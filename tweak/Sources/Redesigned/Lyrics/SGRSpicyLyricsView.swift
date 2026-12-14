// Native Swift Spicy Lyrics Renderer (lean & battery-safe for iPhone 12 Pro and ProMotion displays).
//
// Visual choreography:
//   - Indivisible joined-syllable word-cluster layout (no mid-word wrapping across lines like no-one / si-tting)
//   - Exact CoreText glyph-bounds CAGradientLayer sweep masks (monotone cubic across joined syllables,
//     keeping unsung words on the active line dimmed at ~0.35 alpha until swept)
//   - Rise-and-settle bell envelope (sin(progress * .pi) eased curve: lifts up to -3.5pt & 1.04x scale,
//     then settles smoothly back down to 0pt / 1.0x as each syllable finishes)
//   - Multi-layered additive CALayer text bloom (crisp white core glow + soft warm-white outer aura),
//     scaled by Effects & Glow Strength (0.0x–1.6x), dropping to 0 GPU shadow cost once settled
//   - Smooth dim + scale distance falloff (0.94x -> 0.88x) on surrounding lines with ZERO per-line blur layers
//   - Graceful customizable scroll curve (~0.75s critically-damped glide default) + ~35ms per-row wave stagger
//   - Synthesized progressive 3-dot instrumental indicator on all >= 2.2s gaps (dot 1 -> 2 -> 3 illumination +
//     sinusoidal wave bobbing) with smooth final ~350ms shrink/fade + row-height collapse into incoming line
//   - Strict viewport virtualization: only ~5–7 visible lines are mounted & animated; offscreen lines freeze

import UIKit
import QuartzCore
import CoreText

// MARK: - Data Source / Host Delegate Protocol (bridged cleanly to Objective-C)

@objc(SGRSpicyLyricsHostDelegate)
public protocol SGRSpicyLyricsHostDelegate: AnyObject {
    @objc func spicyLyricsCurrentTrackID() -> String?
    @objc func spicyLyricsCurrentPositionMs() -> Int
    @objc func spicyLyricsIsPaused() -> Bool
    @objc(spicyLyricsDocumentForTrackID:)
    func spicyLyricsDocument(forTrackID trackID: String) -> SGSpicyLyricDocument?
    @objc(spicyLyricsAttributionForTrackID:)
    func spicyLyricsAttribution(forTrackID trackID: String) -> String?
    @objc(spicyLyricsIsFetchingForTrackID:)
    func spicyLyricsIsFetching(forTrackID trackID: String) -> Bool
    @objc(spicyLyricsDidExhaustForTrackID:)
    func spicyLyricsDidExhaust(forTrackID trackID: String) -> Bool
    @objc func spicyLyricsRequestRefresh()
    @objc func spicyLyricsShouldShowAttribution() -> Bool
    @objc func spicyLyricsShouldSimulateWords() -> Bool
    /// 0 = Spicy Lyrics (default), 1 = Normal stock-style flat lyrics
    @objc func spicyLyricsRendererMode() -> Int
    /// 0 = Syllable > Word > Line (default), 1 = Word > Line, 2 = Line Sync Only
    @objc func spicyLyricsSyncPriority() -> Int
    /// 0 = Slow & Graceful (~0.75s, default), 1 = Balanced (~0.52s), 2 = Snappy (~0.34s)
    @objc func spicyLyricsScrollSpeed() -> Int
    /// Multiplier: 0.0 (Off), 0.55 (Subtle), 1.0 (Spicy default), 1.6 (Extra Eyecandy)
    @objc func spicyLyricsEffectStrength() -> Double
    /// Default ON: synthesizes wavy 3-dot waiting indicator on all >= 2.2s vocal gaps
    @objc func spicyLyricsShouldShowInstrumentalDots() -> Bool
    @objc func spicyLyricsShouldShowPronunciation() -> Bool
    @objc func spicyLyricsShouldShowTranslation() -> Bool
    /// Array of NSNumber: 0 = lyrics, 1 = pronunciation, 2 = translation (largest first).
    @objc func spicyLyricsTextOrder() -> [NSNumber]
    @objc func spicyLyricsTogglePronunciation()
    @objc func spicyLyricsToggleTranslation()
    @objc func spicyLyricsIsPowerThrottled() -> Bool
    @objc func spicyLyricsIsAppBackgrounded() -> Bool
    @objc func spicyLyricsIsReduceMotionEnabled() -> Bool
    @objc func spicyLyricsTransitionEndTime() -> CFTimeInterval
    @objc(spicyLyricsDidTapSeekToMs:)
    func spicyLyricsDidTapSeek(toMs ms: Int)
    @objc func spicyLyricsDidTriggerHaptic()
    @objc(spicyLyricsDidLongPressLineAtIndex:lineText:)
    func spicyLyricsDidLongPressLine(atIndex index: Int, lineText: String)
}

// MARK: - Choreography Configuration Snapshot

private enum SpicyRendererStyle: Int {
    case spicy = 0
    case normal = 1
}

private enum SpicySyncPriorityMode: Int {
    case syllable = 0
    case word = 1
    case line = 2
}

private enum SpicyScrollPreset: Int {
    case slowGraceful = 0
    case balanced = 1
    case snappy = 2

    var springOmega: CGFloat {
        switch self {
        case .slowGraceful: return 7.4   // ~0.75s smooth critically-damped glide
        case .balanced:     return 10.6  // ~0.52s balanced glide
        case .snappy:       return 16.0  // ~0.34s crisp response
        }
    }
}

private struct SpicyChoreographyConfig: Equatable {
    let rendererStyle: SpicyRendererStyle
    let syncPriority: SpicySyncPriorityMode
    let scrollPreset: SpicyScrollPreset
    let effectStrength: Double
    let showInstrumentalDots: Bool
    let simulateWords: Bool

    static func current(from delegate: SGRSpicyLyricsHostDelegate?) -> SpicyChoreographyConfig {
        let style = SpicyRendererStyle(rawValue: delegate?.spicyLyricsRendererMode() ?? 0) ?? .spicy
        let sync = SpicySyncPriorityMode(rawValue: delegate?.spicyLyricsSyncPriority() ?? 0) ?? .syllable
        let scroll = SpicyScrollPreset(rawValue: delegate?.spicyLyricsScrollSpeed() ?? 0) ?? .slowGraceful
        let rawStrength = delegate?.spicyLyricsEffectStrength() ?? 1.0
        let strength = style == .normal ? 0.0 : max(0.0, min(1.8, rawStrength))
        let dots = (style == .spicy) && (delegate?.spicyLyricsShouldShowInstrumentalDots() ?? true)
        let sim = (style == .spicy) && (delegate?.spicyLyricsShouldSimulateWords() ?? false)
        return SpicyChoreographyConfig(
            rendererStyle: style,
            syncPriority: style == .normal ? .line : sync,
            scrollPreset: scroll,
            effectStrength: strength,
            showInstrumentalDots: dots,
            simulateWords: sim
        )
    }
}

// MARK: - Direction & Bidi Helpers

private func sgIsRightToLeftText(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
        let v = scalar.value
        if (0x0590...0x08FF).contains(v) || (0xFB1D...0xFDFF).contains(v) ||
           (0xFE70...0xFEFF).contains(v) || (0x10800...0x10FFF).contains(v) ||
           (0x1E800...0x1EFFF).contains(v) {
            return true
        }
        if CharacterSet.letters.contains(scalar) {
            return false
        }
    }
    return false
}

// MARK: - Precomputed Off-Thread Layout Models

private struct SpicySyllablePlacement {
    let frame: CGRect
    let glyphMinX: CGFloat
    let glyphMaxX: CGFloat
    let clusterId: Int
}

private struct SpicyGroupLayout {
    let syllablePlacements: [SpicySyllablePlacement]
    let romanPlacements: [SpicySyllablePlacement]
    let romanPlainFrame: CGRect?
    let height: CGFloat
    let isRTL: Bool
}

private struct SpicyLineLayout {
    let top: CGFloat
    let height: CGFloat
    let alignRight: Bool
    let leadFont: UIFont
    let romanFont: UIFont?
    let transFont: UIFont?
    let bgLeadFont: UIFont
    let bgRomanFont: UIFont?
    let leadLayout: SpicyGroupLayout
    let leadTop: CGFloat
    let translationFrame: CGRect?
    let bgLayouts: [(top: CGFloat, layout: SpicyGroupLayout)]
}

private struct SpicyBreakSlot {
    let startMs: Int
    let endMs: Int
    let beforeLine: Int
    let baseY: CGFloat
    let rowHeight: CGFloat
    let alignRight: Bool
}

private struct SpicyDocumentLayout {
    let width: CGFloat
    let lines: [SpicyLineLayout]
    let breakSlots: [SpicyBreakSlot]
    let footerTop: CGFloat
    let contentHeight: CGFloat
    let anchorRatio: CGFloat
}

// MARK: - Layout Engine (Thread-Safe CoreText Word-Cluster & Exact Glyph Measurement)

private enum SpicyLayoutBuilder {
    static let rowTighten: CGFloat = 2.0
    static let bgScale: CGFloat = 0.66
    static let bgGap: CGFloat = 4.0
    static let partGap: CGFloat = 5.0
    static let breakMinDurationMs: Int = 2200   // All >= 2.2s vocal gaps synthesize wavy 3-dot indicator

    private struct SyllableMetrics {
        let advanceWidth: CGFloat
        let rightOverhang: CGFloat
        let inkMinX: CGFloat
        let inkMaxX: CGFloat
    }

    private static func measureSingleSyllable(_ text: String, font: UIFont) -> SyllableMetrics {
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let ctLine = CTLineCreateWithAttributedString(attr as CFAttributedString)
        let typoW = max(1.0, CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
        let img = CTLineGetImageBounds(ctLine, nil)
        if !img.isNull && !img.isEmpty && img.width.isFinite && img.width > 0.2 {
            let minX = max(0.0, floor(img.minX * 2.0) * 0.5)
            let maxX = max(minX + 1.0, ceil(img.maxX * 2.0) * 0.5)
            let overhang = max(0.0, maxX - typoW)
            return SyllableMetrics(advanceWidth: typoW, rightOverhang: overhang, inkMinX: minX, inkMaxX: maxX)
        }
        let ceiled = ceil(typoW)
        return SyllableMetrics(advanceWidth: typoW, rightOverhang: 0.0, inkMinX: 0.0, inkMaxX: ceiled)
    }

    /// Groups joined syllables (`joinedToPrevious` or `prev.isPartOfWord`) into indivisible word clusters
    /// so words never break mid-word across lines (`no-one`, `si-tting`), while computing exact CoreText
    /// glyph bounds for sub-point sweep alignment.
    private static func flowSyllableClusters(
        syllables: [SGSpicySyllable],
        font: UIFont,
        maxWidth: CGFloat,
        topOffset: CGFloat,
        lineH: CGFloat,
        rowStep: CGFloat,
        isRTL: Bool,
        alignRight: Bool
    ) -> (placements: [SpicySyllablePlacement], bottom: CGFloat) {
        guard !syllables.isEmpty else { return ([], topOffset) }

        let spaceAttr = NSAttributedString(string: " ", attributes: [.font: font])
        let spaceLine = CTLineCreateWithAttributedString(spaceAttr as CFAttributedString)
        let spaceW = max(3.0, ceil(CGFloat(CTLineGetTypographicBounds(spaceLine, nil, nil, nil))))

        // 1. Group contiguous joined syllables into indivisible word clusters
        var wordRanges: [Range<Int>] = []
        var clusterStart = 0
        for i in 1..<syllables.count {
            let isJoined = syllables[i].joinedToPrevious || syllables[i - 1].isPartOfWord
            if !isJoined {
                wordRanges.append(clusterStart..<i)
                clusterStart = i
            }
        }
        wordRanges.append(clusterStart..<syllables.count)

        // 2. Measure exact kerning-aware syllable advances and optical glyph bounds per word cluster
        var metrics = Array(repeating: SyllableMetrics(advanceWidth: 1, rightOverhang: 0, inkMinX: 0, inkMaxX: 1), count: syllables.count)
        for range in wordRanges {
            if !isRTL && range.count > 1 {
                let clusterStr = syllables[range].map(\.text).joined()
                let clusterAttr = NSAttributedString(string: clusterStr, attributes: [.font: font])
                let clusterCT = CTLineCreateWithAttributedString(clusterAttr as CFAttributedString)
                var utf16Cursor = 0
                for idx in range {
                    let sText = syllables[idx].text
                    let uLen = (sText as NSString).length
                    let x0 = CTLineGetOffsetForStringIndex(clusterCT, utf16Cursor, nil)
                    let x1 = CTLineGetOffsetForStringIndex(clusterCT, utf16Cursor + uLen, nil)
                    utf16Cursor += uLen
                    let adv = max(1.0, abs(x1 - x0))
                    let single = measureSingleSyllable(sText, font: font)
                    let clampedMin = min(adv - 0.5, single.inkMinX)
                    let clampedMax = max(clampedMin + 1.0, min(adv + single.rightOverhang, single.inkMaxX))
                    metrics[idx] = SyllableMetrics(
                        advanceWidth: adv,
                        rightOverhang: single.rightOverhang,
                        inkMinX: max(0.0, clampedMin),
                        inkMaxX: clampedMax
                    )
                }
            } else {
                for idx in range {
                    metrics[idx] = measureSingleSyllable(syllables[idx].text, font: font)
                }
            }
        }

        // 3. Flow indivisible word clusters across rows
        struct RawItem {
            let x: CGFloat
            let advanceW: CGFloat
            let overhangW: CGFloat
            let inkMinX: CGFloat
            let inkMaxX: CGFloat
            let row: Int
            let clusterId: Int
        }

        var rawItems: [RawItem] = []
        rawItems.reserveCapacity(syllables.count)

        var x: CGFloat = 0
        var row = 0
        var nextClusterId = 0

        for (wIdx, range) in wordRanges.enumerated() {
            let clusterAdvWidth = range.reduce(CGFloat(0)) { $0 + metrics[$1].advanceWidth }
            let lastOverhang = metrics[range.upperBound - 1].rightOverhang
            let clusterVisualWidth = clusterAdvWidth + lastOverhang
            var lead: CGFloat = (x > 0 && wIdx > 0) ? spaceW : 0

            if clusterVisualWidth <= maxWidth {
                // Indivisible word cluster: wrap the entire word together if it doesn't fit on this row
                if x > 0 && (x + lead + clusterVisualWidth > maxWidth) {
                    row += 1
                    x = 0
                    lead = 0
                }
                x += lead
                let cid = nextClusterId
                nextClusterId += 1
                for idx in range {
                    let m = metrics[idx]
                    rawItems.append(RawItem(
                        x: x,
                        advanceW: m.advanceWidth,
                        overhangW: m.rightOverhang,
                        inkMinX: m.inkMinX,
                        inkMaxX: m.inkMaxX,
                        row: row,
                        clusterId: cid
                    ))
                    x += m.advanceWidth
                }
            } else {
                // Oversized cluster (> maxWidth, e.g. long unspaced CJK sentence or ultra-long compound word):
                // give alphabetic words a fresh line first, then wrap cleanly only at syllable boundaries reaching maxWidth.
                let clusterText = syllables[range].map(\.text).joined()
                if x > 0 && !SGSpicyLyricsParser.containsUnspacedScript(clusterText) {
                    row += 1
                    x = 0
                    lead = 0
                }
                x += lead
                var cid = nextClusterId
                nextClusterId += 1
                for idx in range {
                    let m = metrics[idx]
                    if x > 0 && (x + m.advanceWidth > maxWidth) {
                        row += 1
                        x = 0
                        cid = nextClusterId
                        nextClusterId += 1
                    }
                    rawItems.append(RawItem(
                        x: x,
                        advanceW: m.advanceWidth,
                        overhangW: m.rightOverhang,
                        inkMinX: m.inkMinX,
                        inkMaxX: m.inkMaxX,
                        row: row,
                        clusterId: cid
                    ))
                    x += m.advanceWidth
                }
            }
        }

        let rowCount = row + 1
        var rects: [CGRect] = rawItems.map {
            let baseW = isRTL ? ceil($0.advanceW) : $0.advanceW
            return CGRect(x: $0.x, y: topOffset + CGFloat($0.row) * rowStep, width: max(1.0, baseW), height: lineH)
        }
        settleRowAlignment(&rects, rows: rawItems.map(\.row), rowCount: rowCount, maxWidth: maxWidth, isRTL: isRTL, alignRight: alignRight)

        var placements: [SpicySyllablePlacement] = []
        placements.reserveCapacity(rawItems.count)
        for i in 0..<rawItems.count {
            let item = rawItems[i]
            var frame = rects[i]
            if !isRTL {
                // Expand clear UILabel width slightly to accommodate ceil + glyph overhang without shifting siblings
                frame.size.width = max(1.0, ceil(item.advanceW + item.overhangW))
            }
            let gMin = max(0.0, min(frame.size.width - 0.5, isRTL ? (frame.size.width - item.inkMaxX) : item.inkMinX))
            let gMax = max(gMin + 0.5, min(frame.size.width, isRTL ? (frame.size.width - item.inkMinX) : item.inkMaxX))
            placements.append(SpicySyllablePlacement(
                frame: frame,
                glyphMinX: gMin,
                glyphMaxX: gMax,
                clusterId: item.clusterId
            ))
        }

        let bottom = topOffset + CGFloat(rowCount - 1) * rowStep + lineH
        return (placements, bottom)
    }

    static func measureGroup(
        syllables: [SGSpicySyllable],
        font: UIFont,
        romanSyllables: [SGSpicySyllable],
        romanPlain: String?,
        romanFont: UIFont?,
        maxWidth: CGFloat,
        alignRight: Bool
    ) -> SpicyGroupLayout {
        let joinedText = syllables.map(\.text).joined()
        let isRTL = sgIsRightToLeftText(joinedText)
        let lineH = ceil(font.lineHeight)
        let rowStep = max(14, lineH - rowTighten)

        let leadFlow = flowSyllableClusters(
            syllables: syllables,
            font: font,
            maxWidth: maxWidth,
            topOffset: 0,
            lineH: lineH,
            rowStep: rowStep,
            isRTL: isRTL,
            alignRight: alignRight
        )
        var currentBottom: CGFloat = syllables.isEmpty ? 0 : leadFlow.bottom

        // Optional Romanization / Pronunciation sub-row
        var romPlacements: [SpicySyllablePlacement] = []
        var romPlainRect: CGRect? = nil

        if let rFont = romanFont {
            if !romanSyllables.isEmpty {
                let rTop = currentBottom + 2
                let rLineH = ceil(rFont.lineHeight)
                let rStep = max(12, rLineH - 2)
                let romFlow = flowSyllableClusters(
                    syllables: romanSyllables,
                    font: rFont,
                    maxWidth: maxWidth,
                    topOffset: rTop,
                    lineH: rLineH,
                    rowStep: rStep,
                    isRTL: false,
                    alignRight: alignRight
                )
                romPlacements = romFlow.placements
                currentBottom = romFlow.bottom
            } else if let plain = romanPlain, !plain.isEmpty {
                let rTop = currentBottom + 2
                let bounds = (plain as NSString).boundingRect(
                    with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: rFont],
                    context: nil
                )
                let h = ceil(bounds.height)
                romPlainRect = CGRect(x: 0, y: rTop, width: maxWidth, height: h)
                currentBottom = rTop + h
            }
        }

        return SpicyGroupLayout(
            syllablePlacements: leadFlow.placements,
            romanPlacements: romPlacements,
            romanPlainFrame: romPlainRect,
            height: currentBottom,
            isRTL: isRTL
        )
    }

