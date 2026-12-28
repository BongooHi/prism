#import <CoreFoundation/CoreFoundation.h>
#import <os/lock.h>
#import "SGPrefs.h"

// Thread-safe in-memory read-through cache for NSUserDefaults so hot layout/scroll/render hooks
// never hit CFPreferences locking/IPC hundreds of times per second. Invalidated on every SGSet*
// write and on NSUserDefaultsDidChangeNotification.
static os_unfair_lock sg_prefsLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, id> *sg_prefsCache;
static BOOL sg_prefsObserving;

static void ensurePrefsCacheLocked(void) {
    if (!sg_prefsCache) sg_prefsCache = [NSMutableDictionary dictionaryWithCapacity:64];
    if (!sg_prefsObserving) {
        sg_prefsObserving = YES;
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(__unused NSNotification *note) {
            os_unfair_lock_lock(&sg_prefsLock);
            [sg_prefsCache removeAllObjects];
            os_unfair_lock_unlock(&sg_prefsLock);
        }];
    }
}

static id cachedObjectForKey(NSString *key) {
    if (!key.length) return nil;
    os_unfair_lock_lock(&sg_prefsLock);
    ensurePrefsCacheLocked();
    id hit = sg_prefsCache[key];
    os_unfair_lock_unlock(&sg_prefsLock);
    if (hit) return (hit == NSNull.null) ? nil : hit;

    id val = [NSUserDefaults.standardUserDefaults objectForKey:key];
    os_unfair_lock_lock(&sg_prefsLock);
    ensurePrefsCacheLocked();
    sg_prefsCache[key] = val ?: NSNull.null;
    os_unfair_lock_unlock(&sg_prefsLock);
    return val;
}

static void cacheStoreObject(NSString *key, id value) {
    if (!key.length) return;
    os_unfair_lock_lock(&sg_prefsLock);
    ensurePrefsCacheLocked();
    sg_prefsCache[key] = value ?: NSNull.null;
    os_unfair_lock_unlock(&sg_prefsLock);
}

BOOL SGFlag(NSString *key, BOOL fallback) {
    id value = cachedObjectForKey(key);
    if (value) return [value boolValue];
    if (!fallback) return NO;
    id stock = cachedObjectForKey(SGKeyStock);
    return !(stock && [stock boolValue]);
}

BOOL SGEnabled(NSString *key) {
    return SGFlag(key, YES);
}

BOOL SGHidden(NSString *key) {
    return SGFlag(key, NO);
}

void SGSetEnabled(NSString *key, BOOL on) {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:key];
    cacheStoreObject(key, @(on));
}

NSInteger SGInt(NSString *key, NSInteger fallback) {
    id value = cachedObjectForKey(key);
    return value ? [value integerValue] : fallback;
}

void SGSetInt(NSString *key, NSInteger value) {
    [NSUserDefaults.standardUserDefaults setInteger:value forKey:key];
    cacheStoreObject(key, @(value));
}

double SGDouble(NSString *key, double fallback) {
    id value = cachedObjectForKey(key);
    return [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
}

void SGSetDouble(NSString *key, double value) {
    [NSUserDefaults.standardUserDefaults setDouble:value forKey:key];
    cacheStoreObject(key, @(value));
}

NSString *const SGFlagOverridePrefix = @"spotifyglass.flag.";

id SGFlagOverride(NSString *key) {
    return cachedObjectForKey([SGFlagOverridePrefix stringByAppendingString:key]);
}

void SGSetFlagOverride(NSString *key, id value) {
    key = [SGFlagOverridePrefix stringByAppendingString:key];
    if (value) [NSUserDefaults.standardUserDefaults setObject:value forKey:key];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    cacheStoreObject(key, value);
}

void SGMigrateKey(NSString *from, NSString *to) {
    NSUserDefaults *store = NSUserDefaults.standardUserDefaults;
    id value = [store objectForKey:from];
    if (!value || [store objectForKey:to]) return;
    [store setObject:value forKey:to];
    [store removeObjectForKey:from];
    cacheStoreObject(to, value);
    cacheStoreObject(from, nil);
}

void SGRestartSpotify(void) {
    [NSUserDefaults.standardUserDefaults synchronize];
    CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ exit(0); });
}
