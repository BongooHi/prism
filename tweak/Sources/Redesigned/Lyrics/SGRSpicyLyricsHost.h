// Objective-C host bridge connecting SGRSpicyLyricsView (Swift) to Prism's player clock,
// unified lyric documents, haptics, power/thermal guardrails, pronunciation/translation toggles,
// and Genius line meanings.
#import <UIKit/UIKit.h>

@class SGRSpicyLyricsView;
@protocol SGRSpicyLyricsHostDelegate;

@interface SGRSpicyLyricsView : UIView
@property (nonatomic, weak) id<SGRSpicyLyricsHostDelegate> hostDelegate;
- (void)syncSiblings;
- (void)reloadCurrentTrack;
- (void)refreshLyricsIfNeeded;
@end

// Creates a dark-mode SGRSpicyLyricsView wired to the shared host coordinator.
SGRSpicyLyricsView *SGRCreateSpicyLyricsView(CGRect frame);
