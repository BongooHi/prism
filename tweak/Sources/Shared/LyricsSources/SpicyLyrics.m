// Slot #3: Spicy Lyrics (Apple Music syllable endpoint & sanctioned Spicy Developer API).
//
// Respects Spicy Lyrics' Terms of Service:
//   - Never scrapes or queries Spicy's internal extension-only endpoints (client.spicylyrics.org).
//   - Uses the official Developer API (https://api.spicylyrics.org/v1/lyrics/{id}) ONLY when the user
//     has configured their own sanctioned API key from developers.spicylyrics.org.
//   - Otherwise resolves the track via Apple's public iTunes Search catalog and fetches Apple Music
//     syllable TTML/JSON from the public Apple Music syllable endpoint.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

static NSString *const kSpicyDevAPI = @"https://api.spicylyrics.org/v1/lyrics/";
static NSString *const kITunesSearchAPI = @"https://itunes.apple.com/search";
static NSString *const kPublicAppleMusicLyricsAPI = @"https://lyrics.paxsenix.org/apple-music/lyrics";
static const NSInteger kSpicyLengthSlack = 4;

NSString *SGSpicyDeveloperAPIKey(void) {
    NSString *raw = [NSUserDefaults.standardUserDefaults stringForKey:SGKeySpicyAPIKey];
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return trimmed.length ? trimmed : nil;
}

void SGSetSpicyDeveloperAPIKey(NSString *key) {
    NSString *trimmed = [key stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length) [NSUserDefaults.standardUserDefaults setObject:trimmed forKey:SGKeySpicyAPIKey];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:SGKeySpicyAPIKey];
}

static NSDictionary<NSString *, NSString *> *spicyHeaders(NSString *bearerKey) {
    NSMutableDictionary<NSString *, NSString *> *h = [NSMutableDictionary dictionaryWithDictionary:@{
        @"User-Agent": @"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)",
        @"Accept": @"application/json",
    }];
    if (bearerKey.length) {
        h[@"Authorization"] = [@"Bearer " stringByAppendingString:bearerKey];
    }
    return h;
}

