#import <CoreText/CoreText.h>
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import "Core/SGCore.h"
#import "Typography.h"

NSNotificationName const SGAppFontDidChangeNotification = @"spotifyglass.typography.fontDidChange";

static NSString *const kChoiceDefault     = @"default";
static NSString *const kChoiceNunito      = @"nunito";
static NSString *const kChoiceSFPro       = @"sf_pro";
static NSString *const kChoiceSFRounded   = @"sf_rounded";
static NSString *const kChoiceNewYork     = @"new_york";
static NSString *const kChoiceSFMono      = @"sf_mono";
static NSString *const kChoiceAvenirNext  = @"avenir_next";
static NSString *const kChoiceFutura      = @"futura";
static NSString *const kCustomPrefix      = @"custom:";

static __thread BOOL sg_inFontHook = NO;
static os_unfair_lock sg_fontLock = OS_UNFAIR_LOCK_INIT;
static BOOL sg_overrideActive = NO;
static NSString *sg_cachedChoiceID = nil;
static NSString *sg_cachedCustomPS = nil;
static NSString *sg_cachedCustomFamily = nil;
static NSCache<NSString *, UIFont *> *sg_fontMapCache = nil;
static NSMutableArray<SGImportedFont *> *sg_importedFonts = nil;

@implementation SGImportedFont
@end

BOOL SGAppFontInHook(void) {
    return sg_inFontHook;
}

void SGAppFontSetInHook(BOOL inHook) {
    sg_inFontHook = inHook;
}

BOOL SGAppFontOverrideActive(void) {
    return sg_overrideActive;
}

static NSCache<NSString *, UIFont *> *fontCache(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sg_fontMapCache = [NSCache new];
        sg_fontMapCache.countLimit = 256;
    });
    return sg_fontMapCache;
}

static NSURL *fontsDirectoryURL(void) {
    NSArray<NSURL *> *urls = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                                  inDomains:NSUserDomainMask];
    NSURL *base = urls.firstObject ?: [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    NSURL *dir = [[base URLByAppendingPathComponent:@"Prism" isDirectory:YES]
                  URLByAppendingPathComponent:@"Fonts" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static BOOL registerFontFileAtURL(NSURL *fileURL, NSString * __autoreleasing *psOut, NSString * __autoreleasing *familyOut, NSString * __autoreleasing *displayOut) {
    if (!fileURL) return NO;
    CFErrorRef regErr = NULL;
    BOOL ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)fileURL, kCTFontManagerScopeProcess, &regErr);
    if (!ok) {
        // Error code 105 (kCTFontManagerErrorAlreadyRegistered) is a success.
        if (regErr && CFErrorGetCode(regErr) == kCTFontManagerErrorAlreadyRegistered) {
            ok = YES;
        }
        if (regErr) {
            CFRelease(regErr);
            regErr = NULL;
        }
    }

    NSString *psName = nil;
    NSString *famName = nil;
    NSString *dispName = nil;

    CFArrayRef descs = CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)fileURL);
    if (descs) {
        if (CFArrayGetCount(descs) > 0) {
            CTFontDescriptorRef d0 = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, 0);
            CFTypeRef ps = CTFontDescriptorCopyAttribute(d0, kCTFontNameAttribute);
            if (ps) {
                if (CFGetTypeID(ps) == CFStringGetTypeID()) psName = [(__bridge NSString *)ps copy];
                CFRelease(ps);
            }
            CFTypeRef fam = CTFontDescriptorCopyAttribute(d0, kCTFontFamilyNameAttribute);
            if (fam) {
                if (CFGetTypeID(fam) == CFStringGetTypeID()) famName = [(__bridge NSString *)fam copy];
                CFRelease(fam);
            }
            CFTypeRef disp = CTFontDescriptorCopyAttribute(d0, kCTFontDisplayNameAttribute);
            if (disp) {
                if (CFGetTypeID(disp) == CFStringGetTypeID()) dispName = [(__bridge NSString *)disp copy];
                CFRelease(disp);
            }
        }
        CFRelease(descs);
    }

    // Fallback: load CGFont via CGDataProvider and register via CTFontManagerRegisterGraphicsFont.
    if (!ok || !psName.length) {
        CGDataProviderRef provider = CGDataProviderCreateWithURL((__bridge CFURLRef)fileURL);
        if (provider) {
            CGFontRef cgFont = CGFontCreateWithDataProvider(provider);
            CGDataProviderRelease(provider);
            if (cgFont) {
                if (!psName.length) {
                    CFStringRef ps = CGFontCopyPostScriptName(cgFont);
                    if (ps) { psName = [(__bridge NSString *)ps copy]; CFRelease(ps); }
                }
                if (!dispName.length) {
                    CFStringRef full = CGFontCopyFullName(cgFont);
                    if (full) { dispName = [(__bridge NSString *)full copy]; CFRelease(full); }
                }
                if (!ok) {
                    CFErrorRef gErr = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    ok = CTFontManagerRegisterGraphicsFont(cgFont, &gErr);
#pragma clang diagnostic pop
                    if (!ok && gErr && CFErrorGetCode(gErr) == kCTFontManagerErrorAlreadyRegistered) ok = YES;
                    if (gErr) CFRelease(gErr);
                }
                if (!famName.length && psName.length) {
                    CTFontRef ct = CTFontCreateWithGraphicsFont(cgFont, 14.0, NULL, NULL);
                    if (ct) {
                        CFStringRef fn = CTFontCopyFamilyName(ct);
                        if (fn) { famName = [(__bridge NSString *)fn copy]; CFRelease(fn); }
                        CFRelease(ct);
                    }
                }
                CGFontRelease(cgFont);
            }
        }
    }

    if (!ok || !psName.length) return NO;
    if (!famName.length) famName = psName;
    if (!dispName.length) dispName = famName;
    if (psOut) *psOut = psName;
    if (familyOut) *familyOut = famName;
    if (displayOut) *displayOut = dispName;
    return YES;
}