    private static func settleRowAlignment(
        _ rects: inout [CGRect],
        rows: [Int],
        rowCount: Int,
        maxWidth: CGFloat,
        isRTL: Bool,
        alignRight: Bool
    ) {
        if isRTL {
            for i in 0..<rects.count {
                rects[i].origin.x = maxWidth - rects[i].maxX
            }
        }
        for r in 0..<rowCount {
            var extent = CGRect.null
            for i in 0..<rects.count where rows[i] == r {
                extent = extent.union(rects[i])
            }
            guard !extent.isNull else { continue }
            let shift = alignRight ? (maxWidth - extent.maxX) : (-extent.minX)
            if abs(shift) < 0.01 { continue }
            if alignRight && shift < 0 { continue }
            if !alignRight && shift > 0 { continue }
            for i in 0..<rects.count where rows[i] == r {
                rects[i].origin.x += shift
            }
        }
    }

    static func buildDocumentLayout(
        document: SGSpicyLyricDocument,
        viewportSize: CGSize,
        margin: CGFloat,
        baseFontSize: CGFloat,
        lineGap: CGFloat,
        showPronunciation: Bool,
        showTranslation: Bool,
        textOrder: [Int],
        showInstrumentalDots: Bool,
        isNormalMode: Bool,
        attributionText: String?
    ) -> SpicyDocumentLayout {
        let maxWidth = max(120, viewportSize.width - margin * 2)
        let anchorRatio: CGFloat = 0.27

        // Determine font hierarchy from textOrder (0=lyrics, 1=pronunciation, 2=translation)
        let sizes: [CGFloat] = [baseFontSize, round(baseFontSize * 0.65), round(baseFontSize * 0.54)]
        var lyricsFont = UIFont.systemFont(ofSize: baseFontSize, weight: .bold)
        var romanFont: UIFont? = nil
        var transFont: UIFont? = nil

        var activeSlot = 0
        for item in textOrder {
            if item == 1 && !showPronunciation { continue }
            if item == 2 && !showTranslation { continue }
            let pt = sizes[min(activeSlot, sizes.count - 1)]
            activeSlot += 1
            if item == 0 {
                lyricsFont = UIFont.systemFont(ofSize: pt, weight: .bold)
            } else if item == 1 {
                romanFont = UIFont.systemFont(ofSize: pt, weight: .semibold)
            } else if item == 2 {
                transFont = UIFont.systemFont(ofSize: pt, weight: .semibold)
            }
        }

        let bgLeadFont = UIFont.systemFont(ofSize: round(lyricsFont.pointSize * bgScale), weight: .bold)
        let bgRomanFont = romanFont.map { UIFont.systemFont(ofSize: round($0.pointSize * bgScale), weight: .semibold) }
        let dynamicBreakRowHeight = round(ceil(lyricsFont.lineHeight) * 0.96 + lineGap * 0.65)

        var yCursor: CGFloat = round(viewportSize.height * anchorRatio)
        var lineLayouts: [SpicyLineLayout] = []
        lineLayouts.reserveCapacity(document.lines.count)
        var breakSlots: [SpicyBreakSlot] = []

        var sungToMs = 0
        let isTimed = (document.syncType != .none)

        for (idx, line) in document.lines.enumerated() {
            let leadText = line.lead.plainText
            let isRTL = sgIsRightToLeftText(leadText)
            let alignRight = isNormalMode ? isRTL : (line.isOppositeAligned != isRTL)

            // Standalone background vocal lines tuck slightly closer to the preceding lead line
            if !isNormalMode && line.isBackgroundLine && idx > 0 {
                yCursor = max(0, yCursor - lineGap * 0.42)
            }

            // Synthesize dynamic inline 3-dot instrumental slot for any gap >= 2.2s (before line 0 or between lines).
            // Row height expands dynamically during the break and collapses smoothly to 0pt over the final ~350ms
            // so no permanent dead blank space or 1-frame scroll jump ever occurs.
            if isTimed && showInstrumentalDots && !isNormalMode && (line.startTimeMs - sungToMs >= breakMinDurationMs) {
                breakSlots.append(SpicyBreakSlot(
                    startMs: sungToMs,
                    endMs: line.startTimeMs,
                    beforeLine: idx,
                    baseY: yCursor,
                    rowHeight: dynamicBreakRowHeight,
                    alignRight: alignRight
                ))
            }
            sungToMs = max(sungToMs, line.sungEndTimeMs)

            let effectiveLeadFont = (!isNormalMode && line.isBackgroundLine) ? bgLeadFont : lyricsFont
            let effectiveRomanFont = (!isNormalMode && line.isBackgroundLine) ? bgRomanFont : romanFont

            let leadGroupLayout = measureGroup(
                syllables: line.lead.syllables,
                font: effectiveLeadFont,
                romanSyllables: effectiveRomanFont != nil ? line.lead.romanizedSyllables : [],
                romanPlain: effectiveRomanFont != nil ? line.lead.romanizedPlain : nil,
                romanFont: effectiveRomanFont,
                maxWidth: maxWidth,
                alignRight: alignRight
            )

            var localY: CGFloat = 0
            let leadTop: CGFloat = 0
            localY += leadGroupLayout.height

            // Attached tucked x-bg vocal tracks
            var bgLayouts: [(top: CGFloat, layout: SpicyGroupLayout)] = []
            for bg in line.backgrounds where !bg.syllables.isEmpty {
                localY += bgGap
                let bgTop = localY
                let measuredBg = measureGroup(
                    syllables: bg.syllables,
                    font: bgLeadFont,
                    romanSyllables: bgRomanFont != nil ? bg.romanizedSyllables : [],
                    romanPlain: bgRomanFont != nil ? bg.romanizedPlain : nil,
                    romanFont: bgRomanFont,
                    maxWidth: maxWidth,
                    alignRight: alignRight
                )
                bgLayouts.append((top: bgTop, layout: measuredBg))
                localY += measuredBg.height
            }

            // Optional translation row
            var transRect: CGRect? = nil
            if let tFont = transFont, let trans = line.translation, !trans.isEmpty {
                localY += partGap
                let bounds = (trans as NSString).boundingRect(
                    with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: tFont],
                    context: nil
                )
                let th = ceil(bounds.height)
                transRect = CGRect(x: 0, y: localY, width: maxWidth, height: th)
                localY += th
            }

            lineLayouts.append(SpicyLineLayout(
                top: yCursor,
                height: localY,
                alignRight: alignRight,
                leadFont: effectiveLeadFont,
                romanFont: effectiveRomanFont,
                transFont: transFont,
                bgLeadFont: bgLeadFont,
                bgRomanFont: bgRomanFont,
                leadLayout: leadGroupLayout,
                leadTop: leadTop,
                translationFrame: transRect,
                bgLayouts: bgLayouts
            ))
            yCursor += localY + lineGap
        }

        let footerTop = yCursor + 12
        var footerHeight: CGFloat = 0
        if let attr = attributionText, !attr.isEmpty {
            let footerFont = UIFont.systemFont(ofSize: 12.5, weight: .medium)
            let rect = (attr as NSString).boundingRect(
                with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: footerFont],
                context: nil
            )
            footerHeight = ceil(rect.height) + 18
        }

        let tailPadding = max(140, round(viewportSize.height * 0.56))
        let totalHeight = footerTop + footerHeight + tailPadding

        return SpicyDocumentLayout(
            width: viewportSize.width,
            lines: lineLayouts,
            breakSlots: breakSlots,
            footerTop: footerTop,
            contentHeight: totalHeight,
            anchorRatio: anchorRatio
        )
    }
}

// MARK: - Syllable View (0.35 Dim Base + Exact Glyph-Bounds Masked Lit Layer + Bell Envelope + Multi-Layer Bloom)

private final class SpicySyllableView: UIView {
    private static let warmAuraCGColor = UIColor(red: 1.0, green: 0.96, blue: 0.88, alpha: 1.0).cgColor

    let syllable: SGSpicySyllable
    let baseFrame: CGRect
    let glyphMinX: CGFloat
    let glyphMaxX: CGFloat
    let clusterId: Int
    let isBackground: Bool

    private let isRTL: Bool
    private let dimLabel: UILabel
    private let auraContainerView: UIView
    private let litLabel: UILabel
    private let maskGradient: CAGradientLayer
    private let solidMaskWidth: CGFloat

    private var configuredFeather: CGFloat = -1
    private var lastFrontierLocal: CGFloat = .nan
    private var lastTranslateY: CGFloat = 0
    private var lastScale: CGFloat = 1
    private var lastInnerGlowOpacity: Float = 0
    private var lastOuterAuraOpacity: Float = 0

