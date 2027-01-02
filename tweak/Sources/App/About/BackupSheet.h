// Unified Selective Import / Export Inspection Modal for Prism Backup & Restore.
#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, SGBackupSheetMode) {
    SGBackupSheetModeExport = 0,
    SGBackupSheetModeImport = 1,
};

typedef NS_ENUM(NSInteger, SGBackupConflictMode) {
    SGBackupConflictModeMerge = 0,      // Safe default: preserve existing entries & merge new
    SGBackupConflictModeOverwrite = 1,  // Replace existing category data with imported data
};

typedef NS_OPTIONS(NSUInteger, SGBackupCategoryMask) {
    SGBackupCategoryNone            = 0,
    SGBackupCategorySettings        = 1 << 0,
    SGBackupCategoryLyricsOverrides = 1 << 1,
    SGBackupCategoryArtistHeaders   = 1 << 2,
    SGBackupCategoryListeningStats  = 1 << 3,
};

@interface SGBackupCategoryItem : NSObject
@property (nonatomic) SGBackupCategoryMask category;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic, strong) UIColor *badgeColor;
@property (nonatomic) NSUInteger itemCount;
@property (nonatomic) BOOL available;
@property (nonatomic) BOOL selected;
@end

@interface SGBackupInspectionSheetController : UIViewController

@property (nonatomic, readonly) SGBackupSheetMode mode;
@property (nonatomic, copy) void (^onConfirm)(SGBackupCategoryMask selectedMask,
                                              SGBackupConflictMode conflictMode,
                                              SGBackupInspectionSheetController *sheet);

- (instancetype)initWithMode:(SGBackupSheetMode)mode;

// Populates or refreshes the sheet once async inspection completes.
- (void)configureWithItems:(NSArray<SGBackupCategoryItem *> *)items
               sourceBadge:(NSString *)sourceBadge
              subtitleText:(NSString *)subtitleText
                  metaNote:(NSString *)metaNote;

// Displays a spinner while live inventory is loading (Export) or while executing Export/Import.
- (void)setInspecting:(BOOL)inspecting;
- (void)setWorking:(BOOL)working statusText:(NSString *)statusText;

@end