static void refreshActiveStateLocked(void) {
    NSString *choice = sg_cachedChoiceID;
    if (!choice.length || [choice isEqualToString:kChoiceDefault]) {
        sg_overrideActive = NO;
        sg_cachedCustomPS = nil;
        sg_cachedCustomFamily = nil;
        return;
    }
    if ([choice hasPrefix:kCustomPrefix]) {
        NSString *fn = [choice substringFromIndex:kCustomPrefix.length];
        SGImportedFont *match = nil;
        for (SGImportedFont *f in sg_importedFonts) {
            if ([f.filename isEqualToString:fn]) { match = f; break; }
        }
        if (match && match.postScriptName.length) {
            sg_cachedCustomPS = [match.postScriptName copy];
            sg_cachedCustomFamily = [match.familyName copy];
            sg_overrideActive = YES;
        } else {
            sg_cachedChoiceID = kChoiceDefault;
            sg_cachedCustomPS = nil;
            sg_cachedCustomFamily = nil;
            sg_overrideActive = NO;
        }
        return;
    }
    sg_cachedCustomPS = nil;
    sg_cachedCustomFamily = nil;
    sg_overrideActive = YES;
}

static void registerBundledFonts(void) {
    NSMutableArray<NSURL *> *searchDirs = [NSMutableArray array];
    NSURL *mainFonts = [NSBundle.mainBundle URLForResource:@"PrismFonts" withExtension:nil];
    if (mainFonts) [searchDirs addObject:mainFonts];
    NSBundle *tweakBundle = [NSBundle bundleForClass:SGImportedFont.class];
    if (tweakBundle && tweakBundle != NSBundle.mainBundle) {
        NSURL *alt = [tweakBundle URLForResource:@"PrismFonts" withExtension:nil];
        if (alt) [searchDirs addObject:alt];
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSUInteger count = 0;
    for (NSURL *dir in searchDirs) {
        NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:dir
                                    includingPropertiesForKeys:nil
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
        for (NSURL *u in files) {
            NSString *ext = u.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"ttf"] && ![ext isEqualToString:@"otf"]) continue;
            if (registerFontFileAtURL(u, nil, nil, nil)) {
                count++;
            }
        }
    }
    if (count > 0) {
        SGLog(@"typography: registered %lu bundled font files", (unsigned long)count);
    }
}

