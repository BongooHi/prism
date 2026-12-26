// Home redesign: the header the way the Music app has it. The filter pills (All, Music, Podcasts) go and
// a large title takes their place at the leading edge; the avatar that opens the side drawer moves to the
// trailing edge; the scrim Spotify lays behind the header goes too, the soft scroll edge (Kit/SGREdgeEffect.x)
// being what keeps the title clear of the page scrolling under it, as on every other redesigned page.
//
// Tree (trees/clean/home/10.txt:3018-3051): FunkisViewController's view holds a 402x112 UIView around
// Reprise_LiquidGlassKit LiquidGlass.GradientView (the scrim) and, at {0, 62}, an
// ElementView<HomeHeaderElement> 402x50 holding HomeHeaderView > UIStackView {0, 8} 402x34 of two arranged
// views: ListeningActivity_ElementsKit.AdaptiveFaceContainer {16, 0} 32x34 (the avatar,
// id=Components.UI.SideDrawerButton) and LiquidGlass.LeadingFadeMaskView {48, 1} 354x32 around
// Home_PillUIKit.PillScrollView.
//
// The avatar moves by the stack's layout direction rather than by a frame of ours. Right to left, the stack
// lays its first view out at the trailing edge itself on every pass, whatever width the face container
// takes when friends listening show beside the avatar; its leading margin, 16pt, is the one Spotify gives
// the header in a right to left language. The pills stay in the stack with no alpha rather than hidden,
// the way the redesign takes any view out of a stack Spotify arranges (Kit/SGRRestyle.h).
//
// The title is Spotify's own name for the tab, read off its tab bar item (id=TabBar.Item.Home, 10.txt:3100),
// so it follows the app's language.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Home.h"

// Tries at finding the tab's name before settling for the English one: a miss walks the window.
static const NSUInteger kTitleTries = 8;

static char kTitleKey, kTabKey;
static NSString *sg_tabName;
// The header's views, found once: the page lays out again as it appears, and the walk names classes.
static __weak UIView *sg_header;
static __weak UIStackView *sg_stack;
static __weak UIView *sg_scrim;
static __weak UICollectionView *sg_homeFeed;

static NSString *const kLegacyCachedDisplayNameKey = @"spotifyglass.redesign.cachedDisplayName";

static NSString *cleanDisplayName(NSString *raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *s = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length || s.length > 42) return nil;
    NSString *lower = s.lowercaseString;
    if ([lower containsString:@"prism"] || [lower containsString:@"settings"] || [lower containsString:@"profile"] ||
        [lower containsString:@"drawer"] || [lower containsString:@"account"] || [lower containsString:@"menu"]) {
        return nil;
    }
    // Reject opaque 20+ char all-lowercase/digit Spotify user IDs with no spaces.
    if (s.length >= 20 && [s rangeOfString:@" "].location == NSNotFound) {
        NSCharacterSet *nonId = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789"] invertedSet];
        if ([s rangeOfCharacterFromSet:nonId].location == NSNotFound) return nil;
    }
    return s;
}

static NSString *resolveDisplayName(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    // 1) Explicit user-chosen greeting name in Mod Settings -> Home (highest priority).
    NSString *custom = [ud stringForKey:SGRKeyHomeGreetingName];
    if ([custom isKindOfClass:NSString.class]) {
        NSString *trimmed = [custom stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length) return trimmed;
    }
    // 2) Real Spotify user display name stored by Spotify's profile model in user defaults.
    for (NSString *k in @[@"SPTCurrentUserDisplayName", @"com.spotify.user.displayName", @"current_user_display_name", @"user_display_name", @"display_name"]) {
        NSString *found = cleanDisplayName([ud stringForKey:k]);
        if (found.length) return found;
    }
    return nil;
}

static NSString *timeOfDayGreeting(void) {
    NSInteger hour = [NSCalendar.currentCalendar component:NSCalendarUnitHour fromDate:NSDate.date];
    if (hour >= 5 && hour < 12) return @"Good morning";
    if (hour >= 12 && hour < 18) return @"Good afternoon";
    return @"Good evening";
}

