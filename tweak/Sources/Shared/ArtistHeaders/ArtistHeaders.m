#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "ArtistHeaders.h"

@implementation SGArtistHeaderProvider
@end

static SGArtistHeaderProvider *makeProvider(NSString *key, NSString *name, NSString *detail) {
    SGArtistHeaderProvider *p = [SGArtistHeaderProvider new];
    p.key = key;
    p.name = name;
    p.detail = detail;
    return p;
}

NSArray<SGArtistHeaderProvider *> *SGArtistHeaderAllProviders(void) {
    static NSArray<SGArtistHeaderProvider *> *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        all = @[
            makeProvider(@"theaudiodb", @"TheAudioDB", @"Transparent artist wordmark logos & HD fanart banners"),
            makeProvider(@"apple_music", @"Apple Music", @"High-resolution catalog artwork & artist imagery"),
            makeProvider(@"wikimedia", @"Wikimedia Commons", @"Open-license editorial artist portraits & wordmarks"),
            makeProvider(@"community", @"Community GitHub JSON", @"Curated community artist header & logo overrides"),
        ];
    });
    return all;
}

SGArtistHeaderProvider *SGArtistHeaderProviderFor(NSString *key) {
    for (SGArtistHeaderProvider *p in SGArtistHeaderAllProviders()) {
        if ([p.key isEqualToString:key]) return p;
    }
    return nil;
}

NSArray<NSString *> *SGArtistHeaderOrder(void) {
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:SGKeyArtistHeaderSources];
    if ([stored isKindOfClass:NSArray.class]) {
        NSMutableArray<NSString *> *valid = [NSMutableArray array];
        for (id k in (NSArray *)stored) {
            if ([k isKindOfClass:NSString.class] && SGArtistHeaderProviderFor(k) && ![valid containsObject:k]) {
                [valid addObject:k];
            }
        }
        return valid;
    }
    return @[@"theaudiodb", @"apple_music", @"wikimedia", @"community"];
}

void SGArtistHeaderSetOrder(NSArray<NSString *> *keys) {
    [NSUserDefaults.standardUserDefaults setObject:keys ?: @[] forKey:SGKeyArtistHeaderSources];
}

#pragma mark - Local Manual Overrides (Documents/Prism/ArtistHeaders/)

NSString *SGArtistHeadersDirectory(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [[docs stringByAppendingPathComponent:@"Prism"] stringByAppendingPathComponent:@"ArtistHeaders"];
}

static NSString *sanitizedArtistKey(NSString *artistName) {
    if (!artistName.length) return nil;
    NSString *lower = [artistName.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableString *out = [NSMutableString stringWithCapacity:lower.length];
    NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([allowed characterIsMember:c]) [out appendFormat:@"%C", c];
        else if (c == ' ' || c == '-' || c == '_') [out appendString:@"_"];
    }
    if (!out.length) return [NSString stringWithFormat:@"artist_%lu", (unsigned long)lower.hash];
    if (out.length > 64) return [out substringToIndex:64];
    return out;
}

static NSString *overridePathFor(NSString *artistName) {
    NSString *key = sanitizedArtistKey(artistName);
    if (!key.length) return nil;
    return [SGArtistHeadersDirectory() stringByAppendingPathComponent:[key stringByAppendingString:@".png"]];
}

UIImage *SGCustomArtistHeaderFor(NSString *artistName) {
    NSString *path = overridePathFor(artistName);
    if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path]) return nil;
    return [UIImage imageWithContentsOfFile:path];
}

BOOL SGHasCustomArtistHeaderFor(NSString *artistName) {
    NSString *path = overridePathFor(artistName);
    return path && [NSFileManager.defaultManager fileExistsAtPath:path];
}

