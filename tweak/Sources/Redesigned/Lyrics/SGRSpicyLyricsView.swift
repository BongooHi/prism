// Native Swift Spicy Lyrics Renderer (lean & battery-safe for iPhone 12 Pro and ProMotion displays).
//
// Visual choreography:
//   - Character/syllable gradient sweep fill via CALayer masks (monotone cubic across joined syllables)
//   - Under-damped / near-critical spring lift & gentle swell on active syllables
//   - Subtle additive text glow (CALayer shadow bloom) exclusively on active sustained notes
//   - Tucked, scaled background vocals (x-bg vocal groups & parenthesized bg lines)
//   - Opposite-side duet alignment (agent="v2" / "v1000" / "v2000" & RTL script awareness)
//   - Smooth alpha + scale distance falloff for inactive lines (NO WKWebView, NO per-line UIVisualEffectView
//     or CAFilter gaussianBlur layers so thermals and battery stay cool)
//   - Strict viewport virtualization: only ~5–7 visible lines are mounted & animated; offscreen lines freeze
//   - Smooth spring auto-scroll that yields 1:1 on manual drag and offers a dark "Sync" pill to snap back
//   - Tap-to-seek on any timed line + subtle source & mapper credit footer at the bottom of the scroll view

import UIKit
import QuartzCore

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
    let sweepOffset: CGFloat
}

private struct SpicyGroupLayout {
    let syllablePlacements: [SpicySyllablePlacement]
    let romanPlacements: [SpicySyllablePlacement]
    let romanPlainFrame: CGRect?
    let totalSweepWidth: CGFloat
    let romanSweepWidth: CGFloat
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

private struct SpicyDocumentLayout {
    let width: CGFloat
    let lines: [SpicyLineLayout]
    let breakSlots: [(startMs: Int, endMs: Int, beforeLine: Int, y: CGFloat, alignRight: Bool)]
    let footerTop: CGFloat
    let contentHeight: CGFloat
    let anchorRatio: CGFloat
}

// MARK: - Layout Engine (Thread-Safe Pure CoreText / UIFont Measurement)

private enum SpicyLayoutBuilder {
    static let sweepFeather: CGFloat = 18.0
    static let rowTighten: CGFloat = 2.0
    static let bgScale: CGFloat = 0.66
    static let bgGap: CGFloat = 4.0
    static let partGap: CGFloat = 5.0
    static let breakMinDurationMs: Int = 6500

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
        let spaceW = ceil((" " as NSString).size(withAttributes: [.font: font]).width)

        struct RawPos {
            var x: CGFloat
            var w: CGFloat
            var offset: CGFloat
            var row: Int
        }

        var raw: [RawPos] = []
        raw.reserveCapacity(syllables.count)
        var x: CGFloat = 0
        var sweepCursor: CGFloat = 0
        var row = 0

        for i in 0..<syllables.count {
            let syl = syllables[i]
            let w = max(1, ceil((syl.text as NSString).size(withAttributes: [.font: font]).width))
            let needsSpace = (i > 0) && !syl.joinedToPrevious && !syllables[i - 1].isPartOfWord
            var lead = (x > 0 && needsSpace) ? spaceW : 0
            if x > 0 && (x + lead + w > maxWidth) {
                row += 1
                x = 0
                lead = 0
            }
            x += lead
            sweepCursor += lead
            raw.append(RawPos(x: x, w: w, offset: sweepCursor, row: row))
            x += w
            sweepCursor += w
        }

        let rowCount = syllables.isEmpty ? 0 : (row + 1)
        var rects: [CGRect] = raw.map { CGRect(x: $0.x, y: CGFloat($0.row) * rowStep, width: $0.w, height: lineH) }
        settleRowAlignment(&rects, rows: raw.map(\.row), rowCount: rowCount, maxWidth: maxWidth, isRTL: isRTL, alignRight: alignRight)

        let placements: [SpicySyllablePlacement] = zip(rects, raw).map {
            SpicySyllablePlacement(frame: $0.0, sweepOffset: $0.1.offset)
        }
        var currentBottom: CGFloat = rowCount > 0 ? (CGFloat(rowCount - 1) * rowStep + lineH) : 0

        // Optional Romanization / Pronunciation sub-row
        var romPlacements: [SpicySyllablePlacement] = []
        var romSweepWidth: CGFloat = 0
        var romPlainRect: CGRect? = nil

