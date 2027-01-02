// Unified Selective Backup Exporter & Cross-Tweak Importer for Prism.
//
// Export inspects live item counts asynchronously across 4 categories and lets the user
// selectively bundle ONLY checked categories into a portable JSON archive (`prism-backup.json`):
//   1. Prism Settings (`spotifyglass.*` NSUserDefaults keys)
//   2. Lyrics Overrides & Timing Offsets (per-track SQLite `track_preferences` + global offset + local TTML/LRC files)
//   3. Custom Artist Headers (`Documents/Prism/ArtistHeaders/`)
//   4. Listening Stats (portable JSON records exported from `prism_stats.sqlite`)
//
// Import parses `.json` or `.plist` (XML / binary) backups off the main thread from Prism (v1/v2/v3),
// spoti.pw, Chroma, Taurus, or PwEevee — presenting an inspection modal with detected format,
// exact item counts, individual category checkboxes, and safe Merge vs Overwrite mode (default Merge)
// before modifying anything on disk.
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sqlite3.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Shared/ArtistHeaders/ArtistHeaders.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/ListeningStats/ListeningStats.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "About.h"
#import "BackupSheet.h"

static const NSUInteger kMaxHookFileBytes = 4 * 1024 * 1024;   // 4 MB per embedded file
static const NSUInteger kMaxHookFilesPerDir = 250;

static UIColor *backupRGB(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:1.0];
}

// Every user preference key under `spotifyglass.` travels; install-local counters/caches stay behind.
static BOOL isSetting(NSString *key) {
    if (![key isKindOfClass:NSString.class] || ![key hasPrefix:@"spotifyglass."]) return NO;
    for (NSString *local in @[@"spotifyglass.adblock.counts", @"spotifyglass.privacy.counts", @"spotifyglass.update.",
                              @"spotifyglass.signing.", @"spotifyglass.onboarding.", @"spotifyglass.navbar.stock",
                              @"spotifyglass.redesign.navbar.stock"]) {
        if ([key hasPrefix:local]) return NO;
    }
    return YES;
}

static NSDictionary *storedDefaults(void) {
    return [NSUserDefaults.standardUserDefaults persistentDomainForName:NSBundle.mainBundle.bundleIdentifier] ?: @{};
}

static NSString *documentsDir(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

static NSString *spicyLyricsDBPath(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!caches.length) return nil;
    return [[caches stringByAppendingPathComponent:@"com.prism.cache"] stringByAppendingPathComponent:@"spicy_lyrics_v1.sqlite3"];
}

static void presentControllerSafely(UIViewController *vc, UIViewController *dismissingPicker) {
    dispatch_block_t attempt = ^{
        UIViewController *top = SGTopController();
        if (!top) return;
        BOOL pickerBusy = (dismissingPicker && (top == dismissingPicker || top.presentedViewController == dismissingPicker))
            || top.isBeingDismissed
            || (top.presentedViewController && top.presentedViewController.isBeingDismissed);
        if (pickerBusy) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIViewController *ready = SGTopController();
                if (ready && !ready.isBeingDismissed) {
                    [ready presentViewController:vc animated:YES completion:nil];
                }
            });
            return;
        }
        [top presentViewController:vc animated:YES completion:nil];
    };
    if (NSThread.isMainThread) attempt();
    else dispatch_async(dispatch_get_main_queue(), attempt);
}

static void showAlertWithPicker(NSString *title, NSString *message, UIAlertAction *confirm, NSString *cancelTitle, UIViewController *dismissingPicker) {
    dispatch_block_t work = ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        alert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        if (confirm) [alert addAction:confirm];
        [alert addAction:[UIAlertAction actionWithTitle:(cancelTitle.length ? cancelTitle : (confirm ? @"Cancel" : @"OK"))
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        presentControllerSafely(alert, dismissingPicker);
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

static void showAlert(NSString *title, NSString *message, UIAlertAction *confirm, NSString *cancelTitle) {
    showAlertWithPicker(title, message, confirm, cancelTitle, nil);
}

static NSString *isoNowUTC(void) {
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    fmt.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    return [fmt stringFromDate:NSDate.date];
}

#pragma mark - Safe Relative Path & Directory File Helpers

static BOOL isSafeRelativePath(NSString *relative) {
    if (!relative.length || [relative hasPrefix:@"/"] || [relative hasPrefix:@"~"]) return NO;
    for (NSString *part in relative.pathComponents) {
        if ([part isEqualToString:@".."] || [part isEqualToString:@"/"]) return NO;
    }
    return YES;
}

static NSArray<NSDictionary *> *collectFilesInDirectories(NSArray<NSString *> *absoluteDirs,
                                                          NSSet<NSString *> *allowedExtensions,
                                                          BOOL embedContents) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    NSMutableSet<NSString *> *seenRelPaths = [NSMutableSet set];

    for (NSString *dirPath in absoluteDirs) {
        BOOL isDir = NO;
        if (!dirPath.length || ![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) continue;
        NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:dirPath];
        for (NSString *relFile in en) {
            if (files.count >= kMaxHookFilesPerDir) break;
            if ([relFile.lastPathComponent hasPrefix:@"."]) continue;
            if ([seenRelPaths containsObject:relFile]) continue;
            NSString *fullFile = [dirPath stringByAppendingPathComponent:relFile];
            BOOL subIsDir = NO;
            if (![fm fileExistsAtPath:fullFile isDirectory:&subIsDir] || subIsDir) continue;
            if (allowedExtensions.count && ![allowedExtensions containsObject:relFile.pathExtension.lowercaseString]) continue;
            NSDictionary *attrs = [fm attributesOfItemAtPath:fullFile error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            if (size == 0 || size > kMaxHookFileBytes) continue;

            NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:@{
                @"path": relFile,
                @"size": @(size),
            }];
            if (embedContents) {
                NSData *bytes = [NSData dataWithContentsOfFile:fullFile options:NSDataReadingMappedIfSafe error:nil];
                if (!bytes.length) continue;
                entry[@"encoding"] = @"base64";
                entry[@"data"] = [bytes base64EncodedStringWithOptions:0];
            }
            [seenRelPaths addObject:relFile];
            [files addObject:entry];
        }
    }
    return files;
}

static NSUInteger countValidEmbeddedFiles(NSArray *files) {
    if (![files isKindOfClass:NSArray.class]) return 0;
    NSUInteger count = 0;
    for (id item in files) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *rel = item[@"path"];
        NSString *b64 = item[@"data"];
        if ([rel isKindOfClass:NSString.class] && isSafeRelativePath(rel) &&
            [b64 isKindOfClass:NSString.class] && b64.length > 0) {
            count++;
        }
    }
    return count;
}

static NSUInteger restoreEmbeddedFiles(NSArray *files, NSString *destDir, BOOL clearExisting, BOOL skipExisting, BOOL refreshArtistHeaderCache) {
    if (![files isKindOfClass:NSArray.class] || !destDir.length) return 0;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];

    if (clearExisting) {
        NSArray<NSString *> *existing = [fm contentsOfDirectoryAtPath:destDir error:nil];
        for (NSString *name in existing) {
            if ([name hasPrefix:@"."]) continue;
            [fm removeItemAtPath:[destDir stringByAppendingPathComponent:name] error:nil];
        }
    }

    NSUInteger restored = 0;
    for (id item in files) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *relFile = item[@"path"];
        NSString *b64 = item[@"data"];
        if (![relFile isKindOfClass:NSString.class] || ![b64 isKindOfClass:NSString.class]) continue;
        if (!isSafeRelativePath(relFile)) continue;
        NSString *dest = [destDir stringByAppendingPathComponent:relFile];
        if (skipExisting && [fm fileExistsAtPath:dest]) continue;
        NSData *bytes = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!bytes.length || bytes.length > kMaxHookFileBytes) continue;
        [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if ([bytes writeToFile:dest options:NSDataWritingAtomic error:nil]) {
            restored++;
            if (refreshArtistHeaderCache) {
                UIImage *img = [UIImage imageWithData:bytes];
                NSString *stem = relFile.lastPathComponent.stringByDeletingPathExtension;
                if (img && stem.length) {
                    SGCacheWriteObject(@"artist.headers", stem, img, (NSUInteger)bytes.length);
                    SGCacheWriteData(@"artist.headers", stem, bytes);
                }
            }
        }
    }
    return restored;
}

