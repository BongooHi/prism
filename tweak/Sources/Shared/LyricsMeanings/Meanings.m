#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Headers/SPTPlayer.h"
#import "Meanings.h"

static NSString *const kOfficialSearch = @"https://api.genius.com/search";
static NSString *const kOfficialReferents = @"https://api.genius.com/referents";
static NSString *const kWebSearch = @"https://genius.com/api/search/song";
static NSString *const kWebSearchMulti = @"https://genius.com/api/search/multi";
static NSString *const kWebReferents = @"https://genius.com/api/referents";
static const NSUInteger kMostPages = 5, kPerPage = 50;
// Shorter than this, a fragment found inside a line is more likely a common phrase than the line.
static const NSUInteger kLeastContained = 6;
static const double kLeastShared = 0.65;

static NSString *sg_lastStatusSummary = nil;
static NSString *sg_lastStatusDetail = nil;

static void setLastStatus(NSString *summary, NSString *detail) {
    sg_lastStatusSummary = [summary copy];
    sg_lastStatusDetail = [detail copy];
}

NSString *SGLyricsMeaningsLastStatus(void) {
    return sg_lastStatusDetail.length ? sg_lastStatusDetail : @"No fetch yet.";
}

NSString *SGLyricsGeniusToken(void) {
    NSString *raw = [NSUserDefaults.standardUserDefaults stringForKey:SGKeyLyricsGeniusToken];
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return trimmed.length ? trimmed : nil;
}

void SGSetLyricsGeniusToken(NSString *token) {
    NSString *trimmed = [token stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length) [NSUserDefaults.standardUserDefaults setObject:trimmed forKey:SGKeyLyricsGeniusToken];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:SGKeyLyricsGeniusToken];
    SGLyricsMeaningsClearCache();
}

static void promptGeniusToken(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Genius API Token"
        message:@"Optional client access token from genius.com/api-clients. When set, Prism queries the official api.genius.com endpoint directly with Bearer authentication."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Client Access Token";
        tf.text = SGLyricsGeniusToken() ?: @"";
        tf.secureTextEntry = YES;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        SGSetLyricsGeniusToken(alert.textFields.firstObject.text);
    }]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

static void showMeaningsStatusAlert(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Last fetch status"
        message:SGLyricsMeaningsLastStatus()
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

@implementation SGLyricsMeaning
@end

SGLyricsMeaningsLevel SGLyricsMeaningsShown(void) {
    NSInteger level = SGInt(SGKeyLyricsMeanings, SGLyricsMeaningsOff);
    return level >= SGLyricsMeaningsOff && level <= SGLyricsMeaningsAll ? level : SGLyricsMeaningsOff;
}

SGModRow *SGLyricsMeaningsRow(void) {
    SGModRow *row = SGChoiceRow(@"Line meanings", nil, SGKeyLyricsMeanings,
                                @[@"Off", @"From the artist", @"Artist and editors", @"Everyone"], SGLyricsMeaningsOff);
    row.choiceFooter = @"Explanations from Genius. Hold an underlined line to view.";
    return row;
}

SGModRow *SGLyricsGeniusTokenRow(void) {
    SGModRow *row = SGStatActionRow(@"Genius API token",
                                    @"Optional · uses official api.genius.com",
                                    ^NSString *{ return SGLyricsGeniusToken().length ? @"Configured" : @"Not set"; },
                                    ^{ promptGeniusToken(); });
    return SGWithSymbol(row, @"key.fill");
}

SGModRow *SGLyricsMeaningsStatusRow(void) {
    SGModRow *row = SGStatActionRow(@"Last fetch status",
                                    @"Tap for details",
                                    ^NSString *{ return sg_lastStatusSummary.length ? sg_lastStatusSummary : @"None"; },
                                    ^{ showMeaningsStatusAlert(); });
    return SGWithSymbol(row, @"info.circle");
}

#pragma mark - text

// Letters and digits only, lowercase, accents gone and apostrophes closed up, so "Don’t" and "dont"
// read alike across sources.
static NSString *folded(NSString *text) {
    static NSCharacterSet *kept;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ kept = NSCharacterSet.alphanumericCharacterSet; });
    NSString *plain = [text stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch
                                                locale:nil];
    NSMutableString *out = [NSMutableString stringWithCapacity:plain.length];
    BOOL space = NO;
    for (NSUInteger i = 0; i < plain.length; i++) {
        unichar c = [plain characterAtIndex:i];
        if (c == '\'' || c == 0x2019 || c == 0x2018 || c == '`') continue;
        if ([kept characterIsMember:c]) {
            if (space && out.length) [out appendString:@" "];
            space = NO;
            [out appendFormat:@"%C", c];
        } else {
            space = YES;
        }
    }
    return out;
}

