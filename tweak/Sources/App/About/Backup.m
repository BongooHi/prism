// Full Backup Exporter & Cross-Tweak Importer for Prism.
//
// Export creates a single portable JSON bundle (`prism-backup.json`) holding:
//   1. All normalized Prism `spotifyglass.*` preferences.
//   2. Directory hook payloads & manifests for local listening stats DB (`Documents/Prism/Stats/`),
//      custom lyrics (`Documents/Lyrics/`), artist header overrides (`Documents/Prism/ArtistHeaders/`),
//      and custom audio effects libraries (`Documents/Prism/Audio effects/`).
//
// Import parses `.json` or `.plist` (XML / binary) backups from Prism, spoti.pw, Chroma, Taurus,
// or PwEevee — safely mapping legacy UserDefaults prefixes (`spotipw_`, `chroma_`, `taurus_`,
// `pweevee_`, `eevee_`, `spotifyglass_`) into Prism's `spotifyglass.*` keys while strictly
// validating value types and ignoring unknown keys.
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "About.h"

static const NSUInteger kMaxHookFileBytes = 4 * 1024 * 1024;   // 4 MB per embedded hook file
static const NSUInteger kMaxHookFilesPerDir = 250;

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

static void showAlert(NSString *title, NSString *message, UIAlertAction *confirm) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    if (confirm) [alert addAction:confirm];
    [alert addAction:[UIAlertAction actionWithTitle:confirm ? @"Cancel" : @"OK" style:UIAlertActionStyleCancel handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

#pragma mark - directory hooks (export & restore)

static BOOL isSafeRelativePath(NSString *relative) {
    if (!relative.length || [relative hasPrefix:@"/"] || [relative hasPrefix:@"~"]) return NO;
    for (NSString *part in relative.pathComponents) {
        if ([part isEqualToString:@".."] || [part isEqualToString:@"/"]) return NO;
    }
    return YES;
}

static NSDictionary *exportDirectoryHook(NSArray<NSString *> *relativeCandidates, NSSet<NSString *> *allowedExtensions, BOOL embedContents) {
    NSString *docs = documentsDir();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *chosenRel = relativeCandidates.firstObject ?: @"";
    NSString *chosenPath = nil;
    for (NSString *rel in relativeCandidates) {
        NSString *full = [docs stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            chosenRel = rel;
            chosenPath = full;
            break;
        }
    }
    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    if (chosenPath) {
        NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:chosenPath];
        for (NSString *relFile in en) {
            if (files.count >= kMaxHookFilesPerDir) break;
            if ([relFile.lastPathComponent hasPrefix:@"."]) continue;
            NSString *fullFile = [chosenPath stringByAppendingPathComponent:relFile];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:fullFile isDirectory:&isDir] || isDir) continue;
            if (allowedExtensions.count && ![allowedExtensions containsObject:relFile.pathExtension.lowercaseString]) continue;
            NSDictionary *attrs = [fm attributesOfItemAtPath:fullFile error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:@{
                @"path": relFile,
                @"size": @(size),
            }];
            if (embedContents && size > 0 && size <= kMaxHookFileBytes) {
                NSData *bytes = [NSData dataWithContentsOfFile:fullFile options:NSDataReadingMappedIfSafe error:nil];
                if (bytes.length) {
                    entry[@"encoding"] = @"base64";
                    entry[@"data"] = [bytes base64EncodedStringWithOptions:0];
                }
            }
            [files addObject:entry];
        }
    }
    return @{
        @"directory": chosenRel,
        @"exists": @(chosenPath != nil),
        @"files": files,
    };
}

static NSUInteger restoreDirectoryHook(NSDictionary *hook, NSString *targetRelativeDir) {
    if (![hook isKindOfClass:NSDictionary.class]) return 0;
    NSArray *files = hook[@"files"];
    if (![files isKindOfClass:NSArray.class] || !files.count) return 0;
    NSString *docs = documentsDir();
    NSString *baseDir = [docs stringByAppendingPathComponent:targetRelativeDir];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSUInteger restored = 0;
    for (id item in files) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *relFile = item[@"path"];
        NSString *b64 = item[@"data"];
        if (![relFile isKindOfClass:NSString.class] || ![b64 isKindOfClass:NSString.class]) continue;
        if (!isSafeRelativePath(relFile)) continue;
        NSData *bytes = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!bytes.length || bytes.length > kMaxHookFileBytes) continue;
        NSString *dest = [baseDir stringByAppendingPathComponent:relFile];
        [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if ([bytes writeToFile:dest options:NSDataWritingAtomic error:nil]) restored++;
    }
    return restored;
}