void SGAppFontRegisterSavedFontsOnLaunch(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        registerBundledFonts();
        NSURL *dir = fontsDirectoryURL();
        NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:dir
                                                              includingPropertiesForKeys:nil
                                                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                   error:nil];
        NSMutableArray<SGImportedFont *> *loaded = [NSMutableArray array];
        for (NSURL *u in files) {
            NSString *ext = u.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"ttf"] && ![ext isEqualToString:@"otf"] && ![ext isEqualToString:@"ttc"]) continue;
            NSString *ps = nil, *fam = nil, *disp = nil;
            if (registerFontFileAtURL(u, &ps, &fam, &disp)) {
                SGImportedFont *item = [SGImportedFont new];
                item.filename = u.lastPathComponent;
                item.postScriptName = ps;
                item.familyName = fam;
                item.displayName = disp;
                item.fileURL = u;
                [loaded addObject:item];
            }
        }
        [loaded sortUsingComparator:^NSComparisonResult(SGImportedFont *a, SGImportedFont *b) {
            return [a.displayName localizedCaseInsensitiveCompare:b.displayName];
        }];

        NSString *stored = [NSUserDefaults.standardUserDefaults stringForKey:SGKeyAppFontChoice] ?: kChoiceDefault;
        os_unfair_lock_lock(&sg_fontLock);
        sg_importedFonts = loaded;
        sg_cachedChoiceID = [stored copy];
        refreshActiveStateLocked();
        os_unfair_lock_unlock(&sg_fontLock);
    });
}

NSArray<NSString *> *SGAppFontBuiltinIDs(void) {
    return @[
        kChoiceDefault,
        kChoiceNunito,
        kChoiceSFPro,
        kChoiceSFRounded,
        kChoiceNewYork,
        kChoiceSFMono,
        kChoiceAvenirNext,
        kChoiceFutura,
    ];
}

NSString *SGAppFontDisplayNameForID(NSString *choiceID) {
    if (!choiceID.length || [choiceID isEqualToString:kChoiceDefault]) return @"Default (Spotify)";
    if ([choiceID isEqualToString:kChoiceNunito])     return @"Nunito";
    if ([choiceID isEqualToString:kChoiceSFPro])      return @"SF Pro";
    if ([choiceID isEqualToString:kChoiceSFRounded])  return @"SF Pro Rounded";
    if ([choiceID isEqualToString:kChoiceNewYork])    return @"New York";
    if ([choiceID isEqualToString:kChoiceSFMono])     return @"SF Mono";
    if ([choiceID isEqualToString:kChoiceAvenirNext]) return @"Avenir Next";
    if ([choiceID isEqualToString:kChoiceFutura])     return @"Futura";
    if ([choiceID hasPrefix:kCustomPrefix]) {
        NSString *fn = [choiceID substringFromIndex:kCustomPrefix.length];
        SGAppFontRegisterSavedFontsOnLaunch();
        os_unfair_lock_lock(&sg_fontLock);
        NSString *found = nil;
        for (SGImportedFont *f in sg_importedFonts) {
            if ([f.filename isEqualToString:fn]) { found = f.displayName; break; }
        }
        os_unfair_lock_unlock(&sg_fontLock);
        if (found.length) return found;
        return [fn stringByDeletingPathExtension];
    }
    return @"Default (Spotify)";
}

NSString *SGAppFontCurrentChoiceID(void) {
    SGAppFontRegisterSavedFontsOnLaunch();
    os_unfair_lock_lock(&sg_fontLock);
    NSString *cur = sg_cachedChoiceID ?: kChoiceDefault;
    os_unfair_lock_unlock(&sg_fontLock);
    return cur;
}

NSString *SGAppFontCurrentDisplayName(void) {
    return SGAppFontDisplayNameForID(SGAppFontCurrentChoiceID());
}

void SGAppFontSetChoiceID(NSString *choiceID) {
    SGAppFontRegisterSavedFontsOnLaunch();
    NSString *clean = choiceID.length ? choiceID : kChoiceDefault;
    [NSUserDefaults.standardUserDefaults setObject:clean forKey:SGKeyAppFontChoice];
    os_unfair_lock_lock(&sg_fontLock);
    sg_cachedChoiceID = [clean copy];
    refreshActiveStateLocked();
    os_unfair_lock_unlock(&sg_fontLock);
    [fontCache() removeAllObjects];
    [NSNotificationCenter.defaultCenter postNotificationName:SGAppFontDidChangeNotification object:nil];
}

NSArray<SGImportedFont *> *SGAppFontImportedFonts(void) {
    SGAppFontRegisterSavedFontsOnLaunch();
    os_unfair_lock_lock(&sg_fontLock);
    NSArray<SGImportedFont *> *copy = [sg_importedFonts copy] ?: @[];
    os_unfair_lock_unlock(&sg_fontLock);
    return copy;
}

