#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <math.h>
#import "Core/SGCore.h"
#import "SGCanvasCoverMatcher.h"

enum {
    kGridSide = 16,
    kGridPixels = 16 * 16,
};
static const NSTimeInterval kMatchCacheTTL = 14.0 * 24.0 * 3600.0;

// Sensible dual-gated thresholds: require both structural correlation AND spatial color agreement
// so unrelated music-video clips with similar color grading never falsely animate small thumbnails.
static const double kMinCombinedScore = 0.66;
static const double kMinColorScore    = 0.55;
static const double kMinStructScore   = 0.42;

static BOOL downsampleCenterSquareRGBA(CGImageRef cg, uint8_t outRGBA[kGridPixels * 4]) {
    if (!cg) return NO;
    size_t iw = CGImageGetWidth(cg);
    size_t ih = CGImageGetHeight(cg);
    if (iw < 2 || ih < 2) return NO;

    size_t side = MIN(iw, ih);
    CGRect crop = CGRectMake(floor((double)(iw - side) / 2.0), floor((double)(ih - side) / 2.0), (CGFloat)side, (CGFloat)side);
    CGImageRef cropped = CGImageCreateWithImageInRect(cg, crop);
    CGImageRef src = cropped ?: cg;

    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(outRGBA, kGridSide, kGridSide, 8, kGridSide * 4,
                                             srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(srgb);
    if (!ctx) {
        if (cropped) CGImageRelease(cropped);
        return NO;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, kGridSide, kGridSide), src);
    CGContextRelease(ctx);
    if (cropped) CGImageRelease(cropped);
    return YES;
}

static void buildColorHistogram(const uint8_t rgba[kGridPixels * 4], double hist[16]) {
    memset(hist, 0, sizeof(double) * 16);
    for (NSUInteger i = 0; i < kGridPixels; i++) {
        double r = rgba[i * 4 + 0] / 255.0;
        double g = rgba[i * 4 + 1] / 255.0;
        double b = rgba[i * 4 + 2] / 255.0;
        double hi = fmax(r, fmax(g, b));
        double lo = fmin(r, fmin(g, b));
        double d = hi - lo;
        int bin = 0;
        if (d < 0.08) {
            // 4 grayscale luminance bins (0..3)
            double luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            bin = MIN(3, (int)(luma * 3.99));
        } else {
            // 12 hue bins (4..15)
            double h = 0.0;
            if (hi == r) h = (g - b) / d + (g < b ? 6.0 : 0.0);
            else if (hi == g) h = (b - r) / d + 2.0;
            else h = (r - g) / d + 4.0;
            h /= 6.0;
            bin = 4 + MIN(11, MAX(0, (int)(h * 11.99)));
        }
        hist[bin] += 1.0;
    }
}

typedef struct {
    double combined;
    double colorSim;
    double structSim;
} SGSimilarityMetrics;

