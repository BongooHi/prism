// The player redesign (screen key "player"): Spotify's full screen player kept, with its controller,
// units, controls and card list, and restyled from the Kit. Every control stays Spotify's own, so its
// action, state and accessibility do too; the redesign adds the artwork field behind it, glass behind
// the header buttons, bare glyphs for previous, play and next, a lyrics glyph in the footer, and one
// screen with nothing under it: every card is collapsed and the player does not scroll. The lyrics
// come to the player itself, the way the Music app shows them, when the lyrics glyph is tapped.
//
//     PlayerField.x      the switch's flags and rows, the field in the background plane, the cover it reads
//     PlayerArtwork.x    the cover's corners, shadow and paused shrink, the lyric preview under it hidden
//     PlayerHeader.x     glass behind the close and more buttons
//     PlayerControls.x   previous, play and next as bare glyphs, monospaced times
//     PlayerFooter.x     share gone, lyrics, Connect and queue as one row of three glyphs
//     PlayerCards.x      every card under the player collapsed, so the list closes up
//     PlayerScroll.x     the list held at its top, so the player is one screen and cannot be scrolled up
//     PlayerLyrics.x     the lyrics in the player: the cover as a thumbnail, the title up beside it
//     PlayerGestures.x   the gestures' hookup
//     PlayerMorph.x      the open and close grown out of the now playing bar's card, the cover flown
//
// Speed and pitch, once the redesign's own, are Shared/Player/SpeedPitch.h's; PlayerHeader.x still hands
// the more button over, so a menu opened from it is taken for the player's.
//
// Every hook installs only while Redesigned UI is on (SGRedesignedUI); the native look's do not then.
// Threading: main thread only.
#import <UIKit/UIKit.h>

@class SGRArtworkField;

// The artwork's colours moving behind the player (on until switched off), or the blurred artwork held
// still; the row is on the Now playing page (Redesigned/NowPlayingBar/NowPlayingBarSettings.m).
#define SGRKeyPlayerMotion @"spotifyglass.redesign.player.movingBackground"
// Subtle matte audio quality & route badge below the scrub bar on Now Playing.
#define SGRKeyAudioQualityPill @"spotifyglass.redesign.player.audioQualityPill"
// Opens the compact live AVAudioSession route & quality sheet (PlayerAudioBadge.x).
void SGRPlayerPresentAudioRoutePopover(void);

// The field behind the player, nil until the player has laid out once (PlayerField.x).
SGRArtworkField *SGRPlayerField(void);

#pragma mark - the cover (PlayerArtwork.x)

// The sideways list of covers behind the player, nil until one has laid out.
UIView *SGRPlayerCoverList(void);
// The cover on screen as it is drawn, its paused shrink included, in `host`'s coordinates; CGRectNull
// when no cover has laid out.
CGRect SGRPlayerCoverFrameIn(UIView *host);
// The band that cover sits in -- the room the player gives its artwork, between the header row and the
// title -- in `host`'s coordinates; CGRectNull when no cover has laid out.
CGRect SGRPlayerArtworkAreaIn(UIView *host);
// Hides the cover on screen and its shadow, or shows them again, for a stand-in to fly in its place
// (PlayerMorph.x).
void SGRPlayerSetCoverHidden(BOOL hidden);
// Smoothly fades only the inner static cover image + shadow plate while full-bleed Canvas renders,
// keeping the paging collection view interactive for swipe-to-skip and double-tap gestures.
void SGRPlayerSetCoverHiddenForCanvas(BOOL hidden);
void SGRPlayerSetCoverHiddenForCanvasImmediate(BOOL hidden);
// Deterministically reconciles static cover visibility, bounds, transforms, and collection view alpha
// for Full Now Playing (`inlineOpen == NO`) vs inline Lyrics/Queue (`inlineOpen == YES`).
void SGRPlayerReconcileArtworkVisibility(BOOL inlineOpen);
// Refreshes Now Playing Canvas visibility after inline Lyrics / Queue open or close.
void SGRPlayerCanvasRefreshVisibility(void);
// Re-aligns Now Playing Canvas & controls blur bounds when TrackInformationUnit lays out.
void SGRPlayerCanvasRefreshLayout(void);
// Live top Y of the song title / star / ... row in `target`'s coordinate space (<= 0 if unavailable).
CGFloat SGRPlayerInfoRowTopYIn(UIView *target);
// YES while Canvas is active or eligible to cover the static Now Playing album artwork,
// so Lyrics/Queue transitions suppress the static cover card with zero flash.
BOOL SGRPlayerCanvasSuppressesStaticCover(void);

