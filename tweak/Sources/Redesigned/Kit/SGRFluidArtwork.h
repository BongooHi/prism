// Metal-backed fluid artwork renderer (MTKView + domain-warped fragment shader) and its preset /
// fine-tune settings persistence & UI.
//
// Threading: UI and view APIs are main-thread only; artwork downsampling and mipmap texture uploads
// run on a dedicated background queue and notify back on the main queue.
#import <UIKit/UIKit.h>

#ifndef SGRKeyPlayerMotion
#define SGRKeyPlayerMotion @"spotifyglass.redesign.player.movingBackground"
#endif

#define SGRKeyFluidPreset     @"spotifyglass.redesign.fluid.preset"
#define SGRKeyFluidSpeed      @"spotifyglass.redesign.fluid.speed"
#define SGRKeyFluidWarp       @"spotifyglass.redesign.fluid.warp"
#define SGRKeyFluidGrain      @"spotifyglass.redesign.fluid.grain"
#define SGRKeyFluidBlur       @"spotifyglass.redesign.fluid.blur"
#define SGRKeyFluidSaturation @"spotifyglass.redesign.fluid.saturation"
#define SGRKeyFluidBrightness @"spotifyglass.redesign.fluid.brightness"

// Posted on the main thread whenever the Motion toggle, active preset, or any fine-tune slider changes.
extern NSNotificationName const SGRFluidArtworkSettingsDidChangeNotification;

typedef NS_ENUM(NSInteger, SGRFluidPreset) {
    SGRFluidPresetAppleMusic = 0,
    SGRFluidPresetDefault    = 1,
    SGRFluidPresetSoft       = 2,
    SGRFluidPresetVivid      = 3,
};

typedef struct {
    float speed;
    float warp;
    float grain;
    float blur;
    float saturation;
    float brightness;
} SGRFluidParams;

SGRFluidPreset SGRCurrentFluidPreset(void);
NSString *SGRFluidPresetName(SGRFluidPreset preset);
SGRFluidParams SGRFluidPresetParams(SGRFluidPreset preset);
SGRFluidParams SGRCurrentFluidParams(void);
void SGRApplyFluidPreset(SGRFluidPreset preset);
void SGRSetFluidParam(NSString *key, double value);
void SGRResetFluidParamsToPreset(void);
BOOL SGRFluidParamsAreCustomized(void);
NSString *SGRFluidSummary(void);

@interface SGRFluidArtworkView : UIView
+ (BOOL)isSupported;

// When YES (default), stays synced with NSUserDefaults and SGRFluidArtworkSettingsDidChangeNotification.
// Set to NO on preset preview cards so each card renders its fixed preset.
@property (nonatomic) BOOL usesStoredParams;
@property (nonatomic) SGRFluidParams params;

// Freezes drift when YES (e.g., playback paused).
@property (nonatomic) BOOL motionHeld;

// Suspends GPU rendering immediately when YES (e.g., viewWillDisappear) while keeping the last frame visible.
@property (nonatomic) BOOL renderingSuspended;

// When YES, seeds from SGRNowPlayingArtwork and updates automatically on track/artwork changes.
@property (nonatomic) BOOL tracksNowPlayingArtwork;

// Preferred FPS while active and unthrottled (default 24, capped at 30).
@property (nonatomic) NSInteger activePreferredFPS;

// When YES, ignores power/thermal throttling so Settings preview cards and the Fine-tune banner stay live.
@property (nonatomic) BOOL ignoresPowerThrottle;

// When YES, renders even if SGRKeyPlayerMotion is OFF (used by Settings preview cards).
@property (nonatomic) BOOL ignoresMotionToggle;

// When YES (e.g., Fullscreen Lyrics or Fine-tune sheet), pauses all non-overlay SGRFluidArtworkView
// instances underneath while this view is visible in a window so two Metal shaders never run together.
@property (nonatomic) BOOL isFullscreenOverlay;

// Releases Metal drawable IOSurfaces while hidden or backgrounded.
- (void)releaseDrawableResources;

// When YES (inline or full-screen lyrics active), smoothly fades in a dark translucent scrim
// (black 0.36 alpha) and caps peak luminance on bright album palettes while keeping dark covers rich.
@property (nonatomic) BOOL lyricsReadabilityActive;
- (void)setLyricsReadabilityActive:(BOOL)active animated:(BOOL)animated;

// Crossfades (~0.6s) to the new artwork (or resets to the fallback palette when nil) when `animated` is YES.
- (void)setArtwork:(UIImage *)image identity:(NSString *)identity animated:(BOOL)animated;
@end

@class SGModSection;
// Builds the "Motion" section (optional Moving background switch + 4 live-preview cards + Fine-tune >).
SGModSection *SGRFluidMotionSection(BOOL includeToggle);
// Presents the "Fluid artwork" bottom sheet with Reset, checkmark, and 6 live sliders.
void SGRPresentFluidFineTuneSheet(UIViewController *presenter, void (^onDismiss)(void));