BOOL SGSaveCustomArtistHeader(UIImage *image, NSString *artistName) {
    if (!image || !artistName.length) return NO;
    NSString *dir = SGArtistHeadersDirectory();
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = overridePathFor(artistName);
    if (!path) return NO;

    // Normalize size to at most 1600px on longest edge so backups remain compact and fast.
    CGSize sz = image.size;
    CGFloat maxDim = MAX(sz.width, sz.height);
    UIImage *normalized = image;
    if (maxDim > 1600.0) {
        CGFloat scale = 1600.0 / maxDim;
        CGSize target = CGSizeMake(round(sz.width * scale), round(sz.height * scale));
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = 1.0;
        normalized = [[[UIGraphicsImageRenderer alloc] initWithSize:target format:fmt] imageWithActions:^(__unused UIGraphicsImageRendererContext *rc) {
            [image drawInRect:(CGRect){CGPointZero, target}];
        }];
    }
    NSData *png = UIImagePNGRepresentation(normalized);
    if (!png.length) return NO;
    BOOL ok = [png writeToFile:path atomically:YES];
    if (ok) {
        NSString *key = sanitizedArtistKey(artistName);
        if (key.length) {
            SGCacheWriteObject(@"artist.headers", key, normalized, (NSUInteger)png.length);
            SGCacheWriteData(@"artist.headers", key, png);
        }
    }
    return ok;
}

void SGRemoveCustomArtistHeaderFor(NSString *artistName) {
    NSString *path = overridePathFor(artistName);
    if (path) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
}

NSUInteger SGCustomArtistHeaderCount(void) {
    NSArray<NSString *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:SGArtistHeadersDirectory() error:nil];
    NSUInteger count = 0;
    for (NSString *f in files) {
        if (![f hasPrefix:@"."]) count++;
    }
    return count;
}

#pragma mark - External Source Chain (SGCache-backed)

static NSURLSession *headerSession(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = 8;
        cfg.timeoutIntervalForResource = 12;
        cfg.HTTPAdditionalHeaders = @{@"User-Agent": @"Prism/1.0 (https://github.com/BongooHi/prism)"};
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    return session;
}

static void fetchImageFromURL(NSURL *url, void (^done)(UIImage *img)) {
    if (!url || SGAppIsBackgrounded()) { done(nil); return; }
    [[headerSession() dataTaskWithURL:url completionHandler:^(NSData *data, __unused NSURLResponse *resp, NSError *err) {
        UIImage *img = (!err && data.length) ? [UIImage imageWithData:data] : nil;
        done(img);
    }] resume];
}

