// Off-main-thread visual similarity check comparing a downsampled first/mid video frame of a
// Spotify Canvas against the static album cover (16x16 color + hue histogram + luminance NCC).
// Apple Music 1:1 animated artwork matches the album cover by design and qualifies automatically.
#import <UIKit/UIKit.h>
#import "Canvas.h"

@interface SGCanvasCoverMatcher : NSObject
+ (instancetype)shared;

- (void)evaluateAsset:(SGCanvasAsset *)asset
          staticCover:(UIImage *)cover
           completion:(void (^)(BOOL matched, NSInteger scorePercent))completion;

- (void)cancelPending;
@end
