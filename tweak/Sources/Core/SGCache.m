#import <CommonCrypto/CommonDigest.h>
#import "SGCache.h"
#import "SGPower.h"
#import "SGLog.h"

static const NSUInteger kMemoryDataLimit = 16 * 1024 * 1024;   // 16 MB raw data cache
static const NSUInteger kMemoryObjectCount = 160;
static const unsigned long long kDiskBudgetBytes = 64ULL * 1024ULL * 1024ULL;   // 64 MB disk cap
static const NSTimeInterval kArtworkMaxAge = 14 * 24 * 60 * 60;

static NSCache<NSString *, NSData *> *dataCache(void) {
    static NSCache<NSString *, NSData *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.totalCostLimit = kMemoryDataLimit;
        cache.countLimit = 256;
    });
    return cache;
}

static NSCache<NSString *, id> *objectCache(void) {
    static NSCache<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = kMemoryObjectCount;
    });
    return cache;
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

NSData *SGCacheReadData(NSString *space, NSString *key, NSTimeInterval maxAge) {
    if (!key.length) return nil;
    NSString *mkey = memoryKey(space, key);
    NSData *hit = [dataCache() objectForKey:mkey];
    if (hit) return hit;
    if (!SGPowerDiskCacheEnabled()) return nil;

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
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (data.length) [dataCache() setObject:data forKey:mkey cost:data.length];
    return data;
}

void SGCacheWriteData(NSString *space, NSString *key, NSData *data) {
    if (!key.length || !data.length) return;
    NSString *mkey = memoryKey(space, key);
    [dataCache() setObject:data forKey:mkey cost:data.length];
    if (!SGPowerDiskCacheEnabled()) return;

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

id SGCacheReadObject(NSString *space, NSString *key) {
    if (!key.length) return nil;
    return [objectCache() objectForKey:memoryKey(space, key)];
}

void SGCacheWriteObject(NSString *space, NSString *key, id object, NSUInteger cost) {
    if (!key.length || !object) return;
    [objectCache() setObject:object forKey:memoryKey(space, key) cost:cost];
}

void SGCacheFetchArtwork(NSURL *url, void (^done)(UIImage *image)) {
    if (!done) return;
    if (!url.absoluteString.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
        return;
    }
    NSString *key = url.absoluteString;
    UIImage *cachedImg = SGCacheReadObject(@"artwork-img", key);
    if ([cachedImg isKindOfClass:UIImage.class]) {
        dispatch_async(dispatch_get_main_queue(), ^{ done(cachedImg); });
        return;
    }
    NSData *cachedData = SGCacheReadData(@"artwork", key, kArtworkMaxAge);
    if (cachedData.length) {
        dispatch_async(ioQueue(), ^{
            UIImage *img = [UIImage imageWithData:cachedData];
            if (img) SGCacheWriteObject(@"artwork-img", key, img, cachedData.length);
            dispatch_async(dispatch_get_main_queue(), ^{ done(img); });
        });
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:10];
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        UIImage *img = (!error && status >= 200 && status < 300 && data.length) ? [UIImage imageWithData:data] : nil;
        if (img) {
            SGCacheWriteData(@"artwork", key, data);
            SGCacheWriteObject(@"artwork-img", key, img, data.length);
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(img); });
    }] resume];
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
    [objectCache() removeAllObjects];
    dispatch_sync(ioQueue(), ^{
        [NSFileManager.defaultManager removeItemAtPath:cacheRoot() error:nil];
    });
    [NSNotificationCenter.defaultCenter postNotificationName:SGCacheDidClearNotification object:nil];
    SGLog(@"cache: cleared memory and disk cache");
}
