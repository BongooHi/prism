#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "AppIcon.h"

@interface SGAppIconOption : NSObject
@property (nonatomic, copy) NSString *iconName;    // nil for Primary (Prism Classic)
@property (nonatomic, copy) NSString *slug;        // filename stem in PrismIcons/
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *fallbackSymbol;
@end

@implementation SGAppIconOption
@end

static NSArray<SGAppIconOption *> *allIconOptions(void) {
    static NSArray<SGAppIconOption *> *options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGAppIconOption *(^make)(NSString *, NSString *, NSString *, NSString *, NSString *) =
        ^(NSString *iconName, NSString *slug, NSString *title, NSString *subtitle, NSString *symbol) {
            SGAppIconOption *opt = [SGAppIconOption new];
            opt.iconName = iconName;
            opt.slug = slug;
            opt.title = title;
            opt.subtitle = subtitle;
            opt.fallbackSymbol = symbol;
            return opt;
        };
        options = @[
            make(nil, @"spotify-default", @"Spotify (Default)", @"Stock Spotify App Icon", @"music.note"),
            make(@"PrismClassic", @"prism-classic", @"Prism Classic", @"Optical Refraction", @"triangle.fill"),
            make(@"PrismGlassDisc", @"prism-glass-disc", @"Glass Disc", @"Liquid Vinyl / CD", @"opticaldisc.fill"),
            make(@"PrismWaveform", @"prism-waveform", @"Waveform", @"Refracted Equalizer", @"waveform"),
            make(@"PrismClearMinimal", @"prism-clear-minimal", @"Clear Minimal", @"Ultra-Clean Frosted", @"square.stack.3d.up.fill"),
            make(@"PrismDarkObsidian", @"prism-dark-obsidian", @"OLED Stealth", @"Pitch-Black Glass Outline", @"triangle"),
        ];
    });
    return options;
}

static NSString *currentActiveIconName(void) {
    if (UIApplication.sharedApplication.supportsAlternateIcons) {
        return UIApplication.sharedApplication.alternateIconName;
    }
    NSString *stored = [NSUserDefaults.standardUserDefaults stringForKey:SGKeyAppIcon];
    return stored.length ? stored : nil;
}

static NSString *currentIconTitle(void) {
    NSString *active = currentActiveIconName();
    for (SGAppIconOption *opt in allIconOptions()) {
        if ((!active && !opt.iconName) || (active && [opt.iconName isEqualToString:active])) {
            return opt.title;
        }
    }
    return @"Spotify (Default)";
}

static UIImage *primaryBundleIcon(void) {
    NSDictionary *icons = NSBundle.mainBundle.infoDictionary[@"CFBundleIcons"];
    NSDictionary *primary = [icons isKindOfClass:NSDictionary.class] ? icons[@"CFBundlePrimaryIcon"] : nil;
    NSArray *files = [primary isKindOfClass:NSDictionary.class] ? primary[@"CFBundleIconFiles"] : nil;
    NSString *last = [files.lastObject isKindOfClass:NSString.class] ? files.lastObject : nil;
    if (last.length) {
        UIImage *img = [UIImage imageNamed:last];
        if (img) return img;
    }
    return [UIImage imageNamed:@"AppIcon60x60"] ?: [UIImage imageNamed:@"AppIcon"];
}

