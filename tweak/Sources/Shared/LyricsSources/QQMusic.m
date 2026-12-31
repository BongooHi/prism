// QQ Music (QRC) native syllable-synced lyric provider.
// Strictly gated by track duration matching (±3s) so mismatched recordings fall through cleanly.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

static const NSInteger kQQLengthSlackSec = 3;
static const NSUInteger kQQTriedSongs = 3;

static NSDictionary<NSString *, NSString *> *qqHeaders(void) {
    return @{
        @"User-Agent": @"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)",
        @"Referer": @"https://y.qq.com/",
        @"Origin": @"https://y.qq.com",
    };
}

static NSString *qqNorm(NSString *s) {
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

static NSString *extractXMLTagContent(NSString *xml, NSString *tag) {
    if (!xml.length || !tag.length) return nil;
    NSString *open = [NSString stringWithFormat:@"<%@", tag];
    NSString *close = [NSString stringWithFormat:@"</%@>", tag];
    NSRange start = [xml rangeOfString:open options:NSCaseInsensitiveSearch];
    if (start.location == NSNotFound) return nil;
    NSRange gt = [xml rangeOfString:@">" options:0 range:NSMakeRange(NSMaxRange(start), xml.length - NSMaxRange(start))];
    if (gt.location == NSNotFound) return nil;
    NSRange end = [xml rangeOfString:close options:NSCaseInsensitiveSearch range:NSMakeRange(NSMaxRange(gt), xml.length - NSMaxRange(gt))];
    if (end.location == NSNotFound) return nil;
    NSString *inner = [xml substringWithRange:NSMakeRange(NSMaxRange(gt), end.location - NSMaxRange(gt))];
    inner = [inner stringByReplacingOccurrencesOfString:@"<![CDATA[" withString:@""];
    inner = [inner stringByReplacingOccurrencesOfString:@"]]>" withString:@""];
    return [inner stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static void fetchFallbackXMLQRC(NSString *songID, NSString *trackURI, NSString *transB64, void (^done)(SGLyricsResult *)) {
    if (!songID.length) {
        done(nil);
        return;
    }
    NSURL *xmlURL = SGLyricsURL(@"https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg", @{
        @"version": @"15",
        @"miniversion": @"82",
        @"lrctype": @"4",
        @"musicid": songID,
    });
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:xmlURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6];
    [qqHeaders() enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        [req setValue:v forHTTPHeaderField:k];
    }];
    __block NSURLSessionDataTask *task = nil;
    task = [SGLyricsSharedURLSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        SGLyricsUnregisterTaskForTrack(nil, task);
        BOOL cancelled = (error && error.code == NSURLErrorCancelled);
        if (!cancelled) SGLyricsNoteReply(response, error);
        NSString *xml = (!cancelled && data.length) ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *content = extractXMLTagContent(xml, @"content");
            if (content.length) {
                SGSpicyLyricDocument *doc = [SGRegionalLyricsDecoder decodeQRC:content trackURI:trackURI translationBase64:transB64];
                SGLyricsResult *res = SGLyricsResultFromSpicyDocument(doc);
                if (res) {
                    SGLog(@"qqmusic: xml download for %@ yielded %lu syllable lines", songID, (unsigned long)doc.lines.count);
                    done(res);
                    return;
                }
            }
            done(nil);
        });
    }];
    SGLyricsRegisterTaskForTrack(nil, task);
    [task resume];
}

