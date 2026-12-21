// Apple Liquid Glass quick-settings popover anchored at the Now Playing ⋯ button.
// Exposes only real, working Prism controls plus 1-tap passthrough to Spotify's native track menu.
#import <UIKit/UIKit.h>

#define SGRKeyPlayerGlassMenu @"spotifyglass.redesign.player.glassMenu"

void SGRPlayerPresentGlassMenu(UIView *anchorButton, UIView *nativeMoreButton);
UIMenu *SGRPlayerBuildMoreMenu(UIView *anchorButton, UIView *nativeMoreButton);