static NSString *isoNowUTC(void) {
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    fmt.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    return [fmt stringFromDate:NSDate.date];
}

void SGExportSettings(void) {
    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
    [storedDefaults() enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        if (isSetting(key) && [NSJSONSerialization isValidJSONObject:@[value]]) settings[key] = value;
    }];
    NSDictionary *hooks = @{
        @"listeningStatsDB": exportDirectoryHook(@[@"Prism/Stats", @"ListeningStats"],
                                                 [NSSet setWithArray:@[@"sqlite", @"sqlite3", @"db", @"json"]], YES),
        @"customLyrics": exportDirectoryHook(@[@"Lyrics", @"Prism/Lyrics"],
                                             [NSSet setWithArray:@[@"lrc", @"ttml", @"json", @"txt"]], YES),
        @"artistHeaderOverrides": exportDirectoryHook(@[@"Prism/ArtistHeaders", @"ArtistHeaders"],
                                                      [NSSet setWithArray:@[@"json", @"png", @"jpg", @"jpeg", @"webp"]], YES),
        @"audioEffectsProfiles": exportDirectoryHook(@[@"Prism/Audio effects", @"spoti.pw/Audio effects"],
                                                     [NSSet setWithArray:@[@"wav", @"flac", @"irs", @"vdc", @"eel"]], NO),
    };
    NSDictionary *file = @{
        @"format": @"prism-backup",
        @"schemaVersion": @2,
        @"app": @"Prism",
        @"mod": @(SG_VERSION),
        @"spotify": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown",
        @"exportedAt": isoNowUTC(),
        @"settings": settings,
        @"hooks": hooks,
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:file options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"prism-backup.json"]];
    [data writeToURL:url atomically:YES];

    UIViewController *top = SGTopController();
    UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    sheet.popoverPresentationController.sourceView = top.view;
    [top presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - cross-tweak key mapping & safe import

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
                // 1) Check explicit alias map (covers Chroma, Taurus, PwEevee, snake_case spotipw_*)
                NSString *alias = aliases[suffix.lowercaseString];
                if (alias) {
                    targetKey = alias;
                } else if ([key.lowercaseString hasPrefix:@"spotipw_"] || [key.lowercaseString hasPrefix:@"spotipw."] ||
                           [key.lowercaseString hasPrefix:@"spotifyglass_"] || [key.lowercaseString hasPrefix:@"prism_"] ||
                           [key.lowercaseString hasPrefix:@"prism."]) {
                    // 2) Direct prefix rewrite for spotipw_ / spotifyglass_ / prism_ keys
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

        // Convert hex strings (e.g. "#FF2D55" from Chroma/Taurus) when mapping into accent color keys
        if ([targetKey isEqualToString:@"spotifyglass.accent"] || [targetKey isEqualToString:@"spotifyglass.redesign.accent"]) {
            NSNumber *rgb = parseHexRGB(mappedValue);
            if (!rgb) { ignored++; continue; }
            mappedValue = rgb;
            // Apply accent to redesigned look as well if coming from a non-Prism tweak that only had one accent key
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

// A key already stored keeps its type: the hooks send boolValue to whatever they find at launch, and
// an array there would crash Spotify before the reset row could be reached.
static void applyImport(NSDictionary<NSString *, id> *settings, NSDictionary *hooks, BOOL replaceAll) {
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
    NSUInteger hookFiles = 0;
    if ([hooks isKindOfClass:NSDictionary.class]) {
        hookFiles += restoreDirectoryHook(hooks[@"listeningStatsDB"], @"Prism/Stats");
        hookFiles += restoreDirectoryHook(hooks[@"customLyrics"], @"Lyrics");
        hookFiles += restoreDirectoryHook(hooks[@"artistHeaderOverrides"], @"Prism/ArtistHeaders");
    }
    SGLog(@"import: applied %lu keys, skipped %lu, restored %lu hook files",
          (unsigned long)applied, (unsigned long)skipped, (unsigned long)hookFiles);
    SGRestartSpotify();
}

static id parseBackupData(NSData *data) {
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([json isKindOfClass:NSDictionary.class]) return json;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
    if ([plist isKindOfClass:NSDictionary.class]) return plist;
    return nil;
}

@interface SGSettingsPicker : NSObject <UIDocumentPickerDelegate>
@end

@implementation SGSettingsPicker

- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
    if (scoped) [url stopAccessingSecurityScopedResource];

    id root = parseBackupData(data);
    if (![root isKindOfClass:NSDictionary.class]) {
        showAlert(@"Unsupported backup file", @"Choose a .json or .plist backup exported from Prism, spoti.pw, Chroma, Taurus, or PwEevee.", nil);
        return;
    }

    NSDictionary *dict = (NSDictionary *)root;
    NSDictionary *rawSettings = [dict[@"settings"] isKindOfClass:NSDictionary.class] ? dict[@"settings"] : dict;
    NSDictionary *hooks = [dict[@"hooks"] isKindOfClass:NSDictionary.class] ? dict[@"hooks"] : nil;

    NSString *sourceName = nil;
    if ([dict[@"format"] isKindOfClass:NSString.class] && [dict[@"format"] isEqualToString:@"prism-backup"]) {
        sourceName = @"Prism";
    } else if ([dict[@"app"] isKindOfClass:NSString.class]) {
        sourceName = dict[@"app"];
    } else if ([dict[@"settings"] isKindOfClass:NSDictionary.class] && [dict[@"mod"] isKindOfClass:NSString.class]) {
        sourceName = @"spoti.pw";
    }

    NSUInteger ignored = 0;
    NSDictionary<NSString *, id> *normalized = normalizeImportedSettings(rawSettings, &sourceName, &ignored);
    BOOL fullReplace = ([sourceName isEqualToString:@"Prism"] || [sourceName isEqualToString:@"spoti.pw"])
                    && [dict[@"settings"] isKindOfClass:NSDictionary.class];

    NSUInteger hookFileCount = 0;
    if (hooks) {
        for (NSString *k in @[@"listeningStatsDB", @"customLyrics", @"artistHeaderOverrides"]) {
            NSDictionary *h = [hooks[k] isKindOfClass:NSDictionary.class] ? hooks[k] : nil;
            NSArray *files = [h[@"files"] isKindOfClass:NSArray.class] ? h[@"files"] : nil;
            for (NSDictionary *f in files) {
                if ([f isKindOfClass:NSDictionary.class] && [f[@"data"] isKindOfClass:NSString.class]) hookFileCount++;
            }
        }
    }

    if (!normalized.count && hookFileCount == 0) {
        showAlert(@"No compatible settings found",
                  [NSString stringWithFormat:@"Read %lu keys, none matched Prism's settings schema.", (unsigned long)ignored],
                  nil);
        return;
    }

    NSString *sourceLabel = sourceName ?: @"external backup";
    NSString *ver = [dict[@"mod"] isKindOfClass:NSString.class] ? [NSString stringWithFormat:@" (%@)", dict[@"mod"]] : @"";
    NSMutableString *message = [NSMutableString stringWithFormat:
        @"Detected %@%@: %lu compatible setting%@%@.",
        sourceLabel, ver, (unsigned long)normalized.count, normalized.count == 1 ? @"" : @"s",
        ignored ? [NSString stringWithFormat:@" (%lu unknown key%@ safely ignored)", (unsigned long)ignored, ignored == 1 ? @"" : @"s"] : @""];
    if (hookFileCount > 0) {
        [message appendFormat:@" Also restores %lu local hook file%@ (custom lyrics, stats, artist headers).",
         (unsigned long)hookFileCount, hookFileCount == 1 ? @"" : @"s"];
    }
    [message appendString:fullReplace
        ? @"\n\nYour current Prism settings will be replaced and Spotify will restart."
        : @"\n\nMapped settings will be merged into your current Prism configuration and Spotify will restart."];

    showAlert(@"Import backup?", message, [UIAlertAction actionWithTitle:@"Import and restart" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        applyImport(normalized, hooks, fullReplace);
    }]);
}

@end

void SGImportSettings(void) {
    static SGSettingsPicker *delegate;
    if (!delegate) delegate = [SGSettingsPicker new];
    NSArray<UTType *> *types = @[UTTypeJSON, UTTypePropertyList, UTTypeXML, UTTypeData];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = delegate;
    [SGTopController() presentViewController:picker animated:YES completion:nil];
}

SGModSection *SGBackupSection(void) {
    SGModRow *exp = SGWithSymbol(
        SGActionRow(@"Export Full Backup",
                    @"Saves Prism settings and local data hooks (stats, custom lyrics, artist headers)",
                    ^{ SGExportSettings(); }),
        @"square.and.arrow.up"
    );
    SGModRow *imp = SGWithSymbol(
        SGActionRow(@"Import Backup",
                    @"Imports .json or .plist from Prism, spoti.pw, Chroma, Taurus, or PwEevee",
                    ^{ SGImportSettings(); }),
        @"square.and.arrow.down"
    );
    return SGNotedSection(@"Backup & Restore", @[exp, imp],
                          @"Exports a single portable JSON bundle. Cross-tweak imports safely map known legacy keys and ignore unknown entries.");
}