#pragma mark - Lyrics Overrides & Timing Offsets (Off-Main SQLite + Prefs + Local Files)

static NSArray<NSDictionary<NSString *, id> *> *readLyricsTrackPreferencesOffMain(void) {
    NSString *dbPath = spicyLyricsDBPath();
    if (!dbPath.length || ![NSFileManager.defaultManager fileExistsAtPath:dbPath]) return @[];

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK || !db) {
        if (db) sqlite3_close_v2(db);
        return @[];
    }
    sqlite3_busy_timeout(db, 1500);

    NSMutableArray<NSDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    const char *sql =
        "SELECT track_uri, provider_override, timing_offset_ms, updated_at "
        "FROM track_preferences "
        "WHERE (provider_override IS NOT NULL AND LENGTH(TRIM(provider_override)) > 0) "
        "   OR timing_offset_ms != 0 "
        "ORDER BY updated_at DESC;";
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK && stmt) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const unsigned char *cURI = sqlite3_column_text(stmt, 0);
            if (!cURI) continue;
            NSString *uri = [NSString stringWithUTF8String:(const char *)cURI];
            if (!uri.length) continue;

            const unsigned char *cProv = sqlite3_column_text(stmt, 1);
            NSString *prov = cProv ? [NSString stringWithUTF8String:(const char *)cProv] : nil;
            NSInteger offsetMs = (NSInteger)sqlite3_column_int(stmt, 2);
            int64_t updatedAt = sqlite3_column_int64(stmt, 3);

            if (!prov.length && offsetMs == 0) continue;
            NSMutableDictionary<NSString *, id> *entry = [NSMutableDictionary dictionary];
            entry[@"trackURI"] = uri;
            if (prov.length) entry[@"providerOverride"] = prov;
            entry[@"timingOffsetMs"] = @(MAX((NSInteger)-5000, MIN((NSInteger)5000, offsetMs)));
            if (updatedAt > 0) entry[@"updatedAt"] = @(updatedAt);
            [rows addObject:entry];
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close_v2(db);
    return rows;
}

static NSArray<NSString *> *readAllLyricsPreferenceURIsOffMain(void) {
    NSString *dbPath = spicyLyricsDBPath();
    if (!dbPath.length || ![NSFileManager.defaultManager fileExistsAtPath:dbPath]) return @[];
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK || !db) {
        if (db) sqlite3_close_v2(db);
        return @[];
    }
    sqlite3_busy_timeout(db, 1500);
    NSMutableArray<NSString *> *uris = [NSMutableArray array];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, "SELECT track_uri FROM track_preferences;", -1, &stmt, NULL) == SQLITE_OK && stmt) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const unsigned char *cURI = sqlite3_column_text(stmt, 0);
            if (!cURI) continue;
            NSString *uri = [NSString stringWithUTF8String:(const char *)cURI];
            if (uri.length) [uris addObject:uri];
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_close_v2(db);
    return uris;
}

static NSString *formatLyricsDetail(NSUInteger trackEntries, NSInteger globalOffsetMs, NSUInteger localFiles, NSString *emptyLabel) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (trackEntries > 0) {
        [parts addObject:[NSString stringWithFormat:@"%lu track %@",
                          (unsigned long)trackEntries, trackEntries == 1 ? @"entry" : @"entries"]];
    }
    if (globalOffsetMs != 0) {
        [parts addObject:[NSString stringWithFormat:@"Global %@", SGLyricsFormatTimingOffsetMs(globalOffsetMs)]];
    }
    if (localFiles > 0) {
        [parts addObject:[NSString stringWithFormat:@"%lu local %@",
                          (unsigned long)localFiles, localFiles == 1 ? @"file" : @"files"]];
    }
    return parts.count ? [parts componentsJoinedByString:@" · "] : emptyLabel;
}

static NSUInteger applyLyricsOverridesOffMain(NSArray<NSDictionary *> *trackEntries,
                                              NSNumber *globalOffsetObj,
                                              NSArray *localFiles,
                                              BOOL overwrite) {
    SGSpicyLyricsCache *cache = SGSpicyLyricsCache.shared;
    NSMutableSet<NSString *> *importedURIs = [NSMutableSet set];

    // Pre-canonicalize imported URIs so Overwrite mode only clears tracks absent from the backup.
    for (id item in trackEntries) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *rawURI = item[@"trackURI"] ?: item[@"track_uri"];
        if (![rawURI isKindOfClass:NSString.class] || !rawURI.length) continue;
        NSString *canon = [SGSpicyLyricsCache canonicalTrackURI:rawURI];
        if (canon.length) [importedURIs addObject:canon];
    }

    if (overwrite) {
        NSArray<NSString *> *existingURIs = readAllLyricsPreferenceURIsOffMain();
        for (NSString *uri in existingURIs) {
            if (![importedURIs containsObject:uri]) {
                [cache setProviderOverride:nil forTrackURI:uri];
                [cache setTimingOffsetMs:0 forTrackURI:uri];
            }
        }
    }

    NSUInteger applied = 0;
    for (id item in trackEntries) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = (NSDictionary *)item;
        NSString *rawURI = d[@"trackURI"] ?: d[@"track_uri"];
        if (![rawURI isKindOfClass:NSString.class] || !rawURI.length) continue;
        NSString *canon = [SGSpicyLyricsCache canonicalTrackURI:rawURI];
        if (!canon.length) continue;

        id rawProv = d[@"providerOverride"] ?: d[@"provider_override"];
        NSString *prov = ([rawProv isKindOfClass:NSString.class] && [(NSString *)rawProv length] > 0) ? (NSString *)rawProv : nil;
        id rawOff = d[@"timingOffsetMs"] ?: d[@"timing_offset_ms"];
        NSInteger offset = [rawOff isKindOfClass:NSNumber.class] ? [(NSNumber *)rawOff integerValue] : 0;
        offset = MAX((NSInteger)-5000, MIN((NSInteger)5000, offset));

        if (overwrite) {
            [cache setProviderOverride:prov forTrackURI:canon];
            [cache setTimingOffsetMs:offset forTrackURI:canon];
            if (prov.length || offset != 0) applied++;
        } else {
            // Safe Merge: preserve existing local per-track overrides and timing offsets; only fill missing entries.
            BOOL touched = NO;
            if (prov.length && [cache providerOverrideForTrackURI:canon].length == 0) {
                [cache setProviderOverride:prov forTrackURI:canon];
                touched = YES;
            }
            if (offset != 0 && [cache timingOffsetMsForTrackURI:canon] == 0) {
                [cache setTimingOffsetMs:offset forTrackURI:canon];
                touched = YES;
            }
            if (touched) applied++;
        }
    }

    if (globalOffsetObj) {
        NSInteger gOff = MAX((NSInteger)-5000, MIN((NSInteger)5000, globalOffsetObj.integerValue));
        if (overwrite) {
            SGLyricsSetGlobalTimingOffsetMs(gOff);
            if (gOff != 0) applied++;
        } else if (gOff != 0 && SGLyricsGlobalTimingOffsetMs() == 0) {
            SGLyricsSetGlobalTimingOffsetMs(gOff);
            applied++;
        }
    }

    if ([localFiles isKindOfClass:NSArray.class] && localFiles.count > 0) {
        NSString *lyricsDir = [documentsDir() stringByAppendingPathComponent:@"Lyrics"];
        applied += restoreEmbeddedFiles(localFiles, lyricsDir, overwrite, !overwrite, NO);
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SGLyricsTimingOffsetDidChangeNotification object:nil];
    });
    return applied;
}