// "Song (feat. X) - Remastered 2011" as Genius titles it: "Song".
static NSString *bareTitle(NSString *title) {
    NSString *bare = title ?: @"";
    NSRange dash = [bare rangeOfString:@" - "];
    if (dash.location != NSNotFound) bare = [bare substringToIndex:dash.location];
    static NSRegularExpression *brackets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ brackets = [NSRegularExpression regularExpressionWithPattern:@"\\s*[\\(\\[][^\\)\\]]*[\\)\\]]" options:0 error:nil]; });
    bare = [brackets stringByReplacingMatchesInString:bare options:0 range:NSMakeRange(0, bare.length) withTemplate:@""];
    return [bare stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

static BOOL containsWholePhrase(NSString *haystack, NSString *needle) {
    NSString *paddedH = [NSString stringWithFormat:@" %@ ", haystack];
    NSString *paddedN = [NSString stringWithFormat:@" %@ ", needle];
    return [paddedH containsString:paddedN];
}

static BOOL sameLine(NSString *a, NSString *b) {
    if (!a.length || !b.length) return NO;
    if ([a isEqualToString:b]) return YES;
    NSUInteger minLen = MIN(a.length, b.length);
    if (minLen >= kLeastContained && (containsWholePhrase(a, b) || containsWholePhrase(b, a))) return YES;
    if (minLen >= 10 && ([a containsString:b] || [b containsString:a])) return YES;
    NSArray<NSString *> *wordsA = [a componentsSeparatedByString:@" "], *wordsB = [b componentsSeparatedByString:@" "];
    if (MIN(wordsA.count, wordsB.count) < 3) return NO;
    NSCountedSet *left = [[NSCountedSet alloc] initWithArray:wordsA];
    NSUInteger shared = 0;
    for (NSString *word in wordsB) {
        if (![left countForObject:word]) continue;
        [left removeObject:word];
        shared++;
    }
    return (double)shared / MAX(wordsA.count, wordsB.count) >= kLeastShared;
}

// A fragment's lines as they can be matched, the [Chorus] headings left out.
static NSArray<NSString *> *fragmentLines(NSString *fragment) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *row in [fragment componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *trimmed = [row stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([trimmed hasPrefix:@"["] && [trimmed hasSuffix:@"]"]) continue;
        NSString *text = folded(trimmed);
        if (text.length) [lines addObject:text];
    }
    return lines;
}

#pragma mark - Genius

static NSDictionary<NSString *, NSString *> *headersForToken(NSString *token) {
    if (token.length) {
        return @{@"Authorization": [NSString stringWithFormat:@"Bearer %@", token],
                 @"Accept": @"application/json"};
    }
    return @{@"User-Agent": @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1",
             @"Accept": @"application/json",
             @"Accept-Language": @"en-US,en;q=0.9",
             @"Referer": @"https://genius.com/"};
}

static const NSTimeInterval kMeaningsDiskCacheTTL = 7 * 24 * 60 * 60;

static void getJSON(NSString *base,
                    NSDictionary<NSString *, NSString *> *query,
                    NSString *token,
                    void (^done)(NSDictionary *response, NSInteger status, NSError *error)) {
    NSURLComponents *url = [NSURLComponents componentsWithString:base];
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    [query enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
        [items addObject:[NSURLQueryItem queryItemWithName:name value:value]];
    }];
    url.queryItems = items;
    NSString *cacheKey = url.URL.absoluteString;
    if (cacheKey.length) {
        NSData *cached = SGCacheReadData(@"meanings-http", cacheKey, kMeaningsDiskCacheTTL);
        if (cached.length) {
            id root = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
            id response = [root isKindOfClass:NSDictionary.class] ? root[@"response"] : nil;
            if ([response isKindOfClass:NSDictionary.class]) {
                dispatch_async(dispatch_get_main_queue(), ^{ done(response, 200, nil); });
                return;
            }
        }
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url.URL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:10];
    [headersForToken(token) enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:name];
    }];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *reply, NSError *error) {
        NSInteger status = [reply isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)reply).statusCode : 0;
        id root = !error && status >= 200 && status < 400 && data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id response = [root isKindOfClass:NSDictionary.class] ? root[@"response"] : nil;
        if (![response isKindOfClass:NSDictionary.class]) {
            SGLog(@"meanings: %@ answered %ld, error %@", url.path, (long)status, error);
            response = nil;
        } else if (cacheKey.length && data.length) {
            SGCacheWriteData(@"meanings-http", cacheKey, data);
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(response, status, error); });
    }] resume];
}

