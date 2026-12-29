// Home redesign: the header the way the Music app has it. The filter pills (All, Music, Podcasts) go and
// a large title takes their place at the leading edge; a standalone circular Clear Liquid Glass avatar
// button sits at the trailing edge (profile picture only, zero 3-line/hamburger icons) wired directly to
// Spotify's native side drawer; the scrim Spotify lays behind the header goes too, the soft scroll edge
// (Kit/SGREdgeEffect.x) keeping the title clear of the page scrolling under it.
//
// Spotify 9.2.4 binary classes proven:
//   - _TtC19Home_FunkisPageImpl20FunkisViewController ($__lazy_storage_$_headerElement, $__lazy_storage_$_headerView)
//   - _TtC19Home_FunkisPageImplP33_297EC57FD07AE9FCEAA7B66079FC278C19HomeHeaderElementUI (stackView, sideDrawerButton)
//   - _TtC18Profile_CommonImpl35ProfileUserDataLoaderImplementation (-currentUserProfileUserData, -observeCurrentUserProfileUserDataWithCompletion:)
//   - _TtC18Profile_CommonImpl29ProfileUserDataImplementation (-imageURL, -displayName)
#import <objc/message.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Navigation/Links.h"
#import "Home.h"

@protocol SGRProfileUserDataLike <NSObject>
@optional
- (NSURL *)imageURL;
- (NSString *)displayName;
@end

// Tries at finding the tab's name before settling for the English one: a miss walks the window.
static const NSUInteger kTitleTries = 8;
static const CGFloat kAvatarBlobSide = 40.0;
static const CGFloat kAvatarPhotoSide = 32.0;

static char kTitleKey, kTabKey, kAvatarBtnKey;
static NSString *sg_tabName;
// The header's views, found once: the page lays out again as it appears, and the walk names classes.
static __weak UIView *sg_header;
static __weak UIStackView *sg_stack;
static __weak UIView *sg_scrim;
static __weak UICollectionView *sg_homeFeed;
static __weak UIView *sg_stockDrawerTrigger;
static __weak UIViewController *sg_funkisVC;

static NSString *const kLegacyCachedDisplayNameKey = @"spotifyglass.redesign.cachedDisplayName";
static NSString *const kCachedAvatarURLKey = @"spotifyglass.redesign.home.cachedAvatarURL";
static NSString *const kAvatarCacheSpace = @"profile_avatar";
static NSString *const kAvatarCacheKey = @"current";

static UIImage *sg_cachedAvatarImage;
static NSString *sg_cachedAvatarURL;
static NSString *sg_liveProfileDisplayName;

@class SGRHomeAvatarButton;
static __weak SGRHomeAvatarButton *sg_liveAvatarButton;

#pragma mark - greeting & profile display name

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
    // 2) Live display name from Spotify's ProfileUserDataLoaderImplementation.
    if (sg_liveProfileDisplayName.length) return sg_liveProfileDisplayName;
    // 3) Real Spotify user display name stored by Spotify's profile model in user defaults.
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

#pragma mark - standalone circular Clear Liquid Glass avatar button

static void openSpotifySideDrawer(UIView *origin);

@interface SGRHomeAvatarButton : UIView
- (void)setAvatarImage:(UIImage *)image;
@end