static SGSimilarityMetrics compareDownsampledFrames(const uint8_t a[kGridPixels * 4], const uint8_t b[kGridPixels * 4]) {
    double l1Sum = 0.0;
    double lumaA[kGridPixels], lumaB[kGridPixels];
    double meanA = 0.0, meanB = 0.0;

    for (NSUInteger i = 0; i < kGridPixels; i++) {
        double ra = a[i * 4 + 0] / 255.0, ga = a[i * 4 + 1] / 255.0, ba = a[i * 4 + 2] / 255.0;
        double rb = b[i * 4 + 0] / 255.0, gb = b[i * 4 + 1] / 255.0, bb = b[i * 4 + 2] / 255.0;
        l1Sum += (fabs(ra - rb) + fabs(ga - gb) + fabs(ba - bb)) / 3.0;

        double la = 0.2126 * ra + 0.7152 * ga + 0.0722 * ba;
        double lb = 0.2126 * rb + 0.7152 * gb + 0.0722 * bb;
        lumaA[i] = la;
        lumaB[i] = lb;
        meanA += la;
        meanB += lb;
    }
    double colorSim = fmax(0.0, fmin(1.0, 1.0 - (l1Sum / (double)kGridPixels)));

    meanA /= (double)kGridPixels;
    meanB /= (double)kGridPixels;
    double num = 0.0, denA = 0.0, denB = 0.0;
    for (NSUInteger i = 0; i < kGridPixels; i++) {
        double da = lumaA[i] - meanA;
        double db = lumaB[i] - meanB;
        num += da * db;
        denA += da * da;
        denB += db * db;
    }
    double structSim = 0.0;
    if (denA > 1e-5 && denB > 1e-5) {
        double ncc = num / sqrt(denA * denB);
        structSim = fmax(0.0, fmin(1.0, (ncc + 1.0) * 0.5));
    } else if (denA <= 1e-5 && denB <= 1e-5) {
        // Both frames are flat solid colors: rely on spatial color match.
        structSim = colorSim;
    }

    double histA[16], histB[16];
    buildColorHistogram(a, histA);
    buildColorHistogram(b, histB);
    double hDot = 0.0, hNormA = 0.0, hNormB = 0.0;
    for (int i = 0; i < 16; i++) {
        hDot += histA[i] * histB[i];
        hNormA += histA[i] * histA[i];
        hNormB += histB[i] * histB[i];
    }
    double histSim = (hNormA > 1e-6 && hNormB > 1e-6) ? (hDot / sqrt(hNormA * hNormB)) : 0.0;

    SGSimilarityMetrics m;
    m.colorSim = colorSim;
    m.structSim = structSim;
    m.combined = 0.35 * colorSim + 0.20 * histSim + 0.45 * structSim;
    return m;
}

@implementation SGCanvasCoverMatcher {
    dispatch_queue_t _queue;
    NSCache<NSString *, NSDictionary *> *_memCache;
    AVAssetImageGenerator *_activeGen;
    NSUInteger _generation;
}

+ (instancetype)shared {
    static SGCanvasCoverMatcher *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SGCanvasCoverMatcher new]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _queue = dispatch_queue_create("com.prism.canvas.matcher",
                                   dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    _memCache = [NSCache new];
    _memCache.countLimit = 128;
    __weak typeof(self) weakSelf = self;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
        [weakSelf cancelPending];
    }];
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s) {
            [s->_memCache removeAllObjects];
            [s cancelPending];
        }
    }];
    return self;
}

- (void)cancelPending {
    dispatch_async(_queue, ^{
        self->_generation++;
        [self->_activeGen cancelAllCGImageGeneration];
        self->_activeGen = nil;
    });
}