#pragma mark - Cross-Tweak Key Mapping & Safe Normalization (Preserved 100%)

static Class kindOf(id value) {
    for (Class kind in @[NSNumber.class, NSString.class, NSArray.class, NSDictionary.class]) {
        if ([value isKindOfClass:kind]) return kind;
    }
    return Nil;
}

// Parses "#RRGGBB" or "0xRRGGBB" hex color strings into integer 0xRRGGBB for Prism's accent keys.
static NSNumber *parseHexRGB(id value) {
    if ([value isKindOfClass:NSNumber.class]) return value;
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    else if ([s.lowercaseString hasPrefix:@"0x"]) s = [s substringFromIndex:2];
    if (s.length != 6) return nil;
    unsigned int rgb = 0;
    if (![[NSScanner scannerWithString:s] scanHexInt:&rgb]) return nil;
    return @(rgb & 0xFFFFFF);
}

// Known third-party preference suffixes (from spoti.pw, Chroma, Taurus, PwEevee) mapped to Prism keys.
static NSDictionary<NSString *, NSString *> *crossTweakAliases(void) {
    static NSDictionary<NSString *, NSString *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            // Appearance / UI
            @"redesign": @"spotifyglass.redesign",
            @"redesignedui": @"spotifyglass.redesign",
            @"redesigned_ui": @"spotifyglass.redesign",
            @"liquidglass": @"spotifyglass.redesign",
            @"liquid_glass": @"spotifyglass.redesign",
            @"amoled": @"spotifyglass.amoled",
            @"amoledmode": @"spotifyglass.amoled",
            @"amoled_mode": @"spotifyglass.amoled",
            @"oled": @"spotifyglass.amoled",
            @"oled_mode": @"spotifyglass.amoled",
            @"pitchblack": @"spotifyglass.amoled",
            @"accent": @"spotifyglass.accent",
            @"accentcolor": @"spotifyglass.accent",
            @"accent_color": @"spotifyglass.accent",
            @"tintcolor": @"spotifyglass.accent",
            @"tint_color": @"spotifyglass.accent",
            @"redesign_accent": @"spotifyglass.redesign.accent",
            @"appicon": @"spotifyglass.appIcon",
            @"app_icon": @"spotifyglass.appIcon",
            // Lyrics
            @"lyricsalltracks": @"spotifyglass.lyricsAllTracks",
            @"lyrics_all_tracks": @"spotifyglass.lyricsAllTracks",
            @"customlyrics": @"spotifyglass.lyricsAllTracks",
            @"custom_lyrics": @"spotifyglass.lyricsAllTracks",
            @"lyricsproviders": @"spotifyglass.lyricsProviders",
            @"lyrics_providers": @"spotifyglass.lyricsProviders",
            @"lyricssources": @"spotifyglass.lyricsProviders",
            @"lyrics_sources": @"spotifyglass.lyricsProviders",
            @"lyricscredit": @"spotifyglass.lyricsCredit",
            @"lyrics_credit": @"spotifyglass.lyricsCredit",
            @"lockscreenlyrics": @"spotifyglass.lockScreenLyrics",
            @"lock_screen_lyrics": @"spotifyglass.lockScreenLyrics",
            @"simulatewords": @"spotifyglass.lyricsSimulateWords",
            @"lyrics_simulate_words": @"spotifyglass.lyricsSimulateWords",
            @"simulatesyllables": @"spotifyglass.lyricsSimulateSyllables",
            @"lyrics_simulate_syllables": @"spotifyglass.lyricsSimulateSyllables",
            // Privacy & clutter
            @"blocktelemetry": @"spotifyglass.blockTelemetry",
            @"block_telemetry": @"spotifyglass.blockTelemetry",
            @"telemetryblock": @"spotifyglass.blockTelemetry",
            @"hidecreatebutton": @"spotifyglass.navbar.hideCreate",
            // Haptics & Live Activity
            @"controlhaptics": @"spotifyglass.controlHaptics",
            @"control_haptics": @"spotifyglass.controlHaptics",
            @"musichaptics": @"spotifyglass.musicHaptics",
            @"music_haptics": @"spotifyglass.musicHaptics",
            @"liveactivity": @"spotifyglass.liveActivity",
            @"live_activity": @"spotifyglass.liveActivity",
            // Artist block & gestures
            @"artistblock": @"spotifyglass.artistBlock",
            @"artist_block": @"spotifyglass.artistBlock",
            @"blockedartists": @"spotifyglass.blockedArtists",
            @"blocked_artists": @"spotifyglass.blockedArtists",
            @"gestures": @"spotifyglass.gestures",
            // Power & caching
            @"autothrottle": @"spotifyglass.power.autoThrottle",
            @"auto_throttle": @"spotifyglass.power.autoThrottle",
            @"lowpowerthrottle": @"spotifyglass.power.autoThrottle",
            @"batterythreshold": @"spotifyglass.power.batteryThreshold",
            @"battery_threshold": @"spotifyglass.power.batteryThreshold",
            @"diskcache": @"spotifyglass.power.diskCache",
            @"disk_cache": @"spotifyglass.power.diskCache",
        };
    });
    return map;
}

static NSString *stripKnownPrefix(NSString *key, NSString **detectedSource) {
    NSArray<NSArray<NSString *> *> *prefixes = @[
        @[@"spotifyglass.", @"spoti.pw"],
        @[@"spotifyglass_", @"spoti.pw"],
        @[@"spotipw.", @"spoti.pw"],
        @[@"spotipw_", @"spoti.pw"],
        @[@"prism.", @"Prism"],
        @[@"prism_", @"Prism"],
        @[@"chroma.", @"Chroma"],
        @[@"chroma_", @"Chroma"],
        @[@"taurus.", @"Taurus"],
        @[@"taurus_", @"Taurus"],
        @[@"pweevee.", @"PwEevee"],
        @[@"pweevee_", @"PwEevee"],
        @[@"eevee.", @"PwEevee"],
        @[@"eevee_", @"PwEevee"],
    ];
    NSString *lower = key.lowercaseString;
    for (NSArray<NSString *> *pair in prefixes) {
        if ([lower hasPrefix:pair[0]]) {
            if (detectedSource && !*detectedSource) *detectedSource = pair[1];
            return [key substringFromIndex:pair[0].length];
        }
    }
    return nil;
}

