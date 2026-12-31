// Settings: a Mod Settings row at the end of Spotify's settings list opens the mod's own page: the
// Appearance card with Redesigned UI, then a page per part of Spotify, each holding what that part
// offers in the stored look (App/Pages.m: Navbar, Player, and Home & Library for the native look), Audio
// effects (Shared/AudioEffects, in either look and applying straight away), Privacy & clutter
// and Labs, All flags, a searchable list of every flag with an override per flag, and Mod, the
// build, its updates and links. The same row leads the side drawer's list (trees/test6.txt), above
// Your plan, so the page is a tap from Home, and holding Home on the tab bar opens it too. The tweaks read the switches when they run, so a change
// shows after Spotify restarts; the tab editor on the Navbar page applies as soon as the bar lays
// out again.
//
// Tree (trees/settings.txt): SettingsListViewController.view > SettingsListCollectionView of
//   Element_List cells 402x56: 24pt icon at x 12, 13pt white title and 11pt grey subtitle at
//   x 48, 12pt chevron on the right. A pushed page (trees/settings notifications opened.txt) is a
//   UITableView bg #121212: header with an 11pt grey description at (16, 24), 53pt cells with the
#import "Core/SGCore.h"
#import "Core/SGRebind.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModPage.h"
#import "Shared/Canvas/Canvas.h"
#import "Shared/Canvas/SGCanvasCache.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Power/Power.h"
#import "Shared/ResourceMonitor/ResourceMonitor.h"
#import "App/About/About.h"
#import "Pages.h"
#import "PrismHeroHeader.h"

#ifndef PRISM_BUILD_NUMBER
#define PRISM_BUILD_NUMBER "local"
#endif
#ifndef PRISM_GIT_SHA
#define PRISM_GIT_SHA "unknown"
#endif

