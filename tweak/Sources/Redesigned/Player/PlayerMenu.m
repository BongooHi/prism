#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/AudioEffects/AudioEffectsPage.h"
#import "Shared/Canvas/Canvas.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Player.h"
#import "PlayerLyricsTools.h"
#import "PlayerQueue.h"
#import "PlayerMenu.h"

static NSString *const kSGRLyricsSourceMenuID = @"prism.player.lyricsSource";
static NSString *sg_lastQuickSwitchedTrackID = nil;
static NSString *sg_lastQuickSwitchedProviderKey = nil;
static __weak UIButton *sg_liveMoreButton = nil;
static BOOL sg_lyricsMenuObserverInstalled = NO;

static void fireNativeMore(UIView *nativeBtn) {
    if (!nativeBtn) return;
    if ([nativeBtn isKindOfClass:UIControl.class]) {
        [(UIControl *)nativeBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
        return;
    }
    SGForEachView(nativeBtn, ^(UIView *v) {
        if ([v isKindOfClass:UIControl.class]) {
            [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
    });
}

static void presentModalNav(UIViewController *vc, BOOL sheetDetents) {
    UIViewController *top = SGTopController();
    if (!top || !vc) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.navigationBar.barStyle = UIBarStyleBlack;
    nav.navigationBar.tintColor = UIColor.whiteColor;
    if (sheetDetents) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        if (sheet) {
            sheet.detents = @[
                UISheetPresentationControllerDetent.mediumDetent,
                UISheetPresentationControllerDetent.largeDetent,
            ];
            sheet.prefersGrabberVisible = YES;
            sheet.prefersScrollingExpandsWhenScrolledToEdge = YES;
            sheet.preferredCornerRadius = 26.0;
        }
    }
    __weak UINavigationController *weakNav = nav;
    UIAction *close = [UIAction actionWithHandler:^(__unused UIAction *a) {
        [weakNav dismissViewControllerAnimated:YES completion:nil];
    }];
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone primaryAction:close];
    [top presentViewController:nav animated:YES completion:nil];
}

static void shareCurrentTrack(UIView *anchor) {
    SPTPlayerTrack *track = SGPlayerState().track;
    NSString *uri = track ? SGURIString(track.URI) : nil;
    NSArray<NSString *> *parts = [uri componentsSeparatedByString:@":"];
    NSURL *url = (parts.count >= 3 && [parts[1] isEqualToString:@"track"])
        ? [NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/track/%@", parts[2]]]
        : nil;
    NSMutableArray *activityItems = [NSMutableArray array];
    if (track.trackTitle.length && track.artistName.length) {
        [activityItems addObject:[NSString stringWithFormat:@"%@ — %@", track.trackTitle, track.artistName]];
    }
    if (url) [activityItems addObject:url];
    if (!activityItems.count) return;
    UIViewController *top = SGTopController();
    if (!top) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:activityItems applicationActivities:nil];
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    if (vc.popoverPresentationController && anchor) {
        vc.popoverPresentationController.sourceView = anchor;
        vc.popoverPresentationController.sourceRect = anchor.bounds;
    }
    [top presentViewController:vc animated:YES completion:nil];
}

static NSString *resolveActiveLyricsProviderKey(NSString *trackID, NSArray<NSString *> *enabled) {
    if (!trackID.length) return nil;
    if (sg_lastQuickSwitchedProviderKey.length && [trackID isEqualToString:sg_lastQuickSwitchedTrackID]) {
        return sg_lastQuickSwitchedProviderKey;
    }
    NSString *overrideKey = SGLyricsProviderOverrideForTrack(trackID);
    if (overrideKey.length) return overrideKey;
    SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
    if (doc.sourceId.length) {
        if ([doc.sourceId isEqualToString:@"apple_music"] && [enabled containsObject:@"spicy"]) {
            return @"spicy";
        }
        return doc.sourceId;
    }
    if (SGKaraokeLinesForTrack(trackID).count > 0) {
        NSString *credit = SGLyricsCreditFor(trackID);
        if ([credit isEqualToString:@"Spotify"]) return @"spotify";
        if (credit.length) {
            for (NSString *k in enabled) {
                if ([SGLyricsProviderFor(k).name isEqualToString:credit]) return k;
            }
        }
    }
    return nil;
}

static NSArray<UIMenuElement *> *buildLyricsSourceSubmenuChildren(UIView *anchorButton);

static UIMenu *updatingLyricsSourceMenuIn(UIMenu *menu, UIView *anchor) {
    if (!menu) return nil;
    if ([menu.identifier isEqualToString:kSGRLyricsSourceMenuID]) {
        NSString *tid = SGKaraokePlayingTrack();
        UIMenu *updated = [UIMenu menuWithTitle:@"Lyrics Source"
                                          image:[UIImage systemImageNamed:@"text.quote"]
                                     identifier:kSGRLyricsSourceMenuID
                                        options:0
                                       children:buildLyricsSourceSubmenuChildren(anchor)];
        updated.subtitle = SGLyricsCurrentSourceSummary(tid);
        return updated;
    }
    BOOL changed = NO;
    NSMutableArray<UIMenuElement *> *newChildren = [NSMutableArray arrayWithCapacity:menu.children.count];
    for (UIMenuElement *el in menu.children) {
        if ([el isKindOfClass:UIMenu.class]) {
            UIMenu *sub = (UIMenu *)el;
            UIMenu *rep = updatingLyricsSourceMenuIn(sub, anchor);
            if (rep != sub) changed = YES;
            [newChildren addObject:rep ?: sub];
        } else {
            [newChildren addObject:el];
        }
    }
    return changed ? [menu menuByReplacingChildren:newChildren] : menu;
}

static void refreshVisibleLyricsSourceMenu(UIView *anchorButton) {
    if (![anchorButton isKindOfClass:UIButton.class]) return;
    UIButton *btn = (UIButton *)anchorButton;
    UIContextMenuInteraction *interaction = btn.contextMenuInteraction;
    if (!interaction) return;
    __weak UIView *weakAnchor = anchorButton;
    [interaction updateVisibleMenuWithBlock:^UIMenu * _Nonnull(UIMenu * _Nonnull visibleMenu) {
        return updatingLyricsSourceMenuIn(visibleMenu, weakAnchor) ?: visibleMenu;
    }];
}

static void stepLyricsProvider(NSInteger direction, UIView *anchorButton) {
    NSString *tid = SGKaraokePlayingTrack();
    if (!tid.length) return;
    NSArray<NSString *> *enabled = SGLyricsOrder();
    if (!enabled.count) return;

    if (![tid isEqualToString:sg_lastQuickSwitchedTrackID]) {
        sg_lastQuickSwitchedTrackID = tid;
        sg_lastQuickSwitchedProviderKey = nil;
    }

    NSString *currentKey = resolveActiveLyricsProviderKey(tid, enabled);
    NSUInteger idx = currentKey.length ? [enabled indexOfObject:currentKey] : NSNotFound;
    NSUInteger nextIdx = 0;
    if (idx != NSNotFound) {
        nextIdx = (direction > 0)
            ? ((idx + 1) % enabled.count)
            : ((idx + enabled.count - 1) % enabled.count);
    } else {
        nextIdx = (direction > 0) ? 0 : (enabled.count - 1);
    }

    NSString *targetKey = enabled[nextIdx];
    sg_lastQuickSwitchedTrackID = tid;
    sg_lastQuickSwitchedProviderKey = targetKey;

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    // Cancels any stale in-flight fetch via monotonic requestToken + trackGeneration,
    // persists the per-track SQLite override, and updates live lyrics behind the open glass menu.
    SGLyricsSwitchProviderForTrack(tid, targetKey);
    refreshVisibleLyricsSourceMenu(anchorButton);
}

static NSArray<UIMenuElement *> *buildLyricsSourceSubmenuChildren(UIView *anchorButton) {
    __weak UIView *weakAnchor = anchorButton;
    NSString *tid = SGKaraokePlayingTrack();
    NSArray<NSString *> *enabled = SGLyricsOrder() ?: @[];
    NSString *overrideKey = tid.length ? SGLyricsProviderOverrideForTrack(tid) : nil;
    if (tid.length && ![tid isEqualToString:sg_lastQuickSwitchedTrackID]) {
        sg_lastQuickSwitchedTrackID = tid;
        sg_lastQuickSwitchedProviderKey = nil;
    }
    NSString *activeKey = resolveActiveLyricsProviderKey(tid, enabled);

    // 1) Top inline palette bar: Previous / Search All / Next, all keeping the native Liquid Glass menu open.
    UIAction *prevAction = [UIAction actionWithTitle:@"Previous Provider"
                                               image:[UIImage systemImageNamed:@"chevron.left"]
                                          identifier:nil
                                             handler:^(__unused UIAction *a) {
        stepLyricsProvider(-1, weakAnchor);
    }];
    prevAction.attributes = UIMenuElementAttributesKeepsMenuPresented;
    if (!enabled.count) prevAction.attributes |= UIMenuElementAttributesDisabled;

    UIAction *searchAllAction = [UIAction actionWithTitle:@"Search All Sources"
                                                    image:[UIImage systemImageNamed:@"magnifyingglass"]
                                               identifier:nil
                                                  handler:^(__unused UIAction *a) {
        NSString *cur = SGKaraokePlayingTrack();
        if (!cur.length) return;
        sg_lastQuickSwitchedTrackID = cur;
        sg_lastQuickSwitchedProviderKey = nil;
        UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [haptic impactOccurred];
        SGLyricsForceSearchAllSourcesForTrack(cur);
        refreshVisibleLyricsSourceMenu(weakAnchor);
    }];
    searchAllAction.attributes = UIMenuElementAttributesKeepsMenuPresented;

    UIAction *nextAction = [UIAction actionWithTitle:@"Next Provider"
                                               image:[UIImage systemImageNamed:@"chevron.right"]
                                          identifier:nil
                                             handler:^(__unused UIAction *a) {
        stepLyricsProvider(+1, weakAnchor);
    }];
    nextAction.attributes = UIMenuElementAttributesKeepsMenuPresented;
    if (!enabled.count) nextAction.attributes |= UIMenuElementAttributesDisabled;

    UIMenuOptions paletteOpts = UIMenuOptionsDisplayInline;
    if (@available(iOS 17.0, *)) {
        paletteOpts |= UIMenuOptionsDisplayAsPalette;
    }
    UIMenu *quickControls = [UIMenu menuWithTitle:@""
                                            image:nil
                                       identifier:nil
                                          options:paletteOpts
                                         children:@[prevAction, searchAllAction, nextAction]];
    if (@available(iOS 16.0, *)) {
        quickControls.preferredElementSize = UIMenuElementSizeSmall;
    }

    // 2) Inline list of all enabled lyrics providers + Native Spotify with live active checkmark.
    NSMutableArray<UIMenuElement *> *providerActions = [NSMutableArray arrayWithCapacity:enabled.count + 1];
    for (NSUInteger i = 0; i < enabled.count; i++) {
        NSString *key = enabled[i];
        SGLyricsProvider *prov = SGLyricsProviderFor(key);
        NSString *name = prov.name ?: key;
        BOOL isActive = ([activeKey isEqualToString:key] ||
                         ([key isEqualToString:@"spicy"] && [activeKey isEqualToString:@"apple_music"]));
        UIAction *act = [UIAction actionWithTitle:name
                                            image:[UIImage systemImageNamed:@"text.quote"]
                                       identifier:nil
                                          handler:^(__unused UIAction *a) {
            NSString *cur = SGKaraokePlayingTrack();
            if (!cur.length) return;
            sg_lastQuickSwitchedTrackID = cur;
            sg_lastQuickSwitchedProviderKey = key;
            SGPlayFeedback(SGFeedbackToggle);
            SGLyricsSwitchProviderForTrack(cur, key);
        }];
        act.subtitle = [NSString stringWithFormat:@"#%lu · %@", (unsigned long)(i + 1), prov.tierBadge ?: @"LRC"];
        act.state = isActive ? UIMenuElementStateOn : UIMenuElementStateOff;
        [providerActions addObject:act];
    }

    UIAction *spotifyNative = [UIAction actionWithTitle:@"Spotify (Native)"
                                                  image:[UIImage systemImageNamed:@"music.note"]
                                             identifier:nil
                                                handler:^(__unused UIAction *a) {
        NSString *cur = SGKaraokePlayingTrack();
        if (!cur.length) return;
        sg_lastQuickSwitchedTrackID = cur;
        sg_lastQuickSwitchedProviderKey = @"spotify";
        SGPlayFeedback(SGFeedbackToggle);
        SGLyricsSwitchProviderForTrack(cur, @"spotify");
    }];
    spotifyNative.subtitle = @"Built-in catalog";
    spotifyNative.state = [activeKey isEqualToString:@"spotify"] ? UIMenuElementStateOn : UIMenuElementStateOff;
    [providerActions addObject:spotifyNative];

    UIMenu *providersSection = [UIMenu menuWithTitle:@""
                                               image:nil
                                          identifier:nil
                                             options:UIMenuOptionsDisplayInline
                                            children:providerActions];

    // 3) Reset to Auto action.
    NSString *resetSubtitle = @"Follow priority waterfall";
    if (overrideKey.length) {
        NSString *pinnedName = [overrideKey isEqualToString:@"spotify"]
            ? @"Spotify (Native)"
            : (SGLyricsProviderFor(overrideKey).name ?: overrideKey);
        resetSubtitle = [NSString stringWithFormat:@"Currently pinned to %@", pinnedName];
    }
    UIAction *resetAuto = [UIAction actionWithTitle:@"Reset to Auto"
                                              image:[UIImage systemImageNamed:@"arrow.counterclockwise"]
                                         identifier:nil
                                            handler:^(__unused UIAction *a) {
        NSString *cur = SGKaraokePlayingTrack();
        if (!cur.length) return;
        sg_lastQuickSwitchedTrackID = cur;
        sg_lastQuickSwitchedProviderKey = nil;
        SGPlayFeedback(SGFeedbackToggle);
        SGLyricsSwitchProviderForTrack(cur, nil);
    }];
    resetAuto.subtitle = resetSubtitle;
    UIMenu *resetSection = [UIMenu menuWithTitle:@""
                                           image:nil
                                      identifier:nil
                                         options:UIMenuOptionsDisplayInline
                                        children:@[resetAuto]];

    return @[quickControls, providersSection, resetSection];
}

static void installLiveLyricsMenuObserverOnce(void) {
    if (sg_lyricsMenuObserverInstalled) return;
    sg_lyricsMenuObserverInstalled = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:SGLyricsStatusDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        UIButton *btn = sg_liveMoreButton;
        if (btn && btn.window) {
            refreshVisibleLyricsSourceMenu(btn);
        }
    }];
}

