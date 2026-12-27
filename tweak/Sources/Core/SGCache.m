#import <CommonCrypto/CommonDigest.h>
#import <os/lock.h>
#import "SGCache.h"
#import "SGPower.h"
#import "SGLog.h"

@interface SGCacheRAMTracker : NSObject <NSCacheDelegate>
- (void)recordObject:(id)obj cost:(NSUInteger)cost;
- (void)reset;
- (unsigned long long)bytes;
@end

@implementation SGCacheRAMTracker {
    os_unfair_lock _lock;
    NSMapTable<id, NSNumber *> *_costs;
    unsigned long long _total;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _lock = OS_UNFAIR_LOCK_INIT;
    _costs = [[NSMapTable alloc] initWithKeyOptions:(NSPointerFunctionsOpaqueMemory | NSPointerFunctionsObjectPointerPersonality)
                                       valueOptions:NSPointerFunctionsStrongMemory
                                           capacity:64];
    return self;
}

- (void)recordObject:(id)obj cost:(NSUInteger)cost {
    if (!obj) return;
    os_unfair_lock_lock(&_lock);
    NSNumber *prev = [_costs objectForKey:obj];
    if (prev) {
        unsigned long long oldCost = prev.unsignedLongLongValue;
        _total = (_total >= oldCost) ? (_total - oldCost) : 0;
    }
    [_costs setObject:@(cost) forKey:obj];
    _total += (unsigned long long)cost;
    os_unfair_lock_unlock(&_lock);
}

- (void)cache:(__unused NSCache *)cache willEvictObject:(id)obj {
    if (!obj) return;
    os_unfair_lock_lock(&_lock);
    NSNumber *prev = [_costs objectForKey:obj];
    if (prev) {
        unsigned long long oldCost = prev.unsignedLongLongValue;
        _total = (_total >= oldCost) ? (_total - oldCost) : 0;
        [_costs removeObjectForKey:obj];
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)reset {
    os_unfair_lock_lock(&_lock);
    [_costs removeAllObjects];
    _total = 0;
    os_unfair_lock_unlock(&_lock);
}

- (unsigned long long)bytes {
    os_unfair_lock_lock(&_lock);
    unsigned long long total = _total;
    os_unfair_lock_unlock(&_lock);
    return total;
}

@end

static SGCacheRAMTracker *dataTracker(void) {
    static SGCacheRAMTracker *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [SGCacheRAMTracker new]; });
    return t;
}

static SGCacheRAMTracker *objectTracker(void) {
    static SGCacheRAMTracker *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [SGCacheRAMTracker new]; });
    return t;
}

static SGCacheRAMTracker *mediaDataTracker(void) {
    static SGCacheRAMTracker *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [SGCacheRAMTracker new]; });
    return t;
}

static SGCacheRAMTracker *mediaObjectTracker(void) {
    static SGCacheRAMTracker *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [SGCacheRAMTracker new]; });
    return t;
}

static const NSUInteger kMemoryDataLimit = 16 * 1024 * 1024;   // 16 MB raw data cache
static const NSUInteger kMemoryObjectLimit = 32 * 1024 * 1024; // 32 MB decoded object/image cache
static const NSUInteger kMemoryObjectCount = 160;
static const unsigned long long kDiskBudgetBytes = 64ULL * 1024ULL * 1024ULL;   // 64 MB disk cap
static const NSTimeInterval kArtworkMaxAge = 14 * 24 * 60 * 60;

static NSUInteger imageBitmapCost(UIImage *img, NSUInteger fallback) {
    CGImageRef cg = img.CGImage;
    if (cg) {
        size_t bytes = CGImageGetBytesPerRow(cg) * CGImageGetHeight(cg);
        if (bytes > 0) return (NSUInteger)bytes;
    }
    CGFloat w = img.size.width * img.scale;
    CGFloat h = img.size.height * img.scale;
    if (w > 0 && h > 0) return (NSUInteger)(w * h * 4.0);
    return MAX((NSUInteger)1, fallback);
}

static NSMutableDictionary<NSString *, NSMutableArray<void (^)(UIImage *)> *> *inFlightArtwork(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static NSCache<NSString *, NSData *> *dataCache(void) {
    static NSCache<NSString *, NSData *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.totalCostLimit = kMemoryDataLimit;
        cache.countLimit = 256;
        cache.delegate = dataTracker();
    });
    return cache;
}