static NSString *stringIn(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}

// Strip leftover HTML tags, decode common HTML entities, and normalize whitespace/linebreaks.
static NSString *cleanGeniusBody(NSString *raw) {
    if (!raw.length) return @"";
    NSString *s = raw;
    static NSRegularExpression *brRegex, *blockCloseRegex, *tagRegex, *multiNewlineRegex;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        brRegex = [NSRegularExpression regularExpressionWithPattern:@"<br\\s*/?>" options:NSRegularExpressionCaseInsensitive error:nil];
        blockCloseRegex = [NSRegularExpression regularExpressionWithPattern:@"</(?:p|div|li|blockquote|h[1-6])>" options:NSRegularExpressionCaseInsensitive error:nil];
        tagRegex = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>" options:0 error:nil];
        multiNewlineRegex = [NSRegularExpression regularExpressionWithPattern:@"\\n{3,}" options:0 error:nil];
    });
    s = [brRegex stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n"];
    s = [blockCloseRegex stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n\n"];
    s = [tagRegex stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    NSDictionary<NSString *, NSString *> *entities = @{
        @"&amp;": @"&",
        @"&lt;": @"<",
        @"&gt;": @">",
        @"&quot;": @"\"",
        @"&apos;": @"'",
        @"&#39;": @"'",
        @"&#x27;": @"'",
        @"&#x2F;": @"/",
        @"&nbsp;": @" ",
    };
    for (NSString *ent in entities) {
        if ([s containsString:ent]) s = [s stringByReplacingOccurrencesOfString:ent withString:entities[ent]];
    }
    s = [s stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    s = [multiNewlineRegex stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n\n"];
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *primaryArtistName(NSString *artist) {
    if (!artist.length) return @"";
    NSString *lead = artist;
    for (NSString *sep in @[@", ", @" feat. ", @" feat ", @" ft. ", @" ft ", @" & ", @" x "]) {
        NSRange r = [lead rangeOfString:sep options:NSCaseInsensitiveSearch];
        if (r.location != NSNotFound && r.location > 0) {
            lead = [lead substringToIndex:r.location];
        }
    }
    return [lead stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// The hit whose title and primary artist both agree with the track's; fails silently if no match.
static NSNumber *songIn(NSDictionary *response, NSString *title, NSString *artist) {
    NSString *wantTitle = folded(bareTitle(title));
    NSString *wantArtist = folded(primaryArtistName(artist));
    if (!wantTitle.length || !wantArtist.length) return nil;
    id sections = response[@"sections"];
    NSArray *containers = [sections isKindOfClass:NSArray.class] ? sections : (
        [response[@"hits"] isKindOfClass:NSArray.class] ? @[response] : @[]
    );
    NSNumber *fallbackID = nil;
    for (NSDictionary *section in containers) {
        id hits = [section isKindOfClass:NSDictionary.class] ? section[@"hits"] : nil;
        for (NSDictionary *hit in [hits isKindOfClass:NSArray.class] ? hits : @[]) {
            if (![hit isKindOfClass:NSDictionary.class]) continue;
            NSString *hitType = stringIn(hit[@"type"]);
            if (hitType.length && ![hitType isEqualToString:@"song"]) continue;
            NSDictionary *song = hit[@"result"];
            if (![song isKindOfClass:NSDictionary.class] || ![song[@"id"] isKindOfClass:NSNumber.class]) continue;
            NSString *hitTitle = folded(bareTitle(stringIn(song[@"title"])));
            NSString *hitArtists = folded(stringIn(song[@"artist_names"]) ?: @"");
            NSDictionary *primary = [song[@"primary_artist"] isKindOfClass:NSDictionary.class] ? song[@"primary_artist"] : nil;
            NSString *hitPrimary = folded(stringIn(primary[@"name"]) ?: @"");
            BOOL byArtist = (hitPrimary.length && ([hitPrimary isEqualToString:wantArtist] || [hitPrimary containsString:wantArtist] || [wantArtist containsString:hitPrimary]))
                || (hitArtists.length && ([hitArtists containsString:wantArtist] || [wantArtist containsString:hitArtists]));
            if (!byArtist) continue;
            if ([hitTitle isEqualToString:wantTitle]) return song[@"id"];
            if (!fallbackID && MIN(hitTitle.length, wantTitle.length) >= 5 &&
                ([hitTitle containsString:wantTitle] || [wantTitle containsString:hitTitle])) {
                fallbackID = song[@"id"];
            }
        }
    }
    return fallbackID;
}

// By the annotation, not the referent: a referent the artist spoke to is "verified" as a whole, the
// editors' annotations under it too.
static SGLyricsMeaningAuthor authorOf(NSDictionary *annotation) {
    NSString *state = stringIn(annotation[@"state"]);
    if ([annotation[@"verified"] boolValue] || [state isEqualToString:@"verified"]) return SGLyricsMeaningByArtist;
    if ([state isEqualToString:@"accepted"]) return SGLyricsMeaningByEditors;
    return SGLyricsMeaningByCommunity;
}

static void addMeanings(NSDictionary *response, NSMutableArray<SGLyricsMeaning *> *into) {
    id referents = response[@"referents"];
    for (NSDictionary *referent in [referents isKindOfClass:NSArray.class] ? referents : @[]) {
        if (![referent isKindOfClass:NSDictionary.class] || [referent[@"is_description"] boolValue]) continue;
        NSString *fragment = stringIn(referent[@"fragment"]);
        id annotations = referent[@"annotations"];
        if (!fragment.length || ![annotations isKindOfClass:NSArray.class]) continue;
        for (NSDictionary *annotation in annotations) {
            if (![annotation isKindOfClass:NSDictionary.class] || [annotation[@"deleted"] boolValue]) continue;
            if ([stringIn(annotation[@"state"]) isEqualToString:@"rejected"]) continue;
            id body = annotation[@"body"];
            NSString *rawText = [body isKindOfClass:NSDictionary.class] ? (stringIn(body[@"plain"]) ?: stringIn(body[@"html"])) : nil;
            NSString *text = cleanGeniusBody(rawText);
            if (!text.length) continue;
            SGLyricsMeaning *meaning = [SGLyricsMeaning new];
            meaning.fragment = fragment;
            meaning.body = text;
            meaning.author = authorOf(annotation);
            meaning.url = stringIn(annotation[@"share_url"]) ?: stringIn(referent[@"url"]);
            [into addObject:meaning];
        }
    }
}

static void fetchReferents(NSNumber *song,
                           NSUInteger page,
                           NSString *referentsURL,
                           NSString *token,
                           NSMutableArray<SGLyricsMeaning *> *into,
                           void (^done)(NSInteger lastStatus, NSError *lastError)) {
    getJSON(referentsURL, @{@"song_id": song.stringValue, @"text_format": @"plain",
                            @"per_page": @(kPerPage).stringValue, @"page": @(page).stringValue},
            token, ^(NSDictionary *response, NSInteger status, NSError *error) {
        if (!response) {
            done(status, error);
            return;
        }
        addMeanings(response, into);
        id next = response[@"next_page"];
        if ([next isKindOfClass:NSNumber.class] && page < kMostPages) {
            fetchReferents(song, page + 1, referentsURL, token, into, done);
        } else {
            done(status, error);
        }
    });
}

#pragma mark - asking once per track

// Main queue only: every meaning Genius has for a track, empty for none.
static NSCache<NSString *, NSArray<SGLyricsMeaning *> *> *sg_meanings;
static NSMutableDictionary<NSString *, NSMutableArray *> *sg_waiting;

static NSArray<SGLyricsMeaning *> *loadParsedMeaningsFromDisk(NSString *trackID) {
    NSData *data = SGCacheReadData(@"meanings-parsed", trackID, 14 * 24 * 60 * 60);
    if (!data.length) return nil;
    id arr = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![arr isKindOfClass:NSArray.class]) return nil;
    NSMutableArray<SGLyricsMeaning *> *out = [NSMutableArray array];
    for (NSDictionary *d in (NSArray *)arr) {
        if (![d isKindOfClass:NSDictionary.class]) continue;
        NSString *frag = stringIn(d[@"f"]);
        NSString *body = stringIn(d[@"b"]);
        if (!frag.length || !body.length) continue;
        SGLyricsMeaning *m = [SGLyricsMeaning new];
        m.fragment = frag;
        m.body = body;
        m.author = (SGLyricsMeaningAuthor)[d[@"a"] unsignedIntegerValue];
        m.url = stringIn(d[@"u"]);
        [out addObject:m];
    }
    // Never treat an empty cached array as authoritative (prevents locking out songs after a transient miss).
    return out.count > 0 ? out : nil;
}

static void saveParsedMeaningsToDisk(NSString *trackID, NSArray<SGLyricsMeaning *> *meanings) {
    if (!trackID.length || !meanings.count) return;
    NSMutableArray<NSDictionary *> *arr = [NSMutableArray arrayWithCapacity:meanings.count];
    for (SGLyricsMeaning *m in meanings) {
        if (!m.fragment.length || !m.body.length) continue;
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{
            @"f": m.fragment,
            @"b": m.body,
            @"a": @(m.author),
        }];
        if (m.url.length) d[@"u"] = m.url;
        [arr addObject:d];
    }
    if (!arr.count) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:arr options:0 error:nil];
    if (data.length) SGCacheWriteData(@"meanings-parsed", trackID, data);
}

void SGLyricsMeaningsClearCache(void) {
    [sg_meanings removeAllObjects];
}

__attribute__((constructor)) static void registerMeaningsCacheObserver(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:SGCacheDidClearNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGLyricsMeaningsClearCache();
        });
    }];
}