    init(
        syllable: SGSpicySyllable,
        placement: SpicySyllablePlacement,
        font: UIFont,
        isRTL: Bool,
        isBackground: Bool,
        isNormalMode: Bool
    ) {
        self.syllable = syllable
        self.baseFrame = placement.frame
        self.glyphMinX = placement.glyphMinX
        self.glyphMaxX = placement.glyphMaxX
        self.clusterId = placement.clusterId
        self.isBackground = isBackground
        self.isRTL = isRTL

        let rect = CGRect(origin: .zero, size: placement.frame.size)
        self.dimLabel = UILabel(frame: rect)
        self.auraContainerView = UIView(frame: rect)
        self.litLabel = UILabel(frame: rect)
        self.maskGradient = CAGradientLayer()
        self.solidMaskWidth = max(4.0, rect.width + 48.0)
        super.init(frame: placement.frame)
        self.isUserInteractionEnabled = false

        // Keep unsung words on the active line dimmed (~0.35 alpha) until the syllable sweep passes over them.
        let dimAlpha: CGFloat = isNormalMode ? 0.42 : (isBackground ? 0.26 : 0.35)
        let litAlpha: CGFloat = isBackground ? 0.88 : 1.0

        configureLabel(dimLabel, text: syllable.text, font: font, color: UIColor(white: 1.0, alpha: dimAlpha), isRTL: isRTL)
        configureLabel(litLabel, text: syllable.text, font: font, color: UIColor(white: 1.0, alpha: litAlpha), isRTL: isRTL)

        auraContainerView.backgroundColor = .clear
        auraContainerView.isUserInteractionEnabled = false
        auraContainerView.clipsToBounds = false
        // Keep masked container hidden while inactive or unsung so Core Animation skips offscreen mask/shadow passes.
        auraContainerView.isHidden = true

        addSubview(dimLabel)
        auraContainerView.addSubview(litLabel)
        addSubview(auraContainerView)

        maskGradient.colors = [
            UIColor.white.cgColor,
            UIColor.white.cgColor,
            UIColor.clear.cgColor,
        ]
        maskGradient.startPoint = CGPoint(x: isRTL ? 1.0 : 0.0, y: 0.5)
        maskGradient.endPoint = CGPoint(x: isRTL ? 0.0 : 1.0, y: 0.5)
        configureMaskFeather(10.0)
        litLabel.layer.mask = maskGradient

        // Stage 1 additive bloom: crisp white inner core glow on litLabel.layer
        litLabel.layer.shadowColor = UIColor.white.cgColor
        litLabel.layer.shadowOffset = .zero
        litLabel.layer.shadowOpacity = 0
        litLabel.layer.shadowRadius = 5

        // Stage 2 additive bloom: wide warm-white outer aura on auraContainerView.layer
        // (derived from the masked silhouette of litLabel, so unsung characters cast zero aura!)
        auraContainerView.layer.shadowColor = Self.warmAuraCGColor
        auraContainerView.layer.shadowOffset = .zero
        auraContainerView.layer.shadowOpacity = 0
        auraContainerView.layer.shadowRadius = 14

        updateSweepFrontier(groupFrontierX: isRTL ? .greatestFiniteMagnitude : -.greatestFiniteMagnitude, feather: 10.0, fullyFilled: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configureLabel(_ label: UILabel, text: String, font: UIFont, color: UIColor, isRTL: Bool) {
        label.font = font
        label.textColor = color
        label.backgroundColor = .clear
        label.clipsToBounds = false
        if isRTL {
            let style = NSMutableParagraphStyle()
            style.baseWritingDirection = .rightToLeft
            label.attributedText = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: style,
            ])
        } else {
            label.text = text
        }
    }

    private func configureMaskFeather(_ feather: CGFloat) {
        guard abs(feather - configuredFeather) > 0.1 else { return }
        configuredFeather = feather
        let maskW = solidMaskWidth + feather
        let solidStop = max(0.0, min(0.995, Double(solidMaskWidth / maskW)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskGradient.locations = [0.0, NSNumber(value: solidStop), 1.0]
        CATransaction.commit()
    }

    func setLitVisible(_ visible: Bool) {
        if auraContainerView.isHidden == visible {
            auraContainerView.isHidden = !visible
        }
        if !visible {
            clearGlow()
        }
    }

    func setLitAlpha(_ alpha: CGFloat) {
        if abs(auraContainerView.alpha - alpha) > 0.005 {
            auraContainerView.alpha = alpha
        }
    }

    func setUnsungWaitingState() {
        setLitVisible(false)
        resetTransformAndGlow()
        lastFrontierLocal = .nan
    }

    /// Positions the CAGradientLayer sweep mask against exact screen/group glyph bounds so
    /// adjacent joined syllables share one continuous sub-point gradient frontier.
    func updateSweepFrontier(groupFrontierX: CGFloat, feather: CGFloat, fullyFilled: Bool) {
        configureMaskFeather(feather)
        let w = bounds.width
        let h = bounds.height
        let halfF = feather * 0.5

        let targetLocal: CGFloat
        if fullyFilled {
            targetLocal = isRTL ? (-24.0 - halfF) : (w + 24.0 + halfF)
        } else {
            let rawLocal = groupFrontierX - baseFrame.origin.x
            targetLocal = max(-24.0 - halfF, min(w + 24.0 + halfF, rawLocal))
        }

        guard abs(targetLocal - lastFrontierLocal) > 0.05 || lastFrontierLocal.isNaN else { return }
        lastFrontierLocal = targetLocal

        let maskW = solidMaskWidth + feather
        let maskX: CGFloat
        if isRTL {
            // Solid white covers [maskX + feather, maskX + feather + solidMaskWidth]; fade is [maskX, maskX + feather]
            maskX = targetLocal - halfF
        } else {
            // Solid white covers [maskX, maskX + solidMaskWidth]; fade is [maskX + solidMaskWidth, maskX + maskW]
            maskX = targetLocal - solidMaskWidth - halfF
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskGradient.frame = CGRect(x: maskX, y: -20.0, width: maskW, height: h + 40.0)
        CATransaction.commit()
    }

    /// Rise-and-settle bell envelope (`sin(progress * .pi)` eased curve):
    /// rises smoothly up to `-3.5pt` and `1.04x` scale during vocalization, then settles cleanly
    /// back down to `0pt` / `1.0x` as the syllable finishes instead of staying stuck elevated.
    func updateChoreography(
        nowMs: Double,
        rangeOverride: (startMs: Double, endMs: Double)?,
        isWholeLine: Bool,
        effectStrength: Double,
        reduceMotion: Bool,
        throttled: Bool
    ) {
        if reduceMotion || throttled || effectStrength <= 0.001 {
            resetTransformAndGlow()
            return
        }

        let start = rangeOverride?.startMs ?? Double(syllable.startTimeMs)
        let end = rangeOverride?.endMs ?? Double(syllable.endTimeMs)
        let rawDuration = isWholeLine ? 560.0 : max(85.0, end - start)
        let leadIn = isWholeLine ? 20.0 : 34.0
        let settleTail = isWholeLine ? 180.0 : min(220.0, max(125.0, rawDuration * 0.30))
        let envelopeWindow = max(270.0, rawDuration + leadIn + settleTail)

        let rawProgress = (nowMs - (start - leadIn)) / envelopeWindow
        if rawProgress <= 0.0 || rawProgress >= 1.0 {
            resetTransformAndGlow()
            return
        }

        // Smooth asymmetric bell: prompt vocal attack (~43% crest) and feather-soft zero-velocity landing at 1.0
        let skewedProgress = 1.0 - pow(1.0 - rawProgress, 1.18)
        let sineBell = sin(skewedProgress * .pi)
        let sustained = !isWholeLine && (end - start) >= 680.0 && !syllable.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let bell = sustained ? pow(max(0.0, sineBell), 0.72) : sineBell

        let strength = CGFloat(effectStrength)
        let peakLift: CGFloat
        let peakScaleAdd: CGFloat
        if isWholeLine {
            peakLift = isBackground ? 1.0 : 1.8
            peakScaleAdd = isBackground ? 0.008 : 0.016
        } else if isBackground {
            peakLift = 2.0
            peakScaleAdd = 0.020
        } else if sustained {
            peakLift = 3.8
            peakScaleAdd = 0.046
        } else {
            peakLift = 3.5
            peakScaleAdd = 0.040
        }

        let targetY = -peakLift * strength * CGFloat(bell)
        let targetScale = 1.0 + peakScaleAdd * strength * CGFloat(bell)
        applyTransform(translateY: targetY, scale: targetScale)

        // Multi-layered additive CALayer text bloom on active and sustained syllables
        let roleFactor = isWholeLine ? 0.48 : (isBackground ? 0.42 : (sustained ? 1.24 : 1.0))
        let glowDrive = bell * effectStrength * roleFactor
        if glowDrive > 0.02 {
            applyMultiLayerBloom(drive: glowDrive)
        } else {
            clearGlow()
        }
    }

    func resetTransformAndGlow() {
        applyTransform(translateY: 0, scale: 1.0)
        clearGlow()
    }

    private func applyTransform(translateY: CGFloat, scale: CGFloat) {
        guard abs(translateY - lastTranslateY) > 0.035 || abs(scale - lastScale) > 0.0012 else { return }
        lastTranslateY = translateY
        lastScale = scale
        if abs(translateY) < 0.025 && abs(scale - 1.0) < 0.0008 {
            transform = .identity
        } else {
            transform = CGAffineTransform(translationX: 0, y: translateY).scaledBy(x: scale, y: scale)
        }
    }

    private func applyMultiLayerBloom(drive: Double) {
        let innerOp = Float(min(0.96, max(0.0, drive * 0.68)))
        let outerOp = Float(min(0.80, max(0.0, drive * 0.46)))
        guard abs(innerOp - lastInnerGlowOpacity) > 0.015 || abs(outerOp - lastOuterAuraOpacity) > 0.015 else {
            return
        }
        lastInnerGlowOpacity = innerOp
        lastOuterAuraOpacity = outerOp

        let innerRad = CGFloat(3.5 + min(13.0, drive * 6.5))
        let outerRad = CGFloat(10.0 + min(24.0, drive * 12.0))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        litLabel.layer.shadowOpacity = innerOp
        litLabel.layer.shadowRadius = innerRad
        auraContainerView.layer.shadowOpacity = outerOp
        auraContainerView.layer.shadowRadius = outerRad
        CATransaction.commit()
    }

    private func clearGlow() {
        guard lastInnerGlowOpacity > 0 || lastOuterAuraOpacity > 0 else { return }
        lastInnerGlowOpacity = 0
        lastOuterAuraOpacity = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        litLabel.layer.shadowOpacity = 0
        auraContainerView.layer.shadowOpacity = 0
        CATransaction.commit()
    }
}

// MARK: - Indivisible Word-Cluster Monotone Cubic Sweep (Fritsch-Carlson Hermite Spline)

private final class SpicyWordClusterSweep {
    struct Knot {
        let ms: Double
        var x: Double
        var slope: Double
    }

    let views: [SpicySyllableView]
    let clusterStartMs: Int
    let clusterEndMs: Int
    let mergeAsWholeWord: Bool
    private let isRTL: Bool
    private let originInkX: CGFloat
    private let totalSpan: CGFloat
    private let feather: CGFloat
    private let knots: [Knot]

    init(views: [SpicySyllableView], isRTL: Bool, mergeAsWholeWord: Bool) {
        self.views = views
        self.isRTL = isRTL
        self.mergeAsWholeWord = mergeAsWholeWord

        let first = views[0]
        let last = views[views.count - 1]
        let sMs = first.syllable.startTimeMs
        var eMs = sMs
        for v in views where v.syllable.endTimeMs > eMs {
            eMs = v.syllable.endTimeMs
        }
        self.clusterStartMs = sMs
        self.clusterEndMs = max(sMs, eMs)

        let origX: CGFloat
        let endX: CGFloat
        if isRTL {
            origX = first.baseFrame.origin.x + first.glyphMaxX
            endX = last.baseFrame.origin.x + last.glyphMinX
            self.originInkX = origX
            self.totalSpan = max(1.0, origX - endX)
        } else {
            origX = first.baseFrame.origin.x + first.glyphMinX
            endX = last.baseFrame.origin.x + last.glyphMaxX
            self.originInkX = origX
            self.totalSpan = max(1.0, endX - origX)
        }

        let adaptiveFeather = min(14.0, max(5.0, self.totalSpan * 0.34))
        self.feather = adaptiveFeather
        let halfF = Double(adaptiveFeather * 0.5)
        let spanD = Double(self.totalSpan)

        if mergeAsWholeWord || views.count == 1 {
            let t0 = Double(sMs)
            let t1 = Double(max(sMs + 1, self.clusterEndMs))
            let slope = (spanD + Double(adaptiveFeather)) / max(1.0, t1 - t0)
            self.knots = [
                Knot(ms: t0, x: -halfF, slope: slope),
                Knot(ms: t1, x: spanD + halfF, slope: slope),
            ]
            return
        }

        // Multi-syllable joined word cluster: build exact boundary knots in screen glyph space
        var rawKnots: [Knot] = []
        rawKnots.reserveCapacity(views.count * 2)

        func appendKnot(ms: Double, x: Double) {
            let clampedX = max(-halfF, min(spanD + halfF, x))
            if let prev = rawKnots.last {
                let safeX = max(prev.x, clampedX)
                if ms <= prev.ms + 0.5 {
                    rawKnots[rawKnots.count - 1].x = safeX
                    return
                }
                rawKnots.append(Knot(ms: ms, x: safeX, slope: 0))
            } else {
                rawKnots.append(Knot(ms: ms, x: clampedX, slope: 0))
            }
        }

        for k in 0..<views.count {
            let v = views[k]
            let startX: Double
            if k == 0 {
                startX = -halfF
            } else {
                let prev = views[k - 1]
                let boundaryGroupX: CGFloat
                if isRTL {
                    let prevLeft = prev.baseFrame.origin.x + prev.glyphMinX
                    let curRight = v.baseFrame.origin.x + v.glyphMaxX
                    boundaryGroupX = (prevLeft + curRight) * 0.5
                    startX = Double(origX - boundaryGroupX)
                } else {
                    let prevRight = prev.baseFrame.origin.x + prev.glyphMaxX
                    let curLeft = v.baseFrame.origin.x + v.glyphMinX
                    boundaryGroupX = (prevRight + curLeft) * 0.5
                    startX = Double(boundaryGroupX - origX)
                }
            }

            let finishX: Double
            if k == views.count - 1 {
                finishX = spanD + halfF
            } else {
                let nxt = views[k + 1]
                let boundaryGroupX: CGFloat
                if isRTL {
                    let curLeft = v.baseFrame.origin.x + v.glyphMinX
                    let nxtRight = nxt.baseFrame.origin.x + nxt.glyphMaxX
                    boundaryGroupX = (curLeft + nxtRight) * 0.5
                    finishX = Double(origX - boundaryGroupX)
                } else {
                    let curRight = v.baseFrame.origin.x + v.glyphMaxX
                    let nxtLeft = nxt.baseFrame.origin.x + nxt.glyphMinX
                    boundaryGroupX = (curRight + nxtLeft) * 0.5
                    finishX = Double(boundaryGroupX - origX)
                }
            }

            let kStartMs = Double(v.syllable.startTimeMs)
            let kEndMs = Double(max(v.syllable.startTimeMs, v.syllable.endTimeMs))
            appendKnot(ms: kStartMs, x: startX)
            appendKnot(ms: kEndMs, x: finishX)
        }

        let n = rawKnots.count
        if n >= 2 {
            func secant(_ idx: Int) -> Double {
                let dt = max(1.0, rawKnots[idx + 1].ms - rawKnots[idx].ms)
                return max(0.0, (rawKnots[idx + 1].x - rawKnots[idx].x) / dt)
            }
            for k in 0..<n {
                if k == 0 {
                    rawKnots[k].slope = secant(0)
                } else if k == n - 1 {
                    rawKnots[k].slope = secant(n - 2)
                } else {
                    let s0 = secant(k - 1)
                    let s1 = secant(k)
                    if s0 <= 0.0 || s1 <= 0.0 {
                        rawKnots[k].slope = 0.0
                    } else {
                        let h0 = max(1.0, rawKnots[k].ms - rawKnots[k - 1].ms)
                        let h1 = max(1.0, rawKnots[k + 1].ms - rawKnots[k].ms)
                        let weighted = (s0 * h1 + s1 * h0) / (h0 + h1)
                        rawKnots[k].slope = max(0.0, min(min(2.0 * s0, 2.0 * s1), weighted))
                    }
                }
            }
        }
        self.knots = rawKnots
    }

    private func cursor(atMs ms: Double) -> CGFloat {
        guard !knots.isEmpty else { return -feather * 0.5 }
        if ms <= knots[0].ms { return CGFloat(knots[0].x) }
        if knots.count == 1 || ms >= knots[knots.count - 1].ms {
            return CGFloat(knots[knots.count - 1].x)
        }
        var lo = 0
        var hi = knots.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) >> 1
            if knots[mid].ms <= ms { lo = mid } else { hi = mid }
        }
        let a = knots[lo]
        let b = knots[lo + 1]
        let h = max(1.0, b.ms - a.ms)
        let u = (ms - a.ms) / h
        let u2 = u * u
        let u3 = u2 * u
        let val = (2 * u3 - 3 * u2 + 1) * a.x
                + (u3 - 2 * u2 + u) * h * a.slope
                + (3 * u2 - 2 * u3) * b.x
                + (u3 - u2) * h * b.slope
        return CGFloat(val)
    }

    func prepareForActiveLine() {
        for v in views {
            v.layer.removeAllAnimations()
            v.setLitAlpha(1.0)
            v.setUnsungWaitingState()
        }
    }

    func tick(nowMs: Double, effectStrength: Double, reduceMotion: Bool, throttled: Bool) {
        // Keep unsung words strictly dimmed (~0.35) and unmasked until their vocal cue begins
        let leadInWindow = 36.0
        if nowMs < Double(clusterStartMs) - leadInWindow {
            for v in views {
                v.setUnsungWaitingState()
            }
            return
        }

        let sweepStarted = nowMs >= Double(clusterStartMs)
        let fullyFilled = nowMs >= Double(clusterEndMs)
        let xCluster = sweepStarted ? cursor(atMs: nowMs) : (-feather * 0.5)
        let frontierGroupX = isRTL ? (originInkX - xCluster) : (originInkX + xCluster)
        let wordRange: (Double, Double)? = mergeAsWholeWord ? (Double(clusterStartMs), Double(clusterEndMs)) : nil

        for v in views {
            if sweepStarted {
                v.setLitVisible(true)
                v.updateSweepFrontier(groupFrontierX: frontierGroupX, feather: feather, fullyFilled: fullyFilled)
            } else {
                v.setLitVisible(false)
            }
            v.updateChoreography(
                nowMs: nowMs,
                rangeOverride: wordRange,
                isWholeLine: false,
                effectStrength: effectStrength,
                reduceMotion: reduceMotion,
                throttled: throttled
            )
        }
    }
}

// MARK: - Vocal Group Track (Coordinates Word-Cluster Sweeps or Whole-Line Highlight)

private final class SpicyVocalSweepTrack {
    let allViews: [SpicySyllableView]
    let wholeRangeMs: (startMs: Double, endMs: Double)?
    private let clusters: [SpicyWordClusterSweep]