static void tryQQSongs(NSArray<NSDictionary *> *songs, NSUInteger index, NSString *trackURI, void (^done)(SGLyricsResult *)) {
    if (index >= songs.count || index >= kQQTriedSongs) {
        done(nil);
        return;
    }
    NSDictionary *song = songs[index];
    NSString *songMID = SGLyricsString(song[@"mid"]) ?: SGLyricsString(song[@"songmid"]);
    NSString *songID = SGLyricsString(song[@"id"]) ?: SGLyricsString(song[@"songid"]);
    if (!songMID.length && !songID.length) {
        tryQQSongs(songs, index + 1, trackURI, done);
        return;
    }

    NSURL *apiURL = [NSURL URLWithString:@"https://u.y.qq.com/cgi-bin/musicu.fcg"];
    NSDictionary *param = @{
        @"songMID": songMID ?: @"",
        @"songID": @(SGLyricsInteger(songID)),
        @"qrc": @1,
        @"trans": @1,
        @"roma": @0,
        @"crypt": @1,
        @"lrc_t": @0,
        @"cv": @4747474,
        @"ct": @24,
    };
    NSDictionary *body = @{
        @"comm": @{@"ct": @24, @"cv": @4747474},
        @"req": @{
            @"module": @"music.musichallSong.PlayLyricInfo",
            @"method": @"GetPlayLyricInfo",
            @"param": param,
        },
    };
    SGLyricsPostJSON(apiURL, qqHeaders(), body, ^(id root) {
        NSDictionary *req = [root isKindOfClass:NSDictionary.class] && [root[@"req"] isKindOfClass:NSDictionary.class] ? root[@"req"] : nil;
        NSDictionary *data = [req[@"data"] isKindOfClass:NSDictionary.class] ? req[@"data"] : nil;
        NSString *qrcHex = SGLyricsString(data[@"lyric"]);
        NSString *transB64 = SGLyricsString(data[@"trans"]);
        if (qrcHex.length) {
            SGSpicyLyricDocument *doc = [SGRegionalLyricsDecoder decodeQRC:qrcHex trackURI:trackURI translationBase64:transB64];
            SGLyricsResult *res = SGLyricsResultFromSpicyDocument(doc);
            if (res) {
                SGLog(@"qqmusic: song %@ yielded %lu syllable lines", songMID ?: songID, (unsigned long)doc.lines.count);
                done(res);
                return;
            }
        }
        fetchFallbackXMLQRC(songID, trackURI, transB64, ^(SGLyricsResult *fallbackRes) {
            if (fallbackRes) done(fallbackRes);
            else tryQQSongs(songs, index + 1, trackURI, done);
        });
    });
}

SGLyricsAsk SGQQMusicAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSString *title = query.title;
    NSString *lead = [query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist;
    lead = [lead componentsSeparatedByString:@","].firstObject ?: lead;
    NSInteger seconds = query.seconds;
    if (!title.length || !lead.length || seconds <= 0) {
        done(nil);
        return;
    }

    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID ?: @""];
    NSString *wantTitle = qqNorm(title);
    NSString *wantArtist = qqNorm(lead);

    NSURL *searchURL = SGLyricsURL(@"https://c.y.qq.com/soso/fcgi-bin/client_search_cp", @{
        @"format": @"json",
        @"w": [NSString stringWithFormat:@"%@ %@", title, lead],
        @"n": @"10",
        @"p": @"1",
        @"new_json": @"1",
    });
    SGLyricsGetJSON(searchURL, qqHeaders(), ^(id root) {
        NSDictionary *data = [root isKindOfClass:NSDictionary.class] && [root[@"data"] isKindOfClass:NSDictionary.class] ? root[@"data"] : nil;
        NSDictionary *songWrap = [data[@"song"] isKindOfClass:NSDictionary.class] ? data[@"song"] : nil;
        NSArray *list = [songWrap[@"list"] isKindOfClass:NSArray.class] ? songWrap[@"list"] : nil;

        NSMutableArray<NSDictionary *> *fitting = [NSMutableArray array];
        for (NSDictionary *song in list ?: @[]) {
            if (![song isKindOfClass:NSDictionary.class]) continue;
            NSInteger interval = SGLyricsInteger(song[@"interval"]);
            if (interval <= 0 || labs(interval - seconds) > kQQLengthSlackSec) continue;

            NSString *candTitle = qqNorm(SGLyricsString(song[@"name"]) ?: SGLyricsString(song[@"songname"]));
            if (wantTitle.length && candTitle.length &&
                ![candTitle containsString:wantTitle] && ![wantTitle containsString:candTitle]) {
                continue;
            }

            BOOL artistOk = !wantArtist.length;
            NSArray *singers = [song[@"singer"] isKindOfClass:NSArray.class] ? song[@"singer"] : nil;
            for (NSDictionary *s in singers ?: @[]) {
                if (![s isKindOfClass:NSDictionary.class]) continue;
                NSString *sname = qqNorm(SGLyricsString(s[@"name"]));
                if (sname.length && ([sname containsString:wantArtist] || [wantArtist containsString:sname])) {
                    artistOk = YES;
                    break;
                }
            }
            if (!artistOk) continue;
            [fitting addObject:song];
        }
        [fitting sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger da = labs(SGLyricsInteger(a[@"interval"]) - seconds);
            NSInteger db = labs(SGLyricsInteger(b[@"interval"]) - seconds);
            return [@(da) compare:@(db)];
        }];
        if (!fitting.count) {
            SGLog(@"qqmusic: no recording of %@ by %@ within %lds of %lds", title, lead, (long)kQQLengthSlackSec, (long)seconds);
            done(nil);
            return;
        }
        tryQQSongs(fitting, 0, trackURI, done);
    });
};
