// What the lines mean: Genius's annotations on the song, matched by their text to the lines the
// lyrics view shows, whichever source those came from. Genius's own web endpoints, which take no key.
#import <UIKit/UIKit.h>
#import "Shared/Lyrics/Lyrics.h"

// Whose annotations show, as SGLyricsMeaningsLevel; unset is off.
#define SGKeyLyricsMeanings @"spotifyglass.lyricsMeanings"
// Optional official Genius API bearer token (uses api.genius.com).
#define SGKeyLyricsGeniusToken @"spotifyglass.lyricsGeniusToken"

typedef NS_ENUM(NSInteger, SGLyricsMeaningsLevel) {
    SGLyricsMeaningsOff = 0,
    SGLyricsMeaningsArtist,    // written or verified by the artist
    SGLyricsMeaningsEditors,   // and the ones Genius's editors accepted
    SGLyricsMeaningsAll,       // and the community's not yet reviewed
};

// Ordered as they are listed, the artist's first.
typedef NS_ENUM(NSUInteger, SGLyricsMeaningAuthor) {
    SGLyricsMeaningByArtist = 0,
    SGLyricsMeaningByEditors,
    SGLyricsMeaningByCommunity,
};

@interface SGLyricsMeaning : NSObject
@property (nonatomic, copy) NSString *fragment;   // the words it explains, as Genius has them
@property (nonatomic, copy) NSString *body;
@property (nonatomic) SGLyricsMeaningAuthor author;
@property (nonatomic, copy) NSString *url;
@end

SGLyricsMeaningsLevel SGLyricsMeaningsShown(void);
NSString *SGLyricsGeniusToken(void);
void SGSetLyricsGeniusToken(NSString *token);
NSString *SGLyricsMeaningsLastStatus(void);
@class SGModRow;
SGModRow *SGLyricsMeaningsRow(void);
SGModRow *SGLyricsGeniusTokenRow(void);
SGModRow *SGLyricsMeaningsStatusRow(void);

// The meanings of the lines by index into `lines`, on the main queue: empty when Genius has none for
// the song or it could not be told apart, never called while the setting is off. Genius is asked once
// per track and parsed annotations are cached locally on disk for repeat plays.
void SGLyricsMeaningsFor(NSString *trackID, NSArray<SGKaraokeLine *> *lines,
                         void (^done)(NSDictionary<NSNumber *, NSArray<SGLyricsMeaning *> *> *byLine));
void SGLyricsMeaningsClearCache(void);