    init(
        views: [SpicySyllableView],
        isRTL: Bool,
        wholeRangeMs: (startMs: Double, endMs: Double)?,
        mergeWords: Bool
    ) {
        self.allViews = views
        self.wholeRangeMs = wholeRangeMs
        if wholeRangeMs != nil || views.isEmpty {
            self.clusters = []
            return
        }

        var builtClusters: [SpicyWordClusterSweep] = []
        var bucket: [SpicySyllableView] = []
        var activeCid = views[0].clusterId

        for v in views {
            if v.clusterId != activeCid && !bucket.isEmpty {
                builtClusters.append(SpicyWordClusterSweep(views: bucket, isRTL: isRTL, mergeAsWholeWord: mergeWords))
                bucket.removeAll(keepingCapacity: true)
            }
            activeCid = v.clusterId
            bucket.append(v)
        }
        if !bucket.isEmpty {
            builtClusters.append(SpicyWordClusterSweep(views: bucket, isRTL: isRTL, mergeAsWholeWord: mergeWords))
        }
        self.clusters = builtClusters
    }

    func activate(animated: Bool, wholeViewsCollector: inout [SpicySyllableView]) {
        if wholeRangeMs != nil {
            for sv in allViews {
                sv.layer.removeAllAnimations()
                sv.setLitVisible(true)
                sv.updateSweepFrontier(groupFrontierX: .greatestFiniteMagnitude, feather: 8.0, fullyFilled: true)
                sv.setLitAlpha(animated ? 0.0 : 1.0)
                wholeViewsCollector.append(sv)
            }
        } else {
            for cluster in clusters {
                cluster.prepareForActiveLine()
            }
        }
    }

    func tick(nowMs: Double, effectStrength: Double, reduceMotion: Bool, throttled: Bool) {
        if let whole = wholeRangeMs {
            for v in allViews {
                v.updateChoreography(
                    nowMs: nowMs,
                    rangeOverride: whole,
                    isWholeLine: true,
                    effectStrength: effectStrength,
                    reduceMotion: reduceMotion,
                    throttled: throttled
                )
            }
            return
        }
        for cluster in clusters {
            cluster.tick(nowMs: nowMs, effectStrength: effectStrength, reduceMotion: reduceMotion, throttled: throttled)
        }
    }
}

// MARK: - Line View (Lead + Romanization + Tucked Background Vocals + Translation + Wave Offset)

private final class SpicyLineView: UIView {
    let lineIndex: Int
    let line: SGSpicyLyricLine
    let alignRight: Bool

    private var baseLayerPosition: CGPoint = .zero
    private let isNormalMode: Bool
    private var sweepTracks: [SpicyVocalSweepTrack] = []
    private var allSyllableViews: [SpicySyllableView] = []
    private var staticAuxLabels: [UILabel] = []
    private var isActiveState = false
    private var activeGeneration = 0
    private var currentDistanceAlpha: CGFloat = -1
    private var currentDistanceScale: CGFloat = -1
    private var appliedVerticalShift: CGFloat = 0
    var smoothedWaveDelay: Double = -1

