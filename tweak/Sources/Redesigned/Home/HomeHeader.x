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
#import "Shared/Haptics/Haptics.h"
#import "Shared/Player/PlayerState.h"
#import "Home.h"

// Tries at finding the tab's name before settling for the English one: a miss walks the window.
static const NSUInteger kTitleTries = 8;
static const CGFloat kQuickResumeHeight = 56;
static const CGFloat kQuickResumeInset = 68;

static char kTitleKey, kTabKey, kQuickCardKey, kQuickInsetKey;
static NSString *sg_tabName;
// The header's views, found once: the page lays out again as it appears, and the walk names classes.
static __weak UIView *sg_header;
static __weak UIStackView *sg_stack;
static __weak UIView *sg_scrim;
static __weak UICollectionView *sg_homeFeed;

static NSString *const kCachedDisplayNameKey = @"spotifyglass.redesign.cachedDisplayName";
static NSString *sg_displayName;

static NSString *cleanDisplayName(NSString *raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *s = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length || s.length > 42) return nil;
    // Strip common prefixes/suffixes if an accessibility label says "Profile, Name" or "Name, Profile".
    if ([s containsString:@","]) {
        for (NSString *part in [s componentsSeparatedByString:@","]) {
            NSString *cand = cleanDisplayName(part);
            if (cand.length) return cand;
        }
        return nil;
    }
    NSString *lower = s.lowercaseString;
    static NSSet<NSString *> *blocked;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blocked = [NSSet setWithArray:@[
            @"profile", @"view profile", @"your profile", @"account", @"my account",
            @"settings", @"settings and privacy", @"menu", @"home", @"search", @"your library",
            @"what's new", @"whats new", @"recents", @"listening history", @"add account",
            @"your plan", @"prism", @"open navigation drawer", @"side drawer", @"show profile",
            @"back", @"close", @"premium", @"free",
        ]];
    });
    if ([blocked containsObject:lower]) return nil;
    // Reject opaque 22+ char all-lowercase/digit Spotify user IDs with no spaces.
    if (s.length >= 20 && [s rangeOfString:@" "].location == NSNotFound) {
        NSCharacterSet *nonId = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789"] invertedSet];
        if ([s rangeOfCharacterFromSet:nonId].location == NSNotFound) return nil;
    }
    return s;
}

static void recordDisplayName(NSString *candidate) {
    NSString *clean = cleanDisplayName(candidate);
    if (!clean.length || [clean isEqualToString:sg_displayName]) return;
    sg_displayName = [clean copy];
    [NSUserDefaults.standardUserDefaults setObject:sg_displayName forKey:kCachedDisplayNameKey];
    if (sg_header) {
        UILabel *title = objc_getAssociatedObject(sg_header, &kTitleKey);
        if (title && SGFlag(SGRKeyHomeGreeting, YES)) {
            NSString *text = [NSString stringWithFormat:@"Hello, %@", sg_displayName];
            title.text = text;
            title.accessibilityLabel = text;
        }
    }
}

static NSString *resolveDisplayName(UIView *face) {
    if (!sg_displayName.length) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSString *cached = cleanDisplayName([ud stringForKey:kCachedDisplayNameKey]);
        if (cached.length) sg_displayName = cached;
        if (!sg_displayName.length) {
            for (NSString *k in @[@"SPTCurrentUserDisplayName", @"com.spotify.user.displayName", @"current_user_display_name", @"user_display_name", @"display_name"]) {
                NSString *found = cleanDisplayName([ud stringForKey:k]);
                if (found.length) { recordDisplayName(found); break; }
            }
        }
    }
    if (!sg_displayName.length && face) {
        recordDisplayName(face.accessibilityLabel);
        if (!sg_displayName.length) {
            SGForEachView(face, ^(UIView *v) {
                if (!sg_displayName.length && v.accessibilityLabel.length) recordDisplayName(v.accessibilityLabel);
            });
        }
    }
    return sg_displayName;
}

static NSString *homeGreetingText(UIView *face) {
    NSString *name = resolveDisplayName(face);
    return name.length ? [NSString stringWithFormat:@"Hello, %@", name] : @"Hello";
}

