// TTML wrapper bridging to the unified Swift SGSpicyLyricsParser.
// Supports Apple Music, AMLL TTML DB, Unison, BiniLyrics, and custom local TTML files,
// including agent="v2" / "v1000" / "v2000" duet alignments, x-bg background vocals,
// <amll:meta> mapper credits, <iTunesMetadata> translations & transliterations, and inline roles.
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

SGSpicyLyricDocument *SGTTMLDocument(NSString *xml, NSString *trackID, NSString *sourceId, NSString *sourceName) {
    if (![xml isKindOfClass:NSString.class] || !xml.length) return nil;
    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:trackID ?: @""];
    return [SGSpicyLyricsParser parseTTML:xml
                                 trackURI:trackURI
                                 sourceId:(sourceId.length ? sourceId : @"ttml")
                               sourceName:(sourceName.length ? sourceName : @"TTML")
                 preferredTranslationLang:SGLyricsTranslationLanguage()];
}

NSArray<SGKaraokeLine *> *SGTTMLLines(NSString *xml) {
    SGSpicyLyricDocument *doc = SGTTMLDocument(xml, @"track", @"ttml", @"TTML");
    return SGKaraokeLinesFromSpicyDocument(doc);
}
