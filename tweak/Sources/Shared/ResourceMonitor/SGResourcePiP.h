#import <UIKit/UIKit.h>

@interface SGResourcePiPController : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly) BOOL isVisible;
@property (nonatomic, readonly) BOOL isExpanded;
- (void)syncVisibility;
- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated;
@end