static NSCache<NSString *, id> *objectCache(void) {
    static NSCache<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = kMemoryObjectCount;
        cache.totalCostLimit = kMemoryObjectLimit;
        cache.delegate = objectTracker();
    });
    return cache;
}

static NSCache<NSString *, NSData *> *mediaDataCache(void);
static NSCache<NSString *, id> *mediaObjectCache(void);

__attribute__((constructor)) static void sg_cacheMemoryWarningInit(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(__unused NSNotification *note) {
        [dataCache() removeAllObjects];
        [dataTracker() reset];
        [objectCache() removeAllObjects];
        [objectTracker() reset];
        [mediaDataCache() removeAllObjects];
        [mediaDataTracker() reset];
        [mediaObjectCache() removeAllObjects];
        [mediaObjectTracker() reset];
    }];
}

static dispatch_queue_t ioQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.prism.cache.io", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return queue;
}

static NSString *cacheRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
        root = [caches stringByAppendingPathComponent:@"com.prism.cache"];
    });
    return root;
}

static NSString *sha256Hex(NSString *input) {
    NSData *utf8 = [input dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(utf8.bytes, (CC_LONG)utf8.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *safeSpace(NSString *space) {
    NSString *s = space.length ? space : @"default";
    return [[s componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:"]] componentsJoinedByString:@"_"];
}

static NSString *memoryKey(NSString *space, NSString *key) {
    return [NSString stringWithFormat:@"%@::%@", safeSpace(space), key];
}

static NSString *diskPath(NSString *space, NSString *key) {
    return [[cacheRoot() stringByAppendingPathComponent:safeSpace(space)] stringByAppendingPathComponent:sha256Hex(key)];
}

static void pruneDiskIfNeeded(void) {
    static NSUInteger writes;
    if (++writes % 32 != 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *rootURL = [NSURL fileURLWithPath:cacheRoot()];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:rootURL
                                  includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey, NSURLContentModificationDateKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles
                                                errorHandler:nil];
    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSURL *url in en) {
        NSNumber *isFile = nil, *size = nil;
        NSDate *mtime = nil;
        [url getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (!isFile.boolValue) continue;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        [url getResourceValue:&mtime forKey:NSURLContentModificationDateKey error:nil];
        unsigned long long bytes = size.unsignedLongLongValue;
        total += bytes;
        [files addObject:@{@"url": url, @"size": @(bytes), @"date": mtime ?: NSDate.distantPast}];
    }
    if (total <= kDiskBudgetBytes) return;
    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"date"] compare:b[@"date"]];
    }];
    unsigned long long target = kDiskBudgetBytes * 3 / 4;
    for (NSDictionary *entry in files) {
        if (total <= target) break;
        [fm removeItemAtURL:entry[@"url"] error:nil];
        total -= [entry[@"size"] unsignedLongLongValue];
    }
}

NSData *SGCacheReadDiskData(NSString *space, NSString *key, NSTimeInterval maxAge) {
    if (!key.length || !SGPowerDiskCacheEnabled()) return nil;
    NSString *path = diskPath(space, key);
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (!attrs) return nil;
    if (maxAge > 0) {
        NSDate *modified = attrs[NSFileModificationDate];
        if (modified && -modified.timeIntervalSinceNow > maxAge) {
            dispatch_async(ioQueue(), ^{ [NSFileManager.defaultManager removeItemAtPath:path error:nil]; });
            return nil;
        }
    }
    return [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
}

void SGCacheWriteDiskData(NSString *space, NSString *key, NSData *data) {
    if (!key.length || !data.length || !SGPowerDiskCacheEnabled()) return;
    NSString *path = diskPath(space, key);
    NSData *copy = [data copy];
    dispatch_async(ioQueue(), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = path.stringByDeletingLastPathComponent;
        if (![fm fileExistsAtPath:dir]) [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [copy writeToFile:path options:NSDataWritingAtomic error:nil];
        pruneDiskIfNeeded();
    });
}

NSData *SGCacheReadData(NSString *space, NSString *key, NSTimeInterval maxAge) {
    if (!key.length) return nil;
    NSString *mkey = memoryKey(space, key);
    NSData *hit = [dataCache() objectForKey:mkey];
    if (hit) return hit;
    NSData *data = SGCacheReadDiskData(space, key, maxAge);
    if (data.length) {
        [dataTracker() recordObject:data cost:data.length];
        [dataCache() setObject:data forKey:mkey cost:data.length];
    }
    return data;
}

void SGCacheWriteData(NSString *space, NSString *key, NSData *data) {
    if (!key.length || !data.length) return;
    NSString *mkey = memoryKey(space, key);
    [dataTracker() recordObject:data cost:data.length];
    [dataCache() setObject:data forKey:mkey cost:data.length];
    SGCacheWriteDiskData(space, key, data);
}

id SGCacheReadObject(NSString *space, NSString *key) {
    if (!key.length) return nil;
    NSString *mkey = memoryKey(space, key);
    return [objectCache() objectForKey:mkey] ?: [mediaObjectCache() objectForKey:mkey];
}

void SGCacheWriteObject(NSString *space, NSString *key, id object, NSUInteger cost) {
    if (!key.length || !object) return;
    [objectTracker() recordObject:object cost:cost];
    [objectCache() setObject:object forKey:memoryKey(space, key) cost:cost];
}

void SGCacheFetchArtwork(NSURL *url, void (^done)(UIImage *image)) {
    SGMediaCacheFetchArtwork(url, done);
}

#pragma mark - Bounded 150 MB LRU Media Cache (Artwork, Provider Assets, Track Metadata)

static const NSUInteger kMediaMemoryDataLimit = 32 * 1024 * 1024;   // 32 MB raw media memory cache
static const NSUInteger kMediaMemoryObjectCount = 120;
static const unsigned long long kMediaDiskBudgetBytes = 150ULL * 1024ULL * 1024ULL; // 150 MB LRU disk cap
static const NSTimeInterval kMediaMetadataMaxAge = 14 * 24 * 60 * 60;

static NSCache<NSString *, NSData *> *mediaDataCache(void) {
    static NSCache<NSString *, NSData *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.totalCostLimit = kMediaMemoryDataLimit;
        cache.countLimit = 180;
        cache.delegate = mediaDataTracker();
    });
    return cache;
}

