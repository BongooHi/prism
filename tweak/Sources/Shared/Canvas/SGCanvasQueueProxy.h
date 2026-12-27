// Lightweight manager for animating unplayed upcoming tracks in Queue strictly using
// tiny 144x144 (~100 KB, 16 fps, muted) local square proxies:
//   - Never plays full-res 1080p/720p streams in Queue thumbnails (static cover until proxy ready).
//   - Respects Strict vs Always cover-matching mode.
//   - Bounded concurrency (max 2 background prefetches/transcodes, max 4 active visible proxy players).
//   - Immediately pauses on fast scroll, leaving Queue, app background, or SGPowerIsThrottled().
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import "Headers/SPTPlayer.h"

@interface SGCanvasQueueProxyManager : NSObject
+ (instancetype)shared;

- (void)setQueueVisible:(BOOL)visible;
- (void)setQueueScrolling:(BOOL)scrolling;

- (void)bindTrack:(SPTPlayerTrack *)track
      staticCover:(UIImage *)cover
          toLayer:(AVPlayerLayer *)layer
        forCellID:(NSString *)cellID;

- (void)updateStaticCover:(UIImage *)cover forCellID:(NSString *)cellID;
- (void)unbindCellID:(NSString *)cellID;
- (void)pauseAndReleaseAll;
@end