static NSString *normStr(NSString *s) {
    if (!s.length) return @"";
    NSString *folded = [[s lowercaseString] stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:NSLocale.currentLocale];
    NSMutableString *out = [NSMutableString stringWithCapacity:folded.length];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    for (NSUInteger i = 0; i < folded.length; i++) {
        unichar c = [folded characterAtIndex:i];
        if ([alnum characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

static NSString *bestAppleMusicTrackID(id root, SGLyricsQuery *query) {
    NSArray *results = [root isKindOfClass:NSDictionary.class] ? root[@"results"] : nil;
    if (![results isKindOfClass:NSArray.class] || !results.count) return nil;

    NSString *wantTitle = normStr(query.title);
    NSString *leadArtist = [query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist;
    leadArtist = [leadArtist componentsSeparatedByString:@","].firstObject ?: leadArtist;
    NSString *wantArtist = normStr(leadArtist);
    NSString *wantAlbum = normStr(query.album);

    NSString *bestID = nil;
    NSInteger bestScore = NSIntegerMin;

    for (NSDictionary *item in results) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        id trackIdObj = item[@"trackId"];
        NSString *candID = SGLyricsString(trackIdObj);
        if (!candID.length) continue;

        NSInteger lengthSec = SGLyricsInteger(item[@"trackTimeMillis"]) / 1000;
        NSInteger diff = (query.seconds > 0 && lengthSec > 0) ? labs(lengthSec - query.seconds) : 0;
        if (query.seconds > 0 && lengthSec > 0 && diff > kSpicyLengthSlack) continue;

        NSString *candArtist = normStr([item[@"artistName"] isKindOfClass:NSString.class] ? item[@"artistName"] : @"");
        NSString *candTitle = normStr([item[@"trackName"] isKindOfClass:NSString.class] ? item[@"trackName"] : @"");
        NSString *candAlbum = normStr([item[@"collectionName"] isKindOfClass:NSString.class] ? item[@"collectionName"] : @"");

        if (wantArtist.length && candArtist.length &&
            ![candArtist containsString:wantArtist] && ![wantArtist containsString:candArtist]) {
            continue;
        }

        NSInteger score = 100 - diff * 12;
        if ([candTitle isEqualToString:wantTitle]) score += 40;
        else if (wantTitle.length && ([candTitle containsString:wantTitle] || [wantTitle containsString:candTitle])) score += 15;
        else continue;

        if (wantAlbum.length && candAlbum.length &&
            ([candAlbum isEqualToString:wantAlbum] || [candAlbum containsString:wantAlbum])) {
            score += 20;
        }

        if (score > bestScore) {
            bestScore = score;
            bestID = candID;
        }
    }
    return bestID;
}

static void fetchPublicAppleMusicSyllables(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    if (!query.title.length || !query.artist.length) {
        done(nil);
        return;
    }

    NSString *leadArtist = [query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist;
    NSString *term = [NSString stringWithFormat:@"%@ %@", query.title, leadArtist];
    NSURL *searchURL = SGLyricsURL(kITunesSearchAPI, @{
        @"term": term,
        @"entity": @"song",
        @"limit": @"15",
    });

    void (^fetchByAppleID)(NSString *) = ^(NSString *appleID) {
        if (!appleID.length) {
            done(nil);
            return;
        }
        NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID ?: @""];
        NSString *lang = SGLyricsTranslationLanguage();
        NSURL *ttmlURL = SGLyricsURL(kPublicAppleMusicLyricsAPI, @{
            @"id": appleID,
            @"ttml": @"true",
            @"v": @"2",
        });
        SGLyricsGetJSON(ttmlURL, spicyHeaders(nil), ^(id payload) {
            SGSpicyLyricDocument *doc = nil;
            if ([payload isKindOfClass:NSDictionary.class] || [payload isKindOfClass:NSArray.class]) {
                NSData *rawData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
                if (rawData.length) {
                    doc = [SGSpicyLyricsParser parseJSON:rawData
                                                trackURI:trackURI
                                                sourceId:@"apple_music"
                                              sourceName:@"Apple Music"
                                preferredTranslationLang:lang];
                }
            }
            if (doc && doc.lines.count) {
                SGLog(@"spicy: Apple Music id %@ yielded %lu lines (sync=%ld)",
                      appleID, (unsigned long)doc.lines.count, (long)doc.syncType);
                done(SGLyricsResultFromSpicyDocument(doc));
                return;
            }

            // Fallback to structured syllable JSON endpoint without ttml=true
            NSURL *jsonURL = SGLyricsURL(kPublicAppleMusicLyricsAPI, @{@"id": appleID});
            SGLyricsGetJSON(jsonURL, spicyHeaders(nil), ^(id jsonPayload) {
                SGSpicyLyricDocument *fallbackDoc = nil;
                if ([jsonPayload isKindOfClass:NSDictionary.class] || [jsonPayload isKindOfClass:NSArray.class]) {
                    NSData *rawData = [NSJSONSerialization dataWithJSONObject:jsonPayload options:0 error:nil];
                    if (rawData.length) {
                        fallbackDoc = [SGSpicyLyricsParser parseJSON:rawData
                                                            trackURI:trackURI
                                                            sourceId:@"apple_music"
                                                          sourceName:@"Apple Music"
                                            preferredTranslationLang:lang];
                    }
                }
                done(SGLyricsResultFromSpicyDocument(fallbackDoc));
            });
        });
    };

    SGLyricsGetJSON(searchURL, spicyHeaders(nil), ^(id root) {
        NSString *appleID = bestAppleMusicTrackID(root, query);
        if (appleID.length) {
            fetchByAppleID(appleID);
            return;
        }
        // Retry with title-only search when combined term returned 0 results (e.g., localized featured artist string)
        NSURL *titleOnlyURL = SGLyricsURL(kITunesSearchAPI, @{
            @"term": query.title,
            @"entity": @"song",
            @"limit": @"15",
        });
        SGLyricsGetJSON(titleOnlyURL, spicyHeaders(nil), ^(id secondRoot) {
            fetchByAppleID(bestAppleMusicTrackID(secondRoot, query));
        });
    });
}

SGLyricsAsk SGSpicyLyricsAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSString *devKey = SGSpicyDeveloperAPIKey();
    if (devKey.length && query.trackID.length) {
        NSString *escaped = [query.trackID stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
        NSURL *devURL = [NSURL URLWithString:[kSpicyDevAPI stringByAppendingString:escaped]];
        SGLyricsGetJSON(devURL, spicyHeaders(devKey), ^(id root) {
            if ([root isKindOfClass:NSDictionary.class]) {
                NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
                NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID];
                NSString *rawSource = SGLyricsString(root[@"source"]) ?: SGLyricsString(root[@"Type"]);
                BOOL hasUploadAttr = [root[@"UploadAttribution"] isKindOfClass:NSDictionary.class] ||
                                     [root[@"uploadAttribution"] isKindOfClass:NSDictionary.class];
                BOOL hasMapper = hasUploadAttr || SGLyricsString(root[@"mapper"]).length > 0 || SGLyricsString(root[@"contributor"]).length > 0;
                BOOL isAppleCatalog = !hasMapper && rawSource.length > 0 && [rawSource.lowercaseString containsString:@"apple"];
                BOOL isSpicyCommunity = [rawSource.lowercaseString isEqualToString:@"spicy_lyrics"] || hasUploadAttr;
                NSString *srcId = isAppleCatalog ? @"apple_music" : (isSpicyCommunity ? @"spicy_lyrics" : @"spicy");
                NSString *srcName = isAppleCatalog ? @"Apple Music" : @"Spicy Lyrics";
                SGSpicyLyricDocument *doc = data.length
                    ? [SGSpicyLyricsParser parseJSON:data trackURI:trackURI sourceId:srcId sourceName:srcName preferredTranslationLang:SGLyricsTranslationLanguage()]
                    : nil;
                SGLyricsResult *res = SGLyricsResultFromSpicyDocument(doc);
                if (res) {
                    SGLog(@"spicy: Developer API answered %lu lines for %@", (unsigned long)doc.lines.count, query.trackID);
                    done(res);
                    return;
                }
            }
            fetchPublicAppleMusicSyllables(query, done);
        });
        return;
    }

    fetchPublicAppleMusicSyllables(query, done);
};