- (void)evaluateAsset:(SGCanvasAsset *)asset
          staticCover:(UIImage *)cover
           completion:(void (^)(BOOL matched, NSInteger scorePercent))completion {
    if (!completion) return;
    if (!asset) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, 0); });
        return;
    }
    // Apple Music 1:1 animated artwork matches the original album cover by design.
    if (asset.sourceKind == SGCanvasSourceAppleMusic) {
        asset.coverMatched = YES;
        asset.coverMatchEvaluated = YES;
        asset.coverMatchPercent = 100;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, 100); });
        return;
    }

    NSURL *videoURL = asset.tallURL ?: asset.squareURL;
    CGImageRef coverCG = cover.CGImage;
    if (!videoURL || !coverCG) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, -1); });
        return;
    }

    NSString *cacheKey = [NSString stringWithFormat:@"%@::%@", asset.trackID ?: @"", asset.identifier ?: videoURL.absoluteString];
    CGImageRetain(coverCG);

    dispatch_async(_queue, ^{
        NSUInteger gen = ++self->_generation;
        [self->_activeGen cancelAllCGImageGeneration];
        self->_activeGen = nil;

        // 1. Check bounded memory + disk cache first.
        NSDictionary *cached = [self->_memCache objectForKey:cacheKey];
        if (!cached) {
            NSData *raw = SGMediaCacheReadData(@"canvas-match-v1", cacheKey, kMatchCacheTTL);
            if (raw.length) {
                id obj = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
                if ([obj isKindOfClass:NSDictionary.class]) {
                    cached = obj;
                    [self->_memCache setObject:cached forKey:cacheKey];
                }
            }
        }
        if (cached) {
            CGImageRelease(coverCG);
            BOOL m = [cached[@"matched"] boolValue];
            NSInteger pct = [cached[@"pct"] integerValue];
            dispatch_async(dispatch_get_main_queue(), ^{
                asset.coverMatched = m;
                asset.coverMatchEvaluated = YES;
                asset.coverMatchPercent = pct;
                completion(m, pct);
            });
            return;
        }

        uint8_t coverPx[kGridPixels * 4];
        BOOL okCover = downsampleCenterSquareRGBA(coverCG, coverPx);
        CGImageRelease(coverCG);
        if (!okCover) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, 0); });
            return;
        }

        AVURLAsset *avAsset = [AVURLAsset URLAssetWithURL:videoURL options:@{
            AVURLAssetPreferPreciseDurationAndTimingKey: @NO,
        }];
        AVAssetImageGenerator *imgGen = [AVAssetImageGenerator assetImageGeneratorWithAsset:avAsset];
        imgGen.appliesPreferredTrackTransform = YES;
        imgGen.maximumSize = CGSizeMake(64.0, 64.0);
        // Snap strictly to the nearest keyframe (single I-frame decode instead of full 60-frame GOP).
        imgGen.requestedTimeToleranceBefore = kCMTimePositiveInfinity;
        imgGen.requestedTimeToleranceAfter = kCMTimePositiveInfinity;
        self->_activeGen = imgGen;

        // Decode 1 keyframe at 0.0s first; only probe 1.5s if frame 0 is near-black (fade-in).
        NSArray<NSValue *> *times = @[
            [NSValue valueWithCMTime:kCMTimeZero],
            [NSValue valueWithCMTime:CMTimeMakeWithSeconds(1.5, 600)],
        ];

        double bestCombined = 0.0;
        BOOL matched = NO;

        for (NSUInteger ti = 0; ti < times.count; ti++) {
            NSValue *tVal = times[ti];
            if (gen != self->_generation || SGAppIsBackgrounded()) {
                [imgGen cancelAllCGImageGeneration];
                self->_activeGen = nil;
                return;
            }
            NSError *err = nil;
            CGImageRef frameCG = [imgGen copyCGImageAtTime:tVal.CMTimeValue actualTime:NULL error:&err];
            if (!frameCG) continue;
            uint8_t framePx[kGridPixels * 4];
            BOOL sampled = downsampleCenterSquareRGBA(frameCG, framePx);
            CGImageRelease(frameCG);
            if (!sampled) continue;

            double avgLuma = 0.0;
            for (NSUInteger pi = 0; pi < kGridPixels; pi++) {
                avgLuma += (0.2126 * framePx[pi * 4 + 0] + 0.7152 * framePx[pi * 4 + 1] + 0.0722 * framePx[pi * 4 + 2]) / 255.0;
            }
            avgLuma /= (double)kGridPixels;

            SGSimilarityMetrics m = compareDownsampledFrames(coverPx, framePx);
            if (m.combined > bestCombined) bestCombined = m.combined;
            if (m.combined >= kMinCombinedScore && m.colorSim >= kMinColorScore && m.structSim >= kMinStructScore) {
                matched = YES;
                break;
            }
            // If frame 0 has real image content (not a black fade-in), don't waste a second decode.
            if (ti == 0 && avgLuma >= 0.07) break;
        }

        self->_activeGen = nil;
        if (gen != self->_generation) return;

        NSInteger pct = (NSInteger)llround(fmax(0.0, fmin(100.0, bestCombined * 100.0)));
        NSDictionary *record = @{@"matched": @(matched), @"pct": @(pct)};
        [self->_memCache setObject:record forKey:cacheKey];
        NSData *json = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
        if (json.length) SGMediaCacheWriteData(@"canvas-match-v1", cacheKey, json);

        SGLog(@"canvas matcher: %@ score=%ld%% matched=%d", asset.identifier, (long)pct, matched);
        dispatch_async(dispatch_get_main_queue(), ^{
            asset.coverMatched = matched;
            asset.coverMatchEvaluated = YES;
            asset.coverMatchPercent = pct;
            completion(matched, pct);
        });
    });
}

@end