#pragma mark - Liquid Glass Quick-Resume Card

@interface SGRHomeQuickResumeCard : UIControl <SGPlayerStateObserver>
@end

@implementation SGRHomeQuickResumeCard {
    UIVisualEffectView *_glass;
    UIImageView *_artView;
    UILabel *_eyebrow;
    UILabel *_titleLabel;
    UIImageView *_playBadge;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.clipsToBounds = YES;
    self.layer.cornerRadius = 18;
    self.layer.cornerCurve = kCACornerCurveContinuous;

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.userInteractionEnabled = NO;
    SGShapeGlass(_glass, 18, NO);
    [self addSubview:_glass];

    _artView = [UIImageView new];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    _artView.layer.cornerRadius = 9;
    _artView.layer.cornerCurve = kCACornerCurveContinuous;
    _artView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    _artView.userInteractionEnabled = NO;
    [self addSubview:_artView];

    _eyebrow = [UILabel new];
    _eyebrow.text = @"CONTINUE LISTENING";
    _eyebrow.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
    _eyebrow.textColor = SGRTertiary();
    _eyebrow.userInteractionEnabled = NO;
    [self addSubview:_eyebrow];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.userInteractionEnabled = NO;
    [self addSubview:_titleLabel];

    _playBadge = [UIImageView new];
    _playBadge.contentMode = UIViewContentModeCenter;
    _playBadge.tintColor = UIColor.whiteColor;
    _playBadge.backgroundColor = [UIColor colorWithWhite:1 alpha:0.16];
    _playBadge.layer.cornerRadius = 16;
    _playBadge.clipsToBounds = YES;
    _playBadge.userInteractionEnabled = NO;
    [self addSubview:_playBadge];

    [self addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    SGAddPlayerStateObserver(self);
    [self syncFromState:SGPlayerState()];
    return self;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    [self syncFromState:state];
}

- (void)syncFromState:(SPTPlayerState *)state {
    SPTPlayerTrack *track = state.track;
    BOOL hasTrack = track.trackTitle.length > 0;
    self.hidden = !hasTrack;
    if (!hasTrack) return;

    NSString *artist = track.artistName.length ? [NSString stringWithFormat:@" · %@", track.artistName] : @"";
    _titleLabel.text = [track.trackTitle stringByAppendingString:artist];
    UIImage *art = SGRNowPlayingArtwork(NULL, NULL);
    if (art) _artView.image = art;

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightBold];
    _playBadge.image = [UIImage systemImageNamed:state.isPaused ? @"play.fill" : @"pause.fill" withConfiguration:cfg];
    self.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", state.isPaused ? @"Resume" : @"Pause", _titleLabel.text];
}

- (void)tapped {
    id<SPTPlayer> player = SGPlayer();
    SPTPlayerState *state = SGPlayerState();
    if (state.isPaused) {
        if ([player respondsToSelector:@selector(resume:)]) [player resume:nil];
        SGPlayFeedback(SGFeedbackPlay);
    } else {
        if ([player respondsToSelector:@selector(pause:)]) [player pause:nil];
        SGPlayFeedback(SGFeedbackPause);
    }
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    CGAffineTransform t = highlighted ? CGAffineTransformMakeScale(0.985, 0.985) : CGAffineTransformIdentity;
    SGRAnimate(SGRMotionPress, ^{ self.transform = t; }, nil);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _glass.frame = b;
    CGFloat pad = 10;
    CGFloat artSide = 38;
    _artView.frame = CGRectMake(pad, round((b.size.height - artSide) / 2.0), artSide, artSide);
    CGFloat playSide = 32;
    _playBadge.frame = CGRectMake(b.size.width - pad - playSide, round((b.size.height - playSide) / 2.0), playSide, playSide);
    CGFloat textX = CGRectGetMaxX(_artView.frame) + 10;
    CGFloat textW = MAX(40, CGRectGetMinX(_playBadge.frame) - textX - 10);
    _eyebrow.frame = CGRectMake(textX, 11, textW, 13);
    _titleLabel.frame = CGRectMake(textX, 26, textW, 19);
}