        if let rFont = romanFont {
            if !romanSyllables.isEmpty {
                let rTop = currentBottom + 2
                let rLineH = ceil(rFont.lineHeight)
                let rStep = max(12, rLineH - 2)
                let rSpace = ceil((" " as NSString).size(withAttributes: [.font: rFont]).width)
                var rx: CGFloat = 0
                var rSweep: CGFloat = 0
                var rRow = 0
                var rRaw: [RawPos] = []
                for i in 0..<romanSyllables.count {
                    let rs = romanSyllables[i]
                    let rw = max(1, ceil((rs.text as NSString).size(withAttributes: [.font: rFont]).width))
                    let rNeedsSpace = (i > 0) && !rs.joinedToPrevious && !romanSyllables[i - 1].isPartOfWord
                    var rLead = (rx > 0 && rNeedsSpace) ? rSpace : 0
                    if rx > 0 && (rx + rLead + rw > maxWidth) {
                        rRow += 1
                        rx = 0
                        rLead = 0
                    }
                    rx += rLead
                    rSweep += rLead
                    rRaw.append(RawPos(x: rx, w: rw, offset: rSweep, row: rRow))
                    rx += rw
                    rSweep += rw
                }
                let rRowCount = rRow + 1
                var rRects = rRaw.map { CGRect(x: $0.x, y: rTop + CGFloat($0.row) * rStep, width: $0.w, height: rLineH) }
                settleRowAlignment(&rRects, rows: rRaw.map(\.row), rowCount: rRowCount, maxWidth: maxWidth, isRTL: false, alignRight: alignRight)
                romPlacements = zip(rRects, rRaw).map { SpicySyllablePlacement(frame: $0.0, sweepOffset: $0.1.offset) }
                romSweepWidth = rSweep
                currentBottom = rTop + CGFloat(rRowCount - 1) * rStep + rLineH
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
            syllablePlacements: placements,
            romanPlacements: romPlacements,
            romanPlainFrame: romPlainRect,
            totalSweepWidth: sweepCursor,
            romanSweepWidth: romSweepWidth,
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
            if alignRight ? (shift <= 0) : (shift >= 0) {
                if !alignRight && shift < 0 {
                    for i in 0..<rects.count where rows[i] == r { rects[i].origin.x += shift }
                }
                continue
            }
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
        let breakRowHeight = ceil(lyricsFont.lineHeight) + lineGap * 0.75

        var yCursor: CGFloat = round(viewportSize.height * anchorRatio)
        var lineLayouts: [SpicyLineLayout] = []
        lineLayouts.reserveCapacity(document.lines.count)
        var breakSlots: [(startMs: Int, endMs: Int, beforeLine: Int, y: CGFloat, alignRight: Bool)] = []

        var sungToMs = 0
        let isTimed = (document.syncType != .none)

        for (idx, line) in document.lines.enumerated() {
            let leadText = line.lead.plainText
            let isRTL = sgIsRightToLeftText(leadText)
            let alignRight = (line.isOppositeAligned != isRTL)

            // Instrumental break slot before this line when gap >= 6.5s
            if isTimed && (line.startTimeMs - sungToMs >= breakMinDurationMs) {
                let breakY = yCursor
                breakSlots.append((
                    startMs: sungToMs,
                    endMs: line.startTimeMs,
                    beforeLine: idx,
                    y: breakY,
                    alignRight: alignRight
                ))
                yCursor += breakRowHeight
            }
            sungToMs = max(sungToMs, line.sungEndTimeMs)

            // Standalone background vocal lines tuck slightly closer to the preceding lead line
            if line.isBackgroundLine && idx > 0 {
                yCursor = max(0, yCursor - lineGap * 0.42)
            }

            let effectiveLeadFont = line.isBackgroundLine ? bgLeadFont : lyricsFont
            let effectiveRomanFont = line.isBackgroundLine ? bgRomanFont : romanFont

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

// MARK: - Syllable View (Dim Base + Gradient-Masked Lit Layer + Spring Lift + Sustained Glow)

private final class SpicySyllableView: UIView {
    let syllable: SGSpicySyllable
    let sweepOffset: CGFloat
    let isBackground: Bool
    private let isRTL: Bool
    private let dimLabel: UILabel
    private let litLabel: UILabel
    private let maskGradient: CAGradientLayer

    private var lastFillLocal: CGFloat = .nan
    private var lastTranslateY: CGFloat = 0
    private var lastScale: CGFloat = 1
    private var lastGlowOpacity: Float = 0

    init(
        syllable: SGSpicySyllable,
        placement: SpicySyllablePlacement,
        font: UIFont,
        isRTL: Bool,
        isBackground: Bool
    ) {
        self.syllable = syllable
        self.sweepOffset = placement.sweepOffset
        self.isBackground = isBackground
        self.isRTL = isRTL
        let rect = CGRect(origin: .zero, size: placement.frame.size)
        self.dimLabel = UILabel(frame: rect)
        self.litLabel = UILabel(frame: rect)
        self.maskGradient = CAGradientLayer()
        super.init(frame: placement.frame)
        self.isUserInteractionEnabled = false

        let dimAlpha: CGFloat = isBackground ? 0.25 : 0.32
        let litAlpha: CGFloat = isBackground ? 0.84 : 1.0

        configureLabel(dimLabel, text: syllable.text, font: font, color: UIColor(white: 1.0, alpha: dimAlpha), isRTL: isRTL)
        configureLabel(litLabel, text: syllable.text, font: font, color: UIColor(white: 1.0, alpha: litAlpha), isRTL: isRTL)

        // Keep masked layer hidden while inactive so Core Animation skips offscreen mask compositing.
        litLabel.isHidden = true
        addSubview(dimLabel)
        addSubview(litLabel)

        let feather = SpicyLayoutBuilder.sweepFeather
        let maskW = max(1, rect.width + feather)
        maskGradient.colors = [
            UIColor.white.cgColor,
            UIColor.white.cgColor,
            UIColor.clear.cgColor,
        ]
        maskGradient.locations = [
            0.0,
            NSNumber(value: Double(max(0, (maskW - feather) / maskW))),
            1.0,
        ]
        maskGradient.startPoint = CGPoint(x: isRTL ? 1.0 : 0.0, y: 0.5)
        maskGradient.endPoint = CGPoint(x: isRTL ? 0.0 : 1.0, y: 0.5)
        litLabel.layer.mask = maskGradient

        // Prepare additive glow properties on litLabel.layer (shadowOpacity=0 costs 0 GPU until sustained)
        litLabel.layer.shadowColor = UIColor.white.cgColor
        litLabel.layer.shadowOffset = .zero
        litLabel.layer.shadowOpacity = 0
        litLabel.layer.shadowRadius = 5

        updateSweep(cursor: -.greatestFiniteMagnitude)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configureLabel(_ label: UILabel, text: String, font: UIFont, color: UIColor, isRTL: Bool) {
        label.font = font
        label.textColor = color
        label.backgroundColor = .clear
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

    func setLitVisible(_ visible: Bool) {
        if litLabel.isHidden == visible {
            litLabel.isHidden = !visible
        }
        if !visible {
            clearGlow()
        }
    }

    func setLitAlpha(_ alpha: CGFloat) {
        if abs(litLabel.alpha - alpha) > 0.005 {
            litLabel.alpha = alpha
        }
    }

    func updateSweep(cursor: CGFloat) {
        let w = bounds.width
        let h = bounds.height
        let feather = SpicyLayoutBuilder.sweepFeather
        let local = max(-feather * 0.5, min(w + feather * 0.5, cursor - sweepOffset))
        guard local != lastFillLocal else { return }
        lastFillLocal = local

        let left = isRTL ? (w - local - feather * 0.5) : (local - feather * 0.5 - w)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskGradient.frame = CGRect(x: left, y: -h * 0.35, width: w + feather, height: h * 1.7)
        CATransaction.commit()
    }

    func updateChoreography(nowMs: Double, wholeStartMs: Double?, reduceMotion: Bool, throttled: Bool) {
        if reduceMotion || throttled {
            resetTransformAndGlow()
            return
        }

        let start = wholeStartMs ?? Double(syllable.startTimeMs)
        let rawDuration = wholeStartMs != nil ? 760.0 : Double(max(180, syllable.durationMs))
        let leadIn = 45.0
        let elapsed = nowMs - (start - leadIn)

        if elapsed <= 0 {
            resetTransformAndGlow()
            return
        }

        // Spicy spring lift + subtle scale swell
        let window = max(480.0, min(1400.0, rawDuration + 220.0))
        let u = min(1.8, elapsed / window)

        // Analytic under-damped Spicy spring (damping=0.68, omega=6.8) -> soft rise with tiny organic crest
        let zeta = 0.68
        let omega = 6.8
        let omegaD = omega * sqrt(1.0 - zeta * zeta)
        let decay = exp(-zeta * omega * u)
        let spring = 1.0 - decay * (cos(omegaD * u) + (zeta / sqrt(1.0 - zeta * zeta)) * sin(omegaD * u))

        let sustained = wholeStartMs == nil && syllable.isSustained
        let maxLift: CGFloat = isBackground ? 1.8 : (sustained ? 3.5 : 2.6)
        let targetY = -maxLift * CGFloat(max(0.0, min(1.12, spring)))

        // Subtle scale swell during active vocalization, settling back to 1.0
        let sungWindow = max(220.0, rawDuration)
        let sungProgress = (nowMs - start) / sungWindow
        var targetScale: CGFloat = 1.0
        if wholeStartMs == nil && sungProgress > 0.0 && sungProgress < 1.15 {
            let bell = sin(min(1.0, sungProgress / 1.15) * .pi)
            let peakAdd: CGFloat = isBackground ? 0.014 : (sustained ? 0.048 : 0.024)
            targetScale = 1.0 + peakAdd * CGFloat(bell)
        }

        applyTransform(translateY: targetY, scale: targetScale)

        // Subtle additive text glow on sustained notes only
        if sustained && !isBackground && sungProgress > 0.0 && sungProgress < 1.12 {
            let p = min(1.0, max(0.0, sungProgress / 1.12))
            let glow: Double
            if p < 0.16 {
                glow = p / 0.16
            } else if p < 0.68 {
                glow = 1.0
            } else {
                glow = max(0.0, 1.0 - (p - 0.68) / 0.32)
            }
            applyGlow(intensity: glow)
        } else {
            clearGlow()
        }
    }

    func resetTransformAndGlow() {
        applyTransform(translateY: 0, scale: 1.0)
        clearGlow()
    }

    private func applyTransform(translateY: CGFloat, scale: CGFloat) {
        guard abs(translateY - lastTranslateY) > 0.04 || abs(scale - lastScale) > 0.0015 else { return }
        lastTranslateY = translateY
        lastScale = scale
        if abs(translateY) < 0.03 && abs(scale - 1.0) < 0.001 {
            transform = .identity
        } else {
            transform = CGAffineTransform(translationX: 0, y: translateY).scaledBy(x: scale, y: scale)
        }
    }

    private func applyGlow(intensity: Double) {
        let opacity = Float(min(0.55, max(0.0, intensity * 0.52)))
        guard abs(opacity - lastGlowOpacity) > 0.015 else { return }
        lastGlowOpacity = opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        litLabel.layer.shadowOpacity = opacity
        litLabel.layer.shadowRadius = CGFloat(4.0 + 7.5 * intensity)
        CATransaction.commit()
    }

    private func clearGlow() {
        guard lastGlowOpacity > 0 else { return }
        lastGlowOpacity = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        litLabel.layer.shadowOpacity = 0
        CATransaction.commit()
    }
}

// MARK: - Monotone Cubic Sweep Track (Fritsch-Carlson Hermite Spline)

private final class SpicyVocalSweepTrack {
    struct Knot {
        var ms: Double
        var x: Double
        var slope: Double
    }

    let views: [SpicySyllableView]
    let wholeStartMs: Double?
    private let knots: [Knot]

    init(views: [SpicySyllableView], wholeStartMs: Double?) {
        self.views = views
        self.wholeStartMs = wholeStartMs
        if wholeStartMs != nil || views.isEmpty {
            self.knots = []
            return
        }

        let featherHalf = Double(SpicyLayoutBuilder.sweepFeather * 0.5)
        var rawKnots: [Knot] = []
        rawKnots.reserveCapacity(views.count + 1)

        for i in 0...views.count {
            let v = views[min(i, views.count - 1)]
            let ms = Double(i < views.count ? v.syllable.startTimeMs : v.syllable.endTimeMs)
            let x: Double
            if i == 0 {
                x = -featherHalf
            } else if i < views.count {
                x = Double(v.sweepOffset)
            } else {
                x = Double(v.sweepOffset + v.bounds.width) + featherHalf
            }
            if let last = rawKnots.last, ms <= last.ms {
                rawKnots[rawKnots.count - 1].x = x
            } else {
                rawKnots.append(Knot(ms: ms, x: x, slope: 0))
            }
        }

        let n = rawKnots.count
        if n >= 2 {
            func secant(_ idx: Int) -> Double {
                let dt = max(1.0, rawKnots[idx + 1].ms - rawKnots[idx].ms)
                return (rawKnots[idx + 1].x - rawKnots[idx].x) / dt
            }
            for k in 0..<n {
                if k == 0 {
                    rawKnots[k].slope = secant(0)
                } else if k == n - 1 {
                    rawKnots[k].slope = secant(n - 2)
                } else {
                    let s0 = secant(k - 1)
                    let s1 = secant(k)
                    let h0 = max(1.0, rawKnots[k].ms - rawKnots[k - 1].ms)
                    let h1 = max(1.0, rawKnots[k + 1].ms - rawKnots[k].ms)
                    let weighted = (s0 * h1 + s1 * h0) / (h0 + h1)
                    rawKnots[k].slope = max(0.0, min(min(2.0 * s0, 2.0 * s1), weighted))
                }
            }
        }
        self.knots = rawKnots
    }

    func cursor(atMs ms: Double) -> CGFloat {
        if wholeStartMs != nil { return .greatestFiniteMagnitude }
        guard !knots.isEmpty else { return -.greatestFiniteMagnitude }
        if ms <= knots[0].ms { return CGFloat(knots[0].x) }
        if knots.count == 1 || ms >= knots[knots.count - 1].ms {
            return CGFloat(knots[knots.count - 1].x)
        }
        // Binary search knot interval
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

    func tick(nowMs: Double, reduceMotion: Bool, throttled: Bool) {
        let cur = cursor(atMs: nowMs)
        for v in views {
            v.updateSweep(cursor: cur)
            v.updateChoreography(nowMs: nowMs, wholeStartMs: wholeStartMs, reduceMotion: reduceMotion, throttled: throttled)
        }
    }
}

// MARK: - Line View (Lead + Romanization + Tucked Background Vocals + Translation)

private final class SpicyLineView: UIView {
    let lineIndex: Int
    let line: SGSpicyLyricLine
    let alignRight: Bool

    private var sweepTracks: [SpicyVocalSweepTrack] = []
    private var allSyllableViews: [SpicySyllableView] = []
    private var staticAuxLabels: [UILabel] = []
    private var isActiveState = false
    private var activeGeneration = 0
    private var currentDistanceAlpha: CGFloat = -1
    private var currentDistanceScale: CGFloat = -1

    init(
        lineIndex: Int,
        line: SGSpicyLyricLine,
        layout: SpicyLineLayout,
        margin: CGFloat,
        maxWidth: CGFloat,
        simulateWords: Bool,
        isStaticDocument: Bool
    ) {
        self.lineIndex = lineIndex
        self.line = line
        self.alignRight = layout.alignRight
        super.init(frame: CGRect(x: margin, y: layout.top, width: maxWidth, height: layout.height))

        // Set horizontal anchor to the aligned edge so inactive lines scale cleanly toward their vocal side.
        let anchorX: CGFloat = layout.alignRight ? 1.0 : 0.0
        layer.anchorPoint = CGPoint(x: anchorX, y: 0.5)
        frame = CGRect(x: margin, y: layout.top, width: maxWidth, height: layout.height)

        let sweepAsSyllables = (line.syncType == .syllable) || (line.syncType == .line && simulateWords)

        // 1. Lead vocal group
        mountVocalGroup(
            group: line.lead,
            groupLayout: layout.leadLayout,
            topOffset: layout.leadTop,
            leadFont: layout.leadFont,
            romanFont: layout.romanFont,
            isBackground: line.isBackgroundLine,
            alignRight: layout.alignRight,
            sweepAsSyllables: sweepAsSyllables,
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
                sweepAsSyllables: sweepAsSyllables,
                isStaticDocument: isStaticDocument
            )
        }

        // 3. Optional translation label
        if let transFrame = layout.translationFrame, let tFont = layout.transFont, let trans = line.translation {
            let lbl = UILabel(frame: transFrame)
            lbl.numberOfLines = 0
            lbl.font = tFont
            lbl.textColor = UIColor(white: 1.0, alpha: isStaticDocument ? 0.68 : 0.34)
            lbl.textAlignment = layout.alignRight ? .right : .left
            lbl.text = trans
            addSubview(lbl)
            staticAuxLabels.append(lbl)
        }

        if isStaticDocument {
            for sv in allSyllableViews {
                sv.setLitVisible(true)
                sv.setLitAlpha(1.0)
                sv.updateSweep(cursor: .greatestFiniteMagnitude)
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
        sweepAsSyllables: Bool,
        isStaticDocument: Bool
    ) {
        var views: [SpicySyllableView] = []
        views.reserveCapacity(group.syllables.count)
        for (i, syl) in group.syllables.enumerated() where i < groupLayout.syllablePlacements.count {
            var p = groupLayout.syllablePlacements[i]
            p = SpicySyllablePlacement(frame: p.frame.offsetBy(dx: 0, dy: topOffset), sweepOffset: p.sweepOffset)
            let sv = SpicySyllableView(
                syllable: syl,
                placement: p,
                font: leadFont,
                isRTL: groupLayout.isRTL,
                isBackground: isBackground
            )
            addSubview(sv)
            views.append(sv)
            allSyllableViews.append(sv)
        }
        if !views.isEmpty && !isStaticDocument {
            let wholeStart: Double? = sweepAsSyllables ? nil : Double(group.startTimeMs)
            sweepTracks.append(SpicyVocalSweepTrack(views: views, wholeStartMs: wholeStart))
        }

        // Romanization sub-row
        if let rFont = romanFont {
            if !group.romanizedSyllables.isEmpty && groupLayout.romanPlacements.count == group.romanizedSyllables.count {
                var rViews: [SpicySyllableView] = []
                for (i, rs) in group.romanizedSyllables.enumerated() {
                    var rp = groupLayout.romanPlacements[i]
                    rp = SpicySyllablePlacement(frame: rp.frame.offsetBy(dx: 0, dy: topOffset), sweepOffset: rp.sweepOffset)
                    let rv = SpicySyllableView(syllable: rs, placement: rp, font: rFont, isRTL: false, isBackground: true)
                    addSubview(rv)
                    rViews.append(rv)
                    allSyllableViews.append(rv)
                }
                if !rViews.isEmpty && !isStaticDocument {
                    let wholeStart: Double? = sweepAsSyllables ? nil : Double(group.startTimeMs)
                    sweepTracks.append(SpicyVocalSweepTrack(views: rViews, wholeStartMs: wholeStart))
                }
            } else if let plainRect = groupLayout.romanPlainFrame, let rPlain = group.romanizedPlain {
                let lbl = UILabel(frame: plainRect.offsetBy(dx: 0, dy: topOffset))
                lbl.numberOfLines = 0
                lbl.font = rFont
                lbl.textColor = UIColor(white: 1.0, alpha: isStaticDocument ? 0.68 : 0.34)
                lbl.textAlignment = alignRight ? .right : .left
                lbl.text = rPlain
                addSubview(lbl)
                staticAuxLabels.append(lbl)
            }
        }
    }

    func setActive(_ active: Bool, animated: Bool) {
        guard active != isActiveState else { return }
        isActiveState = active
        activeGeneration &+= 1
        let gen = activeGeneration

        let auxAlpha: CGFloat = active ? 0.68 : 0.34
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
                for sv in track.views {
                    sv.layer.removeAllAnimations()
                    sv.setLitVisible(true)
                    if track.wholeStartMs != nil {
                        sv.updateSweep(cursor: .greatestFiniteMagnitude)
                        sv.setLitAlpha(animated ? 0.0 : 1.0)
                        wholeViews.append(sv)
                    } else {
                        sv.setLitAlpha(1.0)
                        sv.updateSweep(cursor: -.greatestFiniteMagnitude)
                    }
                }
            }
            if animated && !wholeViews.isEmpty {
                UIView.animate(withDuration: 0.30, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                    for sv in wholeViews { sv.setLitAlpha(1.0) }
                }
            }
        } else {
            if !animated {
                for sv in allSyllableViews {
                    sv.resetTransformAndGlow()
                    sv.updateSweep(cursor: -.greatestFiniteMagnitude)
                    sv.setLitAlpha(1.0)
                    sv.setLitVisible(false)
                }
                return
            }
            UIView.animate(
                withDuration: 0.65,
                delay: 0,
                usingSpringWithDamping: 0.94,
                initialSpringVelocity: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                for sv in self.allSyllableViews { sv.resetTransformAndGlow() }
            }
            UIView.animate(withDuration: 0.38, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                for sv in self.allSyllableViews { sv.setLitAlpha(0.0) }
            } completion: { _ in
                guard gen == self.activeGeneration, !self.isActiveState else { return }
                for sv in self.allSyllableViews {
                    sv.updateSweep(cursor: -.greatestFiniteMagnitude)
                    sv.setLitAlpha(1.0)
                    sv.setLitVisible(false)
                }
            }
        }
    }

    /// Smooth alpha + scale falloff for inactive lines (zero per-line blur views!).
    func applyDistanceStyle(distance: Int, userBrowsing: Bool, animated: Bool) {
        let targetAlpha: CGFloat
        let targetScale: CGFloat

        if userBrowsing {
            targetAlpha = (distance == 0) ? 1.0 : 0.85
            targetScale = (distance == 0) ? 1.0 : 0.985
        } else {
            switch distance {
            case 0:
                targetAlpha = 1.0
                targetScale = 1.0
            case 1:
                targetAlpha = 0.56
                targetScale = 0.96
            case 2:
                targetAlpha = 0.40
                targetScale = 0.945
            default:
                targetAlpha = 0.28
                targetScale = 0.935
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
                withDuration: 0.48,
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

    func tickActive(nowMs: Double, reduceMotion: Bool, throttled: Bool) {
        guard isActiveState else { return }
        for track in sweepTracks {
            track.tick(nowMs: nowMs, reduceMotion: reduceMotion, throttled: throttled)
        }
    }
}

// MARK: - Lightweight Instrumental Break 3-Dot View

private final class SpicyBreakDotsView: UIView {
    private let dotLayers: [CALayer]
    private let groupLayer = CALayer()
    var alignRight = false {
        didSet { if oldValue != alignRight { setNeedsLayout() } }
    }

    init(fontSize: CGFloat) {
        let side = round(fontSize * 0.44)
        let gap = round(fontSize * 0.24)
        var created: [CALayer] = []
        for i in 0..<3 {
            let dot = CALayer()
            dot.frame = CGRect(x: CGFloat(i) * (side + gap), y: 0, width: side, height: side)
            dot.cornerRadius = side * 0.5
            dot.backgroundColor = UIColor.white.cgColor
            dot.opacity = 0.28
            groupLayer.addSublayer(dot)
            created.append(dot)
        }
        self.dotLayers = created
        super.init(frame: CGRect(x: 0, y: 0, width: 100, height: ceil(fontSize * 1.2)))
        isUserInteractionEnabled = false
        groupLayer.bounds = CGRect(x: 0, y: 0, width: side * 3 + gap * 2, height: side)
        layer.addSublayer(groupLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let gw = groupLayer.bounds.width
        groupLayer.position = CGPoint(
            x: alignRight ? (bounds.width - gw * 0.5) : (gw * 0.5),
            y: bounds.height * 0.5
        )
        CATransaction.commit()
    }

    func update(nowMs: Double, startMs: Int, endMs: Int, reduceMotion: Bool) {
        let total = Double(max(1, endMs - startMs))
        let elapsed = max(0.0, nowMs - Double(startMs))
        let progress = min(1.0, elapsed / total)

        let fadeIn = min(1.0, elapsed / 380.0)
        let remainMs = Double(endMs) - nowMs
        let fadeOut = remainMs < 420.0 ? max(0.0, remainMs / 420.0) : 1.0
        let visibility = Float(fadeIn * fadeOut)

        let breathScale: CGFloat
        if reduceMotion {
            breathScale = 1.0
        } else {
            let breath = 0.92 + 0.12 * (0.5 + 0.5 * sin(elapsed / 1000.0 * (.pi / 2.2)))
            breathScale = CGFloat(breath)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        groupLayer.opacity = visibility
        groupLayer.setAffineTransform(CGAffineTransform(scaleX: breathScale, y: breathScale))
        for i in 0..<3 {
            let segStart = Double(i) / 3.0
            let segP = max(0.0, min(1.0, (progress - segStart) * 3.0))
            dotLayers[i].opacity = Float(0.28 + 0.72 * segP)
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
    private var layoutGeneration = 0
    private var lastBuiltSize: CGSize = .zero

    // Strictly virtualized visible line views (~5-7 on screen)
    private var mountedLines: [Int: SpicyLineView] = [:]
    private var activeIndices: [Int] = []
    private var focusLineIndex: Int = -1
    private var activeBreakIndex: Int = -1
    private var isShowingLyrics = false
    private var isShowingLoading = false
    private var isShowingEmpty = false

    // Smooth clock prediction & spring auto-scroll state
    private var predictedClockMs: Double = 0
    private var lastReportedRawMs: Int = -1
    private var lastClockTimestamp: CFTimeInterval = 0

    private var targetScrollOffsetY: CGFloat = 0
    private var springScrollY: CGFloat = 0
    private var springScrollVelocity: CGFloat = 0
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

    // MARK: - UI Setup (Extras Menu, Gestures)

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
        if currentDocument == nil, let tid = activeTrack, !tid.isEmpty {
            if let doc = delegate.spicyLyricsDocument(forTrackID: tid) {
                currentDocument = doc
                if bounds.width > 80 {
                    rebuildDocumentLayout()
                }
            } else {
                delegate.spicyLyricsRequestRefresh()
            }
        }
        updateStatusOverlay(trackID: activeTrack)
    }

    private func setShowing(_ showing: Bool) {
        guard showing != isShowingLyrics else { return }
        isShowingLyrics = showing
        isHidden = !showing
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
            if bounds.width > 80 {
                rebuildDocumentLayout()
            }
        }
        updateStatusOverlay(trackID: tid)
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
        scrollView.contentSize = CGSize(width: built.width, height: built.contentHeight)

        if let text = attributionText, !text.isEmpty {
            let maxW = max(120, built.width - currentMargin * 2)
            attributionLabel.text = text
            let fit = attributionLabel.sizeThatFits(CGSize(width: maxW, height: .greatestFiniteMagnitude))
            attributionLabel.frame = CGRect(x: currentMargin, y: built.footerTop, width: maxW, height: ceil(fit.height))
            attributionLabel.isHidden = false
        } else {
            attributionLabel.isHidden = true
        }

        updateStatusOverlay(trackID: currentTrackID)

        // Snap immediately to current playback position on initial layout
        if let doc = currentDocument, doc.syncType != .none {
            let rawMs = hostDelegate?.spicyLyricsCurrentPositionMs() ?? 0
            predictedClockMs = Double(max(0, rawMs))
            lastReportedRawMs = rawMs
            lastClockTimestamp = CACurrentMediaTime()
            evaluateActiveLines(nowMs: predictedClockMs, initialSnap: true)
        } else {
            scrollView.contentOffset = .zero
            springScrollY = 0
            targetScrollOffsetY = 0
            virtualizeVisibleLines(animatedStyle: false)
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

    private func virtualizeVisibleLines(animatedStyle: Bool) {
        guard let doc = currentDocument, let layout = docLayout, !layout.lines.isEmpty else { return }

        let viewH = max(1, scrollView.bounds.height)
        let offsetY = scrollView.contentOffset.y
        // Tight viewport buffer (~80pt above/below) so only ~5-7 visible lines stay live in memory
        let mountMinY = offsetY - 90.0
        let mountMaxY = offsetY + viewH + 90.0
        let unmountSlack: CGFloat = 60.0

        // Unmount offscreen inactive lines to freeze them completely
        var toRemove: [Int] = []
        for idx in mountedLines.keys {
            let l = layout.lines[idx]
            let bottom = l.top + l.height
            let isCurrentlyActive = activeIndices.contains(idx)
            if !isCurrentlyActive && (bottom < mountMinY - unmountSlack || l.top > mountMaxY + unmountSlack) {
                toRemove.append(idx)
            }
        }
        for idx in toRemove {
            mountedLines[idx]?.removeFromSuperview()
            mountedLines.removeValue(forKey: idx)
        }

        let simulateWords = hostDelegate?.spicyLyricsShouldSimulateWords() ?? false
        let isStatic = (doc.syncType == .none)
        let margin = currentMargin
        let maxW = max(120, layout.width - margin * 2)

        // Mount lines entering the visible band (up to 5 per frame to avoid hitching during fast flicks)
        var createdThisFrame = 0
        for idx in 0..<layout.lines.count {
            let l = layout.lines[idx]
            let bottom = l.top + l.height
            if bottom < mountMinY || l.top > mountMaxY { continue }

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
                simulateWords: simulateWords,
                isStaticDocument: isStatic
            )
            scrollView.addSubview(view)
            mountedLines[idx] = view

            let isActive = activeIndices.contains(idx)
            if isActive && !isStatic {
                view.setActive(true, animated: false)
            }
            view.applyDistanceStyle(
                distance: lineDistance(of: idx),
                userBrowsing: isUserScrolling,
                animated: false
            )
        }
    }

    // MARK: - Frame Tick, Clock Smoothing & Spring Auto-Scroll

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
                let maxW = max(120, layout.width - currentMargin * 2)
                attributionLabel.text = attr
                let fit = attributionLabel.sizeThatFits(CGSize(width: maxW, height: .greatestFiniteMagnitude))
                attributionLabel.frame = CGRect(x: currentMargin, y: layout.footerTop, width: maxW, height: ceil(fit.height))
                attributionLabel.isHidden = false
            }
        }

        if doc.syncType == .none {
            virtualizeVisibleLines(animatedStyle: false)
            return
        }

        // 2. Advance smoothed playback clock & active line state
        let nowMs = advanceSmoothedClock(link: link)
        let dt = max(1.0 / 240.0, min(1.0 / 20.0, link.targetTimestamp - link.timestamp))
        evaluateActiveLines(nowMs: nowMs, initialSnap: false)

        // 3. Critically-damped spring auto-scroll (yields cleanly while user scrolls)
        if !isUserScrolling && isAutoScrollAnimating {
            if delegate.spicyLyricsIsReduceMotionEnabled() {
                springScrollY = targetScrollOffsetY
                springScrollVelocity = 0
                isAutoScrollAnimating = false
                scrollView.contentOffset = CGPoint(x: 0, y: springScrollY)
            } else {
                // Critically damped spring (response = 0.42s -> omega = 2*pi/0.42 ≈ 14.96)
                let omega: CGFloat = 14.5
                let disp = springScrollY - targetScrollOffsetY
                let accel = -omega * omega * disp - 2.0 * omega * springScrollVelocity
                springScrollVelocity += accel * CGFloat(dt)
                springScrollY += springScrollVelocity * CGFloat(dt)

                if abs(targetScrollOffsetY - springScrollY) < 0.35 && abs(springScrollVelocity) < 2.0 {
                    springScrollY = targetScrollOffsetY
                    springScrollVelocity = 0
                    isAutoScrollAnimating = false
                }
                scrollView.contentOffset = CGPoint(x: 0, y: springScrollY)
            }
        }

        virtualizeVisibleLines(animatedStyle: true)

        // 4. Only animate currently visible active lines (~5-7 lines in viewport); offscreen lines stay frozen!
        let viewH = scrollView.bounds.height
        let visMinY = scrollView.contentOffset.y - 40.0
        let visMaxY = scrollView.contentOffset.y + viewH + 40.0
        let reduceMotion = delegate.spicyLyricsIsReduceMotionEnabled()
        let throttled = delegate.spicyLyricsIsPowerThrottled()

        for idx in activeIndices {
            guard let lineView = mountedLines[idx], idx < layout.lines.count else { continue }
            let l = layout.lines[idx]
            if (l.top + l.height) >= visMinY && l.top <= visMaxY {
                lineView.tickActive(nowMs: nowMs, reduceMotion: reduceMotion, throttled: throttled)
            }
        }

        // 5. Update instrumental break dots if visible
        if activeBreakIndex >= 0, activeBreakIndex < layout.breakSlots.count, let dots = breakDotsView {
            let slot = layout.breakSlots[activeBreakIndex]
            if dots.frame.maxY >= visMinY && dots.frame.minY <= visMaxY {
                dots.update(nowMs: nowMs, startMs: slot.startMs, endMs: slot.endMs, reduceMotion: reduceMotion)
            }
        }
    }

    private func evaluateActiveLines(nowMs: Double, initialSnap: Bool) {
        guard let doc = currentDocument, let layout = docLayout, !doc.lines.isEmpty else { return }
        let nowInt = Int(nowMs.rounded())

        // Determine if an instrumental break slot is currently open
        var openBreak = -1
        for (bIdx, slot) in layout.breakSlots.enumerated() {
            if nowInt >= slot.startMs && nowInt < (slot.endMs - 420) {
                openBreak = bIdx
                break
            }
        }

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
        if openBreak >= 0 {
            newFocus = layout.breakSlots[openBreak].beforeLine
        } else if let firstActive = newlySung.first {
            newFocus = firstActive
        } else {
            newFocus = max(0, lastStarted)
        }

        guard initialSnap || newFocus != focusLineIndex || openBreak != activeBreakIndex || newlySung != activeIndices else {
            return
        }

        let bigJump = initialSnap || abs(newFocus - focusLineIndex) > 3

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
        activeBreakIndex = openBreak

        // Manage instrumental break 3-dot indicator
        if openBreak >= 0 {
            let slot = layout.breakSlots[openBreak]
            if breakDotsView == nil {
                breakDotsView = SpicyBreakDotsView(fontSize: currentBaseFontSize)
            }
            if let dots = breakDotsView {
                let margin = currentMargin
                dots.alignRight = slot.alignRight
                dots.frame = CGRect(x: margin, y: slot.y, width: max(120, layout.width - margin * 2), height: dots.bounds.height)
                if dots.superview !== scrollView { scrollView.addSubview(dots) }
            }
        } else {
            breakDotsView?.removeFromSuperview()
        }

        // Compute target scroll offset anchored at ~27% from top
        let anchorY = scrollView.bounds.height * layout.anchorRatio
        let focusTopY: CGFloat
        if openBreak >= 0 {
            focusTopY = layout.breakSlots[openBreak].y
        } else if newFocus >= 0 && newFocus < layout.lines.count {
            focusTopY = layout.lines[newFocus].top
        } else {
            focusTopY = anchorY
        }

        let maxScrollY = max(0, layout.contentHeight - scrollView.bounds.height)
        let desiredOffset = max(0, min(maxScrollY, focusTopY - anchorY))
        targetScrollOffsetY = desiredOffset

        if isUserScrolling && !scrollView.isDragging && !scrollView.isDecelerating && CACurrentMediaTime() >= manualScrollIdleDeadline {
            snapBackToSync()
        } else if !isUserScrolling {
            if bigJump {
                springScrollY = desiredOffset
                springScrollVelocity = 0
                isAutoScrollAnimating = false
                scrollView.contentOffset = CGPoint(x: 0, y: desiredOffset)
            } else {
                springScrollY = scrollView.contentOffset.y
                isAutoScrollAnimating = true
            }
        }

        virtualizeVisibleLines(animatedStyle: !bigJump)
    }

    // MARK: - Manual Scroll Yield & Automatic Idle Re-Sync

    private func snapBackToSync() {
        autoResumeWorkItem?.cancel()
        autoResumeWorkItem = nil
        manualScrollIdleDeadline = 0
        guard isUserScrolling else { return }
        // Stop any residual scroll deceleration cleanly before handing off to the spring
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        isUserScrolling = false

        springScrollY = scrollView.contentOffset.y
        springScrollVelocity = 0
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

        // Hit-test only mounted visible lines (~5-7 items)
        for (idx, lineView) in mountedLines {
            let l = layout.lines[idx]
            let hitRect = CGRect(x: 0, y: l.top - halfGap, width: layout.width, height: l.height + currentLineGap)
            if hitRect.contains(pt) {
                let targetMs = doc.lines[idx].startTimeMs
                // Subtle immediate press flash feedback
                UIView.animate(withDuration: 0.12, animations: {
                    lineView.alpha = 1.0
                })
                hostDelegate?.spicyLyricsDidTriggerHaptic()
                hostDelegate?.spicyLyricsDidTapSeek(toMs: targetMs)

                predictedClockMs = Double(targetMs)
                lastReportedRawMs = targetMs
                autoResumeWorkItem?.cancel()
                autoResumeWorkItem = nil
                manualScrollIdleDeadline = 0
                scrollView.setContentOffset(scrollView.contentOffset, animated: false)
                isUserScrolling = false
                evaluateActiveLines(nowMs: Double(targetMs), initialSnap: false)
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
            let hitRect = CGRect(x: 0, y: l.top - halfGap, width: layout.width, height: l.height + currentLineGap)
            if hitRect.contains(pt) {
                hostDelegate?.spicyLyricsDidLongPressLine(atIndex: idx, lineText: doc.lines[idx].plainText)
                return
            }
        }
    }
}