    init(
        lineIndex: Int,
        line: SGSpicyLyricLine,
        layout: SpicyLineLayout,
        margin: CGFloat,
        maxWidth: CGFloat,
        config: SpicyChoreographyConfig,
        isStaticDocument: Bool
    ) {
        self.lineIndex = lineIndex
        self.line = line
        self.alignRight = layout.alignRight
        self.isNormalMode = (config.rendererStyle == .normal)
        let targetFrame = CGRect(x: margin, y: layout.top, width: maxWidth, height: layout.height)
        super.init(frame: targetFrame)

        // Set horizontal anchor to the aligned edge so inactive lines scale cleanly toward their vocal side.
        let anchorX: CGFloat = layout.alignRight ? 1.0 : 0.0
        layer.anchorPoint = CGPoint(x: anchorX, y: 0.5)
        frame = targetFrame
        self.baseLayerPosition = layer.position

        let sweepEnabled: Bool
        let mergeWords: Bool
        if isNormalMode || config.syncPriority == .line {
            sweepEnabled = false
            mergeWords = false
        } else if line.syncType == .syllable {
            sweepEnabled = true
            mergeWords = (config.syncPriority == .word)
        } else if line.syncType == .line && config.simulateWords {
            sweepEnabled = true
            mergeWords = true
        } else {
            sweepEnabled = false
            mergeWords = false
        }

        // 1. Lead vocal group
        mountVocalGroup(
            group: line.lead,
            groupLayout: layout.leadLayout,
            topOffset: layout.leadTop,
            leadFont: layout.leadFont,
            romanFont: layout.romanFont,
            isBackground: !isNormalMode && line.isBackgroundLine,
            alignRight: layout.alignRight,
            sweepEnabled: sweepEnabled,
            mergeWords: mergeWords,
            isStaticDocument: isStaticDocument
        )

        // 2. Attached tucked background vocal tracks (x-bg)
        for (bIdx, bgEntry) in layout.bgLayouts.enumerated() where bIdx < line.backgrounds.count {
            mountVocalGroup(
                group: line.backgrounds[bIdx],
                groupLayout: bgEntry.layout,
                topOffset: bgEntry.top,
                leadFont: layout.bgLeadFont,
                romanFont: layout.bgRomanFont,
                isBackground: true,
                alignRight: layout.alignRight,
                sweepEnabled: sweepEnabled,
                mergeWords: mergeWords,
                isStaticDocument: isStaticDocument
            )
        }

        // 3. Optional translation label
        if let transFrame = layout.translationFrame, let tFont = layout.transFont, let trans = line.translation {
            let lbl = UILabel(frame: transFrame)
            lbl.numberOfLines = 0
            lbl.font = tFont
            lbl.textColor = UIColor(white: 1.0, alpha: isStaticDocument ? 0.68 : 0.35)
            lbl.textAlignment = layout.alignRight ? .right : .left
            lbl.text = trans
            addSubview(lbl)
            staticAuxLabels.append(lbl)
        }

        if isStaticDocument {
            for sv in allSyllableViews {
                sv.setLitVisible(true)
                sv.setLitAlpha(1.0)
                sv.updateSweepFrontier(groupFrontierX: .greatestFiniteMagnitude, feather: 8.0, fullyFilled: true)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func mountVocalGroup(
        group: SGSpicyVocalGroup,
        groupLayout: SpicyGroupLayout,
        topOffset: CGFloat,
        leadFont: UIFont,
        romanFont: UIFont?,
        isBackground: Bool,
        alignRight: Bool,
        sweepEnabled: Bool,
        mergeWords: Bool,
        isStaticDocument: Bool
    ) {
        var views: [SpicySyllableView] = []
        views.reserveCapacity(group.syllables.count)
        for (i, syl) in group.syllables.enumerated() where i < groupLayout.syllablePlacements.count {
            var p = groupLayout.syllablePlacements[i]
            p = SpicySyllablePlacement(
                frame: p.frame.offsetBy(dx: 0, dy: topOffset),
                glyphMinX: p.glyphMinX,
                glyphMaxX: p.glyphMaxX,
                clusterId: p.clusterId
            )
            let sv = SpicySyllableView(
                syllable: syl,
                placement: p,
                font: leadFont,
                isRTL: groupLayout.isRTL,
                isBackground: isBackground,
                isNormalMode: isNormalMode
            )
            addSubview(sv)
            views.append(sv)
            allSyllableViews.append(sv)
        }
        if !views.isEmpty && !isStaticDocument {
            let wholeRange: (Double, Double)? = sweepEnabled
                ? nil
                : (Double(group.startTimeMs), Double(max(group.startTimeMs + 300, group.endTimeMs)))
            sweepTracks.append(SpicyVocalSweepTrack(
                views: views,
                isRTL: groupLayout.isRTL,
                wholeRangeMs: wholeRange,
                mergeWords: mergeWords
            ))
        }

        // Romanization sub-row
        if let rFont = romanFont {
            if !group.romanizedSyllables.isEmpty && groupLayout.romanPlacements.count == group.romanizedSyllables.count {
                var rViews: [SpicySyllableView] = []
                for (i, rs) in group.romanizedSyllables.enumerated() {
                    var rp = groupLayout.romanPlacements[i]
                    rp = SpicySyllablePlacement(
                        frame: rp.frame.offsetBy(dx: 0, dy: topOffset),
                        glyphMinX: rp.glyphMinX,
                        glyphMaxX: rp.glyphMaxX,
                        clusterId: rp.clusterId
                    )
                    let rv = SpicySyllableView(
                        syllable: rs,
                        placement: rp,
                        font: rFont,
                        isRTL: false,
                        isBackground: true,
                        isNormalMode: isNormalMode
                    )
                    addSubview(rv)
                    rViews.append(rv)
                    allSyllableViews.append(rv)
                }
                if !rViews.isEmpty && !isStaticDocument {
                    let wholeRange: (Double, Double)? = sweepEnabled
                        ? nil
                        : (Double(group.startTimeMs), Double(max(group.startTimeMs + 300, group.endTimeMs)))
                    sweepTracks.append(SpicyVocalSweepTrack(
                        views: rViews,
                        isRTL: false,
                        wholeRangeMs: wholeRange,
                        mergeWords: mergeWords
                    ))
                }
            } else if let plainRect = groupLayout.romanPlainFrame, let rPlain = group.romanizedPlain {
                let lbl = UILabel(frame: plainRect.offsetBy(dx: 0, dy: topOffset))
                lbl.numberOfLines = 0
                lbl.font = rFont
                lbl.textColor = UIColor(white: 1.0, alpha: isStaticDocument ? 0.68 : 0.35)
                lbl.textAlignment = alignRight ? .right : .left
                lbl.text = rPlain
                addSubview(lbl)
                staticAuxLabels.append(lbl)
            }
        }
    }

    /// Applies combined vertical wave stagger + active instrumental 3-dot collapse push via `layer.position.y`,
    /// completely independent of `UIView.transform` scale animations.
    func applyDynamicVerticalShift(_ shiftY: CGFloat) {
        guard abs(shiftY - appliedVerticalShift) > 0.04 else { return }
        appliedVerticalShift = shiftY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = CGPoint(x: baseLayerPosition.x, y: baseLayerPosition.y + shiftY)
        CATransaction.commit()
    }

    func setActive(_ active: Bool, animated: Bool) {
        guard active != isActiveState else { return }
        isActiveState = active
        activeGeneration &+= 1
        let gen = activeGeneration

        let auxAlpha: CGFloat = active ? 0.72 : 0.35
        if animated {
            UIView.animate(withDuration: active ? 0.26 : 0.42, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                for lbl in self.staticAuxLabels {
                    lbl.textColor = UIColor(white: 1.0, alpha: auxAlpha)
                }
            }
        } else {
            for lbl in staticAuxLabels {
                lbl.textColor = UIColor(white: 1.0, alpha: auxAlpha)
            }
        }

        if active {
            var wholeViews: [SpicySyllableView] = []
            for track in sweepTracks {
                track.activate(animated: animated, wholeViewsCollector: &wholeViews)
            }
            if animated && !wholeViews.isEmpty {
                UIView.animate(withDuration: isNormalMode ? 0.18 : 0.28, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                    for sv in wholeViews { sv.setLitAlpha(1.0) }
                }
            }
        } else {
            if !animated {
                for sv in allSyllableViews {
                    sv.resetTransformAndGlow()
                    sv.setLitAlpha(1.0)
                    sv.setUnsungWaitingState()
                }
                return
            }
            UIView.animate(
                withDuration: 0.58,
                delay: 0,
                usingSpringWithDamping: 0.94,
                initialSpringVelocity: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                for sv in self.allSyllableViews { sv.resetTransformAndGlow() }
            }
            UIView.animate(withDuration: 0.36, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                for sv in self.allSyllableViews { sv.setLitAlpha(0.0) }
            } completion: { _ in
                guard gen == self.activeGeneration, !self.isActiveState else { return }
                for sv in self.allSyllableViews {
                    sv.setLitAlpha(1.0)
                    sv.setUnsungWaitingState()
                }
            }
        }
    }

    /// Smooth dim + scale falloff (1.0x active -> 0.94x -> 0.91x -> 0.88x on surrounding lines;
    /// flat 1.0x in Normal stock Spotify mode) with zero per-line blur layers!
    func applyDistanceStyle(distance: Int, userBrowsing: Bool, animated: Bool) {
        let targetAlpha: CGFloat
        let targetScale: CGFloat

        if isNormalMode {
            targetAlpha = (distance == 0 || userBrowsing) ? 1.0 : 0.90
            targetScale = 1.0
        } else if userBrowsing {
            targetAlpha = (distance == 0) ? 1.0 : 0.92
            targetScale = (distance == 0) ? 1.0 : 0.965
        } else {
            switch distance {
            case 0:
                targetAlpha = 1.0
                targetScale = 1.0
            case 1:
                targetAlpha = 0.84
                targetScale = 0.94
            case 2:
                targetAlpha = 0.62
                targetScale = 0.91
            default:
                targetAlpha = 0.42
                targetScale = 0.88
            }
        }

        guard abs(targetAlpha - currentDistanceAlpha) > 0.005 || abs(targetScale - currentDistanceScale) > 0.002 else {
            return
        }
        currentDistanceAlpha = targetAlpha
        currentDistanceScale = targetScale
        let targetTransform = (targetScale == 1.0) ? CGAffineTransform.identity : CGAffineTransform(scaleX: targetScale, y: targetScale)

        if animated {
            UIView.animate(
                withDuration: 0.56,
                delay: 0,
                usingSpringWithDamping: 0.92,
                initialSpringVelocity: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.alpha = targetAlpha
                self.transform = targetTransform
            }
        } else {
            alpha = targetAlpha
            transform = targetTransform
        }
    }

    func tickActive(nowMs: Double, effectStrength: Double, reduceMotion: Bool, throttled: Bool) {
        guard isActiveState else { return }
        for track in sweepTracks {
            track.tick(nowMs: nowMs, effectStrength: effectStrength, reduceMotion: reduceMotion, throttled: throttled)
        }
    }
}

// MARK: - Progressive 3-Dot Instrumental Indicator (Sequential Illumination + Wave Bobbing + Smooth 350ms Collapse)

private final class SpicyBreakDotsView: UIView {
    private let dotLayers: [CALayer]
    private let groupLayer = CALayer()
    private let dotSide: CGFloat
    private let dotGap: CGFloat

    var alignRight = false {
        didSet { if oldValue != alignRight { setNeedsLayout() } }
    }

    init(fontSize: CGFloat) {
        let side = max(8.0, round(fontSize * 0.38))
        let gap = max(6.0, round(fontSize * 0.28))
        self.dotSide = side
        self.dotGap = gap

        var created: [CALayer] = []
        for i in 0..<3 {
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            dot.position = CGPoint(x: side * 0.5 + CGFloat(i) * (side + gap), y: side * 0.5)
            dot.cornerRadius = side * 0.5
            dot.backgroundColor = UIColor.white.cgColor
            dot.opacity = 0.25
            dot.shadowColor = UIColor.white.cgColor
            dot.shadowOffset = .zero
            dot.shadowOpacity = 0
            dot.shadowRadius = 4
            groupLayer.addSublayer(dot)
            created.append(dot)
        }
        self.dotLayers = created
        super.init(frame: CGRect(x: 0, y: 0, width: 120, height: ceil(fontSize * 1.2)))
        isUserInteractionEnabled = false
        groupLayer.bounds = CGRect(x: 0, y: 0, width: side * 3 + gap * 2, height: side)
        groupLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.addSublayer(groupLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        positionGroupLayer(visibleHeight: bounds.height)
    }

    private func positionGroupLayer(visibleHeight: CGFloat) {
        let gw = groupLayer.bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        groupLayer.position = CGPoint(
            x: alignRight ? (bounds.width - gw * 0.5) : (gw * 0.5),
            y: max(dotSide * 0.5, visibleHeight * 0.48)
        )
        CATransaction.commit()
    }

    func update(
        nowMs: Double,
        startMs: Int,
        endMs: Int,
        collapsedRowHeight: CGFloat,
        effectStrength: Double,
        reduceMotion: Bool,
        throttled: Bool
    ) {
        let totalGap = Double(max(1, endMs - startMs))
        let elapsed = max(0.0, nowMs - Double(startMs))
        let remain = max(0.0, Double(endMs) - nowMs)

        // Smooth entrance over 280ms (instant when waiting at 0:00 intro)
        let enterT = (startMs == 0 && elapsed < 360.0) ? 1.0 : min(1.0, elapsed / 280.0)
        let enterEase = 1.0 - pow(1.0 - enterT, 3.0)

        // Final ~350ms smooth shrink (1.0x -> 0.0x) and fade (alpha -> 0) into incoming line
        let collapseWindow = 350.0
        let collapseT = remain < collapseWindow ? min(1.0, max(0.0, (collapseWindow - remain) / collapseWindow)) : 0.0
        let collapseEase = collapseT * collapseT * (3.0 - 2.0 * collapseT)

        let groupAlpha = Float(enterEase * (1.0 - collapseEase))
        let enterScale = 0.72 + 0.28 * enterEase
        let exitScale = max(0.001, 1.0 - collapseEase)
        let groupScale = CGFloat(enterScale * exitScale)

        // Progressive left-to-right illumination across the active waiting span (dot 1 -> dot 2 -> dot 3)
        let activeFillSpan = max(350.0, totalGap - collapseWindow)
        let fillProgress = min(1.0, max(0.0, elapsed / activeFillSpan))

        let tSec = nowMs / 1000.0
        let waveSpeed = 3.3
        let bobAmp: CGFloat = (reduceMotion || throttled)
            ? 0.0
            : CGFloat(2.4 + 1.2 * min(1.5, max(0.25, effectStrength)))
        let allowGlow = !reduceMotion && !throttled && effectStrength > 0.01

        let gw = groupLayer.bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        groupLayer.position = CGPoint(
            x: alignRight ? (bounds.width - gw * 0.5) : (gw * 0.5),
            y: max(dotSide * 0.35, collapsedRowHeight * 0.46)
        )
        groupLayer.opacity = groupAlpha
        groupLayer.setAffineTransform(CGAffineTransform(scaleX: groupScale, y: groupScale))

        for i in 0..<3 {
            // Sequential left-to-right fill: dot 0 [0..1/3], dot 1 [1/3..2/3], dot 2 [2/3..1]
            let rawSeg = min(1.0, max(0.0, fillProgress * 3.0 - Double(i)))
            let lit = rawSeg * rawSeg * (3.0 - 2.0 * rawSeg)
            let crest = sin(rawSeg * .pi) * 0.12

            let dotOpacity = Float(0.24 + 0.76 * lit)
            let dotScale = CGFloat(0.86 + 0.18 * lit + crest)
            let bobY = bobAmp * CGFloat(sin(tSec * waveSpeed - Double(i) * 0.9))

            let dot = dotLayers[i]
            dot.opacity = dotOpacity
            dot.position = CGPoint(
                x: dotSide * 0.5 + CGFloat(i) * (dotSide + dotGap),
                y: dotSide * 0.5 + bobY
            )
            dot.setAffineTransform(CGAffineTransform(scaleX: dotScale, y: dotScale))

            if allowGlow && lit > 0.02 {
                let glowStrength = lit * min(1.6, effectStrength)
                dot.shadowOpacity = Float(min(0.88, 0.58 * glowStrength))
                dot.shadowRadius = CGFloat(3.5 + 6.5 * glowStrength)
            } else {
                dot.shadowOpacity = 0
            }
        }
        CATransaction.commit()
    }
}

// MARK: - Bottom-Left Loading Indicator (Apple Shimmer Sweep + Sequential Dots)

private final class SpicyLoadingIndicatorView: UIView {
    private let baseLabel = UILabel()
    private let highlightLabel = UILabel()
    private let shimmerMask = CAGradientLayer()
    private var dotLayers: [CALayer] = []
    private var animating = false

    private let dotSize: CGFloat = 4.0
    private let dotGap: CGFloat = 4.5
    private let textToDotsGap: CGFloat = 6.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear

        let font = UIFont.systemFont(ofSize: 13.5, weight: .medium)

        baseLabel.text = "Loading lyrics"
        baseLabel.font = font
        baseLabel.textColor = UIColor(white: 1.0, alpha: 0.44)
        baseLabel.isUserInteractionEnabled = false
        addSubview(baseLabel)

        highlightLabel.text = "Loading lyrics"
        highlightLabel.font = font
        highlightLabel.textColor = UIColor(white: 1.0, alpha: 0.96)
        highlightLabel.isUserInteractionEnabled = false
        highlightLabel.layer.shadowColor = UIColor.white.cgColor
        highlightLabel.layer.shadowRadius = 4.0
        highlightLabel.layer.shadowOpacity = 0.55
        highlightLabel.layer.shadowOffset = .zero

        shimmerMask.startPoint = CGPoint(x: 0.0, y: 0.5)
        shimmerMask.endPoint = CGPoint(x: 1.0, y: 0.5)
        shimmerMask.colors = [
            UIColor.clear.cgColor,
            UIColor(white: 1.0, alpha: 0.35).cgColor,
            UIColor.white.cgColor,
            UIColor(white: 1.0, alpha: 0.35).cgColor,
            UIColor.clear.cgColor,
        ]
        shimmerMask.locations = [-0.5, -0.35, -0.2, -0.05, 0.1]
        highlightLabel.layer.mask = shimmerMask
        addSubview(highlightLabel)

        for _ in 0..<3 {
            let dot = CALayer()
            dot.backgroundColor = UIColor(white: 1.0, alpha: 0.85).cgColor
            dot.cornerRadius = dotSize * 0.5
            dot.opacity = 0.25
            layer.addSublayer(dot)
            dotLayers.append(dot)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let textFit = baseLabel.sizeThatFits(size)
        let dotsW = CGFloat(dotLayers.count) * dotSize + CGFloat(max(0, dotLayers.count - 1)) * dotGap
        return CGSize(width: ceil(textFit.width) + textToDotsGap + dotsW + 2.0, height: max(ceil(textFit.height), 18.0))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let textFit = baseLabel.sizeThatFits(bounds.size)
        let textW = ceil(textFit.width)
        let textH = ceil(textFit.height)
        let textY = round((bounds.height - textH) * 0.5)
        let textFrame = CGRect(x: 0, y: textY, width: textW, height: textH)
        baseLabel.frame = textFrame
        highlightLabel.frame = textFrame

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerMask.frame = highlightLabel.bounds
        let dotY = round(textY + textH * 0.56 - dotSize * 0.5)
        var x = textW + textToDotsGap
        for dot in dotLayers {
            dot.frame = CGRect(x: x, y: dotY, width: dotSize, height: dotSize)
            x += dotSize + dotGap
        }
        CATransaction.commit()
    }

    func startAnimating() {
        if animating { return }
        animating = true
        if UIAccessibility.isReduceMotionEnabled {
            highlightLabel.isHidden = true
            for dot in dotLayers { dot.opacity = 0.55 }
            return
        }
        highlightLabel.isHidden = false

        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = [-0.5, -0.35, -0.2, -0.05, 0.1]
        sweep.toValue = [0.9, 1.05, 1.2, 1.35, 1.5]
        sweep.duration = 1.65
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.isRemovedOnCompletion = false
        shimmerMask.add(sweep, forKey: "appleShimmerSweep")

        let now = CACurrentMediaTime()
        for (i, dot) in dotLayers.enumerated() {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.22, 0.95, 0.22, 0.22]
            fade.keyTimes = [0.0, 0.28, 0.60, 1.0]
            fade.duration = 1.2
            fade.beginTime = now + Double(i) * 0.2
            fade.repeatCount = .infinity
            fade.timingFunctions = [
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .linear),
            ]
            fade.isRemovedOnCompletion = false
            dot.add(fade, forKey: "sequentialDotFade")
        }
    }

    func stopAnimating() {
        guard animating else { return }
        animating = false
        shimmerMask.removeAnimation(forKey: "appleShimmerSweep")
        for dot in dotLayers {
            dot.removeAnimation(forKey: "sequentialDotFade")
            dot.opacity = 0.25
        }
    }
}

// MARK: - Scroll History Ring Buffer (Drives Continuous ~35ms Per-Row Wave Stagger)

private struct SpicyScrollHistoryBuffer {
    private static let capacity = 128
    private var times = Array(repeating: CFTimeInterval(0), count: capacity)
    private var offsets = Array(repeating: CGFloat(0), count: capacity)
    private var head = 0
    private var count = 0

    mutating func reset(to y: CGFloat, at timestamp: CFTimeInterval) {
        head = 0
        count = 1
        times[0] = timestamp
        offsets[0] = y
    }

    mutating func record(y: CGFloat, at timestamp: CFTimeInterval) {
        if count == 0 {
            reset(to: y, at: timestamp)
            return
        }
        let lastIdx = (head + count - 1) % Self.capacity
        if timestamp <= times[lastIdx] {
            offsets[lastIdx] = y
            return
        }
        if count < Self.capacity {
            let writeIdx = (head + count) % Self.capacity
            times[writeIdx] = timestamp
            offsets[writeIdx] = y
            count += 1
        } else {
            times[head] = timestamp
            offsets[head] = y
            head = (head + 1) % Self.capacity
        }
    }

    func sample(at queryTime: CFTimeInterval, fallback: CGFloat) -> CGFloat {
        guard count > 0 else { return fallback }
        let oldestIdx = head
        let newestIdx = (head + count - 1) % Self.capacity
        if queryTime <= times[oldestIdx] { return offsets[oldestIdx] }
        if queryTime >= times[newestIdx] { return offsets[newestIdx] }

        var lo = 0
        var hi = count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) >> 1
            let idx = (head + mid) % Self.capacity
            if times[idx] <= queryTime { lo = mid } else { hi = mid }
        }
        let idxA = (head + lo) % Self.capacity
        let idxB = (head + hi) % Self.capacity
        let dt = times[idxB] - times[idxA]
        guard dt > 0.00001 else { return offsets[idxB] }
        let t = CGFloat((queryTime - times[idxA]) / dt)
        return offsets[idxA] + (offsets[idxB] - offsets[idxA]) * t
    }
}

// MARK: - Main View: SGRSpicyLyricsView

@objc(SGRSpicyLyricsView)
public final class SGRSpicyLyricsView: UIView, UIScrollViewDelegate {
    @objc public weak var hostDelegate: SGRSpicyLyricsHostDelegate?