@end

static void placeQuickResumeIn(UIView *root) {
    if (!SGFlag(SGRKeyHomeQuickResume, YES)) return;
    __block UICollectionView *feed = nil;
    SGForEachView(root, ^(UIView *v) {
        if (!feed && [v isKindOfClass:UICollectionView.class] && v.bounds.size.height > 300) {
            feed = (UICollectionView *)v;
        }
    });
    if (!feed) return;
    sg_homeFeed = feed;
    SGRHomeQuickResumeCard *card = objc_getAssociatedObject(feed, &kQuickCardKey);
    if (!card) {
        card = [[SGRHomeQuickResumeCard alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(feed, &kQuickCardKey, card, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (card.superview != feed) [feed addSubview:card];
    BOOL active = SGPlayerState().track.trackTitle.length > 0;
    card.hidden = !active;
    card.frame = CGRectMake(SGRSideMargin, -(kQuickResumeHeight + 8), MAX(0, feed.bounds.size.width - SGRSideMargin * 2), kQuickResumeHeight);

    BOOL added = [objc_getAssociatedObject(feed, &kQuickInsetKey) boolValue];
    if (active && !added) {
        UIEdgeInsets inset = feed.contentInset;
        inset.top += kQuickResumeInset;
        feed.contentInset = inset;
        objc_setAssociatedObject(feed, &kQuickInsetKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (!active && added) {
        UIEdgeInsets inset = feed.contentInset;
        inset.top = MAX(0, inset.top - kQuickResumeInset);
        feed.contentInset = inset;
        objc_setAssociatedObject(feed, &kQuickInsetKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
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
    title.alpha = alpha;
    title.transform = CGAffineTransformMakeTranslation(0, -MIN(scrollY, 44.0));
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
    }
    [stack layoutIfNeeded];

    UILabel *title = titleIn(header);
    NSString *text = SGFlag(SGRKeyHomeGreeting, YES) ? homeGreetingText(face) : tabName(header.window);
    if (![title.text isEqualToString:text]) {
        title.text = text;
        title.accessibilityLabel = text;
    }
    UIFont *font = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    if (![title.font isEqual:font]) title.font = font;

    CGFloat trailing = face ? CGRectGetMinX([stack convertRect:face.frame toView:header]) - 10 : header.bounds.size.width - SGRSideMargin;
    CGFloat width = MAX(220, trailing - SGRSideMargin);
    CGFloat height = ceil(font.lineHeight);
    CGRect frame = CGRectMake(SGRSideMargin, round(CGRectGetMidY(stack.frame) - height / 2), width, height);
    // Measure/set bounds+center so an active scroll transform never corrupts layout.
    if (!CGSizeEqualToSize(title.bounds.size, frame.size)) title.bounds = (CGRect){CGPointZero, frame.size};
    CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    if (!CGPointEqualToPoint(title.center, center)) title.center = center;

    placeQuickResumeIn(view);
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

// Capture the current user's Spotify display name from the side drawer's profile header whenever opened.
%hook _TtC23SideDrawer_ListPageImpl18ListViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *root = ((UIViewController *)self).viewIfLoaded;
    if (!root) return;
    __block UILabel *bestLabel = nil;
    __block CGFloat bestFontSize = 0;
    SGForEachView(root, ^(UIView *v) {
        if (![v isKindOfClass:UILabel.class]) return;
        UILabel *lbl = (UILabel *)v;
        CGRect f = SGFrameIn(lbl, root);
        if (f.origin.y < 0 || f.origin.y > 190) return;
        if (!cleanDisplayName(lbl.text)) return;
        CGFloat sz = lbl.font.pointSize;
        if (sz > bestFontSize) {
            bestFontSize = sz;
            bestLabel = lbl;
        }
    });
    if (bestLabel.text.length) recordDisplayName(bestLabel.text);
}
%end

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
    %init;
    SGRequireClasses(@[
        @"_TtC19Home_FunkisPageImpl20FunkisViewController",
        @"_TtC29ListeningActivity_ElementsKit21AdaptiveFaceContainer",
    ]);
}