#pragma mark - the lyrics & inline queue in the player (PlayerLyrics.x)

// Whether the playing track has lyrics the player can show.
BOOL SGRPlayerLyricsAvailable(void);
// Whether the player is showing inline lyrics.
BOOL SGRPlayerLyricsOpen(void);
// Whether the player is showing the inline Continue Playing queue.
BOOL SGRPlayerQueueOpen(void);
// YES while an inline Lyrics / Queue transition spring is actively in flight.
BOOL SGRPlayerOverlayIsTransitioning(void);
// Single authoritative, idempotent reconciler for Full Now Playing vs Inline Lyrics vs Inline Queue.
// Stops/invalidates stale animators when `animated == YES` and enforces exact mode invariants.
void SGRPlayerApplyLayoutForCurrentMode(BOOL animated);
// Shows inline lyrics, or puts the cover back; does nothing when there are none to show.
void SGRPlayerToggleLyrics(void);
// Shows the inline Continue Playing queue on the same Now Playing screen, or puts the cover back.
void SGRPlayerToggleQueue(void);
// Called by PlayerLyrics.x whenever lyrics/queue open state changed, so the footer glyphs follow
// (PlayerFooter.x). It returns at once when nothing changed.
void SGRPlayerLyricsChanged(void);

// Alpha 0, no touches, hidden from accessibility, set again on every call: for Spotify's Swift views,
// which SGRSuppress cannot keep (PlayerControls.x).
void SGRPlayerVanish(UIView *view);

// Stops any active marquee scroll animation/timer inside `element`, resets horizontal offset to x=0,
// and updates edge fade masks so left-edge fade is disabled while at rest (x <= 1pt) or paused.
void SGRPlayerResetMarquee(UIView *element, BOOL paused);
void SGRPlayerApplyMarqueeMask(UIView *element, CGFloat allowedWidth, BOOL isPaused);
// Authoritative Auto Layout pass for the Now Playing title/artist + trailing action buttons (+/✓, ⋯)
// in both normal cover-art mode (18pt leading) and inline lyrics/queue mode (88pt leading).
// Shared horizontal edge margin pinning artwork, title/artist, scrub bar track, and elapsed timer.
static const CGFloat SGRPlayerEdgeMargin = 18.0;

void SGRPlayerLayoutHeaderRow(UIView *host, BOOL inlineOpen);
void SGRPlayerUpdateHeaderRowConstraints(UIView *host, BOOL inlineOpen);
void SGRPlayerPrepareHeaderTransition(UIView *host);
void SGRPlayerSetHeaderTransitioning(BOOL moving);
void SGRPlayerRefreshHeaderLayout(void);
void SGRPlayerRefreshControlsLayout(void);
void SGRPlayerReconcileControlsLayout(void);
void SGRPlayerRefreshFooterLayout(void);
void SGRPlayerReconcileFooterLayout(void);
void SGRPlayerRefreshFooterTint(void);
// Reads Spotify's real playback context name (playlist/album/artist) from the hidden header unit.
NSString *SGRPlayerNativeContextTitle(void);

// Configurable quick-action buttons shown in the Now Playing header row (live-applied).
#define SGRKeyPlayerHeaderShowAdd    @"spotifyglass.redesign.player.header.showAdd"
#define SGRKeyPlayerHeaderShowMore   @"spotifyglass.redesign.player.header.showMore"
#define SGRKeyPlayerHeaderShowLyrics @"spotifyglass.redesign.player.header.showLyrics"
#define SGRKeyPlayerHeaderShowQueue  @"spotifyglass.redesign.player.header.showQueue"
#define SGRKeyHideShuffleRepeat      @"spotifyglass.redesign.player.hideShuffleRepeat"
#define SGRKeyPlayerLikeStarStyle    @"spotifyglass.redesign.player.likeStarStyle"