static void queryTheAudioDB(NSString *artist, BOOL wantLogo, void (^done)(UIImage *img)) {
    NSString *q = [artist stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.theaudiodb.com/api/v1/json/2/search.php?s=%@", q ?: @""]];
    [[headerSession() dataTaskWithURL:url completionHandler:^(NSData *data, __unused NSURLResponse *resp, NSError *err) {
        if (err || !data.length) { done(nil); return; }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *artists = [json isKindOfClass:NSDictionary.class] ? json[@"artists"] : nil;
        NSDictionary *first = ([artists isKindOfClass:NSArray.class] && [artists.firstObject isKindOfClass:NSDictionary.class]) ? artists.firstObject : nil;
        if (!first) { done(nil); return; }
        NSString *imgURL = nil;
        if (wantLogo) {
            id raw = first[@"strArtistLogo"];
            if ([raw isKindOfClass:NSString.class] && ((NSString *)raw).length) imgURL = raw;
        } else {
            for (NSString *field in @[@"strArtistFanart", @"strArtistFanart2", @"strArtistWideThumb", @"strArtistBanner"]) {
                id raw = first[field];
                if ([raw isKindOfClass:NSString.class] && ((NSString *)raw).length) { imgURL = raw; break; }
            }
        }
        if (imgURL.length) fetchImageFromURL([NSURL URLWithString:imgURL], done);
        else done(nil);
    }] resume];
}

static void queryWikimediaLogo(NSString *artist, void (^done)(UIImage *img)) {
    NSString *query = [NSString stringWithFormat:@"%@ logo", artist];
    NSString *q = [query stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://commons.wikimedia.org/w/api.php?action=query&generator=search&gsrsearch=%@&gsrnamespace=6&gsrlimit=3&prop=imageinfo&iiprop=url&iiurlwidth=900&format=json", q ?: @""]];
    [[headerSession() dataTaskWithURL:url completionHandler:^(NSData *data, __unused NSURLResponse *resp, NSError *err) {
        if (err || !data.length) { done(nil); return; }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSDictionary *pages = [json isKindOfClass:NSDictionary.class] ? json[@"query"][@"pages"] : nil;
        if (![pages isKindOfClass:NSDictionary.class]) { done(nil); return; }
        for (NSDictionary *page in pages.allValues) {
            NSArray *infos = [page isKindOfClass:NSDictionary.class] ? page[@"imageinfo"] : nil;
            NSDictionary *info = [infos.firstObject isKindOfClass:NSDictionary.class] ? infos.firstObject : nil;
            NSString *thumb = info[@"thumburl"] ?: info[@"url"];
            if ([thumb isKindOfClass:NSString.class] && ([thumb.lowercaseString containsString:@".png"] || [thumb.lowercaseString containsString:@".svg"])) {
                fetchImageFromURL([NSURL URLWithString:thumb], done);
                return;
            }
        }
        done(nil);
    }] resume];
}

static void queryCommunityJSON(NSString *artist, void (^done)(UIImage *img)) {
    NSString *cacheKey = @"community.index";
    NSData *cached = SGCacheReadData(@"artist.headers", cacheKey, 6 * 3600);
    void (^lookupInData)(NSData *) = ^(NSData *data) {
        NSDictionary *map = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![map isKindOfClass:NSDictionary.class]) { done(nil); return; }
        NSString *urlStr = map[artist.lowercaseString] ?: map[sanitizedArtistKey(artist) ?: @""];
        if ([urlStr isKindOfClass:NSString.class] && urlStr.length) {
            fetchImageFromURL([NSURL URLWithString:urlStr], done);
        } else {
            done(nil);
        }
    };
    if (cached) { lookupInData(cached); return; }
    NSURL *url = [NSURL URLWithString:@"https://raw.githubusercontent.com/BongooHi/prism/main/community/artist-headers.json"];
    [[headerSession() dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (err || code != 200 || !data.length) { done(nil); return; }
        SGCacheWriteData(@"artist.headers", cacheKey, data);
        lookupInData(data);
    }] resume];
}

static void tryLogoProvidersAtIndex(NSString *artist, NSArray<NSString *> *order, NSUInteger idx, NSString *cacheKey,
                                    void (^completion)(UIImage *logo, NSString *sourceName)) {
    if (idx >= order.count || SGAppIsBackgrounded()) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil); });
        return;
    }
    NSString *key = order[idx];
    void (^next)(UIImage *) = ^(UIImage *img) {
        if (img) {
            NSData *png = UIImagePNGRepresentation(img);
            SGCacheWriteObject(@"artist.logos", cacheKey, img, (NSUInteger)png.length);
            if (png.length) SGCacheWriteData(@"artist.logos", cacheKey, png);
            NSString *name = SGArtistHeaderProviderFor(key).name ?: key;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(img, name); });
        } else {
            tryLogoProvidersAtIndex(artist, order, idx + 1, cacheKey, completion);
        }
    };
    if ([key isEqualToString:@"theaudiodb"]) queryTheAudioDB(artist, YES, next);
    else if ([key isEqualToString:@"wikimedia"]) queryWikimediaLogo(artist, next);
    else if ([key isEqualToString:@"community"]) queryCommunityJSON(artist, next);
    else next(nil);
}

void SGResolveArtistHeaderFor(NSString *artistName, void (^completion)(UIImage *image, NSString *sourceName)) {
    if (!artistName.length || !completion) return;
    UIImage *custom = SGCustomArtistHeaderFor(artistName);
    if (custom) {
        completion(custom, @"Custom Override");
        return;
    }
    completion(nil, nil);
}