static NSDictionary<NSString *, id> *normalizeImportedSettings(NSDictionary *raw, NSString **detectedSource, NSUInteger *ignoredOut) {
    NSMutableDictionary<NSString *, id> *normalized = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSString *> *aliases = crossTweakAliases();
    NSUInteger ignored = 0;

    for (id rawKey in raw) {
        id value = raw[rawKey];
        if (![rawKey isKindOfClass:NSString.class] || !value || value == NSNull.null) {
            ignored++;
            continue;
        }
        NSString *key = (NSString *)rawKey;
        NSString *targetKey = nil;
        id mappedValue = value;

        if (isSetting(key)) {
            targetKey = key;
        } else {
            NSString *suffix = stripKnownPrefix(key, detectedSource);
            if (suffix.length) {
                NSString *alias = aliases[suffix.lowercaseString];
                if (alias) {
                    targetKey = alias;
                } else if ([key.lowercaseString hasPrefix:@"spotipw_"] || [key.lowercaseString hasPrefix:@"spotipw."] ||
                           [key.lowercaseString hasPrefix:@"spotifyglass_"] || [key.lowercaseString hasPrefix:@"prism_"] ||
                           [key.lowercaseString hasPrefix:@"prism."]) {
                    NSString *dotted = [suffix stringByReplacingOccurrencesOfString:@"_" withString:@"."];
                    NSString *candidate = [@"spotifyglass." stringByAppendingString:dotted];
                    if (isSetting(candidate)) targetKey = candidate;
                }
            }
        }

        if (!targetKey || !isSetting(targetKey)) {
            ignored++;
            continue;
        }

        if ([targetKey isEqualToString:@"spotifyglass.accent"] || [targetKey isEqualToString:@"spotifyglass.redesign.accent"]) {
            NSNumber *rgb = parseHexRGB(mappedValue);
            if (!rgb) { ignored++; continue; }
            mappedValue = rgb;
            if (![raw objectForKey:@"spotifyglass.redesign.accent"] && [targetKey isEqualToString:@"spotifyglass.accent"]) {
                normalized[@"spotifyglass.redesign.accent"] = rgb;
            }
        }

        if (![NSPropertyListSerialization propertyList:mappedValue isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
            ignored++;
            continue;
        }
        normalized[targetKey] = mappedValue;
    }

    if (ignoredOut) *ignoredOut = ignored;
    return normalized;
}

static NSUInteger applySettingsOnly(NSDictionary<NSString *, id> *settings, BOOL replaceAll, NSUInteger *skippedOut) {
    NSUserDefaults *store = NSUserDefaults.standardUserDefaults;
    NSDictionary *stored = storedDefaults();
    if (replaceAll) {
        for (NSString *key in stored) {
            if (isSetting(key)) [store removeObjectForKey:key];
        }
    }
    NSUInteger applied = 0, skipped = 0;
    for (NSString *key in settings) {
        id value = settings[key];
        id current = stored[key];
        BOOL fits = isSetting(key)
            && [NSPropertyListSerialization propertyList:value isValidForFormat:NSPropertyListBinaryFormat_v1_0]
            && (!current || kindOf(current) == kindOf(value));
        if (fits) {
            [store setObject:value forKey:key];
            applied++;
        } else {
            skipped++;
        }
    }
    if (skippedOut) *skippedOut = skipped;
    return applied;
}

static id parseBackupData(NSData *data) {
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([json isKindOfClass:NSDictionary.class]) return json;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
    if ([plist isKindOfClass:NSDictionary.class]) return plist;
    return nil;
}

static NSArray<NSString *> *artistHeaderCandidateDirs(void) {
    NSString *primary = SGArtistHeadersDirectory();
    NSString *legacy = [documentsDir() stringByAppendingPathComponent:@"ArtistHeaders"];
    return primary.length ? @[primary, legacy] : @[legacy];
}

static NSSet<NSString *> *artistHeaderExtensions(void) {
    return [NSSet setWithArray:@[@"json", @"png", @"jpg", @"jpeg", @"webp"]];
}

static NSSet<NSString *> *localLyricsExtensions(void) {
    return [NSSet setWithArray:@[@"lrc", @"ttml", @"json", @"txt"]];
}

static SGBackupCategoryItem *makeCategoryItem(SGBackupCategoryMask cat,
                                              NSString *title,
                                              NSString *detail,
                                              NSString *symbol,
                                              UIColor *badgeColor,
                                              NSUInteger count,
                                              BOOL available) {
    SGBackupCategoryItem *item = [SGBackupCategoryItem new];
    item.category = cat;
    item.title = title;
    item.detail = detail;
    item.symbol = symbol;
    item.badgeColor = badgeColor;
    item.itemCount = count;
    item.available = available;
    item.selected = available;
    return item;
}

#pragma mark - Selective Export Flow

void SGExportSettings(void) {
    UIViewController *presenter = SGTopController();
    if (!presenter) return;

    SGBackupInspectionSheetController *sheet = [[SGBackupInspectionSheetController alloc] initWithMode:SGBackupSheetModeExport];
    [sheet setInspecting:YES];
    [presenter presentViewController:sheet animated:YES completion:nil];

    __weak SGBackupInspectionSheetController *weakSheet = sheet;

    // 1. Inspect Listening Stats count asynchronously first (flushes active session safely),
    // then gather Settings, Lyrics Overrides/Offsets, and Artist Headers counts on a utility queue.
    SGListeningStatsFetchBackupCount(^(NSUInteger playCount, int64_t totalListenedMs) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            // Category 1: Prism Settings (exclude global lyrics timing offset, which lives under Lyrics Overrides & Offsets)
            NSDictionary *defaults = storedDefaults();
            __block NSUInteger settingsCount = 0;
            [defaults enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, __unused BOOL *stop) {
                if ([key isEqualToString:SGKeyLyricsGlobalTimingOffsetMs]) return;
                if (isSetting(key) && [NSJSONSerialization isValidJSONObject:@[value]]) settingsCount++;
            }];

            // Category 2: Lyrics Overrides & Timing Offsets
            NSArray<NSDictionary<NSString *, id> *> *trackPrefs = readLyricsTrackPreferencesOffMain();
            NSInteger globalOffset = SGLyricsGlobalTimingOffsetMs();
            NSArray<NSDictionary *> *localLyrics = collectFilesInDirectories(SGLocalLyricsDirectories(), localLyricsExtensions(), NO);
            NSUInteger lyricsTotal = trackPrefs.count + (globalOffset != 0 ? 1 : 0) + localLyrics.count;

            // Category 3: Custom Artist Headers
            NSArray<NSDictionary *> *headerFiles = collectFilesInDirectories(artistHeaderCandidateDirs(), artistHeaderExtensions(), NO);
            NSUInteger headerCount = headerFiles.count;

            NSArray<SGBackupCategoryItem *> *items = @[
                makeCategoryItem(SGBackupCategorySettings,
                                 @"Prism Settings",
                                 settingsCount > 0
                                    ? [NSString stringWithFormat:@"%lu %@", (unsigned long)settingsCount, settingsCount == 1 ? @"setting" : @"settings"]
                                    : @"No customized settings",
                                 @"slider.horizontal.3",
                                 backupRGB(0x5E5CE6),
                                 settingsCount,
                                 settingsCount > 0),
                makeCategoryItem(SGBackupCategoryLyricsOverrides,
                                 @"Lyrics Overrides & Offsets",
                                 formatLyricsDetail(trackPrefs.count, globalOffset, localLyrics.count, @"None saved"),
                                 @"quote.bubble.fill",
                                 backupRGB(0xFF9500),
                                 lyricsTotal,
                                 lyricsTotal > 0),
                makeCategoryItem(SGBackupCategoryArtistHeaders,
                                 @"Custom Artist Headers",
                                 headerCount > 0
                                    ? [NSString stringWithFormat:@"%lu custom %@", (unsigned long)headerCount, headerCount == 1 ? @"header" : @"headers"]
                                    : @"None saved",
                                 @"music.mic",
                                 backupRGB(0x32ADE6),
                                 headerCount,
                                 headerCount > 0),
                makeCategoryItem(SGBackupCategoryListeningStats,
                                 @"Listening Stats",
                                 playCount > 0
                                    ? [NSString stringWithFormat:@"%lu %@ · %@", (unsigned long)playCount, playCount == 1 ? @"play" : @"plays", SGListeningStatsFormatDurationMs(totalListenedMs)]
                                    : @"No listening history yet",
                                 @"chart.bar.fill",
                                 backupRGB(0x30D158),
                                 playCount,
                                 playCount > 0),
            ];

            dispatch_async(dispatch_get_main_queue(), ^{
                SGBackupInspectionSheetController *strongSheet = weakSheet;
                if (!strongSheet) return;
                NSString *ver = [NSString stringWithFormat:@"Prism v%s", SG_VERSION];
                [strongSheet configureWithItems:items
                                    sourceBadge:ver
                                   subtitleText:@"Select the categories to include in your portable prism-backup.json archive."
                                       metaNote:@"Only checked categories are serialized. Sensitive account tokens are never exported."];
            });
        });
    });

    sheet.onConfirm = ^(SGBackupCategoryMask selectedMask,
                        __unused SGBackupConflictMode conflictMode,
                        SGBackupInspectionSheetController *activeSheet) {
        [activeSheet setWorking:YES statusText:@"Preparing Backup…"];

        void (^buildBundle)(NSArray<NSDictionary<NSString *, id> *> *statsRecords) = ^(NSArray<NSDictionary<NSString *, id> *> *statsRecords) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSMutableArray<NSString *> *included = [NSMutableArray array];
                NSMutableDictionary<NSString *, id> *payload = [NSMutableDictionary dictionaryWithDictionary:@{
                    @"format": @"prism-backup",
                    @"schemaVersion": @3,
                    @"app": @"Prism",
                    @"mod": @(SG_VERSION),
                    @"spotify": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown",
                    @"exportedAt": isoNowUTC(),
                }];

                if (selectedMask & SGBackupCategorySettings) {
                    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
                    [storedDefaults() enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, __unused BOOL *stop) {
                        if ([key isEqualToString:SGKeyLyricsGlobalTimingOffsetMs]) return;
                        if (isSetting(key) && [NSJSONSerialization isValidJSONObject:@[value]]) settings[key] = value;
                    }];
                    payload[@"settings"] = settings;
                    [included addObject:@"settings"];
                }

                if (selectedMask & SGBackupCategoryLyricsOverrides) {
                    NSArray<NSDictionary<NSString *, id> *> *trackPrefs = readLyricsTrackPreferencesOffMain();
                    NSInteger globalOffset = SGLyricsGlobalTimingOffsetMs();
                    NSArray<NSDictionary *> *localLyrics = collectFilesInDirectories(SGLocalLyricsDirectories(), localLyricsExtensions(), YES);
                    payload[@"lyricsOverrides"] = @{
                        @"globalTimingOffsetMs": @(globalOffset),
                        @"tracks": trackPrefs ?: @[],
                        @"localLyricsFiles": localLyrics ?: @[],
                    };
                    [included addObject:@"lyricsOverrides"];
                }

                if (selectedMask & SGBackupCategoryArtistHeaders) {
                    NSArray<NSDictionary *> *headers = collectFilesInDirectories(artistHeaderCandidateDirs(), artistHeaderExtensions(), YES);
                    payload[@"artistHeaders"] = @{
                        @"directory": @"Prism/ArtistHeaders",
                        @"files": headers ?: @[],
                    };
                    [included addObject:@"artistHeaders"];
                }

                if (selectedMask & SGBackupCategoryListeningStats) {
                    payload[@"listeningStats"] = @{
                        @"schemaVersion": @1,
                        @"records": statsRecords ?: @[],
                    };
                    [included addObject:@"listeningStats"];
                }

                payload[@"includedCategories"] = included;

                NSError *jsonErr = nil;
                NSData *data = [NSJSONSerialization dataWithJSONObject:payload
                                                               options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                                 error:&jsonErr];
                NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"prism-backup.json"]];
                BOOL wrote = (data.length > 0 && [data writeToURL:url atomically:YES]);

                dispatch_async(dispatch_get_main_queue(), ^{
                    [activeSheet dismissViewControllerAnimated:YES completion:^{
                        if (!wrote) {
                            showAlert(@"Export Failed",
                                      jsonErr.localizedDescription ?: @"Could not serialize the selected backup categories.",
                                      nil, @"OK");
                            return;
                        }
                        UIViewController *top = SGTopController();
                        if (!top) return;
                        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
                        share.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
                        UIPopoverPresentationController *pop = share.popoverPresentationController;
                        if (pop && top.view) {
                            pop.sourceView = top.view;
                            pop.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1.0, 1.0);
                            pop.permittedArrowDirections = 0;
                        }
                        [top presentViewController:share animated:YES completion:nil];
                    }];
                });
            });
        };

        if (selectedMask & SGBackupCategoryListeningStats) {
            SGListeningStatsExportRecords(^(NSArray<NSDictionary<NSString *, id> *> *records) {
                buildBundle(records);
            });
        } else {
            buildBundle(nil);
        }
    };
}

