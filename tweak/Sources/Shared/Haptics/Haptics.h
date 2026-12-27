// Vibrations (Mod Settings > Player > Vibrations), under either look: the Taptic Engine answering
// what a finger does to playback (Controls), and playing along with the music (Music Haptics).
//
//     SGFeedback.m         which tap each kind of control gets, played while Controls is on
//     ControlHaptics.x     the player's and the now playing bar's controls, the scrubber, the cover swipes, the gestures
//     MusicHaptics.x       Spotify's audio output listened to, and Core Haptics played along with it
//     SGMusicAnalyzer.m    the listening: 5-band Accelerate DSP (Bass, Kicks, Drums, Melody, Vocals)
//     HapticsSettings.m    the Vibrations cards and dedicated Music Haptics settings page
//
// Everything applies at once, without a restart.
// Threading: main thread only (except lock-free audio/haptics internals in MusicHaptics.x).
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>

#define SGKeyControlHaptics @"spotifyglass.haptics.controls"
#define SGKeyMusicHaptics @"spotifyglass.haptics.music"
// How hard the taps are, a percentage within the range below; 100 is the feel each shipped with.
#define SGKeyControlStrength @"spotifyglass.haptics.controls.strength"
#define SGKeyMusicStrength @"spotifyglass.haptics.music.strength"
// Legacy follows mode (kept for migration/compatibility).
#define SGKeyMusicFollows @"spotifyglass.haptics.music.follows"

// Per-element Music Haptics enable toggles & dedicated strength percentages (0..200%).
#define SGKeyMusicBassEnabled @"spotifyglass.haptics.music.bass.enabled"
#define SGKeyMusicBassStrength @"spotifyglass.haptics.music.bass.strength"
#define SGKeyMusicKicksEnabled @"spotifyglass.haptics.music.kicks.enabled"
#define SGKeyMusicKicksStrength @"spotifyglass.haptics.music.kicks.strength"
#define SGKeyMusicDrumsEnabled @"spotifyglass.haptics.music.drums.enabled"
#define SGKeyMusicDrumsStrength @"spotifyglass.haptics.music.drums.strength"
#define SGKeyMusicMelodyEnabled @"spotifyglass.haptics.music.melody.enabled"
#define SGKeyMusicMelodyStrength @"spotifyglass.haptics.music.melody.strength"
#define SGKeyMusicVocalsEnabled @"spotifyglass.haptics.music.vocals.enabled"
#define SGKeyMusicVocalsStrength @"spotifyglass.haptics.music.vocals.strength"
// Bass low-pass frequency cutoff choice: 0 = 80 Hz, 1 = 120 Hz (default), 2 = 250 Hz.
#define SGKeyMusicBassCutoff @"spotifyglass.haptics.music.bassCutoff"

// What the keys were called while this was the redesign's alone; the %ctors move them over.
#define SGKeyControlHapticsWas @"spotifyglass.redesign.haptics.controls"
#define SGKeyMusicHapticsWas @"spotifyglass.redesign.haptics.music"
#define SGKeyControlStrengthWas @"spotifyglass.redesign.haptics.controls.strength"
#define SGKeyMusicStrengthWas @"spotifyglass.redesign.haptics.music.strength"
#define SGKeyMusicFollowsWas @"spotifyglass.redesign.haptics.music.follows"

// Controls go softer only: most of their taps are UIKit's at full intensity already.
// Music Haptics master goes 10%..200%; per-element intensities go 0%..200%.
enum {
    SGControlStrengthMin = 10, SGControlStrengthMax = 100,
    SGMusicStrengthMin = 10, SGMusicStrengthMax = 200,
    SGMusicElementMin = 0, SGMusicElementMax = 200,
    SGStrengthStep = 10,
    // Subtle, refined out-of-the-box defaults (users can crank up to 200% for heavy rumble).
    SGMusicMasterDefault = 60,
    SGMusicBassDefault = 70,
    SGMusicKicksDefault = 75,
    SGMusicDrumsDefault = 60,
    SGMusicMelodyDefault = 50,
    SGMusicVocalsDefault = 50,
};