static NSCache<NSString *, id> *mediaObjectCache(void) {
    static NSCache<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = kMediaMemoryObjectCount;
        cache.totalCostLimit = kMediaMemoryDataLimit;
        cache.delegate = mediaObjectTracker();
    });
    return cache;
}

static NSString *mediaCacheRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
        root = [caches stringByAppendingPathComponent:@"com.prism.media"];
    });
    return root;
}

static NSString *mediaDiskPath(NSString *space, NSString *key) {
    return [[mediaCacheRoot() stringByAppendingPathComponent:safeSpace(space)] stringByAppendingPathComponent:sha256Hex(key)];
}

static void pruneMediaDiskLRU(void) {
    static NSUInteger writes;
    if (++writes % 16 != 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *rootURL = [NSURL fileURLWithPath:mediaCacheRoot()];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:rootURL
                                  includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey, NSURLContentModificationDateKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles
                                                errorHandler:nil];
    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSURL *url in en) {
        NSNumber *isFile = nil, *size = nil;
        NSDate *mtime = nil;
        [url getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (!isFile.boolValue) continue;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        [url getResourceValue:&mtime forKey:NSURLContentModificationDateKey error:nil];
        unsigned long long bytes = size.unsignedLongLongValue;
        total += bytes;
        [files addObject:@{@"url": url, @"size": @(bytes), @"date": mtime ?: NSDate.distantPast}];
    }
    if (total <= kMediaDiskBudgetBytes) return;
    // Evict least-recently-used entries first until down to 75% of budget (112.5 MB).
    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"date"] compare:b[@"date"]];
    }];
    unsigned long long target = kMediaDiskBudgetBytes * 3 / 4;
    for (NSDictionary *entry in files) {
        if (total <= target) break;
        [fm removeItemAtURL:entry[@"url"] error:nil];
        total -= [entry[@"size"] unsignedLongLongValue];
    }
}