#pragma mark - Parsed Backup Model (Off-Main Inspection)

@interface SGParsedBackupBundle : NSObject
@property (nonatomic, copy) NSString *sourceFormatLabel;
@property (nonatomic, copy) NSString *rawSourceName;
@property (nonatomic, copy) NSString *versionTag;
@property (nonatomic) BOOL fullSettingsReplace;
@property (nonatomic) NSUInteger ignoredKeyCount;

// 1. Settings
@property (nonatomic, copy) NSDictionary<NSString *, id> *normalizedSettings;

// 2. Lyrics Overrides & Timing Offsets
@property (nonatomic, copy) NSArray<NSDictionary *> *lyricsTracks;
@property (nonatomic, strong) NSNumber *lyricsGlobalOffsetMs;
@property (nonatomic, copy) NSArray<NSDictionary *> *localLyricsFiles;

// 3. Custom Artist Headers
@property (nonatomic, copy) NSArray<NSDictionary *> *artistHeaderFiles;

// 4. Listening Stats (structured v3 records OR legacy v2 embedded SQLite/JSON)
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *statsRecords;
@property (nonatomic, strong) NSData *legacyStatsSQLiteData;
@property (nonatomic) NSUInteger statsCount;
@property (nonatomic) int64_t statsTotalMs;
@end

@implementation SGParsedBackupBundle
@end

static void inspectLegacySQLiteStatsData(NSData *sqliteData, NSUInteger *countOut, int64_t *totalMsOut) {
    if (!sqliteData.length) return;
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"prism_inspect_%@.sqlite", NSUUID.UUID.UUIDString]];
    if (![sqliteData writeToFile:tmpPath atomically:YES]) return;
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(tmpPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK && db) {
        sqlite3_stmt *stmt = NULL;
        if (sqlite3_prepare_v2(db, "SELECT COUNT(*), COALESCE(SUM(listened_ms), 0) FROM listens;", -1, &stmt, NULL) == SQLITE_OK && stmt) {
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                if (countOut) *countOut = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(stmt, 0));
                if (totalMsOut) *totalMsOut = MAX((int64_t)0, sqlite3_column_int64(stmt, 1));
            }
            sqlite3_finalize(stmt);
        }
        sqlite3_close_v2(db);
    }
    [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
}