@implementation SGRHomeAvatarButton {
    UIVisualEffectView *_glass;
    UIImageView *_photoView;
    UIImageView *_placeholderIcon;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.backgroundColor = UIColor.clearColor;
    self.clipsToBounds = NO;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityLabel = @"Profile and Settings";
    self.accessibilityIdentifier = @"Prism.Home.ProfileAvatarButton";

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGInteractiveClearGlassEffect()];
    _glass.frame = self.bounds;
    _glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.backgroundColor = UIColor.clearColor;
    _glass.contentView.backgroundColor = UIColor.clearColor;
    _glass.contentView.clipsToBounds = YES;
    _glass.userInteractionEnabled = YES;
    SGShapeGlass(_glass, kAvatarBlobSide / 2.0, YES);
    [self addSubview:_glass];

    _photoView = [UIImageView new];
    _photoView.contentMode = UIViewContentModeScaleAspectFill;
    _photoView.clipsToBounds = YES;
    _photoView.backgroundColor = UIColor.clearColor;
    _photoView.userInteractionEnabled = NO;
    _photoView.layer.borderWidth = 0.5;
    _photoView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    _photoView.hidden = YES;
    [_glass.contentView addSubview:_photoView];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    _placeholderIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"person.fill" withConfiguration:cfg]];
    _placeholderIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    _placeholderIcon.contentMode = UIViewContentModeCenter;
    _placeholderIcon.userInteractionEnabled = NO;
    _placeholderIcon.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45].CGColor;
    _placeholderIcon.layer.shadowOpacity = 1.0f;
    _placeholderIcon.layer.shadowRadius = 2.0;
    _placeholderIcon.layer.shadowOffset = CGSizeMake(0.0, 0.5);
    [_glass.contentView addSubview:_placeholderIcon];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleAvatarTap)];
    tap.cancelsTouchesInView = NO;
    [_glass addGestureRecognizer:tap];

    if (sg_cachedAvatarImage) {
        [self setAvatarImage:sg_cachedAvatarImage];
    }
    return self;
}

- (void)setAvatarImage:(UIImage *)image {
    _photoView.image = image;
    BOOL hasPhoto = (image != nil);
    _photoView.hidden = !hasPhoto;
    _placeholderIcon.hidden = hasPhoto;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (b.size.width < 10.0 || b.size.height < 10.0) return;
    if (!CGRectEqualToRect(_glass.frame, b)) _glass.frame = b;
    CGFloat photoSide = MIN(kAvatarPhotoSide, b.size.width - 8.0);
    _photoView.bounds = CGRectMake(0, 0, photoSide, photoSide);
    _photoView.center = CGPointMake(b.size.width / 2.0, b.size.height / 2.0);
    _photoView.layer.cornerRadius = photoSide / 2.0;
    _placeholderIcon.frame = b;
}

- (void)handleAvatarTap {
    SGPlayFeedback(SGFeedbackTab);
    if (!SGRReduceMotion() && !SGPowerIsThrottled()) {
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.10 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            weakSelf.transform = CGAffineTransformMakeScale(0.91, 0.91);
        } completion:^(__unused BOOL finished) {
            [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.68 initialSpringVelocity:0.6 options:UIViewAnimationOptionAllowUserInteraction animations:^{
                weakSelf.transform = CGAffineTransformIdentity;
            } completion:nil];
        }];
    }
    openSpotifySideDrawer(self);
}

@end

#pragma mark - live profile avatar loading & disk cache

static NSURL *normalizedAvatarURL(id raw) {
    NSString *str = nil;
    if ([raw isKindOfClass:NSURL.class]) str = ((NSURL *)raw).absoluteString;
    else if ([raw isKindOfClass:NSString.class]) str = (NSString *)raw;
    if (!str.length) return nil;
    if ([str hasPrefix:@"spotify:image:"]) {
        NSString *hash = [str substringFromIndex:@"spotify:image:".length];
        if (!hash.length) return nil;
        str = [@"https://i.scdn.co/image/" stringByAppendingString:hash];
    }
    return [NSURL URLWithString:str];
}

static void applyResolvedAvatarImage(UIImage *img, BOOL persistToDisk) {
    if (!img) return;
    if (persistToDisk && img != sg_cachedAvatarImage) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSData *jpg = UIImageJPEGRepresentation(img, 0.85);
            if (jpg.length) SGCacheWriteData(kAvatarCacheSpace, kAvatarCacheKey, jpg);
        });
    }
    dispatch_block_t updateUI = ^{
        sg_cachedAvatarImage = img;
        [sg_liveAvatarButton setAvatarImage:img];
    };
    if (NSThread.isMainThread) updateUI();
    else dispatch_async(dispatch_get_main_queue(), updateUI);
}

