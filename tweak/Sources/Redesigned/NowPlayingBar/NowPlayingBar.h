// The redesign's now playing bar: the glass card it becomes (NowPlayingBar.x), Spotify's device button
// on that card hidden on request (BarConnect.x), glass behind the bar's and the tab bar's stand-ins while
// the player opens and closes (BarTransition.x), and the bar's page in Mod Settings
// (NowPlayingBarSettings.m). The redesign keeps its own copy of the hide switch and its own key; the
// native look's lives in Native/NowPlayingBar/.
#import <UIKit/UIKit.h>

#define SGRHideBarConnect @"spotifyglass.redesign.hide.barConnect"   // the device button on the card
// Apple Music style toggle: YES (default) = split Liquid Glass tab pill + morphing compact miniplayer;
// NO = Spotify Classic glass bar & static tab bar.
#define SGRKeyAppleMusicStyle @"spotifyglass.redesign.appleMusicStyle"
#define SGRKeyBarStyle @"spotifyglass.redesign.barStyle"

BOOL SGRUsesAppleMusicBars(void);
void SGRNowPlayingBarSetCollapsed(BOOL collapsed, BOOL animated);
// Coordinated morph hooks invoked by TabBar.x inside its single shared UIViewPropertyAnimator
// so the mini player and tab bar contract/expand together as one interruptible unit.
void SGRNowPlayingBarApplyCoordinatedScale(CGFloat scale);
void SGRNowPlayingBarApplyCoordinatedState(BOOL collapsed);
void SGRNowPlayingBarFinishCoordinatedState(BOOL collapsed);
// Forwards a hit-test in `fromView`'s coordinates to the live Apple Music miniplayer pill if visible.
UIView *SGRNowPlayingBarHitTest(UIView *fromView, CGPoint point, UIEvent *event);

UIViewController *SGRNowPlayingBarSettingsPage(void);

// The bar's glass card in `host`'s coordinates, with its corner radius; CGRectNull before the bar has
// been styled or while it is out of a window (NowPlayingBar.x). The bar keeps its geometry while
// Spotify hides it for the player's open and close.
CGRect SGRNowPlayingCardFrameIn(UIView *host, CGFloat *radius);
// The round artwork on that card in `host`'s coordinates; CGRectNull when none was found.
CGRect SGRNowPlayingArtworkFrameIn(UIView *host);