static SGParsedBackupBundle *parseBackupBundleOffMain(NSData *data) {
    id root = parseBackupData(data);
    if (![root isKindOfClass:NSDictionary.class]) return nil;

    NSDictionary *dict = (NSDictionary *)root;
    SGParsedBackupBundle *bundle = [SGParsedBackupBundle new];

    // Detect source format cleanly across Prism (v1/v2/v3), spoti.pw, Chroma, Taurus, PwEevee.
    NSString *sourceName = nil;
    BOOL isPrismFormat = ([dict[@"format"] isKindOfClass:NSString.class] && [dict[@"format"] isEqualToString:@"prism-backup"]);
    if (isPrismFormat) {
        sourceName = @"Prism";
    } else if ([dict[@"app"] isKindOfClass:NSString.class]) {
        sourceName = dict[@"app"];
    } else if ([dict[@"settings"] isKindOfClass:NSDictionary.class] && [dict[@"mod"] isKindOfClass:NSString.class]) {
        sourceName = @"spoti.pw";
    }

    if ([dict[@"mod"] isKindOfClass:NSString.class]) {
        bundle.versionTag = dict[@"mod"];
    }

    // 1. Settings
    BOOL hasStructuredTopLevel = isPrismFormat
        || [dict[@"settings"] isKindOfClass:NSDictionary.class]
        || [dict[@"hooks"] isKindOfClass:NSDictionary.class]
        || [dict[@"lyricsOverrides"] isKindOfClass:NSDictionary.class]
        || [dict[@"artistHeaders"] isKindOfClass:NSDictionary.class]
        || [dict[@"listeningStats"] isKindOfClass:NSDictionary.class];

    NSDictionary *rawSettings = [dict[@"settings"] isKindOfClass:NSDictionary.class]
        ? dict[@"settings"]
        : (hasStructuredTopLevel ? nil : dict);

    NSUInteger ignored = 0;
    if (rawSettings) {
        bundle.normalizedSettings = normalizeImportedSettings(rawSettings, &sourceName, &ignored);
        bundle.ignoredKeyCount = ignored;
    } else {
        bundle.normalizedSettings = @{};
    }

    bundle.rawSourceName = sourceName ?: @"External Backup";
    if ([sourceName isEqualToString:@"Prism"]) {
        bundle.sourceFormatLabel = @"Prism Backup";
    } else if ([sourceName isEqualToString:@"spoti.pw"]) {
        bundle.sourceFormatLabel = @"spoti.pw Backup";
    } else if (sourceName.length) {
        bundle.sourceFormatLabel = sourceName;
    } else {
        bundle.sourceFormatLabel = @"External Backup";
    }

    bundle.fullSettingsReplace = ([sourceName isEqualToString:@"Prism"] || [sourceName isEqualToString:@"spoti.pw"])
        && [dict[@"settings"] isKindOfClass:NSDictionary.class];

    NSDictionary *hooks = [dict[@"hooks"] isKindOfClass:NSDictionary.class] ? dict[@"hooks"] : nil;

    // 2. Lyrics Overrides & Timing Offsets (v3 structured + v2 legacy hooks.customLyrics)
    NSDictionary *lyricsObj = [dict[@"lyricsOverrides"] isKindOfClass:NSDictionary.class] ? dict[@"lyricsOverrides"] : nil;
    NSMutableArray<NSDictionary *> *validTracks = [NSMutableArray array];
    if (lyricsObj) {
        NSArray *tracks = [lyricsObj[@"tracks"] isKindOfClass:NSArray.class] ? lyricsObj[@"tracks"] : nil;
        for (id item in tracks) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSString *uri = item[@"trackURI"] ?: item[@"track_uri"];
            if (![uri isKindOfClass:NSString.class] || !uri.length) continue;
            id prov = item[@"providerOverride"] ?: item[@"provider_override"];
            id off = item[@"timingOffsetMs"] ?: item[@"timing_offset_ms"];
            BOOL hasProv = ([prov isKindOfClass:NSString.class] && [(NSString *)prov length] > 0);
            BOOL hasOff = ([off isKindOfClass:NSNumber.class] && [(NSNumber *)off integerValue] != 0);
            if (hasProv || hasOff) [validTracks addObject:item];
        }
        if ([lyricsObj[@"globalTimingOffsetMs"] isKindOfClass:NSNumber.class]) {
            bundle.lyricsGlobalOffsetMs = lyricsObj[@"globalTimingOffsetMs"];
        }
        if ([lyricsObj[@"localLyricsFiles"] isKindOfClass:NSArray.class]) {
            bundle.localLyricsFiles = lyricsObj[@"localLyricsFiles"];
        }
    }
    if (bundle.normalizedSettings[SGKeyLyricsGlobalTimingOffsetMs]) {
        id legacyOffset = bundle.normalizedSettings[SGKeyLyricsGlobalTimingOffsetMs];
        if (!bundle.lyricsGlobalOffsetMs && [legacyOffset isKindOfClass:NSNumber.class]) {
            bundle.lyricsGlobalOffsetMs = (NSNumber *)legacyOffset;
        }
        NSMutableDictionary<NSString *, id> *trimmed = [bundle.normalizedSettings mutableCopy];
        [trimmed removeObjectForKey:SGKeyLyricsGlobalTimingOffsetMs];
        bundle.normalizedSettings = trimmed;
    }
    if (!bundle.localLyricsFiles.count && hooks) {
        NSDictionary *legacyLyrics = [hooks[@"customLyrics"] isKindOfClass:NSDictionary.class] ? hooks[@"customLyrics"] : nil;
        if ([legacyLyrics[@"files"] isKindOfClass:NSArray.class]) {
            bundle.localLyricsFiles = legacyLyrics[@"files"];
        }
    }
    bundle.lyricsTracks = validTracks;

    // 3. Custom Artist Headers (v3 structured + v2 legacy hooks.artistHeaderOverrides)
    NSDictionary *headersObj = [dict[@"artistHeaders"] isKindOfClass:NSDictionary.class] ? dict[@"artistHeaders"] : nil;
    if ([headersObj[@"files"] isKindOfClass:NSArray.class]) {
        bundle.artistHeaderFiles = headersObj[@"files"];
    } else if (hooks) {
        NSDictionary *legacyHeaders = [hooks[@"artistHeaderOverrides"] isKindOfClass:NSDictionary.class] ? hooks[@"artistHeaderOverrides"] : nil;
        if ([legacyHeaders[@"files"] isKindOfClass:NSArray.class]) {
            bundle.artistHeaderFiles = legacyHeaders[@"files"];
        }
    }

    // 4. Listening Stats (v3 structured records + v2 legacy hooks.listeningStatsDB)
    NSDictionary *statsObj = [dict[@"listeningStats"] isKindOfClass:NSDictionary.class] ? dict[@"listeningStats"] : nil;
    if ([statsObj[@"records"] isKindOfClass:NSArray.class]) {
        NSMutableArray<NSDictionary<NSString *, id> *> *validRecs = [NSMutableArray array];
        int64_t totalMs = 0;
        for (id item in (NSArray *)statsObj[@"records"]) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSString *uri = item[@"track_uri"] ?: item[@"trackURI"];
            id playedObj = item[@"played_at"] ?: item[@"playedAt"];
            id listenedObj = item[@"listened_ms"] ?: item[@"listenedMs"];
            if (![uri isKindOfClass:NSString.class] || !uri.length) continue;
            int64_t played = [playedObj isKindOfClass:NSNumber.class] ? [(NSNumber *)playedObj longLongValue] : 0;
            int64_t listened = [listenedObj isKindOfClass:NSNumber.class] ? [(NSNumber *)listenedObj longLongValue] : 0;
            if (played <= 0 || listened <= 0) continue;
            totalMs += listened;
            [validRecs addObject:item];
        }
        bundle.statsRecords = validRecs;
        bundle.statsCount = validRecs.count;
        bundle.statsTotalMs = totalMs;
    } else if (hooks) {
        NSDictionary *legacyStats = [hooks[@"listeningStatsDB"] isKindOfClass:NSDictionary.class] ? hooks[@"listeningStatsDB"] : nil;
        NSArray *files = [legacyStats[@"files"] isKindOfClass:NSArray.class] ? legacyStats[@"files"] : nil;
        for (id f in files) {
            if (![f isKindOfClass:NSDictionary.class]) continue;
            NSString *path = f[@"path"];
            NSString *b64 = f[@"data"];
            if (![path isKindOfClass:NSString.class] || ![b64 isKindOfClass:NSString.class]) continue;
            NSString *ext = path.pathExtension.lowercaseString;
            NSData *rawBytes = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
            if (!rawBytes.length) continue;
            if ([ext isEqualToString:@"json"]) {
                id parsed = [NSJSONSerialization JSONObjectWithData:rawBytes options:0 error:nil];
                NSArray *recs = [parsed isKindOfClass:NSArray.class] ? parsed
                    : ([parsed isKindOfClass:NSDictionary.class] && [parsed[@"records"] isKindOfClass:NSArray.class] ? parsed[@"records"] : nil);
                if (recs.count) {
                    NSMutableArray<NSDictionary<NSString *, id> *> *validRecs = [NSMutableArray array];
                    int64_t totalMs = 0;
                    for (id item in recs) {
                        if (![item isKindOfClass:NSDictionary.class]) continue;
                        NSString *uri = item[@"track_uri"] ?: item[@"trackURI"];
                        id playedObj = item[@"played_at"] ?: item[@"playedAt"];
                        id listenedObj = item[@"listened_ms"] ?: item[@"listenedMs"];
                        if (![uri isKindOfClass:NSString.class] || !uri.length) continue;
                        int64_t played = [playedObj isKindOfClass:NSNumber.class] ? [(NSNumber *)playedObj longLongValue] : 0;
                        int64_t listened = [listenedObj isKindOfClass:NSNumber.class] ? [(NSNumber *)listenedObj longLongValue] : 0;
                        if (played <= 0 || listened <= 0) continue;
                        totalMs += listened;
                        [validRecs addObject:item];
                    }
                    if (validRecs.count) {
                        bundle.statsRecords = validRecs;
                        bundle.statsCount = validRecs.count;
                        bundle.statsTotalMs = totalMs;
                        break;
                    }
                }
            } else if ([ext isEqualToString:@"sqlite"] || [ext isEqualToString:@"sqlite3"] || [ext isEqualToString:@"db"]) {
                NSUInteger c = 0;
                int64_t ms = 0;
                inspectLegacySQLiteStatsData(rawBytes, &c, &ms);
                if (c > 0) {
                    bundle.legacyStatsSQLiteData = rawBytes;
                    bundle.statsCount = c;
                    bundle.statsTotalMs = ms;
                    break;
                }
            }
        }
    }

    return bundle;
}