NSData *SGMediaCacheReadData(NSString *space, NSString *key, NSTimeInterval maxAge) {
    if (!key.length) return nil;
    NSString *mkey = memoryKey(space, key);
    NSData *hit = [mediaDataCache() objectForKey:mkey];
    if (hit) return hit;
    if (!SGPowerDiskCacheEnabled()) return nil;

    NSString *path = mediaDiskPath(space, key);
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (!attrs) return nil;
    if (maxAge > 0) {
        NSDate *modified = attrs[NSFileModificationDate];
        if (modified && -modified.timeIntervalSinceNow > maxAge) {
            dispatch_async(ioQueue(), ^{ [NSFileManager.defaultManager removeItemAtPath:path error:nil]; });
            return nil;
        }
    }
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (data.length) {
        [mediaDataTracker() recordObject:data cost:data.length];
        [mediaDataCache() setObject:data forKey:mkey cost:data.length];
        // Refresh mtime for LRU ordering.
        dispatch_async(ioQueue(), ^{
            [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: [NSDate date]} ofItemAtPath:path error:nil];
        });
    }
    return data;
}

void SGMediaCacheWriteData(NSString *space, NSString *key, NSData *data) {
    if (!key.length || !data.length) return;
    NSString *mkey = memoryKey(space, key);
    [mediaDataTracker() recordObject:data cost:data.length];
    [mediaDataCache() setObject:data forKey:mkey cost:data.length];
    if (!SGPowerDiskCacheEnabled()) return;

    NSString *path = mediaDiskPath(space, key);
    NSData *copy = [data copy];
    dispatch_async(ioQueue(), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = path.stringByDeletingLastPathComponent;
        if (![fm fileExistsAtPath:dir]) [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [copy writeToFile:path options:NSDataWritingAtomic error:nil];
        pruneMediaDiskLRU();
    });
}

void SGMediaCacheFetchArtwork(NSURL *url, void (^done)(UIImage *image)) {
    if (!done) return;
    if (!url.absoluteString.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
        return;
    }
    NSString *key = url.absoluteString;
    NSString *objKey = memoryKey(@"artwork-img", key);
    UIImage *cachedImg = [mediaObjectCache() objectForKey:objKey];
    if ([cachedImg isKindOfClass:UIImage.class]) {
        dispatch_async(dispatch_get_main_queue(), ^{ done(cachedImg); });
        return;
    }
    NSMutableDictionary *inFlight = inFlightArtwork();
    BOOL shouldStart = NO;
    @synchronized (inFlight) {
        NSMutableArray *waiters = inFlight[key];
        if (waiters) {
            [waiters addObject:[done copy]];
        } else {
            inFlight[key] = [NSMutableArray arrayWithObject:[done copy]];
            shouldStart = YES;
        }
    }
    if (!shouldStart) return;

    void (^finish)(UIImage *) = ^(UIImage *img) {
        NSArray<void (^)(UIImage *)> *callbacks = nil;
        @synchronized (inFlight) {
            callbacks = [inFlight[key] copy];
            [inFlight removeObjectForKey:key];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            for (void (^cb)(UIImage *) in callbacks) cb(img);
        });
    };

    dispatch_async(ioQueue(), ^{
        NSData *cachedData = SGMediaCacheReadData(@"artwork", key, kArtworkMaxAge);
        if (cachedData.length) {
            UIImage *img = [UIImage imageWithData:cachedData];
            if (img) {
                NSUInteger cost = imageBitmapCost(img, cachedData.length);
                [mediaObjectTracker() recordObject:img cost:cost];
                [mediaObjectCache() setObject:img forKey:objKey cost:cost];
            }
            finish(img);
            return;
        }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:10];
        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            UIImage *img = (!error && status >= 200 && status < 300 && data.length) ? [UIImage imageWithData:data] : nil;
            if (img) {
                SGMediaCacheWriteData(@"artwork", key, data);
                NSUInteger cost = imageBitmapCost(img, data.length);
                [mediaObjectTracker() recordObject:img cost:cost];
                [mediaObjectCache() setObject:img forKey:objKey cost:cost];
            }
            finish(img);
        }] resume];
    });
}

void SGMediaCacheSaveMetadata(NSString *trackID, NSDictionary *metadata) {
    if (!trackID.length || ![metadata isKindOfClass:NSDictionary.class] || !metadata.count) return;
    if (![NSJSONSerialization isValidJSONObject:metadata]) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:nil];
    if (json.length) SGMediaCacheWriteData(@"metadata", trackID, json);
}

