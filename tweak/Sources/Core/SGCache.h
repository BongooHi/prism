// Two-tier memory (NSCache) + disk (Library/Caches/com.prism.cache) cache for external lyrics,
// Genius line meanings, artwork images, and derived artwork palettes so repeat views make zero
// redundant network calls or GPU blur passes.
#import <UIKit/UIKit.h>

// Reads cached raw bytes for `key` in `space`. Checks NSCache first, then Library/Caches if
// SGPowerDiskCacheEnabled() and the file is newer than `maxAge` seconds (<= 0 disables expiry).
NSData *SGCacheReadData(NSString *space, NSString *key, NSTimeInterval maxAge);

// Stores raw bytes in NSCache immediately and writes atomically to disk on a utility queue when
// SGPowerDiskCacheEnabled().
void SGCacheWriteData(NSString *space, NSString *key, NSData *data);

// Disk-only variants for large payloads (e.g. multi-MB lyric indices) that should not evict
// smaller items from the in-memory data cache.
NSData *SGCacheReadDiskData(NSString *space, NSString *key, NSTimeInterval maxAge);
void SGCacheWriteDiskData(NSString *space, NSString *key, NSData *data);

// In-memory NSCache helpers for decoded objects (parsed lyrics, palettes, UIImages).
id SGCacheReadObject(NSString *space, NSString *key);
void SGCacheWriteObject(NSString *space, NSString *key, id object, NSUInteger cost);

// Fetches an external artwork image with memory + disk caching (zero network on repeat views).
// Calls back on the main queue with the decoded UIImage or nil on failure.
void SGCacheFetchArtwork(NSURL *url, void (^done)(UIImage *image));

// Disk footprint under Library/Caches/com.prism.cache and cache purge for Battery & Performance.
extern NSNotificationName const SGCacheWillClearNotification;
extern NSNotificationName const SGCacheDidClearNotification;
unsigned long long SGCacheDiskUsageBytes(void);
NSString *SGCacheFormattedDiskUsage(void);
unsigned long long SGCacheRAMUsageBytes(void);
unsigned long long SGMediaCacheRAMUsageBytes(void);
unsigned long long SGCacheExternalRAMUsageBytes(void);
void SGCacheReportExternalRAMBytes(NSString *bucket, unsigned long long bytes);
NSString *SGCacheFormattedRAMUsage(void);
void SGCacheClearAll(void);

// Bounded LRU media cache (150 MB disk cap + 32 MB memory cap) under Library/Caches/com.prism.media,
// kept separate from the lyrics cache so clearing one does not wipe the other.
NSData *SGMediaCacheReadData(NSString *space, NSString *key, NSTimeInterval maxAge);
void SGMediaCacheWriteData(NSString *space, NSString *key, NSData *data);
void SGMediaCacheFetchArtwork(NSURL *url, void (^done)(UIImage *image));
void SGMediaCacheSaveMetadata(NSString *trackID, NSDictionary *metadata);
NSDictionary *SGMediaCacheReadMetadata(NSString *trackID);
unsigned long long SGMediaCacheDiskUsageBytes(void);
NSString *SGMediaCacheFormattedDiskUsage(void);
void SGMediaCacheClearAll(void);