SGImportedFont *SGAppFontImportFromURL(NSURL *sourceURL, NSString * __autoreleasing *errorOut) {
    SGAppFontRegisterSavedFontsOnLaunch();
    if (!sourceURL) {
        if (errorOut) *errorOut = @"No file selected.";
        return nil;
    }
    BOOL scoped = [sourceURL startAccessingSecurityScopedResource];
    NSString *ext = sourceURL.pathExtension.lowercaseString;
    if (![ext isEqualToString:@"ttf"] && ![ext isEqualToString:@"otf"] && ![ext isEqualToString:@"ttc"]) {
        if (scoped) [sourceURL stopAccessingSecurityScopedResource];
        if (errorOut) *errorOut = @"Only .ttf and .otf font files are supported.";
        return nil;
    }

    NSString *origName = sourceURL.lastPathComponent ?: @"CustomFont.ttf";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    NSString *safeName = [[origName componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    if (!safeName.length) safeName = [NSString stringWithFormat:@"CustomFont.%@", ext];

    NSURL *dir = fontsDirectoryURL();
    NSURL *destURL = [dir URLByAppendingPathComponent:safeName];

    NSError *fsErr = nil;
    NSData *data = [NSData dataWithContentsOfURL:sourceURL options:0 error:&fsErr];
    if (scoped) [sourceURL stopAccessingSecurityScopedResource];
    if (!data.length) {
        if (errorOut) *errorOut = fsErr.localizedDescription ?: @"Could not read the selected font file.";
        return nil;
    }

    // Validate before committing to disk.
    if (![data writeToURL:destURL options:NSDataWritingAtomic error:&fsErr]) {
        if (errorOut) *errorOut = fsErr.localizedDescription ?: @"Could not save font file.";
        return nil;
    }

    NSString *ps = nil, *fam = nil, *disp = nil;
    if (!registerFontFileAtURL(destURL, &ps, &fam, &disp)) {
        [NSFileManager.defaultManager removeItemAtURL:destURL error:nil];
        if (errorOut) *errorOut = @"The file is not a valid TrueType (.ttf) or OpenType (.otf) font.";
        return nil;
    }

    SGImportedFont *item = [SGImportedFont new];
    item.filename = safeName;
    item.postScriptName = ps;
    item.familyName = fam;
    item.displayName = disp;
    item.fileURL = destURL;

    os_unfair_lock_lock(&sg_fontLock);
    if (!sg_importedFonts) sg_importedFonts = [NSMutableArray array];
    for (NSUInteger i = 0; i < sg_importedFonts.count; i++) {
        if ([sg_importedFonts[i].filename isEqualToString:safeName]) {
            [sg_importedFonts removeObjectAtIndex:i];
            break;
        }
    }
    [sg_importedFonts addObject:item];
    [sg_importedFonts sortUsingComparator:^NSComparisonResult(SGImportedFont *a, SGImportedFont *b) {
        return [a.displayName localizedCaseInsensitiveCompare:b.displayName];
    }];
    os_unfair_lock_unlock(&sg_fontLock);

    SGAppFontSetChoiceID([kCustomPrefix stringByAppendingString:safeName]);
    return item;
}

BOOL SGAppFontDeleteImportedFilename(NSString *filename) {
    if (!filename.length) return NO;
    SGAppFontRegisterSavedFontsOnLaunch();
    NSURL *targetURL = nil;
    BOOL wasActive = NO;

    os_unfair_lock_lock(&sg_fontLock);
    for (NSUInteger i = 0; i < sg_importedFonts.count; i++) {
        if ([sg_importedFonts[i].filename isEqualToString:filename]) {
            targetURL = sg_importedFonts[i].fileURL;
            [sg_importedFonts removeObjectAtIndex:i];
            break;
        }
    }
    NSString *customID = [kCustomPrefix stringByAppendingString:filename];
    if ([sg_cachedChoiceID isEqualToString:customID]) {
        wasActive = YES;
        sg_cachedChoiceID = kChoiceDefault;
        refreshActiveStateLocked();
    }
    os_unfair_lock_unlock(&sg_fontLock);

    if (targetURL) {
        CTFontManagerUnregisterFontsForURL((__bridge CFURLRef)targetURL, kCTFontManagerScopeProcess, NULL);
        [NSFileManager.defaultManager removeItemAtURL:targetURL error:nil];
    }
    if (wasActive) {
        [NSUserDefaults.standardUserDefaults setObject:kChoiceDefault forKey:SGKeyAppFontChoice];
    }
    [fontCache() removeAllObjects];
    [NSNotificationCenter.defaultCenter postNotificationName:SGAppFontDidChangeNotification object:nil];
    return targetURL != nil;
}

#pragma mark - Icon / Symbol Font Protection & Safe Mapping

BOOL SGAppFontIsProtectedName(NSString *name) {
    if (!name.length) return NO;
    NSString *lo = name.lowercaseString;
    // Protect ALL Spotify icon/glyph fonts, SF Symbols, Apple Emoji, and private fallback symbol fonts.
    if ([lo containsString:@"spoticon"] ||
        [lo containsString:@"glueicon"] ||
        [lo containsString:@"encoreicon"] ||
        [lo containsString:@"spotifyicon"] ||
        [lo containsString:@"spticon"] ||
        [lo containsString:@"icon"] ||
        [lo containsString:@"symbol"] ||
        [lo containsString:@"emoji"] ||
        [lo containsString:@"glyph"] ||
        [lo containsString:@"lastresort"] ||
        [lo containsString:@"dingbat"] ||
        [lo containsString:@"wingding"] ||
        [lo containsString:@"webding"] ||
        [lo containsString:@"pictograph"] ||
        [lo containsString:@"braille"]) {
        return YES;
    }
    return NO;
}

BOOL SGAppFontIsProtectedFont(UIFont *font) {
    if (!font) return YES;
    if (SGAppFontIsProtectedName(font.fontName) || SGAppFontIsProtectedName(font.familyName)) {
        return YES;
    }
    CTFontSymbolicTraits ctTraits = CTFontGetSymbolicTraits((__bridge CTFontRef)font);
    if ((ctTraits & kCTFontTraitColorGlyphs) != 0) {
        return YES;
    }
    return NO;
}

static BOOL fontHasTabularDigits(UIFont *font) {
    if (!font) return NO;
    NSString *lo = font.fontName.lowercaseString;
    if ([lo containsString:@"monospaceddigit"] || [lo containsString:@"tabular"]) return YES;
    NSDictionary *attrs = font.fontDescriptor.fontAttributes;
    NSArray<NSDictionary *> *features = attrs[UIFontDescriptorFeatureSettingsAttribute];
    if ([features isKindOfClass:NSArray.class]) {
        for (NSDictionary *f in features) {
            if (![f isKindOfClass:NSDictionary.class]) continue;
            NSNumber *typeId = f[(__bridge NSString *)kCTFontFeatureTypeIdentifierKey];
            NSNumber *selId = f[(__bridge NSString *)kCTFontFeatureSelectorIdentifierKey];
            if (typeId.integerValue == kNumberSpacingType && selId.integerValue == kMonospacedNumbersSelector) {
                return YES;
            }
        }
    }
    return NO;
}

static UIFontWeight extractWeightFromFont(UIFont *font) {
    if (!font) return UIFontWeightRegular;
    NSDictionary *traits = [font.fontDescriptor objectForKey:UIFontDescriptorTraitsAttribute];
    NSNumber *wNum = traits[UIFontWeightTrait];
    if (wNum) {
        CGFloat w = (CGFloat)wNum.doubleValue;
        if (w <= -0.70) return UIFontWeightUltraLight;
        if (w <= -0.50) return UIFontWeightThin;
        if (w <= -0.25) return UIFontWeightLight;
        if (w < 0.12)   return UIFontWeightRegular;
        if (w < 0.27)   return UIFontWeightMedium;
        if (w < 0.35)   return UIFontWeightSemibold;
        if (w < 0.48)   return UIFontWeightBold;
        if (w < 0.59)   return UIFontWeightHeavy;
        return UIFontWeightBlack;
    }
    UIFontDescriptorSymbolicTraits sym = font.fontDescriptor.symbolicTraits;
    if (sym & UIFontDescriptorTraitBold) return UIFontWeightBold;
    NSString *lo = font.fontName.lowercaseString;
    if ([lo containsString:@"black"]) return UIFontWeightBlack;
    if ([lo containsString:@"heavy"] || [lo containsString:@"extrabold"]) return UIFontWeightHeavy;
    if ([lo containsString:@"bold"] && ![lo containsString:@"semi"] && ![lo containsString:@"demi"]) return UIFontWeightBold;
    if ([lo containsString:@"semi"] || [lo containsString:@"demi"]) return UIFontWeightSemibold;
    if ([lo containsString:@"medium"] || [lo containsString:@"book"]) return UIFontWeightMedium;
    if ([lo containsString:@"light"]) return UIFontWeightLight;
    if ([lo containsString:@"thin"]) return UIFontWeightThin;
    return UIFontWeightRegular;
}

static UIFont *applyTabularFeature(UIFont *font, CGFloat size, BOOL tabularDigits) {
    if (!font || !tabularDigits) return font;
    UIFontDescriptor *desc = [font.fontDescriptor fontDescriptorByAddingAttributes:@{
        UIFontDescriptorFeatureSettingsAttribute: @[@{
            (__bridge NSString *)kCTFontFeatureTypeIdentifierKey: @(kNumberSpacingType),
            (__bridge NSString *)kCTFontFeatureSelectorIdentifierKey: @(kMonospacedNumbersSelector),
        }],
    }];
    return desc ? [UIFont fontWithDescriptor:desc size:size] : font;
}

static UIFont *buildSystemDesignFont(UIFontDescriptorSystemDesign design, CGFloat size, UIFontWeight weight, BOOL italic, BOOL tabularDigits) {
    UIFont *base = tabularDigits
        ? [UIFont monospacedDigitSystemFontOfSize:size weight:weight]
        : [UIFont systemFontOfSize:size weight:weight];
    UIFontDescriptor *desc = [base.fontDescriptor fontDescriptorWithDesign:design] ?: base.fontDescriptor;
    if (italic) {
        UIFontDescriptor *itDesc = [desc fontDescriptorWithSymbolicTraits:(desc.symbolicTraits | UIFontDescriptorTraitItalic)];
        if (itDesc) desc = itDesc;
    }
    UIFont *out = [UIFont fontWithDescriptor:desc size:size] ?: base;
    return applyTabularFeature(out, size, tabularDigits);
}

static UIFont *buildNunitoFont(CGFloat size, UIFontWeight weight, BOOL italic, BOOL tabularDigits) {
    NSString *ps = @"Nunito-Regular";
    if (italic && weight < UIFontWeightSemibold) {
        ps = @"Nunito-Italic";
    } else if (weight < UIFontWeightMedium) {
        ps = @"Nunito-Regular";
    } else if (weight < UIFontWeightSemibold) {
        ps = @"Nunito-Medium";
    } else if (weight < UIFontWeightBold) {
        ps = @"Nunito-SemiBold";
    } else {
        ps = @"Nunito-Bold";
    }
    UIFont *f = [UIFont fontWithName:ps size:size]
        ?: [UIFont fontWithName:@"Nunito-Regular" size:size]
        ?: [UIFont systemFontOfSize:size weight:weight];
    if (italic && weight >= UIFontWeightSemibold && !(f.fontDescriptor.symbolicTraits & UIFontDescriptorTraitItalic)) {
        UIFontDescriptor *itDesc = [f.fontDescriptor fontDescriptorWithSymbolicTraits:(f.fontDescriptor.symbolicTraits | UIFontDescriptorTraitItalic)];
        if (itDesc) {
            UIFont *itFont = [UIFont fontWithDescriptor:itDesc size:size];
            if (itFont && [itFont.familyName.lowercaseString containsString:@"nunito"]) f = itFont;
        }
    }
    return applyTabularFeature(f, size, tabularDigits);
}

static UIFont *buildAvenirNextFont(CGFloat size, UIFontWeight weight, BOOL italic, BOOL tabularDigits) {
    NSString *ps = @"AvenirNext-Regular";
    if (weight <= UIFontWeightLight)          ps = italic ? @"AvenirNext-UltraLightItalic" : @"AvenirNext-UltraLight";
    else if (weight < UIFontWeightMedium)     ps = italic ? @"AvenirNext-Italic"           : @"AvenirNext-Regular";
    else if (weight < UIFontWeightSemibold)   ps = italic ? @"AvenirNext-MediumItalic"     : @"AvenirNext-Medium";
    else if (weight < UIFontWeightBold)       ps = italic ? @"AvenirNext-DemiBoldItalic"   : @"AvenirNext-DemiBold";
    else if (weight < UIFontWeightHeavy)      ps = italic ? @"AvenirNext-BoldItalic"       : @"AvenirNext-Bold";
    else                                      ps = italic ? @"AvenirNext-HeavyItalic"      : @"AvenirNext-Heavy";
    UIFont *f = [UIFont fontWithName:ps size:size] ?: [UIFont systemFontOfSize:size weight:weight];
    return applyTabularFeature(f, size, tabularDigits);
}

static UIFont *buildFuturaFont(CGFloat size, UIFontWeight weight, BOOL italic, BOOL tabularDigits) {
    NSString *ps = @"Futura-Medium";
    if (weight >= UIFontWeightHeavy)          ps = @"Futura-CondensedExtraBold";
    else if (weight >= UIFontWeightSemibold)  ps = @"Futura-Bold";
    else if (italic)                          ps = @"Futura-MediumItalic";
    UIFont *f = [UIFont fontWithName:ps size:size] ?: [UIFont systemFontOfSize:size weight:weight];
    return applyTabularFeature(f, size, tabularDigits);
}

static UIFont *buildCustomImportedFont(NSString *psName, NSString *familyName, CGFloat size, UIFontWeight weight, BOOL italic, BOOL tabularDigits) {
    UIFont *result = nil;
    if (familyName.length) {
        UIFontDescriptorSymbolicTraits sym = 0;
        if (weight >= UIFontWeightBold) sym |= UIFontDescriptorTraitBold;
        if (italic) sym |= UIFontDescriptorTraitItalic;
        UIFontDescriptor *query = [UIFontDescriptor fontDescriptorWithFontAttributes:@{
            UIFontDescriptorFamilyAttribute: familyName,
            UIFontDescriptorTraitsAttribute: @{
                UIFontWeightTrait: @(weight),
                UIFontSymbolicTrait: @(sym),
            },
        }];
        UIFont *cand = [UIFont fontWithDescriptor:query size:size];
        if (cand && [cand.familyName isEqualToString:familyName]) {
            result = cand;
        }
    }
    if (!result && psName.length) {
        result = [UIFont fontWithName:psName size:size];
    }
    if (!result) return nil;
    if (italic && !(result.fontDescriptor.symbolicTraits & UIFontDescriptorTraitItalic)) {
        UIFontDescriptor *it = [result.fontDescriptor fontDescriptorWithSymbolicTraits:(result.fontDescriptor.symbolicTraits | UIFontDescriptorTraitItalic)];
        if (it) {
            UIFont *itFont = [UIFont fontWithDescriptor:it size:size];
            if (itFont && (!familyName.length || [itFont.familyName isEqualToString:familyName])) {
                result = itFont;
            }
        }
    }
    return applyTabularFeature(result, size, tabularDigits);
}

static UIFont *resolveFontForChoice(NSString *choiceID, NSString *customPS, NSString *customFamily,
                                    CGFloat size, UIFontWeight weight, BOOL italic, BOOL tabularDigits) {
    if (!choiceID.length || [choiceID isEqualToString:kChoiceDefault]) return nil;
    CGFloat pt = MAX(6.0, size);
    if ([choiceID isEqualToString:kChoiceNunito])     return buildNunitoFont(pt, weight, italic, tabularDigits);
    if ([choiceID isEqualToString:kChoiceSFPro])      return buildSystemDesignFont(UIFontDescriptorSystemDesignDefault, pt, weight, italic, tabularDigits);
    if ([choiceID isEqualToString:kChoiceSFRounded])  return buildSystemDesignFont(UIFontDescriptorSystemDesignRounded, pt, weight, italic, tabularDigits);
    if ([choiceID isEqualToString:kChoiceNewYork])    return buildSystemDesignFont(UIFontDescriptorSystemDesignSerif, pt, weight, italic, tabularDigits);
    if ([choiceID isEqualToString:kChoiceSFMono])     return buildSystemDesignFont(UIFontDescriptorSystemDesignMonospaced, pt, weight, italic, tabularDigits);
    if ([choiceID isEqualToString:kChoiceAvenirNext]) return buildAvenirNextFont(pt, weight, italic, tabularDigits);
    if ([choiceID isEqualToString:kChoiceFutura])     return buildFuturaFont(pt, weight, italic, tabularDigits);
    if ([choiceID hasPrefix:kCustomPrefix]) {
        return buildCustomImportedFont(customPS, customFamily, pt, weight, italic, tabularDigits);
    }
    return nil;
}

UIFont *SGAppFontPreviewFontForChoice(NSString *choiceID, CGFloat size, UIFontWeight weight, BOOL tabularDigits) {
    SGAppFontRegisterSavedFontsOnLaunch();
    if (!choiceID.length || [choiceID isEqualToString:kChoiceDefault]) {
        BOOL prev = sg_inFontHook;
        sg_inFontHook = YES;
        UIFont *f = tabularDigits
            ? [UIFont monospacedDigitSystemFontOfSize:size weight:weight]
            : [UIFont systemFontOfSize:size weight:weight];
        sg_inFontHook = prev;
        return f;
    }
    NSString *ps = nil, *fam = nil;
    if ([choiceID hasPrefix:kCustomPrefix]) {
        NSString *fn = [choiceID substringFromIndex:kCustomPrefix.length];
        os_unfair_lock_lock(&sg_fontLock);
        for (SGImportedFont *f in sg_importedFonts) {
            if ([f.filename isEqualToString:fn]) { ps = f.postScriptName; fam = f.familyName; break; }
        }
        os_unfair_lock_unlock(&sg_fontLock);
    }
    BOOL prev = sg_inFontHook;
    sg_inFontHook = YES;
    UIFont *out = resolveFontForChoice(choiceID, ps, fam, size, weight, NO, tabularDigits)
        ?: [UIFont systemFontOfSize:size weight:weight];
    sg_inFontHook = prev;
    return out;
}

UIFont *SGAppFontTransform(UIFont *originalFont) {
    if (!originalFont || !sg_overrideActive || sg_inFontHook) return originalFont;

    BOOL prevHook = sg_inFontHook;
    sg_inFontHook = YES;

    if (SGAppFontIsProtectedFont(originalFont)) {
        sg_inFontHook = prevHook;
        return originalFont;
    }

    os_unfair_lock_lock(&sg_fontLock);
    NSString *choiceID = sg_cachedChoiceID;
    NSString *customPS = sg_cachedCustomPS;
    NSString *customFam = sg_cachedCustomFamily;
    os_unfair_lock_unlock(&sg_fontLock);

    if (!choiceID.length || [choiceID isEqualToString:kChoiceDefault]) {
        sg_inFontHook = prevHook;
        return originalFont;
    }

    CGFloat size = originalFont.pointSize;
    UIFontWeight weight = extractWeightFromFont(originalFont);
    UIFontDescriptorSymbolicTraits sym = originalFont.fontDescriptor.symbolicTraits;
    BOOL italic = (sym & UIFontDescriptorTraitItalic) != 0;
    BOOL tabular = fontHasTabularDigits(originalFont);

    // Keep explicitly monospaced diagnostic/code fonts tabular even if mapped.
    if ((sym & UIFontDescriptorTraitMonoSpace) != 0) tabular = YES;

    NSString *cacheKey = [NSString stringWithFormat:@"%@|%ld|%ld|%d|%d",
                          choiceID, (long)llround(size * 10.0), (long)llround(weight * 100.0), italic ? 1 : 0, tabular ? 1 : 0];
    UIFont *hit = [fontCache() objectForKey:cacheKey];
    if (hit) {
        sg_inFontHook = prevHook;
        return hit;
    }

    UIFont *mapped = resolveFontForChoice(choiceID, customPS, customFam, size, weight, italic, tabular);
    if (mapped) {
        [fontCache() setObject:mapped forKey:cacheKey];
        sg_inFontHook = prevHook;
        return mapped;
    }

    sg_inFontHook = prevHook;
    return originalFont;
}

UIFont *SGAppFontTransformWithDescriptor(UIFontDescriptor *descriptor, CGFloat size, UIFont *fallback) {
    if (!sg_overrideActive || sg_inFontHook) return fallback;
    if (fallback) return SGAppFontTransform(fallback);
    if (!descriptor) return nil;
    BOOL prevHook = sg_inFontHook;
    sg_inFontHook = YES;
    UIFont *orig = [UIFont fontWithDescriptor:descriptor size:size];
    sg_inFontHook = prevHook;
    return orig ? SGAppFontTransform(orig) : nil;
}

NSAttributedString *SGAppFontTransformAttributedString(NSAttributedString *attributed) {
    if (!attributed.length || !sg_overrideActive || sg_inFontHook) return attributed;
    __block BOOL anyChanged = NO;
    __block NSMutableAttributedString *mut = nil;
    NSRange full = NSMakeRange(0, attributed.length);
    [attributed enumerateAttribute:NSFontAttributeName inRange:full options:0 usingBlock:^(id val, NSRange range, __unused BOOL *stop) {
        if (![val isKindOfClass:UIFont.class]) return;
        UIFont *orig = (UIFont *)val;
        UIFont *mapped = SGAppFontTransform(orig);
        if (mapped && mapped != orig) {
            if (!mut) mut = [attributed mutableCopy];
            [mut addAttribute:NSFontAttributeName value:mapped range:range];
            anyChanged = YES;
        }
    }];
    return anyChanged ? [mut copy] : attributed;
}
