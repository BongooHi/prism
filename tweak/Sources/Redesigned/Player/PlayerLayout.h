// Interactive artwork layout settings (Small, Full screen, With CD + disc styles, Classic vs Editorial
// album headers, and square animated covers) with a live preview card.
#import <UIKit/UIKit.h>

#define SGRKeyArtworkLayout @"spotifyglass.redesign.player.artworkLayout"
#define SGRKeyArtworkDiscStyle @"spotifyglass.redesign.player.discStyle"
#define SGRKeyAlbumHeaderStyle @"spotifyglass.redesign.album.headerStyle"
#define SGRKeyAnimatedCovers @"spotifyglass.redesign.player.animatedCovers"

typedef NS_ENUM(NSInteger, SGRArtworkLayoutMode) {
    SGRArtworkLayoutSmall = 0,
    SGRArtworkLayoutFullScreen = 1,
    SGRArtworkLayoutWithCD = 2,
};

typedef NS_ENUM(NSInteger, SGRArtworkDiscStyle) {
    SGRArtworkDiscSilver = 0,
    SGRArtworkDiscVinyl = 1,
    SGRArtworkDiscGold = 2,
    SGRArtworkDiscClear = 3,
};

typedef NS_ENUM(NSInteger, SGRAlbumHeaderStyle) {
    SGRAlbumHeaderClassic = 0,
    SGRAlbumHeaderEditorial = 1,
};

SGRArtworkLayoutMode SGRCurrentArtworkLayout(void);
SGRArtworkDiscStyle SGRCurrentDiscStyle(void);
SGRAlbumHeaderStyle SGRCurrentAlbumHeaderStyle(void);
BOOL SGRAnimatedCoversEnabled(void);
NSString *SGRArtworkLayoutSummary(void);

// Renders a crisp Retina optical disc (Silver CD, Vinyl LP, Gold CD, or Clear Glass disc).
UIImage *SGRRenderDiscImage(SGRArtworkDiscStyle style, CGFloat diameter);

// Interactive Settings page with a live animated preview card.
UIViewController *SGRArtworkLayoutSettingsPage(void);