#pragma mark - Selective Import Flow

static void executeSelectiveImport(SGParsedBackupBundle *bundle,
                                   SGBackupCategoryMask selectedMask,
                                   SGBackupConflictMode conflictMode,
                                   SGBackupInspectionSheetController *sheet) {
    BOOL overwrite = (conflictMode == SGBackupConflictModeOverwrite);
    [sheet setWorking:YES statusText:@"Importing Selected…"];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<NSString *> *summaryLines = [NSMutableArray array];
        BOOL importedSettings = NO;

        // 1. Prism Settings (preserve existing global lyrics timing offset if user unchecked Lyrics Overrides & Offsets)
        if ((selectedMask & SGBackupCategorySettings) && bundle.normalizedSettings.count > 0) {
            BOOL preserveGlobalLyricsOffset = !(selectedMask & SGBackupCategoryLyricsOverrides);
            NSInteger prevGlobalOffset = preserveGlobalLyricsOffset ? SGLyricsGlobalTimingOffsetMs() : 0;
            BOOL hadGlobalOffsetKey = preserveGlobalLyricsOffset &&
                ([NSUserDefaults.standardUserDefaults objectForKey:SGKeyLyricsGlobalTimingOffsetMs] != nil);

            NSUInteger skipped = 0;
            NSUInteger applied = applySettingsOnly(bundle.normalizedSettings, bundle.fullSettingsReplace, &skipped);

            if (preserveGlobalLyricsOffset) {
                if (hadGlobalOffsetKey) SGSetInt(SGKeyLyricsGlobalTimingOffsetMs, prevGlobalOffset);
                else [NSUserDefaults.standardUserDefaults removeObjectForKey:SGKeyLyricsGlobalTimingOffsetMs];
            }

            if (applied > 0) {
                importedSettings = YES;
                [summaryLines addObject:[NSString stringWithFormat:@"• %lu Prism %@",
                    (unsigned long)applied, applied == 1 ? @"setting" : @"settings"]];
            }
            SGLog(@"import: applied %lu settings (skipped %lu)", (unsigned long)applied, (unsigned long)skipped);
        }

        // 2. Lyrics Overrides & Timing Offsets
        if (selectedMask & SGBackupCategoryLyricsOverrides) {
            NSUInteger appliedLyrics = applyLyricsOverridesOffMain(bundle.lyricsTracks,
                                                                   bundle.lyricsGlobalOffsetMs,
                                                                   bundle.localLyricsFiles,
                                                                   overwrite);
            [summaryLines addObject:[NSString stringWithFormat:@"• %lu lyrics %@ (%@)",
                (unsigned long)appliedLyrics,
                appliedLyrics == 1 ? @"override/offset" : @"overrides/offsets",
                overwrite ? @"Overwritten" : @"Merged"]];
            SGLog(@"import: applied %lu lyrics overrides/offsets (overwrite=%d)", (unsigned long)appliedLyrics, overwrite);
        }

        // 3. Custom Artist Headers
        if ((selectedMask & SGBackupCategoryArtistHeaders) && bundle.artistHeaderFiles.count > 0) {
            NSUInteger restoredHeaders = restoreEmbeddedFiles(bundle.artistHeaderFiles, SGArtistHeadersDirectory(), NO, NO, YES);
            [summaryLines addObject:[NSString stringWithFormat:@"• %lu custom artist %@",
                (unsigned long)restoredHeaders, restoredHeaders == 1 ? @"header" : @"headers"]];
            SGLog(@"import: restored %lu custom artist headers", (unsigned long)restoredHeaders);
        }

        void (^finishUI)(void) = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                [sheet dismissViewControllerAnimated:YES completion:^{
                    SGPlayFeedback(SGFeedbackAdd);
                    NSMutableString *msg = [NSMutableString stringWithString:
                        summaryLines.count ? [summaryLines componentsJoinedByString:@"\n"] : @"Selected categories processed."];
                    if (importedSettings) {
                        [msg appendString:@"\n\nRestart Spotify to apply imported Prism Settings."];
                        showAlert(@"Import Complete",
                                  msg,
                                  [UIAlertAction actionWithTitle:@"Restart Now"
                                                           style:UIAlertActionStyleDefault
                                                         handler:^(__unused UIAlertAction *a) {
                                      SGRestartSpotify();
                                  }],
                                  @"Later");
                    } else {
                        [msg appendString:@"\n\nYour changes are active immediately."];
                        showAlert(@"Import Complete", msg, nil, @"OK");
                    }
                }];
            });
        };

        // 4. Listening Stats (async serial DB transaction)
        if ((selectedMask & SGBackupCategoryListeningStats) && bundle.statsCount > 0) {
            if (bundle.statsRecords.count > 0) {
                SGListeningStatsImportRecords(bundle.statsRecords, overwrite, ^(NSUInteger imported, NSUInteger skipped) {
                    NSString *skipNote = (!overwrite && skipped > 0)
                        ? [NSString stringWithFormat:@", %lu duplicate%@ skipped", (unsigned long)skipped, skipped == 1 ? @"" : @"s"]
                        : @"";
                    [summaryLines addObject:[NSString stringWithFormat:@"• %lu listening stats %@ (%@%@)",
                        (unsigned long)imported,
                        imported == 1 ? @"play" : @"plays",
                        overwrite ? @"Overwritten" : @"Merged",
                        skipNote]];
                    SGLog(@"import: listening stats imported %lu, skipped %lu (overwrite=%d)",
                          (unsigned long)imported, (unsigned long)skipped, overwrite);
                    finishUI();
                });
                return;
            } else if (bundle.legacyStatsSQLiteData.length > 0) {
                NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"prism_import_%@.sqlite", NSUUID.UUID.UUIDString]];
                if ([bundle.legacyStatsSQLiteData writeToFile:tmpPath atomically:YES]) {
                    SGListeningStatsImportFromSQLiteFile(tmpPath, overwrite, ^(NSUInteger imported, NSUInteger skipped) {
                        [NSFileManager.defaultManager removeItemAtPath:tmpPath error:nil];
                        [summaryLines addObject:[NSString stringWithFormat:@"• %lu listening stats %@ (%@)",
                            (unsigned long)imported,
                            imported == 1 ? @"play" : @"plays",
                            overwrite ? @"Overwritten" : @"Merged"]];
                        SGLog(@"import: legacy sqlite stats imported %lu, skipped %lu", (unsigned long)imported, (unsigned long)skipped);
                        finishUI();
                    });
                    return;
                }
            }
        }

        finishUI();
    });
}

