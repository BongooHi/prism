// Dual-tier persistent local disk cache for Animated Artwork / Canvas:
//   - Tier 1: Full-res local .mp4 (tall 3:4 / square 1:1) for Now Playing & iOS 26+ Lock Screen.
//   - Tier 2: Tiny 144x144, 15 fps, ~100 KB muted square proxy .mp4 strictly for Mini Bar & Queue.
//   - Bounded LRU eviction in Library/Caches/PrismCanvas, with pinned artworks stored permanently
//     in Application Support/Prism/PinnedCanvas (exempt from LRU eviction).
#import <Foundation/Foundation.h>
#import "Canvas.h"

@interface SGCanvasCache : NSObject
+ (instancetype)shared;

- (NSString *)cacheKeyForAsset:(SGCanvasAsset *)asset;

// O(1) synchronous local file checks (returns file:// URL if present on disk and valid).
- (NSURL *)localFullTallURLForAsset:(SGCanvasAsset *)asset;
- (NSURL *)localFullSquareURLForAsset:(SGCanvasAsset *)asset;
- (NSURL *)localProxy144URLForAsset:(SGCanvasAsset *)asset;
- (BOOL)isAssetPinned:(SGCanvasAsset *)asset;

// Off-main download/remux of full-res .mp4(s) + 144x144 square proxy generation.
// Deduplicated per cacheKey; calls completion on main queue when finished.
- (void)cacheFullAndProxyForAsset:(SGCanvasAsset *)asset
                         forcePin:(BOOL)forcePin
                       completion:(void (^)(NSURL *fullTallURL, NSURL *fullSquareURL, NSURL *proxy144URL))completion;

// Lightweight off-main job for unplayed upcoming Queue tracks (max 1 concurrent, low priority):
// generates ONLY the tiny 144x144 square proxy .mp4 without bloating disk with full-res streams.
- (void)cacheProxy144OnlyForAsset:(SGCanvasAsset *)asset
                       completion:(void (^)(NSURL *proxy144URL))completion;

// Immediately cancels in-flight downloads, remuxes, and transcodes for abandoned tracks on skip.
- (void)cancelActiveTrackJobs;

// Lock Screen (MPMediaItemAnimatedArtwork) async helper:
// Returns a symlink-resolved, faststart, video-only local file:// .mp4 URL staged inside real
// NSTemporaryDirectory()/PrismLockScreenArt/<artworkID>.mp4 for 1x1 or 3x4, waiting up to
// timeoutSec for an in-flight download (and transcoding a clean 3:4 540x720 or 1:1 540x540 copy
// when the source aspect ratio does not match). Always calls completion once.
- (void)waitForLocalFullMP4ForAsset:(SGCanvasAsset *)asset
                            want1x1:(BOOL)want1x1
                          artworkID:(NSString *)artworkID
                         timeoutSec:(NSTimeInterval)timeoutSec
                         completion:(void (^)(NSURL *fileURL, NSString *errorReason))completion;

- (void)unpinAsset:(SGCanvasAsset *)asset;
- (void)enforceLRULimit;
- (void)clearCacheIncludingPinned:(BOOL)includePinned;
- (void)statsCachedCount:(NSUInteger *)countOut pinnedCount:(NSUInteger *)pinnedOut totalBytes:(unsigned long long *)bytesOut;
- (NSString *)formattedUsageSummary;
@end
