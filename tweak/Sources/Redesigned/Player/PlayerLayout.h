// Interactive Now Playing artwork & Album CD Showcase layout settings.
// CD lives on Album pages (Redesigned/Album/AlbumHeader.x) with curved typography printed on the disc
// and multi-layer moving diffraction parts — NOT on the Now Playing screen.
#import <UIKit/UIKit.h>

#define SGRKeyArtworkLayout @"spotifyglass.redesign.player.artworkLayout"
#define SGRKeyArtworkDiscStyle @"spotifyglass.redesign.player.discStyle"
#define SGRKeyAlbumHeaderStyle @"spotifyglass.redesign.album.headerStyle"
#define SGRKeyAnimatedCovers @"spotifyglass.redesign.player.animatedCovers"

typedef NS_ENUM(NSInteger, SGRArtworkLayoutMode) {
    SGRArtworkLayoutSmall = 0,
    SGRArtworkLayoutFullScreen = 1,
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
    SGRAlbumHeaderWithCD = 2,
};

SGRArtworkLayoutMode SGRCurrentArtworkLayout(void);
SGRArtworkDiscStyle SGRCurrentDiscStyle(void);
SGRAlbumHeaderStyle SGRCurrentAlbumHeaderStyle(void);
BOOL SGRAnimatedCoversEnabled(void);
NSString *SGRArtworkLayoutSummary(void);

// Renders a detailed Retina optical disc with curved album title, artist name, micro technical ring,
// concentric tracks, matrix barcode ticks, and clamping hub.
UIImage *SGRRenderDetailedDiscImage(SGRArtworkDiscStyle style, CGFloat diameter, NSString *albumTitle, NSString *artistName);
UIImage *SGRRenderDiscImage(SGRArtworkDiscStyle style, CGFloat diameter);

// Reusable multi-layer animated optical disc view with rotating disc + curved words, counter-glinting
// rainbow diffraction layer, and stationary overhead glass highlight.
@interface SGRAlbumCDView : UIView
- (void)configureWithStyle:(SGRArtworkDiscStyle)style albumTitle:(NSString *)title artistName:(NSString *)artist;
- (void)updateMotion;
@end

// Interactive Settings page with a live animated Album CD & Now Playing preview card.
UIViewController *SGRArtworkLayoutSettingsPage(void);
