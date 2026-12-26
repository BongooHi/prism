#import <Foundation/Foundation.h>
#import "Headers/SPTPlayer.h"
#import "Canvas.h"

@interface SGCanvasFetcher : NSObject
+ (instancetype)shared;

// Resolves animated artwork / canvas off the main thread following `sourceOrder`
// (ordered subset of @[SGCanvasSourceKeyAppleMusic, SGCanvasSourceKeySpotify]).
// Calls `completion` on the main queue with a resolved SGCanvasAsset or nil.
// Starting a new fetch automatically supersedes prior track fetches.
- (void)fetchForTrack:(SPTPlayerTrack *)track
          sourceOrder:(NSArray<NSString *> *)sourceOrder
           completion:(void (^)(SGCanvasAsset *asset))completion;

- (void)cancelCurrentFetch;
@end
