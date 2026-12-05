// Apple Music-style "Continue Playing" queue sheet for the redesigned Now Playing screen.
#import <UIKit/UIKit.h>

#define SGRKeyContinuePlayingQueue @"spotifyglass.redesign.player.continuePlayingQueue"

// Presents the Continue Playing queue sheet over the active player.
void SGRPlayerPresentQueue(UIView *fallbackNativeQueueButton);
// Presents the working Sleep Timer picker anchored at `sourceView`.
void SGRPlayerPresentSleepTimerPicker(UIView *sourceView);
// Returns YES if a sleep timer is currently counting down.
BOOL SGRSleepTimerActive(void);
// Human-readable remaining sleep timer string (e.g. "14:22" or "End of track"), nil when off.
NSString *SGRSleepTimerSummary(void);