    private let maskContainerView = UIView()
    private let edgeFadeMask = CAGradientLayer()
    private let scrollView = UIScrollView()
    private let attributionLabel = UILabel()
    private let loadingIndicator = SpicyLoadingIndicatorView()
    private let emptyStateLabel = UILabel()
    private var extrasButton: UIButton?
    private var breakDotsView: SpicyBreakDotsView?

    private static let autoResumeDelay: TimeInterval = 2.5

    private var displayLink: CADisplayLink?
    private var currentTrackID: String?
    private var currentDocument: SGSpicyLyricDocument?
    private var docLayout: SpicyDocumentLayout?
    private var activeConfig = SpicyChoreographyConfig(
        rendererStyle: .spicy,
        syncPriority: .syllable,
        scrollPreset: .slowGraceful,
        effectStrength: 1.0,
        showInstrumentalDots: true,
        simulateWords: false
    )
    private var layoutGeneration = 0
    private var lastBuiltSize: CGSize = .zero

    // Strictly virtualized visible line views (~5-7 on screen)
    private var mountedLines: [Int: SpicyLineView] = [:]
    private var activeIndices: [Int] = []
    private var focusLineIndex: Int = -1
    private var activeBreakIndex: Int = -1
    private var lastEvaluatedBreakIndex: Int = -1
    private var activeBreakBeforeLine: Int = Int.max
    private var activeBreakPushHeight: CGFloat = 0
    private var isShowingLyrics = false
    private var isShowingLoading = false
    private var isShowingEmpty = false

    // Smooth clock prediction, graceful critically-damped auto-scroll & per-line wave stagger
    private var predictedClockMs: Double = 0
    private var lastReportedRawMs: Int = -1
    private var lastClockTimestamp: CFTimeInterval = 0

    private var targetScrollOffsetY: CGFloat = 0
    private var springScrollY: CGFloat = 0
    private var springScrollVelocity: CGFloat = 0
    private var scrollHistory = SpicyScrollHistoryBuffer()
    private var waveSettleDeadline: CFTimeInterval = 0
    private var isAutoScrollAnimating = false
    private var isUserScrolling = false
    private var manualScrollIdleDeadline: CFTimeInterval = 0
    private var autoResumeWorkItem: DispatchWorkItem?

    @objc public override init(frame: CGRect) {
        super.init(frame: frame)
        overrideUserInterfaceStyle = .dark
        isHidden = true
        backgroundColor = .clear

        // Fixed container holds the top/bottom edge fade mask so the mask never needs per-frame relocation
        maskContainerView.frame = bounds
        maskContainerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        maskContainerView.backgroundColor = .clear

        edgeFadeMask.colors = [
            UIColor.clear.cgColor,
            UIColor.white.cgColor,
            UIColor.white.cgColor,
            UIColor.clear.cgColor,
        ]
        edgeFadeMask.locations = [0.0, 0.08, 0.90, 1.0]
        maskContainerView.layer.mask = edgeFadeMask
        addSubview(maskContainerView)

        scrollView.frame = maskContainerView.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = true
        scrollView.scrollsToTop = false
        scrollView.delegate = self
        maskContainerView.addSubview(scrollView)

        // Subtle source & community mapper credit footer at the bottom of the lyrics scroll view
        attributionLabel.numberOfLines = 0
        attributionLabel.font = UIFont.systemFont(ofSize: 12.5, weight: .medium)
        attributionLabel.textColor = UIColor(white: 1.0, alpha: 0.42)
        attributionLabel.textAlignment = .left
        attributionLabel.isHidden = true
        scrollView.addSubview(attributionLabel)

        setupStatusViews()
        setupGestures()
        registerNotifications()
    }

    private func setupStatusViews() {
        loadingIndicator.isHidden = true
        loadingIndicator.alpha = 0
        addSubview(loadingIndicator)

        emptyStateLabel.text = "No lyrics available for this track."
        emptyStateLabel.font = UIFont.systemFont(ofSize: 16, weight: .medium)
        emptyStateLabel.textColor = UIColor(white: 1.0, alpha: 0.56)
        emptyStateLabel.textAlignment = .center
        emptyStateLabel.numberOfLines = 0
        emptyStateLabel.isHidden = true
        emptyStateLabel.alpha = 0
        emptyStateLabel.isUserInteractionEnabled = false
        addSubview(emptyStateLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        autoResumeWorkItem?.cancel()
        displayLink?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - UI Setup (Extras Menu, Gestures, Notifications)

    private func setupGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        scrollView.addGestureRecognizer(tap)

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        scrollView.addGestureRecognizer(hold)
    }

    private func registerNotifications() {
        let nc = NotificationCenter.default
        let lifecycleNames: [Notification.Name] = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willEnterForegroundNotification,
            Notification.Name("spotifyglass.power.throttleDidChange"),
            Notification.Name("spotifyglass.playerTransition"),
            Notification.Name("spotifyglass.playerTransitionEnded"),
        ]
        for name in lifecycleNames {
            nc.addObserver(self, selector: #selector(handleLifecycleNotification(_:)), name: name, object: nil)
        }
        nc.addObserver(
            self,
            selector: #selector(handleLyricsStatusChanged),
            name: Notification.Name("SGLyricsStatusDidChangeNotification"),
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleTextSettingsChanged),
            name: Notification.Name("spotifyglass.redesign.lyricsTextDidChange"),
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleChoreographySettingsChanged),
            name: Notification.Name("spotifyglass.lyricsChoreographyDidChange"),
            object: nil
        )
    }

    // MARK: - Public Host Interface

    @objc public func syncSiblings() {
        guard isShowingLyrics, let parent = superview else { return }
        for sibling in parent.subviews where sibling !== self {
            sibling.alpha = 0
        }
    }

    @objc public func reloadCurrentTrack() {
        currentTrackID = nil
        currentDocument = nil
        resetDocumentViews()
        updateStatusOverlay(trackID: hostDelegate?.spicyLyricsCurrentTrackID())
    }

    @objc public func refreshLyricsIfNeeded() {
        guard let delegate = hostDelegate else { return }
        let activeTrack = delegate.spicyLyricsCurrentTrackID()
        if activeTrack != currentTrackID {
            currentTrackID = activeTrack
            currentDocument = nil
            resetDocumentViews()
        }
        let latestCfg = SpicyChoreographyConfig.current(from: delegate)
        if currentDocument == nil, let tid = activeTrack, !tid.isEmpty {
            if let doc = delegate.spicyLyricsDocument(forTrackID: tid) {
                currentDocument = doc
                activeConfig = latestCfg
                if bounds.width > 80 {
                    rebuildDocumentLayout()
                }
            } else {
                delegate.spicyLyricsRequestRefresh()
            }
        } else if currentDocument != nil && latestCfg != activeConfig && bounds.width > 80 {
            activeConfig = latestCfg
            rebuildDocumentLayout()
        }
        updateStatusOverlay(trackID: activeTrack)
    }

    private func setShowing(_ showing: Bool) {
        if isHidden == showing {
            isHidden = !showing
        }
        guard showing != isShowingLyrics else { return }
        isShowingLyrics = showing
        if let parent = superview {
            for sibling in parent.subviews where sibling !== self {
                sibling.alpha = showing ? 0 : 1
            }
        }
    }