static void primeCachedAvatarOnLaunch(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *disk = SGCacheReadData(kAvatarCacheSpace, kAvatarCacheKey, 0);
        if (disk.length) {
            UIImage *decoded = [UIImage imageWithData:disk scale:UIScreen.mainScreen.scale];
            if (decoded) sg_cachedAvatarImage = decoded;
        }
        NSString *savedURL = [NSUserDefaults.standardUserDefaults stringForKey:kCachedAvatarURLKey];
        if (savedURL.length) {
            sg_cachedAvatarURL = [savedURL copy];
            if (!sg_cachedAvatarImage) {
                NSURL *url = normalizedAvatarURL(savedURL);
                if (url) {
                    SGCacheFetchArtwork(url, ^(UIImage *img) {
                        if (img) applyResolvedAvatarImage(img, YES);
                    });
                }
            }
        }
    });
}

static void noteCurrentUserProfileData(id data) {
    if (!data) return;
    id<SGRProfileUserDataLike> profile = (id<SGRProfileUserDataLike>)data;
    if ([profile respondsToSelector:@selector(displayName)]) {
        NSString *name = cleanDisplayName([profile displayName]);
        if (name.length && ![name isEqualToString:sg_liveProfileDisplayName]) {
            sg_liveProfileDisplayName = [name copy];
            SGRHomeRefreshGreeting();
        }
    }
    if ([profile respondsToSelector:@selector(imageURL)]) {
        NSURL *url = normalizedAvatarURL([profile imageURL]);
        NSString *urlStr = url.absoluteString;
        if (!urlStr.length) return;
        if ([urlStr isEqualToString:sg_cachedAvatarURL] && sg_cachedAvatarImage) return;
        sg_cachedAvatarURL = [urlStr copy];
        [NSUserDefaults.standardUserDefaults setObject:urlStr forKey:kCachedAvatarURLKey];
        SGCacheFetchArtwork(url, ^(UIImage *img) {
            if (img) applyResolvedAvatarImage(img, YES);
        });
    }
}

static void harvestFallbackPhotoFromStockTrigger(UIView *trigger) {
    if (!trigger || sg_cachedAvatarImage) return;
    __block UIImage *found = nil;
    SGForEachView(trigger, ^(UIView *v) {
        if (found || ![v isKindOfClass:UIImageView.class]) return;
        UIImage *img = ((UIImageView *)v).image;
        if (!img || img.isSymbolImage) return;
        if (img.renderingMode == UIImageRenderingModeAlwaysTemplate) return;
        if (img.size.width < 20.0 || img.size.height < 20.0) return;
        // Skip rectangular icons/badges; real profile avatars are roughly square photos.
        CGFloat ratio = img.size.width / MAX(1.0, img.size.height);
        if (ratio < 0.7 || ratio > 1.4) return;
        found = img;
    });
    if (found) applyResolvedAvatarImage(found, YES);
}

#pragma mark - opening Spotify's native Side Drawer

static BOOL fireTapRecognizersIn(UIView *root) {
    Ivar targetsIvar = class_getInstanceVariable(UIGestureRecognizer.class, "_targets");
    if (!targetsIvar || !root) return NO;
    __block BOOL fired = NO;
    SGForEachView(root, ^(UIView *v) {
        if (fired) return;
        for (UIGestureRecognizer *recognizer in v.gestureRecognizers) {
            if (![recognizer isKindOfClass:UITapGestureRecognizer.class] || !recognizer.enabled) continue;
            for (id pair in object_getIvar(recognizer, targetsIvar)) {
                Ivar targetIvar = class_getInstanceVariable([pair class], "_target");
                Ivar actionIvar = class_getInstanceVariable([pair class], "_action");
                if (!targetIvar || !actionIvar) continue;
                id target = object_getIvar(pair, targetIvar);
                SEL action = *(SEL *)((char *)(__bridge void *)pair + ivar_getOffset(actionIvar));
                if (!target || !action || ![target respondsToSelector:action]) continue;
                ((void (*)(id, SEL, id))objc_msgSend)(target, action, recognizer);
                fired = YES;
                return;
            }
        }
    });
    return fired;
}

