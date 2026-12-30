#import <objc/message.h>
#import "SGGlass.h"
#import "SGRuntime.h"

// +effectWithStyle: is the only initialiser UIGlassEffect has; a bare -init leaves the material
// unresolved and the pane renders as a plain blur, while the capsule shape, which is the view's
// own property, still comes out right. Spotify's own Reprise glass builds its effect the same way.
UIVisualEffect *SGGlassEffect(void) {
    static Class glassClass;
    static BOOL hasStyle;
    static SEL setTintColor;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        glassClass = NSClassFromString(@"UIGlassEffect");
        hasStyle = [glassClass respondsToSelector:@selector(effectWithStyle:)];
        setTintColor = NSSelectorFromString(@"setTintColor:");
    });
    if (hasStyle) {
        UIVisualEffect *effect = [glassClass effectWithStyle:0];
        if (effect && [effect respondsToSelector:setTintColor]) {
            ((void (*)(id, SEL, id))objc_msgSend)(effect, setTintColor, nil);
        }
        if (effect) return effect;
    }
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
}

UIVisualEffect *SGInteractiveGlassEffect(void) {
    static SEL setInteractive;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ setInteractive = NSSelectorFromString(@"setInteractive:"); });
    UIVisualEffect *effect = SGGlassEffect();
    if ([effect respondsToSelector:setInteractive]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, setInteractive, YES);
    }
    return effect;
}

// UIGlassEffectStyleClear = 1 on iOS 26+; explicitly clear tintColor so no dark veil muddies refraction.
UIVisualEffect *SGClearGlassEffect(void) {
    static Class glassClass;
    static BOOL hasStyle;
    static SEL setTintColor;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        glassClass = NSClassFromString(@"UIGlassEffect");
        hasStyle = [glassClass respondsToSelector:@selector(effectWithStyle:)];
        setTintColor = NSSelectorFromString(@"setTintColor:");
    });
    if (hasStyle) {
        UIVisualEffect *effect = [glassClass effectWithStyle:1];
        if (effect && [effect respondsToSelector:setTintColor]) {
            ((void (*)(id, SEL, id))objc_msgSend)(effect, setTintColor, nil);
        }
        if (effect) return effect;
    }
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
}

UIVisualEffect *SGInteractiveClearGlassEffect(void) {
    static SEL setInteractive;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ setInteractive = NSSelectorFromString(@"setInteractive:"); });
    UIVisualEffect *effect = SGClearGlassEffect();
    if ([effect respondsToSelector:setInteractive]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, setInteractive, YES);
    }
    return effect;
}

static UIVisualEffectView *newPane(void) {
    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    glass.userInteractionEnabled = NO;
    // A pane goes in at index 0, but a host that rebuilds its content puts that in at index 0 too
    // and the pane would end up over it. Depth keeps a pane behind whatever the host draws.
    glass.layer.zPosition = -1;
    return glass;
}

UIVisualEffectView *SGGlassFor(UIView *host, const void *key) {
    UIVisualEffectView *glass = objc_getAssociatedObject(host, key);
    if (!glass) {
        glass = newPane();
        objc_setAssociatedObject(host, key, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (glass.superview != host) [host insertSubview:glass atIndex:0];
    return glass;
}

static char kPanesKey;

UIVisualEffectView *SGGlassAt(UIView *host, NSUInteger index) {
    NSMutableArray<UIVisualEffectView *> *panes = objc_getAssociatedObject(host, &kPanesKey);
    if (!panes) {
        panes = [NSMutableArray array];
        objc_setAssociatedObject(host, &kPanesKey, panes, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    while (panes.count <= index) [panes addObject:newPane()];
    UIVisualEffectView *glass = panes[index];
    glass.hidden = NO;
    if (glass.superview != host) [host insertSubview:glass atIndex:0];
    return glass;
}

void SGHideGlassFrom(UIView *host, NSUInteger count) {
    NSArray<UIVisualEffectView *> *panes = objc_getAssociatedObject(host, &kPanesKey);
    for (NSUInteger i = count; i < panes.count; i++) panes[i].hidden = YES;
}

static char kGlassShapeKey;

void SGShapeGlass(UIView *glass, CGFloat radius, BOOL capsule) {
    if (!glass) return;
    static Class configClass, radiusClass;
    static BOOL hasCapsule, hasUniform;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        configClass = NSClassFromString(@"UICornerConfiguration");
        radiusClass = NSClassFromString(@"UICornerRadius");
        hasCapsule = configClass && [configClass respondsToSelector:@selector(capsuleConfiguration)];
        hasUniform = configClass && radiusClass
            && [configClass respondsToSelector:@selector(configurationWithUniformRadius:)]
            && [radiusClass respondsToSelector:@selector(fixedRadius:)];
    });

    BOOL useConfig = configClass && [glass respondsToSelector:@selector(setCornerConfiguration:)] && (capsule ? hasCapsule : hasUniform);
    CGFloat effectiveRadius = useConfig ? (capsule ? -1.0 : radius) : (capsule ? glass.bounds.size.height / 2.0 : radius);
    NSNumber *last = objc_getAssociatedObject(glass, &kGlassShapeKey);
    if (last && fabs(last.doubleValue - effectiveRadius) < 0.01) return;
    // Never tear down or snap an already-configured UIGlassEffect corner configuration mid-animation.
    if (last && UIView.inheritedAnimationDuration > 0.0 && useConfig && last.doubleValue < 0.0 && capsule) return;

    id shape = nil;
    if (useConfig) {
        if (capsule && hasCapsule) {
            shape = [configClass capsuleConfiguration];
        } else if (hasUniform) {
            shape = [configClass configurationWithUniformRadius:[radiusClass fixedRadius:radius]];
        }
    }
    if (shape) {
        [glass setCornerConfiguration:shape];
        if (glass.clipsToBounds) glass.clipsToBounds = NO;
    } else {
        if (fabs(glass.layer.cornerRadius - effectiveRadius) > 0.01) glass.layer.cornerRadius = effectiveRadius;
        if (glass.layer.cornerCurve != kCACornerCurveContinuous) glass.layer.cornerCurve = kCACornerCurveContinuous;
        if (!glass.clipsToBounds && UIView.inheritedAnimationDuration <= 0.0) glass.clipsToBounds = YES;
    }
    objc_setAssociatedObject(glass, &kGlassShapeKey, @(effectiveRadius), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