typedef NS_ENUM(NSInteger, SGMusicFollows) {
    SGMusicFollowsEverything,   // a tap on each kick and snare, and the rumble under the bass
    SGMusicFollowsBeat,         // a tap on each kick and snare, no rumble
    SGMusicFollowsBass,         // a tap on each kick, and the rumble
};

typedef NS_ENUM(NSInteger, SGFeedback) {
    SGFeedbackPlay,      // playback starts
    SGFeedbackPause,     // playback stops
    SGFeedbackSkip,      // previous, next, a jump in the song (a double tap, a lyric line)
    SGFeedbackToggle,    // shuffle, repeat, mode toggles
    SGFeedbackAdd,       // favorite / add to library / long-press action
    SGFeedbackGrab,      // a finger takes the scrubber, or taps mini player bar to open
    SGFeedbackDetent,    // the scrubber passing a tenth of the song, a cover swipe passing halfway
    SGFeedbackEdge,      // the scrubber reaching the start or the end
    SGFeedbackRelease,   // the scrubber or dragged item let go
    SGFeedbackTab,       // subtle selection feedback on tab bar switches
    SGFeedbackSheet,     // subtle impact on Lyrics / Queue open and close
};

// Plays `feedback` while Controls is on.
void SGPlayFeedback(SGFeedback feedback);
// Wakes the Taptic Engine for feedback about to follow quickly (a finger on the scrubber).
void SGPrepareFeedback(SGFeedback feedback);
// Fast cached check whether UI touch haptics (Controls) are enabled.
BOOL SGControlHapticsEnabled(void);

// From the Music Haptics switch: starts or stops listening at once.
void SGSetMusicHapticsEnabled(BOOL on);
// From its master strength, cutoff, or per-element controls: reads them again live.
void SGMusicHapticsSettingsChanged(void);

// Shared zero-overhead read-only PCM tap called from AudioEffects.x / SpeedPitch.x / MusicHaptics.x.
// Safe on Core Audio's real-time render thread (lock-free, zero allocations, atomic deduplication).
void SGMusicHapticsObserveAudio(AudioUnit unit,
                                const AudioUnitRenderActionFlags *flags,
                                const AudioTimeStamp *timestamp,
                                UInt32 frames,
                                const AudioBufferList *data,
                                const AudioStreamBasicDescription *format,
                                const char *sourceTag);

// Live Music Haptics diagnostics readout, dedicated pushable Diagnostics subpage, & test pulse.
void SGMusicHapticsSetDiagnosticsVisible(BOOL visible);
NSString *SGMusicHapticsDiagnosticsText(void);
BOOL SGMusicHapticsFireTestPulse(NSString * __autoreleasing *errorOut);
UIViewController *SGMusicHapticsDiagnosticsPage(void);

// A strength key's percentage as a factor, 1 for 100%, kept within its range.
double SGHapticsStrength(NSString *key);
double SGMusicElementStrength(NSString *key, NSInteger fallbackPercent);
double SGMusicBassCutoffHz(void);
SGMusicFollows SGMusicHapticsFollows(void);

// Dedicated Music Haptics settings page, short status summary ("On · 100%" / "Off"),
// and Now Playing menu subtitle ("On · 5-Band", "On · System", or "Off").
UIViewController *SGMusicHapticsSettingsPage(void);
NSString *SGMusicHapticsSummary(void);
NSString *SGMusicHapticsMenuStatus(void);

// Dedicated Interface Haptics settings page & short status summary ("On · 100%" / "Off").
UIViewController *SGInterfaceHapticsSettingsPage(void);
NSString *SGInterfaceHapticsSummary(void);

@class SGModSection;
// The Vibrations sections of the Player page: Controls card + Music Haptics entry.
NSArray<SGModSection *> *SGVibrationsSections(void);