static NSString *prismShortBuildStamp(void) {
    NSString *num = @(PRISM_BUILD_NUMBER);
    NSString *sha = @(PRISM_GIT_SHA);
    BOOL isNumeric = num.length > 0 && [num rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound;
    return isNumeric
        ? [NSString stringWithFormat:@"#%@ · %@", num, sha]
        : [NSString stringWithFormat:@"%@ · %@", num.length ? num : @"local", sha];
}

static const CGFloat kRowHeight = 56;
static char kRowKey, kInsetKey;
static __weak UICollectionView *sg_settingsList;
static __weak UICollectionView *sg_drawerList;

static SGModRow *pageRow(NSString *title, NSString *symbol, UIViewController *(^page)(void)) {
    return SGWithSymbol(SGPageRow(title, page), symbol);
}

#pragma mark - Crash Logs Subpage (Diagnostics Hub)

static NSArray<NSURL *> *discoverCrashLogFiles(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSURL *> *candidates = [NSMutableArray array];
    NSArray<NSURL *> *searchRoots = @[
        [[fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"Logs/CrashReporter" isDirectory:YES] ?: [NSURL fileURLWithPath:@"/"],
        [[fm URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"CrashReporter" isDirectory:YES] ?: [NSURL fileURLWithPath:@"/"],
        [[fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"Prism/Logs" isDirectory:YES] ?: [NSURL fileURLWithPath:@"/"],
    ];
    for (NSURL *dir in searchRoots) {
        if ([dir.path isEqualToString:@"/"]) continue;
        NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:dir
                                    includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLFileSizeKey]
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
        for (NSURL *u in files) {
            NSString *ext = u.pathExtension.lowercaseString;
            if ([ext isEqualToString:@"ips"] || [ext isEqualToString:@"crash"] || [ext isEqualToString:@"log"] || [ext isEqualToString:@"txt"]) {
                [candidates addObject:u];
            }
        }
    }
    [candidates sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *da = nil, *db = nil;
        [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
        [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
        return [(db ?: [NSDate distantPast]) compare:(da ?: [NSDate distantPast])];
    }];
    return candidates;
}

@interface SGCrashLogsController : UIViewController
@end

@implementation SGCrashLogsController {
    UITextView *_textView;
    NSArray<NSURL *> *_files;
}

+ (void)initialize {
    if (self == SGCrashLogsController.class) {
        SGRegisterPageClass(self);
    }
}

- (NSString *)spt_pageIdentifier { return @"spotifyglass.diagnostics.crashlogs"; }
- (NSURL *)spt_pageURI { return [NSURL URLWithString:@"spotify:internal:spotifyglass:diagnostics:crashlogs"]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.title = @"Crash Logs";
    self.view.backgroundColor = SGPageBackground();
    self.navigationItem.backButtonDisplayMode = UINavigationItemBackButtonDisplayModeMinimal;

    UIBarButtonItem *copyBtn = [[UIBarButtonItem alloc] initWithTitle:@"Copy" style:UIBarButtonItemStylePlain target:self action:@selector(copyLogs)];
    UIBarButtonItem *clearBtn = [[UIBarButtonItem alloc] initWithTitle:@"Clear" style:UIBarButtonItemStylePlain target:self action:@selector(clearLogs)];
    self.navigationItem.rightBarButtonItems = @[copyBtn, clearBtn];

    _textView = [UITextView new];
    _textView.translatesAutoresizingMaskIntoConstraints = NO;
    _textView.editable = NO;
    _textView.selectable = YES;
    _textView.alwaysBounceVertical = YES;
    _textView.backgroundColor = [UIColor colorWithWhite:0x18 / 255.0 alpha:1.0];
    _textView.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    _textView.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    _textView.layer.cornerRadius = 14.0;
    _textView.layer.cornerCurve = kCACornerCurveContinuous;
    _textView.textContainerInset = UIEdgeInsetsMake(14, 14, 112, 14);
    SGApplyTopScrollEdgeEffect(_textView);
    [self.view addSubview:_textView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_textView.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [_textView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_textView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_textView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
    ]];
    [self reloadLogs];
}

- (void)reloadLogs {
    _files = discoverCrashLogFiles();
    NSString *spotifyVer = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"Unknown";
    NSMutableString *out = [NSMutableString stringWithFormat:
        @"Prism %s (%@) · Spotify %@ · iOS %@\n\n",
        SG_VERSION, prismShortBuildStamp(), spotifyVer, UIDevice.currentDevice.systemVersion];

    if (_files.count == 0) {
        [out appendString:@"No local crash logs found in the app container.\n\nIf Spotify crashes, iOS also records system analytics reports under Settings > Privacy & Security > Analytics & Improvements > Analytics Data."];
    } else {
        NSUInteger limit = MIN((NSUInteger)5, _files.count);
        [out appendFormat:@"Showing %lu most recent log%s (%lu total):\n",
            (unsigned long)limit, limit == 1 ? "" : "s", (unsigned long)_files.count];
        for (NSUInteger i = 0; i < limit; i++) {
            NSURL *u = _files[i];
            NSString *raw = [NSString stringWithContentsOfURL:u encoding:NSUTF8StringEncoding error:nil];
            if (raw.length > 3500) raw = [[raw substringToIndex:3500] stringByAppendingString:@"\n… (truncated)"];
            [out appendFormat:@"\n━━━ %@ ━━━\n%@\n", u.lastPathComponent, raw ?: @"(unreadable)"];
        }
    }
    _textView.text = out;
}

- (void)copyLogs {
    UIPasteboard.generalPasteboard.string = _textView.text ?: @"";
    SGPlayFeedback(SGFeedbackAdd);
}

- (void)clearLogs {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSURL *u in _files) {
        [fm removeItemAtURL:u error:nil];
    }
    SGPlayFeedback(SGFeedbackToggle);
    [self reloadLogs];
}

@end

static UIViewController *diagnosticsPage(void) {
    SGModRow *resMon = pageRow(@"Resource Monitor", @"gauge.with.dots.needle.67percent", ^UIViewController *{
        return SGResourceMonitorPage();
    });
    resMon.value = ^NSString *{ return SGResourceMonitorSummary(); };

    SGModRow *hapticsDiag = pageRow(@"Music Haptics Diagnostics", @"waveform.path.ecg", ^UIViewController *{
        return SGMusicHapticsDiagnosticsPage();
    });
    hapticsDiag.value = ^NSString *{ return SGMusicHapticsSummary(); };

    SGModRow *crashLogs = pageRow(@"Crash Logs", @"doc.text.magnifyingglass", ^UIViewController *{
        return [SGCrashLogsController new];
    });
    crashLogs.value = ^NSString *{
        NSUInteger count = discoverCrashLogFiles().count;
        return count > 0 ? [NSString stringWithFormat:@"%lu", (unsigned long)count] : @"None";
    };

    NSString *spotifyVer = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"Unknown";
    SGModRow *buildInfo = SGStatRow(@"Prism & Spotify", ^NSString *{
        return [NSString stringWithFormat:@"%s (%@) · %@", SG_VERSION, prismShortBuildStamp(), spotifyVer];
    });
    SGModRow *audioStatus = SGStatRow(@"Audio Pipeline", ^NSString *{
        return SGRebindImageSummary("AudioOutputUnitStart");
    });

    return [[SGModPage alloc] initWithTitle:@"Diagnostics"
                                      intro:@"Inspect live performance metrics, haptics status, and crash reports. Samplers only run when explicitly enabled or open."
                                   sections:@[
                                       SGNotedSection(@"Performance", @[resMon],
                                                      @"Monitor CPU usage, memory footprint, thermal level, frame rate, and a floating mini overlay. Off by default."),
                                       SGNotedSection(@"Audio & Haptics", @[hapticsDiag],
                                                      @"Inspect live Music Haptics activity, audio levels, and run a Taptic Engine test pulse."),
                                       SGNotedSection(@"Stability", @[crashLogs],
                                                      @"Review local crash logs and export reports for troubleshooting."),
                                       SGSection(@"Runtime", @[buildInfo, audioStatus]),
                                   ]
                                     footer:nil];
}

static UIViewController *storageAndCachePage(void) {
    SGModRow *artworkCache = SGWithSymbol(
        SGStatActionRow(@"Artwork Cache", @"Saved animated artwork and thumbnails", ^NSString *{
            return [[SGCanvasCache shared] formattedUsageSummary];
        }, ^{
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Artwork Cache?"
                                                                           message:@"Choose whether to keep permanently pinned artworks or clear all cached artwork."
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"Clear Cache (Keep Pinned)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
                [[SGCanvasCache shared] clearCacheIncludingPinned:NO];
                SGPlayFeedback(SGFeedbackToggle);
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"Clear All" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
                [[SGCanvasCache shared] clearCacheIncludingPinned:YES];
                SGPlayFeedback(SGFeedbackToggle);
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
            [SGTopController() presentViewController:alert animated:YES completion:nil];
        }),
        @"sparkles.tv.fill"
    );

    return [[SGModPage alloc] initWithTitle:@"Storage & Cache"
                                      intro:nil
                                   sections:@[
                                       SGNotedSection(@"Cached Data", @[
                                           SGLyricsClearCacheRow(),
                                           SGLyricsClearMediaCacheRow(),
                                           artworkCache,
                                       ], @"Cached items are automatically re-fetched when needed during playback."),
                                       SGBackupSection(),
                                   ]
                                     footer:nil];
}

static UIViewController *modSettingsPage(void) {
    // Opening the page checks for updates (throttled to once every six hours).
    SGCheckForUpdate(NO);
    NSMutableArray<SGModSection *> *sections = [NSMutableArray array];

    SGModRow *signing = SGSigningWarningRow();
    if (signing) [sections addObject:SGSection(nil, @[signing])];

    SGModRow *diagnostics = pageRow(@"Diagnostics", @"stethoscope", ^UIViewController *{ return diagnosticsPage(); });
    SGModRow *storage = pageRow(@"Storage & Cache", @"externaldrive.fill", ^UIViewController *{ return storageAndCachePage(); });
    SGModRow *about = pageRow(@"About Prism", @"info.circle.fill", ^UIViewController *{ return SGAboutPage(); });
    about.value = ^NSString *{ return @(SG_VERSION); };

    // Clean 6-section first-party Apple iOS Settings hierarchy:
    //   1. Appearance   2. Now Playing   3. Lyrics   4. Audio & Haptics   5. General   6. Diagnostics & About
    [sections addObjectsFromArray:@[
        SGAppearanceSection(),
        SGNowPlayingSection(),
        SGLyricsSection(),
        SGAudioHapticsSection(),
        SGGeneralSection(),
        SGSection(@"Diagnostics & About", @[diagnostics, storage, about]),
    ]];

    SGModPage *page = [[SGModPage alloc] initWithTitle:@"Prism" intro:nil sections:sections footer:nil];
    page.headerView = [[SGPrismHeroHeader alloc] initWithFrame:CGRectZero];
    return page;
}

#pragma mark - row in the settings list and the side drawer

// The last row of Spotify's settings list, chevron and all, or the first of the side drawer's,
// drawn like the drawer's own rows: no chevron, icon and title 4pt further in.
@interface SGModSettingsRow : UIControl
@property (nonatomic) BOOL drawer;
@end

@implementation SGModSettingsRow {
    UIImageView *_icon;
    UILabel *_title;
    UIImageView *_chevron;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _icon = SGSymbolView(@"slider.horizontal.3", 20, UIImageSymbolWeightRegular, 24);
    _title = [UILabel new];
    _title.text = @"Prism Settings";
    _title.textColor = UIColor.whiteColor;
    _chevron = SGSymbolView(@"chevron.right", 11, UIImageSymbolWeightSemibold, 12);
    for (UIView *v in @[_icon, _title, _chevron]) [self addSubview:v];
    [self addTarget:self action:@selector(open) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _title.font = SGTitleFont();
    CGFloat width = self.bounds.size.width, height = self.bounds.size.height, lead = self.drawer ? 4 : 0;
    _icon.frame = CGRectMake(12 + lead, (height - 24) / 2, 24, 24);
    _title.frame = CGRectMake(48 + lead, 0, width - 96, height);
    _chevron.frame = CGRectMake(width - 24, (height - 12) / 2, 12, 12);
    _chevron.hidden = self.drawer;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.5 : 1;
}

static UINavigationController *navigationIn(UIViewController *page) {
    if ([page isKindOfClass:UINavigationController.class]) return (UINavigationController *)page;
    for (UIViewController *child in page.childViewControllers) {
        UINavigationController *found = navigationIn(child);
        if (found) return found;
    }
    return nil;
}

// The drawer is presented over the app, so its row closes it first and pushes onto the stack it
// was covering, the way the drawer's own rows open their pages.
- (void)open {
    UIViewController *owner = nil;
    for (UIResponder *r = self; r && !owner; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) owner = (UIViewController *)r;
    }
    UIViewController *presenting = self.drawer ? owner.presentingViewController : nil;
    if (!presenting) {
        SGShowPage(owner, modSettingsPage());
        return;
    }
    [presenting dismissViewControllerAnimated:YES completion:^{
        SGShowPage(navigationIn(presenting).topViewController ?: presenting, modSettingsPage());
    }];
}

@end

// The tab bar's controller holds no stack itself; the selected tab's sits among its parent's children.
void SGOpenModSettings(UIView *source) {
    UIViewController *owner = nil;
    for (UIResponder *r = source; r && !owner; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) owner = (UIViewController *)r;
    }
    UINavigationController *nav = nil;
    for (UIViewController *page = owner; page && !nav; page = page.parentViewController) nav = navigationIn(page);
    SGShowPage(nav.topViewController ?: SGTopController(), modSettingsPage());
}

// At the end of the settings list, or above the first row of the drawer's, with the inset for it
// added again whenever Spotify resets the inset.
static void placeRow(UICollectionView *list, SGModSettingsRow *row) {
    SGAdoptFonts(list, row);
    CGFloat bottom = list.contentSize.height;
    BOOL shouldHide = !row.drawer && bottom <= 0;
    if (row.hidden != shouldHide) row.hidden = shouldHide;
    CGRect target = CGRectMake(0, row.drawer ? -kRowHeight : bottom, list.bounds.size.width, kRowHeight);
    if (!CGRectEqualToRect(row.frame, target)) row.frame = target;

    UIEdgeInsets inset = list.contentInset;
    NSValue *applied = objc_getAssociatedObject(list, &kInsetKey);
    if (applied && UIEdgeInsetsEqualToEdgeInsets(inset, applied.UIEdgeInsetsValue)) return;
    if (row.drawer) inset.top += kRowHeight;
    else inset.bottom += kRowHeight;
    objc_setAssociatedObject(list, &kInsetKey, [NSValue valueWithUIEdgeInsets:inset], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    list.contentInset = inset;
}

// Media quality, Playback, Account and most of the rest of settings are the same controller class
// as the list they were opened from, which is why the row turned up at the end of all of them.
// What is on the navigation stack is not that controller though: every page in the app is wrapped
// in a MusicAppPageHostingViewController (trees/settings notifications opened.txt), and Spotify
// pushes a settings sub page as a page of its own, leaving the list it came from on the stack
// underneath. So the settings list inside the lowest wrapper that holds one is the list the row
// belongs at the end of, and a controller with no stack to be found on keeps the row rather than
// losing it.
static UIViewController *settingsListIn(UIViewController *page, Class kind) {
    if ([page isKindOfClass:kind]) return page;
    for (UIViewController *child in page.childViewControllers) {
        UIViewController *found = settingsListIn(child, kind);
        if (found) return found;
    }
    return nil;
}

static BOOL isSettingsRoot(UIViewController *list) {
    for (UIViewController *page in list.navigationController.viewControllers) {
        UIViewController *found = settingsListIn(page, list.class);
        if (found) return found == list;
    }
    return YES;
}

%hook _TtC21Settings_PlatformImpl26SettingsListViewController
- (void)viewDidLayoutSubviews {
    %orig;
    BOOL root = isSettingsRoot((UIViewController *)self);
    for (UIView *sub in ((UIViewController *)self).view.subviews) {
        if (![sub isKindOfClass:UICollectionView.class]) continue;
        SGModSettingsRow *row = objc_getAssociatedObject(sub, &kRowKey);
        // A page that laid itself out before it was on the stack looked like the list for as long
        // as that took; the row goes again as soon as it can be seen for what it is.
        if (!root) {
            [row removeFromSuperview];
            objc_setAssociatedObject(sub, &kRowKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            continue;
        }
        if (row) {
            sg_settingsList = (UICollectionView *)sub;
            continue;
        }
        row = [[SGModSettingsRow alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(sub, &kRowKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        sg_settingsList = (UICollectionView *)sub;
        [sub addSubview:row];
    }
}
%end

// The drawer's list (trees/test6.txt: SideDrawerListCollectionView under the profile header, Your
// plan its first cell) is one of several collection views on the page, so it is found by name.
static char kDrawerInstalledKey;

%hook _TtC23SideDrawer_ListPageImpl18ListViewController
- (void)viewDidLayoutSubviews {
    %orig;
    if (objc_getAssociatedObject(self, &kDrawerInstalledKey)) return;
    __block BOOL installed = NO;
    SGForEachView(((UIViewController *)self).view, ^(UIView *v) {
        if (![v isKindOfClass:UICollectionView.class] || ![NSStringFromClass(v.class) containsString:@"SideDrawerListCollectionView"]) return;
        installed = YES;
        if (objc_getAssociatedObject(v, &kRowKey)) {
            sg_drawerList = (UICollectionView *)v;
            return;
        }
        SGModSettingsRow *row = [[SGModSettingsRow alloc] initWithFrame:CGRectZero];
        row.drawer = YES;
        objc_setAssociatedObject(v, &kRowKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        sg_drawerList = (UICollectionView *)v;
        [v addSubview:row];
    });
    if (installed) objc_setAssociatedObject(self, &kDrawerInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
%end

// The lists lay out after their controllers and again whenever their content changes.
// 2-pointer fast reject skips objc_getAssociatedObject on every other UICollectionView app-wide.
%hook UICollectionView
- (void)layoutSubviews {
    %orig;
    if (self != sg_settingsList && self != sg_drawerList) return;
    SGModSettingsRow *row = objc_getAssociatedObject(self, &kRowKey);
    if (row) placeRow(self, row);
}
%end

%ctor {
    %init;
    SGRequireClasses(@[@"_TtC21Settings_PlatformImpl26SettingsListViewController", @"_TtC23SideDrawer_ListPageImpl18ListViewController"]);
    SGRegisterPages();
    SGCheckSigningOnce();
    SGWatchForUpdates();
}