static UIImage *previewImageFor(SGAppIconOption *option) {
    static NSCache<NSString *, UIImage *> *previewCache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        previewCache = [NSCache new];
        previewCache.countLimit = 16;
    });
    NSString *cacheKey = option.slug ?: @"default";
    UIImage *cached = [previewCache objectForKey:cacheKey];
    if (cached) return cached;

    NSBundle *bundle = NSBundle.mainBundle;
    UIImage *raw = nil;
    if (!option.iconName) {
        raw = primaryBundleIcon();
    } else {
        NSString *path = [bundle pathForResource:option.slug ofType:@"png" inDirectory:@"PrismIcons"];
        if (!path) {
            path = [bundle pathForResource:[option.iconName stringByAppendingString:@"@3x"] ofType:@"png"]
                ?: [bundle pathForResource:[option.iconName stringByAppendingString:@"@2x"] ofType:@"png"]
                ?: [bundle pathForResource:option.iconName ofType:@"png"];
        }
        raw = path ? [UIImage imageWithContentsOfFile:path] : nil;
    }
    CGSize target = CGSizeMake(48, 48);
    if (raw) {
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target];
        UIImage *rendered = [[renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGRect rect = (CGRect){CGPointZero, target};
            UIBezierPath *squircle = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:11];
            [squircle addClip];
            [raw drawInRect:rect];
            [[UIColor colorWithWhite:1 alpha:0.18] setStroke];
            squircle.lineWidth = 1;
            [squircle stroke];
        }] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        if (rendered) [previewCache setObject:rendered forKey:cacheKey];
        return rendered;
    }
    return SGTileImage(option.fallbackSymbol);
}

@interface SGAppIconPickerController : SGPage
@end

@implementation SGAppIconPickerController {
    NSArray<SGAppIconOption *> *_options;
    UIView *_intro;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"App Icon";
    _options = allIconOptions();
    _intro = SGNote(@"Choose how Prism appears on your Home Screen. Icons apply immediately without restarting Spotify.");
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.tableHeaderView = _intro;
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (_intro) SGFitNote(self.tableView, _intro, 24, 0);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_options.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = SGDequeueCell(tableView, @"sg.appicon");
    SGAppIconOption *opt = _options[(NSUInteger)indexPath.row];
    NSString *active = currentActiveIconName();
    BOOL selected = (!active && !opt.iconName) || (active && [opt.iconName isEqualToString:active]);

    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = opt.title;
    content.secondaryText = opt.subtitle;
    content.textProperties.font = SGTitleFont();
    content.textProperties.color = UIColor.whiteColor;
    content.secondaryTextProperties.font = SGSubtitleFont();
    content.secondaryTextProperties.color = SGGrey();
    content.image = previewImageFor(opt);
    content.imageProperties.maximumSize = CGSizeMake(48, 48);
    content.imageProperties.reservedLayoutSize = CGSizeMake(48, 48);
    content.imageToTextPadding = 14;
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(10, 16, 10, 16);
    cell.contentConfiguration = content;
    cell.backgroundColor = SGCardBackground();
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (selected) {
        UIImageView *check = SGSymbolView(@"checkmark", 14, UIImageSymbolWeightBold, 20);
        check.tintColor = SGGreen();
        cell.accessoryView = check;
    } else {
        cell.accessoryView = nil;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    SGAppIconOption *opt = _options[(NSUInteger)indexPath.row];
    if (!UIApplication.sharedApplication.supportsAlternateIcons) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Alternate icons unavailable"
                                                                      message:@"This build was not packaged with alternate app icons. Rebuild with the Prism IPA pipeline to enable live icon switching."
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    __weak SGAppIconPickerController *weakSelf = self;
    [UIApplication.sharedApplication setAlternateIconName:opt.iconName completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGAppIconPickerController *page = weakSelf;
            if (error) {
                SGLog(@"app icon: failed to switch to %@: %@", opt.iconName ?: @"Primary", error);
                if (page) {
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Could not change icon"
                                                                                  message:error.localizedDescription
                                                                           preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
                    [page presentViewController:alert animated:YES completion:nil];
                }
                return;
            }
            if (opt.iconName) [NSUserDefaults.standardUserDefaults setObject:opt.iconName forKey:SGKeyAppIcon];
            else [NSUserDefaults.standardUserDefaults removeObjectForKey:SGKeyAppIcon];
            SGLog(@"app icon: switched to %@", opt.title);
            [page.tableView reloadData];
        });
    }];
}

@end

UIViewController *SGAppIconPickerPage(void) {
    return [SGAppIconPickerController new];
}

SGModRow *SGAppIconRow(void) {
    SGModRow *row = SGWithSymbol(SGPageRow(@"App Icon", ^UIViewController *{ return SGAppIconPickerPage(); }), @"app.dashed");
    row.value = ^NSString *{ return currentIconTitle(); };
    return row;
}
