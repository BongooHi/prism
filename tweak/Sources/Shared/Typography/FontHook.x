// Global UIFont / UILabel / UITextView / UITextField hooks for Prism's App Font picker.
// Zero-overhead fast path when Default (Spotify) is selected (~1ns static bool check).
// Never overrides Spotify icon fonts (Spoticon / GlueIcon / EncoreIcon), SF Symbols, or Emoji.
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Typography.h"

static BOOL viewHostsProtectedIcons(UIView *view) {
    if (!view) return NO;
    NSString *cls = NSStringFromClass(view.class);
    if ([cls containsString:@"Icon"] || [cls containsString:@"Glyph"] || [cls containsString:@"Symbol"]) return YES;
    UIView *sup = view.superview;
    if (sup) {
        NSString *sCls = NSStringFromClass(sup.class);
        if ([sCls containsString:@"Icon"] || [sCls containsString:@"Glyph"]) return YES;
    }
    return NO;
}

%hook UIFont

+ (UIFont *)fontWithName:(NSString *)fontName size:(CGFloat)fontSize {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    if (SGAppFontIsProtectedName(fontName)) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)fontWithDescriptor:(UIFontDescriptor *)descriptor size:(CGFloat)pointSize {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)systemFontOfSize:(CGFloat)fontSize {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)systemFontOfSize:(CGFloat)fontSize weight:(UIFontWeight)weight {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)boldSystemFontOfSize:(CGFloat)fontSize {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)italicSystemFontOfSize:(CGFloat)fontSize {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)monospacedDigitSystemFontOfSize:(CGFloat)fontSize weight:(UIFontWeight)weight {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)preferredFontForTextStyle:(UIFontTextStyle)style {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

+ (UIFont *)preferredFontForTextStyle:(UIFontTextStyle)style compatibleWithTraitCollection:(UITraitCollection *)traitCollection {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

- (UIFont *)fontWithSize:(CGFloat)fontSize {
    UIFont *orig = %orig;
    if (!SGAppFontOverrideActive() || SGAppFontInHook() || !orig) return orig;
    return SGAppFontTransform(orig);
}

%end

%hook UILabel

- (void)setFont:(UIFont *)font {
    if (font && SGAppFontOverrideActive() && !SGAppFontInHook() && !viewHostsProtectedIcons(self)) {
        font = SGAppFontTransform(font);
    }
    %orig(font);
}

- (void)setAttributedText:(NSAttributedString *)attributedText {
    if (attributedText.length && SGAppFontOverrideActive() && !SGAppFontInHook() && !viewHostsProtectedIcons(self)) {
        attributedText = SGAppFontTransformAttributedString(attributedText);
    }
    %orig(attributedText);
}

%end

%hook UITextView

- (void)setFont:(UIFont *)font {
    if (font && SGAppFontOverrideActive() && !SGAppFontInHook() && !viewHostsProtectedIcons(self)) {
        font = SGAppFontTransform(font);
    }
    %orig(font);
}

- (void)setAttributedText:(NSAttributedString *)attributedText {
    if (attributedText.length && SGAppFontOverrideActive() && !SGAppFontInHook() && !viewHostsProtectedIcons(self)) {
        attributedText = SGAppFontTransformAttributedString(attributedText);
    }
    %orig(attributedText);
}

%end

%hook UITextField

- (void)setFont:(UIFont *)font {
    if (font && SGAppFontOverrideActive() && !SGAppFontInHook() && !viewHostsProtectedIcons(self)) {
        font = SGAppFontTransform(font);
    }
    %orig(font);
}

%end

%ctor {
    SGAppFontRegisterSavedFontsOnLaunch();
    %init;
}
