// Apple Music-style "Continue Playing" queue sheet for the redesigned Now Playing screen.
#import <UIKit/UIKit.h>

#define SGRKeyContinuePlayingQueue @"spotifyglass.redesign.player.continuePlayingQueue"
#define SGRKeyQueueAutoMix @"spotifyglass.redesign.player.autoMix"
#define SGRKeyQueueAutoplay @"spotifyglass.redesign.player.autoplay"

// Presents the Continue Playing queue sheet over the active player.
void SGRPlayerPresentQueue(UIView *fallbackNativeQueueButton);
// Returns YES if a sleep timer is currently counting down.
BOOL SGRSleepTimerActive(void);
// Human-readable remaining sleep timer string (e.g. "14:22" or "End of track"), nil when off.
NSString *SGRSleepTimerSummary(void);