static BOOL triggerNativeDrawerView(UIView *trigger) {
    if (!trigger) return NO;
    BOOL prevInteract = trigger.userInteractionEnabled;
    trigger.userInteractionEnabled = YES;

    SEL handleTapSel = NSSelectorFromString(@"handleTap");
    if ([trigger respondsToSelector:handleTapSel]) {
        ((void (*)(id, SEL))objc_msgSend)(trigger, handleTapSel);
        trigger.userInteractionEnabled = prevInteract;
        SGLog(@"redesign home: opened side drawer via -handleTap on %@", NSStringFromClass(trigger.class));
        return YES;
    }

    __block BOOL sent = NO;
    SGForEachView(trigger, ^(UIView *v) {
        if (sent) return;
        if ([v respondsToSelector:handleTapSel]) {
            ((void (*)(id, SEL))objc_msgSend)(v, handleTapSel);
            sent = YES;
            SGLog(@"redesign home: opened side drawer via descendant -handleTap on %@", NSStringFromClass(v.class));
        }
    });
    if (sent) {
        trigger.userInteractionEnabled = prevInteract;
        return YES;
    }

    SGForEachView(trigger, ^(UIView *v) {
        if (sent || ![v isKindOfClass:UIControl.class]) return;
        UIControl *ctrl = (UIControl *)v;
        if (ctrl.allTargets.count > 0) {
            [ctrl sendActionsForControlEvents:UIControlEventTouchUpInside];
            sent = YES;
            SGLog(@"redesign home: opened side drawer via UIControl %@", NSStringFromClass(ctrl.class));
        }
    });
    if (sent) {
        trigger.userInteractionEnabled = prevInteract;
        return YES;
    }

    sent = fireTapRecognizersIn(trigger);
    trigger.userInteractionEnabled = prevInteract;
    if (sent) {
        SGLog(@"redesign home: opened side drawer via tap recognizer on %@", NSStringFromClass(trigger.class));
    }
    return sent;
}

static UIView *findStockDrawerTrigger(UIView *header, UIStackView *stack, UIViewController *page) {
    // 1) Direct accessibilityIdentifier match (Spotify 9.2.4: Components.UI.SideDrawerButton).
    __block UIView *found = nil;
    UIView *searchRoot = header ?: page.viewIfLoaded;
    if (searchRoot) {
        SGForEachView(searchRoot, ^(UIView *v) {
            if (found || [v isKindOfClass:SGRHomeAvatarButton.class]) return;
            if ([v.accessibilityIdentifier isEqualToString:@"Components.UI.SideDrawerButton"]) found = v;
        });
    }
    if (found) return found;

    // 2) AdaptiveFaceContainer anywhere inside header / stack.
    Class faceClass = NSClassFromString(@"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer");
    if (faceClass && searchRoot) {
        SGForEachView(searchRoot, ^(UIView *v) {
            if (!found && [v isKindOfClass:faceClass]) found = v;
        });
    }
    if (found) return found;

    // 3) First non-pill control/gesture view in stack.arrangedSubviews.
    for (UIView *part in stack.arrangedSubviews) {
        NSString *cls = NSStringFromClass(part.class);
        if ([cls containsString:@"Pill"] || [cls containsString:@"FadeMask"]) continue;
        __block BOOL tappable = [part isKindOfClass:UIControl.class] || part.gestureRecognizers.count > 0;
        if (!tappable) {
            SGForEachView(part, ^(UIView *v) {
                if ([v isKindOfClass:UIControl.class] || v.gestureRecognizers.count > 0) tappable = YES;
            });
        }
        if (tappable) return part;
    }
    return nil;
}