static void answer(NSString *trackID, NSArray<SGLyricsMeaning *> *meanings, BOOL keep) {
    if (keep && meanings.count > 0) {
        [sg_meanings setObject:meanings forKey:trackID];
        saveParsedMeaningsToDisk(trackID, meanings);
    }
    NSArray *waiting = sg_waiting[trackID];
    [sg_waiting removeObjectForKey:trackID];
    for (void (^each)(NSArray<SGLyricsMeaning *> *) in waiting) each(meanings);
}

static void meaningsOf(NSString *trackID, void (^done)(NSArray<SGLyricsMeaning *> *meanings)) {
    if (!sg_meanings) {
        sg_meanings = [NSCache new];
        sg_meanings.countLimit = 80;
        sg_waiting = [NSMutableDictionary dictionary];
    }
    NSArray<SGLyricsMeaning *> *known = [sg_meanings objectForKey:trackID];
    if (known) {
        SPTPlayerTrack *cachedTrack = SGKaraokeTrackFor(trackID);
        NSString *tName = cachedTrack.trackTitle.length ? cachedTrack.trackTitle : trackID;
        setLastStatus([NSString stringWithFormat:@"%lu cached", (unsigned long)known.count],
                      [NSString stringWithFormat:@"%@ — %lu annotations (memory cache)", tName, (unsigned long)known.count]);
        done(known);
        return;
    }
    NSArray<SGLyricsMeaning *> *fromDisk = loadParsedMeaningsFromDisk(trackID);
    if (fromDisk) {
        [sg_meanings setObject:fromDisk forKey:trackID];
        SPTPlayerTrack *cachedTrack = SGKaraokeTrackFor(trackID);
        NSString *tName = cachedTrack.trackTitle.length ? cachedTrack.trackTitle : trackID;
        setLastStatus([NSString stringWithFormat:@"%lu cached", (unsigned long)fromDisk.count],
                      [NSString stringWithFormat:@"%@ — %lu annotations (disk cache)", tName, (unsigned long)fromDisk.count]);
        done(fromDisk);
        return;
    }
    if (sg_waiting[trackID]) {
        [sg_waiting[trackID] addObject:[done copy]];
        return;
    }
    sg_waiting[trackID] = [NSMutableArray arrayWithObject:[done copy]];

    SPTPlayerTrack *track = SGKaraokeTrackFor(trackID);
    NSString *title = track.trackTitle, *artist = track.artistName;
    // Not kept: the player may name the track later.
    if (!title.length || !artist.length) {
        setLastStatus(@"No metadata", @"Track title or artist unavailable when fetching Genius meanings.");
        answer(trackID, @[], NO);
        return;
    }

    NSString *token = SGLyricsGeniusToken();
    BOOL useOfficial = token.length > 0;
    NSString *searchURL = useOfficial ? kOfficialSearch : kWebSearch;
    NSString *referentsURL = useOfficial ? kOfficialReferents : kWebReferents;
    NSString *endpointLabel = useOfficial ? @"api.genius.com" : @"genius.com/api";

    NSString *q = [NSString stringWithFormat:@"%@ %@", bareTitle(title), primaryArtistName(artist)];
    void (^reportFailure)(NSInteger, NSError *) = ^(NSInteger status, NSError *error) {
        if (status == 403 && !useOfficial) {
            setLastStatus(@"HTTP 403",
                          [NSString stringWithFormat:@"%@ — HTTP 403 from %@. Add an optional Genius API token above to use api.genius.com directly.", title, endpointLabel]);
        } else if (status == 401 && useOfficial) {
            setLastStatus(@"HTTP 401",
                          [NSString stringWithFormat:@"%@ — HTTP 401 from %@. Check your Genius API token.", title, endpointLabel]);
        } else if (status > 0) {
            setLastStatus([NSString stringWithFormat:@"HTTP %ld", (long)status],
                          [NSString stringWithFormat:@"%@ — HTTP %ld from %@", title, (long)status, endpointLabel]);
        } else if (error) {
            setLastStatus(@"Error",
                          [NSString stringWithFormat:@"%@ — %@ (%@)", title, error.localizedDescription ?: @"request failed", endpointLabel]);
        } else {
            setLastStatus(@"No match",
                          [NSString stringWithFormat:@"%@ — No matching Genius song found (%@)", title, endpointLabel]);
        }
    };

    void (^handleFoundSong)(NSNumber *) = ^(NSNumber *song) {
        NSMutableArray<SGLyricsMeaning *> *meanings = [NSMutableArray array];
        fetchReferents(song, 1, referentsURL, token, meanings, ^(NSInteger refStatus, NSError *refError) {
            SGLog(@"meanings: Genius song %@ for %@ has %lu annotations (%@)", song, title, (unsigned long)meanings.count, endpointLabel);
            if (meanings.count > 0) {
                setLastStatus([NSString stringWithFormat:@"%lu found", (unsigned long)meanings.count],
                              [NSString stringWithFormat:@"%@ — %lu annotations via %@", title, (unsigned long)meanings.count, endpointLabel]);
            } else if (refStatus >= 400 || refError) {
                reportFailure(refStatus, refError);
            } else {
                setLastStatus(@"0 annotations",
                              [NSString stringWithFormat:@"%@ — Matched song #%@ via %@, 0 annotations", title, song, endpointLabel]);
            }
            answer(trackID, meanings, meanings.count > 0);
        });
    };

    getJSON(searchURL, @{@"q": q, @"per_page": @"10"}, token, ^(NSDictionary *response, NSInteger status, NSError *error) {
        NSNumber *song = response ? songIn(response, title, artist) : nil;
        if (song) {
            handleFoundSong(song);
            return;
        }
        if (useOfficial) {
            if (!response) reportFailure(status, error);
            else reportFailure(0, nil);
            SGLog(@"meanings: no Genius song for %@ by %@ (%@, status %ld)", title, artist, endpointLabel, (long)status);
            answer(trackID, @[], NO);
            return;
        }
        // Fallback to /api/search/multi in case /api/search/song missed or was empty.
        getJSON(kWebSearchMulti, @{@"q": q}, nil, ^(NSDictionary *multiResponse, NSInteger multiStatus, NSError *multiError) {
            NSNumber *multiSong = multiResponse ? songIn(multiResponse, title, artist) : nil;
            if (multiSong) {
                handleFoundSong(multiSong);
                return;
            }
            if (!multiResponse) reportFailure(multiStatus ?: status, multiError ?: error);
            else reportFailure(0, nil);
            SGLog(@"meanings: no Genius song for %@ by %@ (status %ld)", title, artist, (long)(multiStatus ?: status));
            answer(trackID, @[], NO);
        });
    });
}