@interface SGSettingsPicker : NSObject <UIDocumentPickerDelegate>
@end

@implementation SGSettingsPicker

- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;

    // Parse and validate entirely off the main thread without modifying any local data yet.
    __weak UIViewController *weakPicker = picker;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (scoped) [url stopAccessingSecurityScopedResource];

        SGParsedBackupBundle *bundle = parseBackupBundleOffMain(data);
        if (!bundle) {
            showAlertWithPicker(@"Unsupported Backup File",
                                @"Choose a .json or .plist backup exported from Prism, spoti.pw, Chroma, Taurus, or PwEevee.",
                                nil, @"OK", weakPicker);
            return;
        }

        NSUInteger settingsCount = bundle.normalizedSettings.count;
        NSUInteger localLyricsCount = countValidEmbeddedFiles(bundle.localLyricsFiles);
        NSInteger globalOffset = bundle.lyricsGlobalOffsetMs ? bundle.lyricsGlobalOffsetMs.integerValue : 0;
        NSUInteger lyricsTotal = bundle.lyricsTracks.count + (globalOffset != 0 ? 1 : 0) + localLyricsCount;
        NSUInteger headerCount = countValidEmbeddedFiles(bundle.artistHeaderFiles);
        NSUInteger statsCount = bundle.statsCount;

        if (settingsCount == 0 && lyricsTotal == 0 && headerCount == 0 && statsCount == 0) {
            NSString *msg = bundle.ignoredKeyCount > 0
                ? [NSString stringWithFormat:@"Read %lu key%@, but none matched Prism's compatible backup schema.",
                   (unsigned long)bundle.ignoredKeyCount, bundle.ignoredKeyCount == 1 ? @"" : @"s"]
                : @"This backup file does not contain any importable settings or local Prism data.";
            showAlertWithPicker(@"No Compatible Data Found", msg, nil, @"OK", weakPicker);
            return;
        }

        NSArray<SGBackupCategoryItem *> *items = @[
            makeCategoryItem(SGBackupCategorySettings,
                             @"Prism Settings",
                             settingsCount > 0
                                ? [NSString stringWithFormat:@"%lu compatible %@", (unsigned long)settingsCount, settingsCount == 1 ? @"setting" : @"settings"]
                                : @"Not in backup",
                             @"slider.horizontal.3",
                             backupRGB(0x5E5CE6),
                             settingsCount,
                             settingsCount > 0),
            makeCategoryItem(SGBackupCategoryLyricsOverrides,
                             @"Lyrics Overrides & Offsets",
                             formatLyricsDetail(bundle.lyricsTracks.count, globalOffset, localLyricsCount, @"Not in backup"),
                             @"quote.bubble.fill",
                             backupRGB(0xFF9500),
                             lyricsTotal,
                             lyricsTotal > 0),
            makeCategoryItem(SGBackupCategoryArtistHeaders,
                             @"Custom Artist Headers",
                             headerCount > 0
                                ? [NSString stringWithFormat:@"%lu custom %@", (unsigned long)headerCount, headerCount == 1 ? @"header" : @"headers"]
                                : @"Not in backup",
                             @"music.mic",
                             backupRGB(0x32ADE6),
                             headerCount,
                             headerCount > 0),
            makeCategoryItem(SGBackupCategoryListeningStats,
                             @"Listening Stats",
                             statsCount > 0
                                ? (bundle.statsTotalMs > 0
                                    ? [NSString stringWithFormat:@"%lu %@ · %@", (unsigned long)statsCount, statsCount == 1 ? @"play" : @"plays", SGListeningStatsFormatDurationMs(bundle.statsTotalMs)]
                                    : [NSString stringWithFormat:@"%lu %@", (unsigned long)statsCount, statsCount == 1 ? @"play" : @"plays"])
                                : @"Not in backup",
                             @"chart.bar.fill",
                             backupRGB(0x30D158),
                             statsCount,
                             statsCount > 0),
        ];

        NSString *badge = bundle.versionTag.length
            ? [NSString stringWithFormat:@"%@ · %@", bundle.sourceFormatLabel, bundle.versionTag]
            : bundle.sourceFormatLabel;

        NSString *metaNote = nil;
        if (bundle.ignoredKeyCount > 0) {
            metaNote = [NSString stringWithFormat:@"%lu unknown %@ safely ignored during inspection.",
                        (unsigned long)bundle.ignoredKeyCount,
                        bundle.ignoredKeyCount == 1 ? @"key was" : @"keys were"];
        } else if (settingsCount > 0) {
            metaNote = bundle.fullSettingsReplace
                ? @"Importing Prism Settings replaces current preferences; unchecked categories remain untouched."
                : @"Mapped cross-tweak settings safely merge into your existing Prism preferences.";
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            SGBackupInspectionSheetController *sheet = [[SGBackupInspectionSheetController alloc] initWithMode:SGBackupSheetModeImport];
            [sheet configureWithItems:items
                          sourceBadge:badge
                         subtitleText:@"Inspect detected categories and choose what to import. Nothing has been modified yet."
                             metaNote:metaNote];
            sheet.onConfirm = ^(SGBackupCategoryMask selectedMask,
                                SGBackupConflictMode conflictMode,
                                SGBackupInspectionSheetController *activeSheet) {
                executeSelectiveImport(bundle, selectedMask, conflictMode, activeSheet);
            };
            presentControllerSafely(sheet, weakPicker);
        });
    });
}

@end

void SGImportSettings(void) {
    static SGSettingsPicker *delegate;
    if (!delegate) delegate = [SGSettingsPicker new];
    NSArray<UTType *> *types = @[UTTypeJSON, UTTypePropertyList, UTTypeXML, UTTypeData];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    picker.delegate = delegate;
    [SGTopController() presentViewController:picker animated:YES completion:nil];
}

SGModSection *SGBackupSection(void) {
    SGModRow *exp = SGWithSymbol(
        SGActionRow(@"Export Full Backup",
                    @"Inspect live counts and selectively export settings, lyrics offsets, headers & stats",
                    ^{ SGExportSettings(); }),
        @"square.and.arrow.up"
    );
    SGModRow *imp = SGWithSymbol(
        SGActionRow(@"Import Backup",
                    @"Inspect & selectively restore .json or .plist from Prism, spoti.pw, Chroma, Taurus, or PwEevee",
                    ^{ SGImportSettings(); }),
        @"square.and.arrow.down"
    );
    return SGNotedSection(@"Backup & Restore", @[exp, imp],
                          @"Selective inspection modal lets you pick exact categories to export or import with safe Merge or Overwrite handling.");
}
