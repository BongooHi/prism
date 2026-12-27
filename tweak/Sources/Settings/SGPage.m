#import "SGPage.h"
#import "SGPageStyle.h"
#import "Core/SGCore.h"


// Spotify's navigation controller asserts that everything on its stack is one of its own pages
// (SPNavigationController.m:645, "[viewController conformsToProtocol:@protocol(SPTPageController)]"),
// and the tab bar asks it for that page on every tab tap to log the interaction. A plain view
// controller of the mod's pushed onto that stack therefore takes the app down the next time a tab
// is pressed, from wherever it was left. The pages below answer the protocol's two questions
// instead and are registered as conforming at load; if the protocol is gone they are presented
// rather than pushed, so a rename in some later Spotify costs the push, not the app.
static BOOL sg_pagesConform;
static NSInteger sg_visibleModPageCount = 0;

NSNotificationName const SGModPageVisibilityDidChangeNotification = @"spotifyglass.settings.modPageVisibilityDidChange";

BOOL SGModSettingsPageIsVisible(void) {
    return sg_visibleModPageCount > 0;
}

void SGModPageDidAppear(void) {
    BOOL wasVisible = (sg_visibleModPageCount > 0);
    sg_visibleModPageCount++;
    if (!wasVisible) {
        [NSNotificationCenter.defaultCenter postNotificationName:SGModPageVisibilityDidChangeNotification object:nil];
    }
}

void SGModPageDidDisappear(void) {
    if (sg_visibleModPageCount > 0) sg_visibleModPageCount--;
    if (sg_visibleModPageCount == 0) {
        [NSNotificationCenter.defaultCenter postNotificationName:SGModPageVisibilityDidChangeNotification object:nil];
    }
}

@implementation SGPage

// Inset grouped cards on Spotify's dark grey, a hairline between the rows of a card.
- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.navigationItem.backButtonDisplayMode = UINavigationItemBackButtonDisplayModeMinimal;
    self.tableView.backgroundColor = SGPageBackground();
    self.tableView.separatorColor = [UIColor colorWithWhite:1 alpha:0.1];
    self.tableView.sectionHeaderTopPadding = 0;
    if ([self respondsToSelector:@selector(setContentScrollView:forEdge:)]) {
        [self setContentScrollView:self.tableView forEdge:NSDirectionalRectEdgeTop];
    }
    SGApplyTopScrollEdgeEffect(self.tableView);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    SGApplyTopScrollEdgeEffect(self.tableView);
    SGModPageDidAppear();
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    SGModPageDidDisappear();
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGApplyTopScrollEdgeEffect(self.tableView);
}

- (NSString *)spt_pageIdentifier {
    return @"spotifyglass";
}

- (NSURL *)spt_pageURI {
    return [NSURL URLWithString:@"spotify:internal:spotifyglass"];
}

@end

void SGRegisterPageClass(Class cls) {
    if (!cls) return;
    Protocol *page = objc_getProtocol("_TtP19Tome_PageAttributes17SPTPageController_") ?: objc_getProtocol("SPTPageController");
    if (page) class_addProtocol(cls, page);
}

void SGRegisterPages(void) {
    // Swift's own name for the protocol, which is what the runtime registers it under.
    Protocol *page = objc_getProtocol("_TtP19Tome_PageAttributes17SPTPageController_") ?: objc_getProtocol("SPTPageController");
    sg_pagesConform = page && class_addProtocol(SGPage.class, page);
    if (!sg_pagesConform) SGLog(@"SPTPageController not found, the mod's pages are presented instead of pushed");
}

void SGShowPage(UIViewController *owner, UIViewController *page) {
    if (owner.navigationController && sg_pagesConform) [owner.navigationController pushViewController:page animated:YES];
    else [owner presentViewController:[[UINavigationController alloc] initWithRootViewController:page] animated:YES completion:nil];
}