// Each meaning goes to every line its fragment's first matchable line matches, so a chorus explained
// once is explained wherever it is sung.
static NSDictionary<NSNumber *, NSArray<SGLyricsMeaning *> *> *matched(NSArray<SGLyricsMeaning *> *meanings,
                                                                        NSArray<SGKaraokeLine *> *lines,
                                                                        SGLyricsMeaningsLevel level) {
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:lines.count];
    for (SGKaraokeLine *line in lines) [texts addObject:folded(SGKaraokeLineText(line))];
    SGLyricsMeaningAuthor furthest = level == SGLyricsMeaningsArtist ? SGLyricsMeaningByArtist
                                   : level == SGLyricsMeaningsEditors ? SGLyricsMeaningByEditors : SGLyricsMeaningByCommunity;
    NSMutableDictionary<NSNumber *, NSMutableArray<SGLyricsMeaning *> *> *byLine = [NSMutableDictionary dictionary];
    for (SGLyricsMeaning *meaning in meanings) {
        if (meaning.author > furthest) continue;
        for (NSString *wanted in fragmentLines(meaning.fragment)) {
            BOOL found = NO;
            for (NSUInteger i = 0; i < texts.count; i++) {
                if (!sameLine(wanted, texts[i])) continue;
                found = YES;
                NSMutableArray<SGLyricsMeaning *> *list = byLine[@(i)] ?: (byLine[@(i)] = [NSMutableArray array]);
                // A chorus annotated at each of its places carries the same words at every one.
                if (![[list valueForKey:@"body"] containsObject:meaning.body]) [list addObject:meaning];
            }
            if (found) break;
        }
    }
    for (NSMutableArray<SGLyricsMeaning *> *list in byLine.allValues) {
        [list sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(SGLyricsMeaning *a, SGLyricsMeaning *b) {
            return a.author < b.author ? NSOrderedAscending : a.author > b.author ? NSOrderedDescending : NSOrderedSame;
        }];
    }
    return byLine;
}

static dispatch_queue_t meaningsMatchQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.prism.lyrics.meanings", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return q;
}

void SGLyricsMeaningsFor(NSString *trackID, NSArray<SGKaraokeLine *> *lines,
                         void (^done)(NSDictionary<NSNumber *, NSArray<SGLyricsMeaning *> *> *byLine)) {
    SGLyricsMeaningsLevel level = SGLyricsMeaningsShown();
    if (level == SGLyricsMeaningsOff || !trackID.length || !lines.count) return;
    NSArray<SGKaraokeLine *> *linesCopy = [lines copy];
    meaningsOf(trackID, ^(NSArray<SGLyricsMeaning *> *meanings) {
        if (!meanings.count) {
            done(@{});
            return;
        }
        dispatch_async(meaningsMatchQueue(), ^{
            NSDictionary *byLine = matched(meanings, linesCopy, level);
            SGLog(@"meanings: %lu of %lu lines of %@ explained", (unsigned long)byLine.count, (unsigned long)linesCopy.count, trackID);
            dispatch_async(dispatch_get_main_queue(), ^{ done(byLine); });
        });
    });
}
