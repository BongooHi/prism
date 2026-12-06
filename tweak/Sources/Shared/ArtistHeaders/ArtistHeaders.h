// Artist Header Banner Source Chain & per-artist manual custom banner overrides in Documents/Prism/ArtistHeaders/.
#import <UIKit/UIKit.h>

#define SGKeyArtistHeaderSources @"spotifyglass.artistHeaders.sources"

@interface SGArtistHeaderProvider : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *detail;
@end

NSArray<SGArtistHeaderProvider *> *SGArtistHeaderAllProviders(void);
SGArtistHeaderProvider *SGArtistHeaderProviderFor(NSString *key);
NSArray<NSString *> *SGArtistHeaderOrder(void);
void SGArtistHeaderSetOrder(NSArray<NSString *> *keys);

// Per-artist manual overrides stored in Documents/Prism/ArtistHeaders/ (included in Full Backup).
NSString *SGArtistHeadersDirectory(void);
UIImage *SGCustomArtistHeaderFor(NSString *artistName);
BOOL SGHasCustomArtistHeaderFor(NSString *artistName);
BOOL SGSaveCustomArtistHeader(UIImage *image, NSString *artistName);
void SGRemoveCustomArtistHeaderFor(NSString *artistName);
NSUInteger SGCustomArtistHeaderCount(void);

// Resolves per-artist manual custom header banner override when set.
void SGResolveArtistHeaderFor(NSString *artistName, void (^completion)(UIImage *image, NSString *sourceName));

// Presents Photos / Files / URL / Reset picker sheet for long-pressing any artist header.
void SGPresentCustomArtistHeaderPicker(NSString *artistName, void (^onUpdated)(UIImage *image));

// Settings page with drag-to-reorder banner source chain and override management.
UIViewController *SGArtistHeaderSourcesPage(void);