static NSString *sg_cachedGreeting;
static CFTimeInterval sg_cachedGreetingAt;

static NSString *homeGreetingText(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (sg_cachedGreeting && (now - sg_cachedGreetingAt) < 60.0) return sg_cachedGreeting;
    NSString *greeting = timeOfDayGreeting();
    NSString *name = resolveDisplayName();
    sg_cachedGreeting = name.length ? [NSString stringWithFormat:@"%@, %@", greeting, name] : greeting;
    sg_cachedGreetingAt = now;
    return sg_cachedGreeting;
}

void SGRHomeRefreshGreeting(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        sg_cachedGreeting = nil;
        sg_cachedGreetingAt = 0;
        UIView *header = sg_header;
        if (!header || !SGFlag(SGRKeyHomeGreeting, YES)) return;
        UILabel *title = objc_getAssociatedObject(header, &kTitleKey);
        if (!title) return;
        NSString *text = homeGreetingText();
        title.text = text;
        title.accessibilityLabel = text;
    });
}

static void vanish(UIView *view) {
    if (!view) return;
    if (view.alpha != 0) view.alpha = 0;
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
}

static UIView *childNamed(UIView *host, NSString *marker) {
    for (UIView *sub in host.subviews) {
        if ([NSStringFromClass(sub.class) containsString:marker]) return sub;
    }
    return nil;
}

