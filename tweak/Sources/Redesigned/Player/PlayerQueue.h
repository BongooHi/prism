// Apple Music-style inline "Continue Playing" queue view mounted directly inside the Now Playing
// screen (sharing the top thumbnail, lifted title row, and bottom scrub bar + controls).
#import <UIKit/UIKit.h>

#define SGRKeyContinuePlayingQueue @"spotifyglass.redesign.player.continuePlayingQueue"

@interface SGRInlineQueueView : UIView
- (void)refreshNow;
@end

// Presents the working Sleep Timer picker anchored at `sourceView`.
void SGRPlayerPresentSleepTimerPicker(UIView *sourceView);
// Returns YES if a sleep timer is currently counting down.
BOOL SGRSleepTimerActive(void);
// Human-readable remaining sleep timer string (e.g. "14:22" or "End of track"), nil when off.
NSString *SGRSleepTimerSummary(void);