void SGResolveArtistLogoFor(NSString *artistName, void (^completion)(UIImage *logo, NSString *sourceName)) {
    if (!artistName.length || !completion) return;
    if (!SGFlag(SGKeyArtistHeaderExternal, YES)) {
        completion(nil, nil);
        return;
    }
    NSString *cacheKey = sanitizedArtistKey(artistName) ?: artistName;
    UIImage *memCached = SGCacheReadObject(@"artist.logos", cacheKey);
    if ([memCached isKindOfClass:UIImage.class]) {
        completion(memCached, @"Cached");
        return;
    }
    NSData *diskCached = SGCacheReadData(@"artist.logos", cacheKey, 14 * 86400);
    if (diskCached.length) {
        UIImage *img = [UIImage imageWithData:diskCached];
        if (img) {
            SGCacheWriteObject(@"artist.logos", cacheKey, img, (NSUInteger)diskCached.length);
            completion(img, @"Disk Cache");
            return;
        }
    }
    if (SGAppIsBackgrounded()) {
        completion(nil, nil);
        return;
    }
    tryLogoProvidersAtIndex(artistName, SGArtistHeaderOrder(), 0, cacheKey, completion);
}

#pragma mark - Interactive Custom Artist Header Picker

@interface SGArtistHeaderPickerBridge : NSObject <UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString *artistName;
@property (nonatomic, copy) void (^onUpdated)(UIImage *image);
@end

static SGArtistHeaderPickerBridge *sg_activeHeaderPicker;

@implementation SGArtistHeaderPickerBridge

- (void)finishWithImage:(UIImage *)image {
    if (image && SGSaveCustomArtistHeader(image, self.artistName)) {
        if (self.onUpdated) self.onUpdated(image);
    }
    sg_activeHeaderPicker = nil;
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *img = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:^{
        [self finishWithImage:img];
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:^{
        sg_activeHeaderPicker = nil;
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) { sg_activeHeaderPicker = nil; return; }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    UIImage *img = data.length ? [UIImage imageWithData:data] : nil;
    [self finishWithImage:img];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    sg_activeHeaderPicker = nil;
}

@end

void SGPresentCustomArtistHeaderPicker(NSString *artistName, void (^onUpdated)(UIImage *image)) {
    if (!artistName.length) return;
    UIViewController *top = SGTopController();
    if (!top) return;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:artistName
                                                                   message:@"Customize artist header banner (saved to Documents/Prism/ArtistHeaders/)"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Choose from Photos" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        SGArtistHeaderPickerBridge *bridge = [SGArtistHeaderPickerBridge new];
        bridge.artistName = artistName;
        bridge.onUpdated = onUpdated;
        sg_activeHeaderPicker = bridge;
        UIImagePickerController *picker = [UIImagePickerController new];
        picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
        picker.delegate = bridge;
        [SGTopController() presentViewController:picker animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Choose from Files" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        SGArtistHeaderPickerBridge *bridge = [SGArtistHeaderPickerBridge new];
        bridge.artistName = artistName;
        bridge.onUpdated = onUpdated;
        sg_activeHeaderPicker = bridge;
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeImage]];
        picker.delegate = bridge;
        [SGTopController() presentViewController:picker animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Enter Image URL" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        UIAlertController *prompt = [UIAlertController alertControllerWithTitle:@"Custom Header URL"
                                                                        message:@"Paste a direct link to a PNG or JPEG banner image."
                                                                 preferredStyle:UIAlertControllerStyleAlert];
        [prompt addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"https://example.com/banner.jpg";
            tf.keyboardType = UIKeyboardTypeURL;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        }];
        [prompt addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [prompt addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *act) {
            NSString *text = [prompt.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            NSURL *url = [NSURL URLWithString:text];
            if (!url || !url.scheme.length) return;
            fetchImageFromURL(url, ^(UIImage *img) {
                if (!img) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (SGSaveCustomArtistHeader(img, artistName) && onUpdated) onUpdated(img);
                });
            });
        }]];
        [SGTopController() presentViewController:prompt animated:YES completion:nil];
    }]];

    if (SGHasCustomArtistHeaderFor(artistName)) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Reset to Automatic" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            SGRemoveCustomArtistHeaderFor(artistName);
            if (onUpdated) onUpdated(nil);
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = top.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), 140, 0, 0);
    [top presentViewController:sheet animated:YES completion:nil];
}