static void openSpotifySideDrawer(UIView *origin) {
    UIView *trigger = sg_stockDrawerTrigger;
    if (!trigger || !trigger.window) {
        trigger = findStockDrawerTrigger(sg_header, sg_stack, sg_funkisVC);
        if (trigger) sg_stockDrawerTrigger = trigger;
    }
    if (trigger && triggerNativeDrawerView(trigger)) return;

    // Cross-tab fallback: find any mounted Components.UI.SideDrawerButton or AdaptiveFaceContainer in the window.
    UIWindow *win = origin.window ?: sg_header.window;
    if (win) {
        Class faceClass = NSClassFromString(@"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer");
        __block UIView *anyTrigger = nil;
        SGForEachView(win, ^(UIView *v) {
            if (anyTrigger || [v isKindOfClass:SGRHomeAvatarButton.class]) return;
            if ([v.accessibilityIdentifier isEqualToString:@"Components.UI.SideDrawerButton"] ||
                (faceClass && [v isKindOfClass:faceClass])) {
                anyTrigger = v;
            }
        });
        if (anyTrigger && triggerNativeDrawerView(anyTrigger)) return;
    }

    // Final fallback if no drawer trigger view is mounted yet: open Spotify Settings directly.
    SGLog(@"redesign home: no native side drawer trigger found, falling back to spotify:settings");
    SGOpenSpotifyURI([NSURL URLWithString:@"spotify:settings"]);
}

#pragma mark - header discovery & layout

static void vanish(UIView *view) {
    if (!view) return;
    if (view.alpha != 0) view.alpha = 0;
    if (!view.layer.mask) view.layer.mask = [CALayer layer];
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
}

static void hardSuppressStockAvatar(UIView *view) {
    if (!view || [view isKindOfClass:SGRHomeAvatarButton.class]) return;
    if (!view.hidden) view.hidden = YES;
    if (view.alpha != 0) view.alpha = 0;
    if (!view.layer.mask) view.layer.mask = [CALayer layer];
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
}

static BOOL isInsideHomeHeader(UIView *view) {
    if (!view) return NO;
    UIView *header = sg_header;
    if (header && (view == header || [view isDescendantOfView:header])) return YES;
    UIView *v = view.superview;
    for (int depth = 0; v && depth < 8; depth++, v = v.superview) {
        NSString *cls = NSStringFromClass(v.class);
        if ([cls containsString:@"HomeHeaderView"] || [cls containsString:@"HomeHeaderElement"]) return YES;
    }
    return NO;
}

