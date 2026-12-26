#import <Foundation/Foundation.h>
#import "Headers/SPTPlayer.h"
#import "Canvas.h"

@interface SGCanvasFetcher : NSObject
+ (instancetype)shared;

// Resolves animated artwork / canvas off the main thread according to `priority`.
// Calls `completion` on the main queue with a resolved SGCanvasAsset or nil.
// Starting a new fetch automatically supersedes prior track fetches.
- (void)fetchForTrack:(SPTPlayerTrack *)track
             priority:(SGCanvasSourcePriority)priority
           completion:(void (^)(SGCanvasAsset *asset))completion;

- (void)cancelCurrentFetch;
@end