UIMenu *SGRPlayerBuildMoreMenu(UIView *anchorButton, UIView *nativeMoreButton) {
    if ([anchorButton isKindOfClass:UIButton.class]) {
        sg_liveMoreButton = (UIButton *)anchorButton;
    }
    installLiveLyricsMenuObserverOnce();

    __weak UIView *weakAnchor = anchorButton;
    __weak UIView *weakNative = nativeMoreButton;

    UIDeferredMenuElement *provider = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        BOOL lyricsOpen = SGRPlayerLyricsOpen();
        BOOL queueOpen = SGRPlayerQueueOpen();
        NSString *hapticsStatus = SGMusicHapticsMenuStatus();
        BOOL musicHapticsOn = ![hapticsStatus isEqualToString:@"Off"];
        BOOL sleepOn = SGRSleepTimerActive();
        NSString *dspSummary = SGDSPSummary();
        NSString *playingTrackID = SGKaraokePlayingTrack();
        NSString *lyricsSourceStatus = SGLyricsCurrentSourceSummary(playingTrackID);
        NSString *lyricsTimingStatus = SGLyricsTimingOffsetMenuSummary(playingTrackID);
        BOOL timingAdjusted = (SGLyricsEffectiveTimingOffsetMs(playingTrackID) != 0);

        // Top 3-icon native palette bar (Lyrics, Queue, Share — icons only).
        UIAction *quickLyrics = [UIAction actionWithTitle:@"Lyrics"
                                                    image:[UIImage systemImageNamed:(lyricsOpen ? @"quote.bubble.fill" : @"quote.bubble")]
                                               identifier:nil
                                                  handler:^(__unused UIAction *a) {
            SGRPlayerToggleLyrics();
        }];
        UIAction *quickQueue = [UIAction actionWithTitle:@"Queue"
                                                   image:[UIImage systemImageNamed:@"list.bullet"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            SGRPlayerToggleQueue();
        }];
        UIAction *quickShare = [UIAction actionWithTitle:@"Share"
                                                   image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            shareCurrentTrack(weakAnchor);
        }];
        if (lyricsOpen) quickLyrics.state = UIMenuElementStateOn;
        if (queueOpen) quickQueue.state = UIMenuElementStateOn;

        UIMenuOptions quickOpts = UIMenuOptionsDisplayInline;
        if (@available(iOS 17.0, *)) {
            quickOpts |= UIMenuOptionsDisplayAsPalette;
        }
        UIMenu *quickRow = [UIMenu menuWithTitle:@""
                                           image:nil
                                      identifier:nil
                                         options:quickOpts
                                        children:@[quickLyrics, quickQueue, quickShare]];
        if (@available(iOS 16.0, *)) {
            quickRow.preferredElementSize = UIMenuElementSizeSmall;
        }

        // Native Lyrics Source submenu with keepsMenuPresented Prev / Search All / Next palette
        // and inline enabled provider list + Reset to Auto.
        UIDeferredMenuElement *lyricsSourceDeferred = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^done)(NSArray<UIMenuElement *> *)) {
            done(buildLyricsSourceSubmenuChildren(weakAnchor));
        }];
        UIMenu *lyricsSourceMenu = [UIMenu menuWithTitle:@"Lyrics Source"
                                                   image:[UIImage systemImageNamed:@"text.quote"]
                                              identifier:kSGRLyricsSourceMenuID
                                                 options:0
                                                children:@[lyricsSourceDeferred]];
        lyricsSourceMenu.subtitle = lyricsSourceStatus;

        UIAction *lyricsTiming = [UIAction actionWithTitle:@"Lyrics Timing"
                                                     image:[UIImage systemImageNamed:@"timer"]
                                                identifier:nil
                                                   handler:^(__unused UIAction *a) {
            SGRPlayerPresentLyricsTimingTray();
        }];
        lyricsTiming.subtitle = lyricsTimingStatus;
        lyricsTiming.state = timingAdjusted ? UIMenuElementStateOn : UIMenuElementStateOff;

        UIAction *audioRoute = [UIAction actionWithTitle:@"Audio Route & Quality"
                                                   image:[UIImage systemImageNamed:@"hifispeaker.fill"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            SGRPlayerPresentAudioRoutePopover();
        }];

        UIAction *dsp = [UIAction actionWithTitle:@"Audio Effects"
                                            image:[UIImage systemImageNamed:@"waveform"]
                                       identifier:nil
                                          handler:^(__unused UIAction *a) {
            presentModalNav(SGDSPSettingsPage(), NO);
        }];
        dsp.subtitle = dspSummary;

        UIAction *haptics = [UIAction actionWithTitle:@"Music Haptics"
                                                image:[UIImage systemImageNamed:@"iphone.radiowaves.left.and.right"]
                                           identifier:nil
                                              handler:^(__unused UIAction *a) {
            SGPlayFeedback(SGFeedbackSheet);
            presentModalNav(SGMusicHapticsSettingsPage(), YES);
        }];
        haptics.subtitle = hapticsStatus;
        haptics.state = musicHapticsOn ? UIMenuElementStateOn : UIMenuElementStateOff;

        UIAction *sleep = [UIAction actionWithTitle:@"Sleep Timer"
                                              image:[UIImage systemImageNamed:@"moon.fill"]
                                         identifier:nil
                                            handler:^(__unused UIAction *a) {
            SGRPlayerPresentSleepTimerPicker(weakAnchor);
        }];
        sleep.subtitle = sleepOn ? SGRSleepTimerSummary() : @"Off";
        sleep.state = sleepOn ? UIMenuElementStateOn : UIMenuElementStateOff;

        // Native Spotify track options fallback section.
        UIAction *native = [UIAction actionWithTitle:@"Spotify Track Options"
                                               image:[UIImage systemImageNamed:@"ellipsis.circle"]
                                          identifier:nil
                                             handler:^(__unused UIAction *a) {
            fireNativeMore(weakNative);
        }];
        native.subtitle = @"Add to Playlist, Queue & more";
        UIMenu *fallbackSection = [UIMenu menuWithTitle:@""
                                                  image:nil
                                             identifier:nil
                                                options:UIMenuOptionsDisplayInline
                                               children:@[native]];

        NSMutableArray<UIMenuElement *> *menuItems = [NSMutableArray arrayWithArray:@[
            quickRow, lyricsSourceMenu, lyricsTiming, audioRoute, dsp, haptics, sleep,
        ]];
        SGCanvasManager *cm = [SGCanvasManager shared];
        if (SGCanvasEnabled() && cm.currentAsset) {
            BOOL pinned = [cm isCurrentAssetPinned];
            UIAction *pinArt = [UIAction actionWithTitle:(pinned ? @"Unpin Animated Artwork" : @"Pin Animated Artwork")
                                                   image:[UIImage systemImageNamed:(pinned ? @"pin.slash.fill" : @"pin.fill")]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
                SGPlayFeedback(SGFeedbackAdd);
                [[SGCanvasManager shared] togglePinCurrentAssetWithCompletion:nil];
            }];
            pinArt.subtitle = pinned ? @"Saved permanently" : @"Save offline (exempt from cache limit)";
            if (pinned) pinArt.state = UIMenuElementStateOn;
            [menuItems addObject:pinArt];
        }
        [menuItems addObject:fallbackSection];

        completion(menuItems);
    }];

    return [UIMenu menuWithChildren:@[provider]];
}