static void suppressAllStockHeaderViews(UIView *header, UIStackView *stack) {
    if (!header) return;
    UILabel *title = objc_getAssociatedObject(header, &kTitleKey);
    SGRHomeAvatarButton *avatarBtn = objc_getAssociatedObject(header, &kAvatarBtnKey);

    for (UIView *part in stack.arrangedSubviews) {
        vanish(part);
    }
    for (UIView *sub in header.subviews) {
        if (sub == stack || sub == title || sub == avatarBtn || [sub isKindOfClass:SGRHomeAvatarButton.class]) continue;
        hardSuppressStockAvatar(sub);
    }

    // Also hard-suppress any stock side drawer button / AdaptiveFaceContainer anywhere inside the
    // Home header or its HomeHeaderElement wrapper (excluding our own SGRHomeAvatarButton).
    UIView *scope = header.superview && [NSStringFromClass(header.superview.class) containsString:@"HomeHeaderElement"]
        ? header.superview
        : header;
    Class faceClass = NSClassFromString(@"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer");
    SGForEachView(scope, ^(UIView *v) {
        if (v == header || v == stack || v == title || v == avatarBtn || [v isKindOfClass:SGRHomeAvatarButton.class]) return;
        if (avatarBtn && [v isDescendantOfView:avatarBtn]) return;
        if ([v.accessibilityIdentifier isEqualToString:@"Components.UI.SideDrawerButton"] ||
            (faceClass && [v isKindOfClass:faceClass])) {
            hardSuppressStockAvatar(v);
        }
    });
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

static SGRHomeAvatarButton *avatarButtonIn(UIView *header) {
    SGRHomeAvatarButton *btn = objc_getAssociatedObject(header, &kAvatarBtnKey);
    if (!btn) {
        btn = [[SGRHomeAvatarButton alloc] initWithFrame:CGRectMake(0, 0, kAvatarBlobSide, kAvatarBlobSide)];
        btn.layer.zPosition = 20;
        objc_setAssociatedObject(header, &kAvatarBtnKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (btn.superview != header) [header addSubview:btn];
    else if (header.subviews.lastObject != btn) [header bringSubviewToFront:btn];
    sg_liveAvatarButton = btn;
    if (sg_cachedAvatarImage) [btn setAvatarImage:sg_cachedAvatarImage];
    return btn;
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
    if (sg_header && [sg_header isDescendantOfView:view]) return YES;
    for (UIView *wrapper in view.subviews) {
        UIView *scrim = childNamed(wrapper, @"GradientView");
        if (scrim) sg_scrim = scrim;
    }
    UIView *header = childNamed(childNamed(view, @"HomeHeaderElement"), @"HomeHeaderView");
    if (!header) {
        __block UIView *foundHeader = nil;
        SGForEachView(view, ^(UIView *v) {
            if (!foundHeader && [NSStringFromClass(v.class) containsString:@"HomeHeaderView"]) {
                foundHeader = v;
            }
        });
        header = foundHeader;
    }
    sg_stack = nil;
    for (UIView *sub in header.subviews) {
        if ([sub isKindOfClass:UIStackView.class]) {
            sg_stack = (UIStackView *)sub;
            break;
        }
    }
    sg_header = header;
    if (header) return YES;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign home: header not found, header left as Spotify's"); });
    return NO;
}

static void layoutHeader(UIViewController *page) {
    UIView *view = page.viewIfLoaded;
    if (!view || !findHeader(view)) return;
    sg_funkisVC = page;
    UIView *header = sg_header;
    UIStackView *stack = sg_stack;
    header.userInteractionEnabled = YES;
    header.clipsToBounds = NO;
    vanish(sg_scrim);

    // Capture the stock drawer trigger before suppressing stock stack items (keeps its tap handler alive
    // while permanently removing any duplicate left-side avatar, 3-line icon, notification dots, or pills).
    UIView *stockTrigger = findStockDrawerTrigger(header, stack, page);
    if (stockTrigger) {
        sg_stockDrawerTrigger = stockTrigger;
        harvestFallbackPhotoFromStockTrigger(stockTrigger);
    }
    suppressAllStockHeaderViews(header, stack);

    // Place standalone circular Clear Liquid Glass avatar blob at top-trailing edge of Home header.
    SGRHomeAvatarButton *avatarBtn = avatarButtonIn(header);
    CGFloat headerW = header.bounds.size.width;
    CGFloat headerH = header.bounds.size.height;
    CGFloat rowMidY = (stack && stack.bounds.size.height > 10.0) ? CGRectGetMidY(stack.frame) : (headerH / 2.0);
    CGFloat avatarX = MAX(SGRSideMargin, headerW - SGRSideMargin - kAvatarBlobSide);
    CGFloat avatarY = round(rowMidY - kAvatarBlobSide / 2.0);
    // Respect status bar / top safe area so the glass blob never collides with the Dynamic Island.
    CGRect safeInHeader = [view convertRect:CGRectMake(0, view.safeAreaInsets.top, view.bounds.size.width, 1.0) toView:header];
    CGFloat minSafeY = MAX(0.0, safeInHeader.origin.y + 2.0);
    if (avatarY < minSafeY) avatarY = round(minSafeY);
    CGRect avatarFrame = CGRectMake(avatarX, avatarY, kAvatarBlobSide, kAvatarBlobSide);
    if (CGAffineTransformIsIdentity(avatarBtn.transform) && !CGRectEqualToRect(avatarBtn.frame, avatarFrame)) {
        avatarBtn.frame = avatarFrame;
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

    CGFloat trailing = CGRectGetMinX(avatarFrame) - 12.0;
    CGFloat width = MAX(180.0, trailing - SGRSideMargin);
    CGFloat height = ceil(font.lineHeight);
    CGFloat titleMidY = CGRectGetMidY(avatarFrame);
    CGRect frame = CGRectMake(SGRSideMargin, round(titleMidY - height / 2.0), width, height);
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
        SGLog(@"redesign home: header %@, avatarBlob %@, stockTrigger %@, title %@, scrim %@",
              NSStringFromCGRect(header.frame), NSStringFromCGRect(avatarFrame),
              stockTrigger ? NSStringFromClass(stockTrigger.class) : @"not found",
              NSStringFromCGRect(frame), sg_scrim ? @"found" : @"not found");
    });
}

#pragma mark - hooks

%hook _TtC19Home_FunkisPageImpl20FunkisViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    layoutHeader((UIViewController *)self);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    layoutHeader((UIViewController *)self);
}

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

// Continuously suppress stock Spotify's left-side AdaptiveFaceContainer whenever Spotify refreshes,
// re-lays out, or unhides it inside the Home header (leaves Prism's right-side glass avatar untouched).
%group SGRHomeAdaptiveFaceHook
%hook _TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer
- (void)didMoveToWindow {
    %orig;
    if (isInsideHomeHeader((UIView *)self)) {
        harvestFallbackPhotoFromStockTrigger((UIView *)self);
        hardSuppressStockAvatar((UIView *)self);
    }
}

- (void)layoutSubviews {
    %orig;
    if (isInsideHomeHeader((UIView *)self)) {
        harvestFallbackPhotoFromStockTrigger((UIView *)self);
        hardSuppressStockAvatar((UIView *)self);
    }
}

- (void)setHidden:(BOOL)hidden {
    if (!hidden && isInsideHomeHeader((UIView *)self)) {
        %orig(YES);
        return;
    }
    %orig;
}

- (void)setAlpha:(CGFloat)alpha {
    if (alpha > 0.0 && isInsideHomeHeader((UIView *)self)) {
        %orig(0.0);
        return;
    }
    %orig;
}
%end
%end

%group SGRHomeHeaderViewHook
%hook _TtC19Home_FunkisPageImplP33_297EC57FD07AE9FCEAA7B66079FC278C14HomeHeaderView
- (void)didMoveToWindow {
    %orig;
    if ((UIView *)self == sg_header) suppressAllStockHeaderViews((UIView *)self, sg_stack);
}

- (void)didAddSubview:(UIView *)subview {
    %orig;
    if ((UIView *)self == sg_header &&
        subview != sg_stack &&
        ![subview isKindOfClass:SGRHomeAvatarButton.class] &&
        subview != objc_getAssociatedObject(self, &kTitleKey)) {
        harvestFallbackPhotoFromStockTrigger(subview);
        hardSuppressStockAvatar(subview);
    }
}

- (void)layoutSubviews {
    %orig;
    if ((UIView *)self == sg_header) {
        suppressAllStockHeaderViews((UIView *)self, sg_stack);
        SGRHomeAvatarButton *btn = objc_getAssociatedObject(self, &kAvatarBtnKey);
        if (btn && btn.superview == (UIView *)self && ((UIView *)self).subviews.lastObject != btn) {
            [(UIView *)self bringSubviewToFront:btn];
        }
    }
}
%end
%end

%hook _TtC18Profile_CommonImpl35ProfileUserDataLoaderImplementation
- (id)currentUserProfileUserData {
    id data = %orig;
    if (data) noteCurrentUserProfileData(data);
    return data;
}

- (id)observeCurrentUserProfileUserDataWithCompletion:(void (^)(id))completion {
    if (!completion) return %orig;
    void (^wrapped)(id) = ^(id data) {
        if (data) noteCurrentUserProfileData(data);
        completion(data);
    };
    return %orig(wrapped);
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
    primeCachedAvatarOnLaunch();
    %init;
    if (objc_getClass("_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer")) {
        %init(SGRHomeAdaptiveFaceHook);
    }
    if (objc_getClass("_TtC19Home_FunkisPageImplP33_297EC57FD07AE9FCEAA7B66079FC278C14HomeHeaderView")) {
        %init(SGRHomeHeaderViewHook);
    }
    SGRequireClasses(@[
        @"_TtC19Home_FunkisPageImpl20FunkisViewController",
        @"_TtC18Profile_CommonImpl35ProfileUserDataLoaderImplementation",
    ]);
}