static NSString *tabName(UIWindow *window) {
    if (sg_tabName || !window) return sg_tabName ?: @"Home";
    static NSUInteger tries;
    if (tries >= kTitleTries) return @"Home";
    tries++;
    UIView *item = SGRFindByIdentifier(window, @"TabBar.Item.Home", &kTabKey);
    __block NSString *name = nil;
    if (item) SGForEachView(item, ^(UIView *v) {
        if (!name && [v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length) name = ((UILabel *)v).text;
    });
    if (!name) {
        if (tries == kTitleTries) SGLog(@"redesign home: the Home tab's name not found, the title stays English");
        return @"Home";
    }
    sg_tabName = [name copy];
    SGLog(@"redesign home: title \"%@\" from the tab bar", sg_tabName);
    return sg_tabName;
}

static UILabel *titleIn(UIView *header) {
    UILabel *title = objc_getAssociatedObject(header, &kTitleKey);
    if (!title) {
        title = [UILabel new];
        title.textColor = SGRPrimary();
        title.accessibilityTraits = UIAccessibilityTraitHeader;
        title.adjustsFontSizeToFitWidth = YES;
        title.minimumScaleFactor = 0.72;
        title.lineBreakMode = NSLineBreakByTruncatingTail;
        title.userInteractionEnabled = NO;
        objc_setAssociatedObject(header, &kTitleKey, title, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (title.superview != header) [header addSubview:title];
    return title;
}

static void syncGreetingScroll(UIScrollView *feed) {
    UIView *header = sg_header;
    if (!header || !feed) return;
    UILabel *title = objc_getAssociatedObject(header, &kTitleKey);
    if (!title) return;
    CGFloat scrollY = MAX(0, feed.contentOffset.y + feed.adjustedContentInset.top);
    CGFloat alpha = MAX(0, MIN(1, 1.0 - (scrollY / 36.0)));
    if (fabs(title.alpha - alpha) > 0.005) title.alpha = alpha;
    CGAffineTransform xf = CGAffineTransformMakeTranslation(0, -MIN(scrollY, 44.0));
    if (!CGAffineTransformEqualToTransform(title.transform, xf)) title.transform = xf;
}

static BOOL findHeader(UIView *view) {
    if (sg_stack && [sg_stack isDescendantOfView:view]) return YES;
    for (UIView *wrapper in view.subviews) {
        UIView *scrim = childNamed(wrapper, @"GradientView");
        if (scrim) sg_scrim = scrim;
    }
    UIView *header = childNamed(childNamed(view, @"HomeHeaderElement"), @"HomeHeaderView");
    for (UIView *sub in header.subviews) {
        if ([sub isKindOfClass:UIStackView.class]) sg_stack = (UIStackView *)sub;
    }
    sg_header = header;
    if (sg_stack) return YES;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign home: header stack not found, header left as Spotify's"); });
    return NO;
}

static void layoutHeader(UIViewController *page) {
    UIView *view = page.viewIfLoaded;
    if (!view || !findHeader(view)) return;
    UIView *header = sg_header;
    UIStackView *stack = sg_stack;
    vanish(sg_scrim);

    static Class faceClass;
    if (!faceClass) faceClass = NSClassFromString(@"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer");
    UIView *face = nil;
    for (UIView *part in stack.arrangedSubviews) {
        if (faceClass && [part isKindOfClass:faceClass]) face = part;
        else vanish(part);
    }
    if (stack.semanticContentAttribute != UISemanticContentAttributeForceRightToLeft) {
        stack.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
        [stack setNeedsLayout];
        [stack layoutIfNeeded];
    }

    UILabel *title = titleIn(header);
    NSString *text = SGFlag(SGRKeyHomeGreeting, YES) ? homeGreetingText() : tabName(header.window);
    if (![title.text isEqualToString:text]) {
        title.text = text;
        title.accessibilityLabel = text;
    }
    static UIFont *headerFont;
    if (!headerFont) headerFont = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    UIFont *font = headerFont;
    if (![title.font isEqual:font]) title.font = font;

    CGFloat trailing = face ? CGRectGetMinX([stack convertRect:face.frame toView:header]) - 10 : header.bounds.size.width - SGRSideMargin;
    CGFloat width = MAX(220, trailing - SGRSideMargin);
    CGFloat height = ceil(font.lineHeight);
    CGRect frame = CGRectMake(SGRSideMargin, round(CGRectGetMidY(stack.frame) - height / 2), width, height);
    // Measure/set bounds+center so an active scroll transform never corrupts layout.
    if (!CGSizeEqualToSize(title.bounds.size, frame.size)) title.bounds = (CGRect){CGPointZero, frame.size};
    CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    if (!CGPointEqualToPoint(title.center, center)) title.center = center;

    if (!sg_homeFeed) {
        SGForEachView(view, ^(UIView *v) {
            if (!sg_homeFeed && [v isKindOfClass:UICollectionView.class] && v.bounds.size.height > 300) {
                sg_homeFeed = (UICollectionView *)v;
            }
        });
    }
    if (sg_homeFeed) {
        if (![sg_homeFeed.backgroundColor isEqual:UIColor.blackColor]) sg_homeFeed.backgroundColor = UIColor.blackColor;
        syncGreetingScroll(sg_homeFeed);
    }

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"redesign home: header %@, avatar %@ in the stack %@, title %@, scrim %@", NSStringFromCGRect(header.frame),
              face ? NSStringFromCGRect(face.frame) : @"not found", NSStringFromCGRect(stack.frame), NSStringFromCGRect(frame),
              sg_scrim ? @"found" : @"not found");
    });
}

%hook _TtC19Home_FunkisPageImpl20FunkisViewController
- (void)viewDidLayoutSubviews {
    %orig;
    CFTimeInterval began = SGRHomeProbeBegin();
    layoutHeader((UIViewController *)self);
    SGRHomeProbeEnd(SGRHomeProbeHeader, began);
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    %orig;
    [((UIViewController *)self).viewIfLoaded setNeedsLayout];
}
%end

%hook UIScrollView
- (void)setContentOffset:(CGPoint)offset {
    %orig;
    if ((id)self == sg_homeFeed) syncGreetingScroll((UIScrollView *)self);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kLegacyCachedDisplayNameKey];
    %init;
    SGRequireClasses(@[
        @"_TtC19Home_FunkisPageImpl20FunkisViewController",
        @"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer",
    ]);
}