NSDictionary *SGMediaCacheReadMetadata(NSString *trackID) {
    if (!trackID.length) return nil;
    NSData *data = SGMediaCacheReadData(@"metadata", trackID, kMediaMetadataMaxAge);
    if (!data.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

unsigned long long SGMediaCacheDiskUsageBytes(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *rootURL = [NSURL fileURLWithPath:mediaCacheRoot()];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:rootURL
                                  includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles
                                                errorHandler:nil];
    unsigned long long total = 0;
    for (NSURL *url in en) {
        NSNumber *isFile = nil, *size = nil;
        [url getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (!isFile.boolValue) continue;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        total += size.unsignedLongLongValue;
    }
    return total;
}

NSString *SGMediaCacheFormattedDiskUsage(void) {
    unsigned long long bytes = SGMediaCacheDiskUsageBytes();
    if (bytes == 0) return @"Empty";
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

void SGMediaCacheClearAll(void) {
    [mediaDataCache() removeAllObjects];
    [mediaDataTracker() reset];
    [mediaObjectCache() removeAllObjects];
    [mediaObjectTracker() reset];
    dispatch_sync(ioQueue(), ^{
        [NSFileManager.defaultManager removeItemAtPath:mediaCacheRoot() error:nil];
    });
    SGLog(@"media cache: cleared memory and disk cache");
}

static os_unfair_lock sg_extRAMLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSNumber *> *sg_extRAMBuckets;

void SGCacheReportExternalRAMBytes(NSString *bucket, unsigned long long bytes) {
    if (!bucket.length) return;
    os_unfair_lock_lock(&sg_extRAMLock);
    if (!sg_extRAMBuckets) sg_extRAMBuckets = [NSMutableDictionary dictionary];
    if (bytes == 0) [sg_extRAMBuckets removeObjectForKey:bucket];
    else sg_extRAMBuckets[bucket] = @(bytes);
    os_unfair_lock_unlock(&sg_extRAMLock);
}

unsigned long long SGCacheExternalRAMUsageBytes(void) {
    unsigned long long total = 0;
    os_unfair_lock_lock(&sg_extRAMLock);
    for (NSNumber *n in sg_extRAMBuckets.allValues) {
        total += n.unsignedLongLongValue;
    }
    os_unfair_lock_unlock(&sg_extRAMLock);
    return total;
}

unsigned long long SGCacheRAMUsageBytes(void) {
    return [dataTracker() bytes] + [objectTracker() bytes] + SGCacheExternalRAMUsageBytes();
}

unsigned long long SGMediaCacheRAMUsageBytes(void) {
    return [mediaDataTracker() bytes] + [mediaObjectTracker() bytes];
}

NSString *SGCacheFormattedRAMUsage(void) {
    unsigned long long bytes = SGCacheRAMUsageBytes() + SGMediaCacheRAMUsageBytes();
    if (bytes == 0) return @"0 KB";
    if (bytes < 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%llu KB", MAX(1ULL, bytes / 1024ULL)];
    }
    return [NSString stringWithFormat:@"%.2f MB", (double)bytes / (1024.0 * 1024.0)];
}

unsigned long long SGCacheDiskUsageBytes(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *rootURL = [NSURL fileURLWithPath:cacheRoot()];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:rootURL
                                  includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles
                                                errorHandler:nil];
    unsigned long long total = 0;
    for (NSURL *url in en) {
        NSNumber *isFile = nil, *size = nil;
        [url getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (!isFile.boolValue) continue;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        total += size.unsignedLongLongValue;
    }
    return total;
}

NSString *SGCacheFormattedDiskUsage(void) {
    unsigned long long bytes = SGCacheDiskUsageBytes();
    if (bytes == 0) return @"Empty";
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

NSNotificationName const SGCacheWillClearNotification = @"spotifyglass.cache.willClear";
NSNotificationName const SGCacheDidClearNotification = @"spotifyglass.cache.didClear";

void SGCacheClearAll(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:SGCacheWillClearNotification object:nil];
    [dataCache() removeAllObjects];
    [dataTracker() reset];
    [objectCache() removeAllObjects];
    [objectTracker() reset];
    dispatch_sync(ioQueue(), ^{
        [NSFileManager.defaultManager removeItemAtPath:cacheRoot() error:nil];
    });
    [NSNotificationCenter.defaultCenter postNotificationName:SGCacheDidClearNotification object:nil];
    SGLog(@"cache: cleared memory and disk cache");
}