    private func updateStatusOverlay(trackID: String?) {
        let hasLyrics = currentDocument != nil
        let tid = trackID ?? currentTrackID
        let fetching = !hasLyrics && (tid.flatMap { $0.isEmpty ? nil : hostDelegate?.spicyLyricsIsFetching(forTrackID: $0) } ?? false)
        let exhausted = !hasLyrics && !fetching && (tid.flatMap { $0.isEmpty ? nil : hostDelegate?.spicyLyricsDidExhaust(forTrackID: $0) } ?? false)

        setShowing(hasLyrics || fetching || exhausted)

        if fetching != isShowingLoading {
            isShowingLoading = fetching
            if fetching {
                loadingIndicator.isHidden = false
                setNeedsLayout()
                loadingIndicator.startAnimating()
                UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.loadingIndicator.alpha = 1
                }
            } else {
                UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                    self.loadingIndicator.alpha = 0
                }, completion: { _ in
                    if !self.isShowingLoading {
                        self.loadingIndicator.stopAnimating()
                        self.loadingIndicator.isHidden = true
                    }
                })
            }
        }

        if exhausted != isShowingEmpty {
            isShowingEmpty = exhausted
            if exhausted {
                emptyStateLabel.isHidden = false
                setNeedsLayout()
                UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.emptyStateLabel.alpha = 1
                }
            } else {
                UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                    self.emptyStateLabel.alpha = 0
                }, completion: { _ in
                    if !self.isShowingEmpty {
                        self.emptyStateLabel.isHidden = true
                    }
                })
            }
        }
    }

    // MARK: - Layout & Adaptive Sizing

    private var currentMargin: CGFloat {
        bounds.width < 360 ? 18.0 : 24.0
    }

    private var currentBaseFontSize: CGFloat {
        // Inline compact stage vs full-screen lyrics view
        bounds.height < 430 ? 24.0 : 30.0
    }

    private var currentLineGap: CGFloat {
        bounds.height < 430 ? 18.0 : 24.0
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            autoResumeWorkItem?.cancel()
            autoResumeWorkItem = nil
            manualScrollIdleDeadline = 0
            isUserScrolling = false
            loadingIndicator.stopAnimating()
        } else {
            refreshLyricsIfNeeded()
            if isShowingLoading { loadingIndicator.startAnimating() }
        }
        scheduleDisplayLink()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeFadeMask.frame = maskContainerView.bounds
        CATransaction.commit()

        let loadingBottomInset: CGFloat = bounds.height < 430 ? 10.0 : (max(safeAreaInsets.bottom, 12.0) + 12.0)
        let loadingMaxW = max(120, bounds.width - 36.0)
        let loadingFit = loadingIndicator.sizeThatFits(CGSize(width: loadingMaxW, height: 28))
        let loadingH = ceil(loadingFit.height)
        loadingIndicator.frame = CGRect(
            x: 18.0,
            y: max(8.0, bounds.height - loadingBottomInset - loadingH),
            width: min(loadingMaxW, ceil(loadingFit.width)),
            height: loadingH
        )

        let emptyMaxW = max(140, bounds.width - currentMargin * 2)
        let emptyFit = emptyStateLabel.sizeThatFits(CGSize(width: emptyMaxW, height: max(40, bounds.height - 40)))
        let emptyH = ceil(emptyFit.height)
        emptyStateLabel.frame = CGRect(
            x: currentMargin,
            y: round((bounds.height - emptyH) * 0.5),
            width: emptyMaxW,
            height: emptyH
        )

        if let extras = extrasButton, !extras.isHidden {
            extras.frame = CGRect(x: currentMargin, y: bounds.height - 54, width: 42, height: 42)
        }

        if currentDocument != nil && abs(bounds.width - lastBuiltSize.width) > 1.0 && bounds.width > 80 {
            rebuildDocumentLayout()
        }
    }

    // MARK: - DisplayLink & Battery / Thermal Guardrails

    private func canRunDisplayLink() -> Bool {
        guard window != nil else { return false }
        if hostDelegate?.spicyLyricsIsAppBackgrounded() == true { return false }
        return UIApplication.shared.applicationState == .active
    }

    @objc private func handleLifecycleNotification(_ note: Notification) {
        if note.name == UIApplication.didBecomeActiveNotification || note.name == UIApplication.willEnterForegroundNotification {
            refreshLyricsIfNeeded()
        }
        scheduleDisplayLink()
    }

    @objc private func handleLyricsStatusChanged() {
        let tid = hostDelegate?.spicyLyricsCurrentTrackID()
        if tid != currentTrackID {
            currentTrackID = tid
            currentDocument = nil
            resetDocumentViews()
        }
        if currentDocument == nil, let tid, !tid.isEmpty, let doc = hostDelegate?.spicyLyricsDocument(forTrackID: tid) {
            currentDocument = doc
            activeConfig = SpicyChoreographyConfig.current(from: hostDelegate)
            if bounds.width > 80 {
                rebuildDocumentLayout()
            }
        }
        updateStatusOverlay(trackID: tid)
    }

    @objc private func handleChoreographySettingsChanged() {
        let nextCfg = SpicyChoreographyConfig.current(from: hostDelegate)
        guard nextCfg != activeConfig else { return }
        activeConfig = nextCfg
        if currentDocument != nil && bounds.width > 80 {
            rebuildDocumentLayout()
        }
    }

    private func scheduleDisplayLink() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(startDisplayLinkNow), object: nil)
        displayLink?.invalidate()
        displayLink = nil
        guard canRunDisplayLink() else { return }

        let transitionEnd = hostDelegate?.spicyLyricsTransitionEndTime() ?? 0
        let wait = transitionEnd - CACurrentMediaTime()
        if wait <= 0 {
            startDisplayLinkNow()
        } else {
            perform(#selector(startDisplayLinkNow), with: nil, afterDelay: wait + 0.05, inModes: [.common])
        }
    }

    @objc private func startDisplayLinkNow() {
        guard canRunDisplayLink(), displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        let throttled = hostDelegate?.spicyLyricsIsPowerThrottled() ?? false
        // Never cap at 60 Hz when unthrottled so 120 Hz ProMotion transitions stay fluid;
        // on 60 Hz devices (e.g. iPhone 12 Pro) CAFrameRateRange(60, 120, 120) runs cleanly at native 60 Hz.
        link.preferredFrameRateRange = throttled
            ? CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
            : CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    // MARK: - Document Rebuilding & Extras Corner Menu

    @objc private func handleTextSettingsChanged() {
        refreshExtrasMenu()
        if currentDocument != nil && bounds.width > 80 {
            rebuildDocumentLayout()
        }
    }

    private func resetDocumentViews() {
        for v in mountedLines.values { v.removeFromSuperview() }
        mountedLines.removeAll()
        breakDotsView?.removeFromSuperview()
        breakDotsView = nil
        attributionLabel.isHidden = true
        docLayout = nil
        activeIndices.removeAll()
        focusLineIndex = -1
        activeBreakIndex = -1
        lastEvaluatedBreakIndex = -1
        activeBreakBeforeLine = Int.max
        activeBreakPushHeight = 0
        waveSettleDeadline = 0
        autoResumeWorkItem?.cancel()
        autoResumeWorkItem = nil
        manualScrollIdleDeadline = 0
        isUserScrolling = false
        isAutoScrollAnimating = false
        layoutGeneration &+= 1
    }

    private func rebuildDocumentLayout() {
        guard let doc = currentDocument, bounds.width > 80, bounds.height > 80 else { return }
        resetDocumentViews()
        lastBuiltSize = bounds.size
        activeConfig = SpicyChoreographyConfig.current(from: hostDelegate)
        let cfg = activeConfig
        let gen = layoutGeneration

        let viewport = bounds.size
        let margin = currentMargin
        let fontSize = currentBaseFontSize
        let gap = currentLineGap
        let showPron = doc.hasPronunciation && (hostDelegate?.spicyLyricsShouldShowPronunciation() ?? false)
        let showTrans = doc.hasTranslation && (hostDelegate?.spicyLyricsShouldShowTranslation() ?? false)
        let orderNums = hostDelegate?.spicyLyricsTextOrder() ?? [0, 1, 2]
        let order = orderNums.map(\.intValue)

        let showCredit = hostDelegate?.spicyLyricsShouldShowAttribution() ?? true
        let attrText: String?
        if showCredit {
            attrText = hostDelegate?.spicyLyricsAttribution(forTrackID: currentTrackID ?? "") ?? doc.attributionFooterText
        } else {
            attrText = nil
        }

        refreshExtrasMenu()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let computed = SpicyLayoutBuilder.buildDocumentLayout(
                document: doc,
                viewportSize: viewport,
                margin: margin,
                baseFontSize: fontSize,
                lineGap: gap,
                showPronunciation: showPron,
                showTranslation: showTrans,
                textOrder: order,
                showInstrumentalDots: cfg.showInstrumentalDots,
                isNormalMode: cfg.rendererStyle == .normal,
                attributionText: attrText
            )
            DispatchQueue.main.async {
                guard let self, self.layoutGeneration == gen else { return }
                self.applyBuiltLayout(computed, attributionText: attrText)
            }
        }
    }

    private func applyBuiltLayout(_ built: SpicyDocumentLayout, attributionText: String?) {
        docLayout = built
        updateContentSizeAndFooter(built: built, attributionText: attributionText, extraPush: 0)
        updateStatusOverlay(trackID: currentTrackID)

        // Snap immediately to current playback position on initial layout
        if let doc = currentDocument, doc.syncType != .none {
            let rawMs = hostDelegate?.spicyLyricsCurrentPositionMs() ?? 0
            predictedClockMs = Double(max(0, rawMs))
            lastReportedRawMs = rawMs
            let nowTs = CACurrentMediaTime()
            lastClockTimestamp = nowTs
            updateBreakProgress(nowMs: predictedClockMs)
            evaluateActiveLines(nowMs: predictedClockMs, initialSnap: true, frameTimestamp: nowTs)
            applyDynamicOffsetsToMountedLines(frameTimestamp: nowTs, dt: 1.0 / 60.0, snap: true)
            let reduceMotion = hostDelegate?.spicyLyricsIsReduceMotionEnabled() ?? false
            let throttled = hostDelegate?.spicyLyricsIsPowerThrottled() ?? false
            for idx in activeIndices {
                mountedLines[idx]?.tickActive(
                    nowMs: predictedClockMs,
                    effectStrength: activeConfig.effectStrength,
                    reduceMotion: reduceMotion,
                    throttled: throttled
                )
            }
            if activeBreakIndex >= 0, activeBreakIndex < built.breakSlots.count, let dots = breakDotsView {
                let slot = built.breakSlots[activeBreakIndex]
                dots.update(
                    nowMs: predictedClockMs,
                    startMs: slot.startMs,
                    endMs: slot.endMs,
                    collapsedRowHeight: max(12.0, activeBreakPushHeight),
                    effectStrength: activeConfig.effectStrength,
                    reduceMotion: reduceMotion,
                    throttled: throttled
                )
            }
        } else {
            scrollView.contentOffset = .zero
            springScrollY = 0
            targetScrollOffsetY = 0
            scrollHistory.reset(to: 0, at: CACurrentMediaTime())
            virtualizeVisibleLines(animatedStyle: false)
        }
    }

    private func updateContentSizeAndFooter(built: SpicyDocumentLayout, attributionText: String?, extraPush: CGFloat) {
        let targetH = built.contentHeight + extraPush
        if abs(scrollView.contentSize.height - targetH) > 0.5 || abs(scrollView.contentSize.width - built.width) > 0.5 {
            scrollView.contentSize = CGSize(width: built.width, height: targetH)
        }
        if let text = attributionText, !text.isEmpty {
            let maxW = max(120, built.width - currentMargin * 2)
            if attributionLabel.text != text {
                attributionLabel.text = text
            }
            let fit = attributionLabel.sizeThatFits(CGSize(width: maxW, height: .greatestFiniteMagnitude))
            attributionLabel.frame = CGRect(x: currentMargin, y: built.footerTop + extraPush, width: maxW, height: ceil(fit.height))
            attributionLabel.isHidden = false
        } else if attributionText != nil {
            attributionLabel.isHidden = true
        } else if !attributionLabel.isHidden {
            attributionLabel.frame.origin.y = built.footerTop + extraPush
        }
    }

    private func refreshExtrasMenu() {
        guard let doc = currentDocument, (doc.hasPronunciation || doc.hasTranslation) else {
            extrasButton?.isHidden = true
            return
        }
        if extrasButton == nil {
            var cfg = UIButton.Configuration.filled()
            cfg.baseBackgroundColor = UIColor(white: 1.0, alpha: 0.16)
            cfg.baseForegroundColor = .white
            cfg.cornerStyle = .capsule
            cfg.image = UIImage(
                systemName: "translate",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            )
            let btn = UIButton(configuration: cfg)
            btn.overrideUserInterfaceStyle = .dark
            btn.showsMenuAsPrimaryAction = true
            btn.accessibilityLabel = "Pronunciation and translation"
            addSubview(btn)
            extrasButton = btn
        }
        var actions: [UIMenuElement] = []
        if doc.hasPronunciation {
            let on = hostDelegate?.spicyLyricsShouldShowPronunciation() ?? false
            actions.append(UIAction(
                title: on ? "Hide Pronunciation" : "Show Pronunciation",
                image: UIImage(systemName: "character.phonetic")
            ) { [weak self] _ in
                self?.hostDelegate?.spicyLyricsTogglePronunciation()
            })
        }
        if doc.hasTranslation {
            let on = hostDelegate?.spicyLyricsShouldShowTranslation() ?? false
            actions.append(UIAction(
                title: on ? "Hide Translation" : "Show Translation",
                image: UIImage(systemName: "character.bubble")
            ) { [weak self] _ in
                self?.hostDelegate?.spicyLyricsToggleTranslation()
            })
        }
        extrasButton?.menu = UIMenu(children: actions)
        extrasButton?.isHidden = false
        setNeedsLayout()
    }

    // MARK: - Strict Viewport Virtualization (~5-7 Visible Lines Mounted & Ticked)

    private func lineDistance(of index: Int) -> Int {
        guard let doc = currentDocument, doc.syncType != .none else { return 0 }
        if activeBreakIndex >= 0, let layout = docLayout, activeBreakIndex < layout.breakSlots.count {
            let bLine = layout.breakSlots[activeBreakIndex].beforeLine
            return index >= bLine ? (index - bLine + 1) : (bLine - index)
        }
        if activeIndices.isEmpty {
            return focusLineIndex >= 0 ? abs(index - focusLineIndex) : index
        }
        var nearest = Int.max
        for a in activeIndices {
            let d = abs(index - a)
            if d < nearest { nearest = d }
        }
        return nearest
    }

    private func visualTop(for index: Int, in layout: SpicyDocumentLayout) -> CGFloat {
        let baseTop = layout.lines[index].top
        return index >= activeBreakBeforeLine ? (baseTop + activeBreakPushHeight) : baseTop
    }

    private func virtualizeVisibleLines(animatedStyle: Bool) {
        guard let doc = currentDocument, let layout = docLayout, !layout.lines.isEmpty else { return }

        let viewH = max(1, scrollView.bounds.height)
        let offsetY = scrollView.contentOffset.y
        // Tight viewport buffer (~85pt above/below) so only ~5-7 visible lines stay live in memory
        let mountMinY = offsetY - 85.0
        let mountMaxY = offsetY + viewH + 85.0
        let unmountSlack: CGFloat = 55.0

        // Unmount offscreen inactive lines to freeze them completely
        var toRemove: [Int] = []
        for idx in mountedLines.keys {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            let bottom = vTop + l.height
            let isCurrentlyActive = activeIndices.contains(idx)
            if !isCurrentlyActive && (bottom < mountMinY - unmountSlack || vTop > mountMaxY + unmountSlack) {
                toRemove.append(idx)
            }
        }
        for idx in toRemove {
            mountedLines[idx]?.removeFromSuperview()
            mountedLines.removeValue(forKey: idx)
        }

        let isStatic = (doc.syncType == .none)
        let margin = currentMargin
        let maxW = max(120, layout.width - margin * 2)

        // Mount lines entering the visible band (up to 5 per frame to avoid hitching during fast flicks)
        var createdThisFrame = 0
        for idx in 0..<layout.lines.count {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            let bottom = vTop + l.height
            if bottom < mountMinY || vTop > mountMaxY { continue }

            if let existing = mountedLines[idx] {
                existing.applyDistanceStyle(
                    distance: lineDistance(of: idx),
                    userBrowsing: isUserScrolling,
                    animated: animatedStyle
                )
                continue
            }

            if createdThisFrame >= 5 { continue }
            createdThisFrame += 1

            let view = SpicyLineView(
                lineIndex: idx,
                line: doc.lines[idx],
                layout: l,
                margin: margin,
                maxWidth: maxW,
                config: activeConfig,
                isStaticDocument: isStatic
            )
            let pushY: CGFloat = idx >= activeBreakBeforeLine ? activeBreakPushHeight : 0
            view.applyDynamicVerticalShift(pushY)
            scrollView.addSubview(view)
            mountedLines[idx] = view

            let isActive = activeIndices.contains(idx)
            if isActive && !isStatic {
                view.setActive(true, animated: false)
                view.tickActive(
                    nowMs: predictedClockMs,
                    effectStrength: activeConfig.effectStrength,
                    reduceMotion: hostDelegate?.spicyLyricsIsReduceMotionEnabled() ?? false,
                    throttled: hostDelegate?.spicyLyricsIsPowerThrottled() ?? false
                )
            }
            view.applyDistanceStyle(
                distance: lineDistance(of: idx),
                userBrowsing: isUserScrolling,
                animated: false
            )
        }
    }

    // MARK: - Frame Tick, Clock Smoothing, Wave-Staggered Glide & 3-Dot Collapse

    private func advanceSmoothedClock(link: CADisplayLink) -> Double {
        let rawMs = hostDelegate?.spicyLyricsCurrentPositionMs() ?? -1
        let paused = hostDelegate?.spicyLyricsIsPaused() ?? false
        let targetTs = link.targetTimestamp
        let dtSec = lastClockTimestamp > 0 ? max(0.0, min(0.1, targetTs - lastClockTimestamp)) : 0.0
        let running = !paused && (rawMs != lastReportedRawMs || dtSec < 0.04)

        let reported = Double(rawMs) + (running ? max(0.0, targetTs - CACurrentMediaTime()) * 1000.0 : 0.0)
        let predicted = predictedClockMs + (!paused ? dtSec * 1000.0 : 0.0)
        let err = reported - predicted

        if rawMs < 0 || lastReportedRawMs < 0 || abs(err) > 240.0 {
            predictedClockMs = max(0.0, Double(rawMs))
        } else if paused {
            predictedClockMs = Double(rawMs)
        } else {
            predictedClockMs = max(0.0, predicted + err * 0.09)
        }
        lastReportedRawMs = rawMs
        lastClockTimestamp = targetTs
        return predictedClockMs
    }

    /// Evaluates active >= 2.2s instrumental break slot and computes smooth row-height expansion/collapse
    /// so the final ~350ms shrink collapses seamlessly into the incoming vocal line without any scroll jump.
    private func updateBreakProgress(nowMs: Double) {
        guard let layout = docLayout, activeConfig.showInstrumentalDots, activeConfig.rendererStyle == .spicy else {
            activeBreakIndex = -1
            activeBreakBeforeLine = Int.max
            activeBreakPushHeight = 0
            breakDotsView?.removeFromSuperview()
            return
        }

        var foundIdx = -1
        for (bIdx, slot) in layout.breakSlots.enumerated() {
            if nowMs >= Double(slot.startMs) && nowMs < Double(slot.endMs) {
                foundIdx = bIdx
                break
            }
        }

        guard foundIdx >= 0 else {
            if activeBreakIndex != -1 || activeBreakPushHeight > 0 {
                activeBreakIndex = -1
                activeBreakBeforeLine = Int.max
                activeBreakPushHeight = 0
                breakDotsView?.removeFromSuperview()
                updateContentSizeAndFooter(built: layout, attributionText: nil, extraPush: 0)
            }
            return
        }

        let slot = layout.breakSlots[foundIdx]
        let elapsed = max(0.0, nowMs - Double(slot.startMs))
        let remain = max(0.0, Double(slot.endMs) - nowMs)

        let enterT = (slot.startMs == 0 && elapsed < 360.0) ? 1.0 : min(1.0, elapsed / 280.0)
        let enterEase = 1.0 - pow(1.0 - enterT, 3.0)
        let collapseT = remain < 350.0 ? min(1.0, max(0.0, (350.0 - remain) / 350.0)) : 0.0
        let collapseEase = collapseT * collapseT * (3.0 - 2.0 * collapseT)

        let openFraction = CGFloat(enterEase * (1.0 - collapseEase))
        activeBreakIndex = foundIdx
        activeBreakBeforeLine = slot.beforeLine
        activeBreakPushHeight = slot.rowHeight * openFraction

        if breakDotsView == nil {
            breakDotsView = SpicyBreakDotsView(fontSize: currentBaseFontSize)
        }
        if let dots = breakDotsView {
            let margin = currentMargin
            dots.alignRight = slot.alignRight
            dots.frame = CGRect(
                x: margin,
                y: slot.baseY,
                width: max(120, layout.width - margin * 2),
                height: max(1.0, slot.rowHeight)
            )
            if dots.superview !== scrollView {
                scrollView.addSubview(dots)
            }
        }
        updateContentSizeAndFooter(built: layout, attributionText: nil, extraPush: activeBreakPushHeight)
    }

    private func applyDynamicOffsetsToMountedLines(frameTimestamp: CFTimeInterval, dt: Double, snap: Bool) {
        let reduceMotion = hostDelegate?.spicyLyricsIsReduceMotionEnabled() ?? false
        let throttled = hostDelegate?.spicyLyricsIsPowerThrottled() ?? false
        let strength = activeConfig.effectStrength
        let waveActive = !snap && !isUserScrolling && !reduceMotion && !throttled
            && activeConfig.rendererStyle == .spicy && strength > 0.01
            && (isAutoScrollAnimating || frameTimestamp <= waveSettleDeadline)

        // ~35ms per visible row at default Spicy strength (scaled gently by Effects & Glow Strength)
        let staggerPerRowSec: Double = waveActive ? (0.035 * min(1.38, max(0.42, strength))) : 0.0
        let originRow = max(0, focusLineIndex - 1)
        let easeAlpha = min(1.0, dt * 11.0)

        for (idx, lineView) in mountedLines {
            let pushY: CGFloat = idx >= activeBreakBeforeLine ? activeBreakPushHeight : 0.0
            if !waveActive {
                lineView.smoothedWaveDelay = -1
                lineView.applyDynamicVerticalShift(pushY)
                continue
            }

            let rank = Double(max(0, min(6, idx - originRow)))
            let targetDelay = rank * staggerPerRowSec
            if lineView.smoothedWaveDelay < 0 {
                lineView.smoothedWaveDelay = targetDelay
            } else {
                lineView.smoothedWaveDelay += (targetDelay - lineView.smoothedWaveDelay) * easeAlpha
            }

            let delayedY = scrollHistory.sample(at: frameTimestamp - lineView.smoothedWaveDelay, fallback: springScrollY)
            let waveY = max(-46.0, min(46.0, springScrollY - delayedY))
            lineView.applyDynamicVerticalShift(pushY + waveY)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let delegate = hostDelegate else { return }

        // 1. Detect track changes or newly arrived higher-precision documents
        let trackID = delegate.spicyLyricsCurrentTrackID()
        if trackID != currentTrackID {
            currentTrackID = trackID
            currentDocument = nil
            resetDocumentViews()
        }

        if let tid = trackID {
            let latestDoc = delegate.spicyLyricsDocument(forTrackID: tid)
            if let latestDoc, latestDoc !== currentDocument {
                currentDocument = latestDoc
                if bounds.width > 80 {
                    rebuildDocumentLayout()
                }
            }
        }

        updateStatusOverlay(trackID: trackID)

        guard let doc = currentDocument, let layout = docLayout else {
            return
        }

        // Refresh attribution text if it arrived asynchronously after initial build
        if attributionLabel.isHidden, delegate.spicyLyricsShouldShowAttribution() {
            if let attr = delegate.spicyLyricsAttribution(forTrackID: trackID ?? ""), !attr.isEmpty {
                updateContentSizeAndFooter(built: layout, attributionText: attr, extraPush: activeBreakPushHeight)
            }
        }

        if doc.syncType == .none {
            virtualizeVisibleLines(animatedStyle: false)
            return
        }

        // 2. Advance smoothed playback clock, >= 2.2s instrumental 3-dot collapse & active line state
        let nowMs = advanceSmoothedClock(link: link)
        let frameTs = link.targetTimestamp
        let dt = max(1.0 / 240.0, min(1.0 / 20.0, frameTs - link.timestamp))

        updateBreakProgress(nowMs: nowMs)
        evaluateActiveLines(nowMs: nowMs, initialSnap: false, frameTimestamp: frameTs)

        let reduceMotion = delegate.spicyLyricsIsReduceMotionEnabled()
        let throttled = delegate.spicyLyricsIsPowerThrottled()

        // 3. Exact analytical critically-damped auto-scroll glide (frame-rate independent at 60 & 120 Hz)
        if !isUserScrolling && isAutoScrollAnimating {
            if reduceMotion {
                springScrollY = targetScrollOffsetY
                springScrollVelocity = 0
                isAutoScrollAnimating = false
                scrollView.contentOffset = CGPoint(x: 0, y: springScrollY)
            } else {
                let omega: CGFloat = activeConfig.rendererStyle == .normal
                    ? 13.5
                    : activeConfig.scrollPreset.springOmega
                let dtCG = CGFloat(dt)
                let d0 = springScrollY - targetScrollOffsetY
                let v0 = springScrollVelocity
                let expTerm = exp(-omega * dtCG)
                let c2 = v0 + omega * d0
                let d1 = (d0 + c2 * dtCG) * expTerm
                let v1 = (v0 - omega * c2 * dtCG) * expTerm

                springScrollY = targetScrollOffsetY + d1
                springScrollVelocity = v1
                waveSettleDeadline = frameTs + 0.30

                if abs(d1) < 0.25 && abs(v1) < 1.2 {
                    springScrollY = targetScrollOffsetY
                    springScrollVelocity = 0
                    isAutoScrollAnimating = false
                }
                scrollView.contentOffset = CGPoint(x: 0, y: springScrollY)
            }
        }
        scrollHistory.record(y: scrollView.contentOffset.y, at: frameTs)

        virtualizeVisibleLines(animatedStyle: true)
        applyDynamicOffsetsToMountedLines(frameTimestamp: frameTs, dt: dt, snap: false)

        // 4. Only animate currently visible active lines (~5-7 lines in viewport); offscreen lines stay frozen!
        let viewH = scrollView.bounds.height
        let visMinY = scrollView.contentOffset.y - 45.0
        let visMaxY = scrollView.contentOffset.y + viewH + 45.0
        let strength = activeConfig.effectStrength

        for idx in activeIndices {
            guard let lineView = mountedLines[idx], idx < layout.lines.count else { continue }
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            if (vTop + l.height) >= visMinY && vTop <= visMaxY {
                lineView.tickActive(
                    nowMs: nowMs,
                    effectStrength: strength,
                    reduceMotion: reduceMotion,
                    throttled: throttled
                )
            }
        }

        // 5. Update progressive 3-dot instrumental wave & smooth final ~350ms shrink/fade
        if activeBreakIndex >= 0, activeBreakIndex < layout.breakSlots.count, let dots = breakDotsView {
            let slot = layout.breakSlots[activeBreakIndex]
            if dots.frame.maxY >= visMinY && dots.frame.minY <= visMaxY {
                dots.update(
                    nowMs: nowMs,
                    startMs: slot.startMs,
                    endMs: slot.endMs,
                    collapsedRowHeight: max(12.0, activeBreakPushHeight),
                    effectStrength: strength,
                    reduceMotion: reduceMotion,
                    throttled: throttled
                )
            }
        }
    }

    private func evaluateActiveLines(nowMs: Double, initialSnap: Bool, frameTimestamp: CFTimeInterval) {
        guard let doc = currentDocument, let layout = docLayout, !doc.lines.isEmpty else { return }
        let nowInt = Int(floor(nowMs))
        let openBreak = activeBreakIndex

        // Find all overlapping vocal lines currently being sung (up to 4 simultaneous voices)
        var lastStarted = -1
        while lastStarted + 1 < doc.lines.count && doc.lines[lastStarted + 1].startTimeMs <= nowInt {
            lastStarted += 1
        }

        var newlySung: [Int] = []
        if lastStarted >= 0 {
            for i in 0...lastStarted {
                let sungEnd = doc.lines[i].sungEndTimeMs
                if sungEnd > nowInt || (i == lastStarted && openBreak < 0) {
                    newlySung.append(i)
                    if newlySung.count == 4 { break }
                }
            }
        }

        let newFocus: Int
        if openBreak >= 0 && openBreak < layout.breakSlots.count {
            newFocus = layout.breakSlots[openBreak].beforeLine
        } else if let firstActive = newlySung.first {
            newFocus = firstActive
        } else {
            newFocus = max(0, lastStarted)
        }

        let prevFocus = focusLineIndex
        guard initialSnap || newFocus != prevFocus || openBreak != lastEvaluatedBreakIndex || newlySung != activeIndices else {
            return
        }
        lastEvaluatedBreakIndex = openBreak

        let bigJump = initialSnap || (prevFocus >= 0 && abs(newFocus - prevFocus) > 4)

        // Deactivate lines no longer sung
        for oldIdx in activeIndices where !newlySung.contains(oldIdx) {
            mountedLines[oldIdx]?.setActive(false, animated: !bigJump)
        }
        // Activate newly sung lines
        for newIdx in newlySung where !activeIndices.contains(newIdx) {
            mountedLines[newIdx]?.setActive(true, animated: !bigJump)
        }

        activeIndices = newlySung
        focusLineIndex = newFocus

        // Compute target scroll offset anchored at ~27% from top.
        // Because slot.baseY == layout.lines[slot.beforeLine].top, transitioning from the 3-dot collapse
        // into the incoming line keeps the exact same targetScrollOffsetY with ZERO backward jump!
        let anchorY = scrollView.bounds.height * layout.anchorRatio
        let focusTopY: CGFloat
        if openBreak >= 0 && openBreak < layout.breakSlots.count {
            focusTopY = layout.breakSlots[openBreak].baseY
        } else if newFocus >= 0 && newFocus < layout.lines.count {
            focusTopY = layout.lines[newFocus].top
        } else {
            focusTopY = anchorY
        }

        let maxScrollY = max(0, layout.contentHeight + activeBreakPushHeight - scrollView.bounds.height)
        let desiredOffset = max(0, min(maxScrollY, focusTopY - anchorY))
        targetScrollOffsetY = desiredOffset

        if isUserScrolling && !scrollView.isDragging && !scrollView.isDecelerating && CACurrentMediaTime() >= manualScrollIdleDeadline {
            snapBackToSync(at: frameTimestamp)
        } else if !isUserScrolling {
            if bigJump {
                springScrollY = desiredOffset
                springScrollVelocity = 0
                isAutoScrollAnimating = false
                scrollView.contentOffset = CGPoint(x: 0, y: desiredOffset)
                scrollHistory.reset(to: desiredOffset, at: frameTimestamp)
            } else {
                springScrollY = scrollView.contentOffset.y
                isAutoScrollAnimating = true
                waveSettleDeadline = frameTimestamp + 0.35
            }
        }

        virtualizeVisibleLines(animatedStyle: !bigJump)
    }

    // MARK: - Manual Scroll Yield & Automatic Idle Re-Sync

    private func snapBackToSync(at timestamp: CFTimeInterval = CACurrentMediaTime()) {
        autoResumeWorkItem?.cancel()
        autoResumeWorkItem = nil
        manualScrollIdleDeadline = 0
        guard isUserScrolling else { return }
        // Stop any residual scroll deceleration cleanly before handing off to the spring
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        isUserScrolling = false

        springScrollY = scrollView.contentOffset.y
        springScrollVelocity = 0
        scrollHistory.reset(to: springScrollY, at: timestamp)
        isAutoScrollAnimating = true
        virtualizeVisibleLines(animatedStyle: true)
    }

    private func scheduleIdleAutoSync() {
        autoResumeWorkItem?.cancel()
        guard let doc = currentDocument, doc.syncType != SGSpicySyncType.none else { return }
        manualScrollIdleDeadline = CACurrentMediaTime() + Self.autoResumeDelay
        let item = DispatchWorkItem { [weak self] in
            self?.snapBackToSync()
        }
        autoResumeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoResumeDelay, execute: item)
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        autoResumeWorkItem?.cancel()
        autoResumeWorkItem = nil
        isAutoScrollAnimating = false
        manualScrollIdleDeadline = .infinity
        if !isUserScrolling {
            isUserScrolling = true
            // Clear any in-flight wave offsets so touch dragging tracks 1:1 with the finger
            for (idx, lineView) in mountedLines {
                let pushY: CGFloat = idx >= activeBreakBeforeLine ? activeBreakPushHeight : 0
                lineView.smoothedWaveDelay = -1
                lineView.applyDynamicVerticalShift(pushY)
            }
            virtualizeVisibleLines(animatedStyle: true)
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if isUserScrolling || currentDocument?.syncType == SGSpicySyncType.none {
            virtualizeVisibleLines(animatedStyle: false)
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            scheduleIdleAutoSync()
        } else {
            manualScrollIdleDeadline = .infinity
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleIdleAutoSync()
    }

    // MARK: - Tap-to-Seek & Long-Press Line Meanings

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard let doc = currentDocument, let layout = docLayout, doc.syncType != .none else { return }
        let ptInSelf = recognizer.location(in: self)
        if let extras = extrasButton, !extras.isHidden && extras.frame.insetBy(dx: -8, dy: -8).contains(ptInSelf) {
            return
        }

        let pt = recognizer.location(in: scrollView)
        let halfGap = currentLineGap * 0.5

        // Hit-test only mounted visible lines (~5-7 items) using their exact dynamic vertical position
        for (idx, lineView) in mountedLines {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            let hitRect = CGRect(x: 0, y: vTop - halfGap, width: layout.width, height: l.height + currentLineGap)
            if hitRect.contains(pt) {
                let targetMs = doc.lines[idx].startTimeMs
                UIView.animate(withDuration: 0.12, animations: {
                    lineView.alpha = 1.0
                })
                hostDelegate?.spicyLyricsDidTriggerHaptic()
                hostDelegate?.spicyLyricsDidTapSeek(toMs: targetMs)

                let nowTs = CACurrentMediaTime()
                predictedClockMs = Double(targetMs)
                lastReportedRawMs = targetMs
                autoResumeWorkItem?.cancel()
                autoResumeWorkItem = nil
                manualScrollIdleDeadline = 0
                scrollView.setContentOffset(scrollView.contentOffset, animated: false)
                isUserScrolling = false
                scrollHistory.reset(to: scrollView.contentOffset.y, at: nowTs)
                updateBreakProgress(nowMs: Double(targetMs))
                evaluateActiveLines(nowMs: Double(targetMs), initialSnap: false, frameTimestamp: nowTs)
                springScrollY = scrollView.contentOffset.y
                isAutoScrollAnimating = true
                return
            }
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, let doc = currentDocument, let layout = docLayout else { return }
        let pt = recognizer.location(in: scrollView)
        let halfGap = currentLineGap * 0.5
        for idx in mountedLines.keys {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            let hitRect = CGRect(x: 0, y: vTop - halfGap, width: layout.width, height: l.height + currentLineGap)
            if hitRect.contains(pt) {
                hostDelegate?.spicyLyricsDidLongPressLine(atIndex: idx, lineText: doc.lines[idx].plainText)
                return
            }
        }
    }
}
