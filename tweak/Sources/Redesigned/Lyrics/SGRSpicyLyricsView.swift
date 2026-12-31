// Native Swift + CoreAnimation Port of Spicy Lyrics Mobile (https://github.com/spicylyrics/mobile, by TheX24)
// and Spicy Lyrics (https://github.com/Spikerko/spicy-lyrics, by Spikerko), with two word-by-word modes:
//
// 1. Spicy Lyrics Mode (Default — 1:1 Port of spicylyrics/mobile):
//    - Exact spr.lua damped SpringSimulation (frequency in Hz × 2π, closed-form underdamped/critical/overdamped,
//      momentum-preserving retargets) + natural tridiagonal CubicSplineInterpolator control points:
//        * Word scale (0->0.95, 0.7->1.0505, 1->1 @ 0.88Hz ζ=0.64), yOffset (0->0.01, 0.9->-1/60, 1->0 @ 1.45Hz ζ=0.40),
//          glow (0->0, 0.15->1, 0.6->1, 1->0 @ 1.18Hz ζ=0.56)
//        * Split-syllable scaleAnchor (1.0 first part, 0.5 middle/whole, 0.0 last part; mirrored for RTL)
//        * Held-word (>= 1000ms, -250ms tail trim) per-letter emphasis: letterScale (0->0.95, 0.7->1.175, 1->1),
//          letterYOffset (0->0.01, 0.9->-1/56, 1->0 × 2*fontSize), distance falloff 1/(1+d^2.8), glowFalloff 1/(1+0.9d),
//          easeSinOut active letter wipe, and 1.85x letter glow halo
//        * 3-state line lifecycle (NotSung 0.51 -> Active 1.0 -> Sung 0.497 over 200ms cubic-bezier(0.61,1,0.88,1))
//          with checkNextLine spring finalization pass so finished lines settle smoothly instead of freezing mid-lift
//        * Exact -20%..100% (20% soft band) CAGradientLayer wipe across indivisible word clusters (LineWrapper CJK rules)
//        * ScrollManager (critically-damped 1.0Hz spring & Chromium cubic-bezier(0.4,0,0,1) glide) + RippleScroll
//          per-row staggered critically-damped springs (42ms step, ×0.9 decay below target, w = 2π * 2.1)
//        * 3-dot interlude indicator (DotSprings across (duration - 550ms)/3, 300ms expansion, and preHiddenDotLineMs = 500ms
//          400ms DOT_COLLAPSE_STOPS swell-then-shrink collapse seamlessly into the incoming line)
//
// 2. Standard (Word-by-Word) Mode (Manual choice OR automatic Low Power / thermal throttle fallback):
//    - Full word-by-word / syllable-by-syllable -20%..100% progressive wipe and smooth line scrolling (never downgraded
//      to line-by-line), with ZERO vertical word/letter bounce, ZERO CALayer glow shadows, and ZERO row ripple stagger.
//
// Strictly virtualizes ~5–7 visible lines in the viewport with zero per-line blur filters for cool thermals & 120Hz ProMotion.

import UIKit
import QuartzCore
import CoreText
import CoreFoundation

// MARK: - Data Source / Host Delegate Protocol (bridged to Objective-C)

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
    @objc(spicyLyricsActiveLoadingProviderForTrackID:)
    func spicyLyricsActiveLoadingProvider(forTrackID trackID: String) -> String?
    @objc func spicyLyricsShouldShowLoadingSource() -> Bool
    @objc func spicyLyricsRequestRefresh()
    @objc(spicyLyricsForceSearchAllSourcesForTrackID:)
    func spicyLyricsForceSearchAllSources(forTrackID trackID: String)
    @objc(spicyLyricsCancelFetchForTrackID:)
    func spicyLyricsCancelFetch(forTrackID trackID: String)
    @objc func spicyLyricsShouldShowAttribution() -> Bool
    @objc func spicyLyricsShouldSimulateWords() -> Bool
    @objc func spicyLyricsShouldSimulateSyllables() -> Bool
    /// 0 = Spicy Lyrics (1:1 spicylyrics/mobile, default), 1 = Standard (Word-by-Word)
    @objc func spicyLyricsRendererMode() -> Int
    /// 0 = Syllable > Word > Line (default), 1 = Word > Line, 2 = Line Sync Only
    @objc func spicyLyricsSyncPriority() -> Int
    /// 0 = Slow & Graceful (~0.8s spring, default), 1 = Balanced (~0.55s spring), 2 = Snappy (cubic-bezier(0.4,0,0,1))
    @objc func spicyLyricsScrollSpeed() -> Int
    /// Motion & glow multiplier: 0.0 (Off), 1.0 (Subtle default — 1:1 reference), 1.45 (Spicy), 2.0 (Extra Eyecandy)
    @objc func spicyLyricsEffectStrength() -> Double
    /// Default ON: synthesizes 3-dot interlude indicator on vocal gaps >= 2.2s
    @objc func spicyLyricsShouldShowInstrumentalDots() -> Bool
    @objc func spicyLyricsFontSizeScale() -> Double
    @objc func spicyLyricsFontWeightIndex() -> Int
    @objc func spicyLyricsLineSpacingScale() -> Double
    @objc func spicyLyricsBlurIntensity() -> Double
    @objc func spicyLyricsTextAlignmentIndex() -> Int
    @objc func spicyLyricsShouldShowPronunciation() -> Bool
    @objc func spicyLyricsShouldShowTranslation() -> Bool
    /// Array of NSNumber: 0 = lyrics, 1 = pronunciation, 2 = translation (largest first).
    @objc func spicyLyricsTextOrder() -> [NSNumber]
    @objc func spicyLyricsTogglePronunciation()
    @objc func spicyLyricsToggleTranslation()
    @objc func spicyLyricsTextDisplayMode() -> Int
    @objc(spicyLyricsSetTextDisplayMode:)
    func spicyLyricsSetTextDisplayMode(_ mode: Int)
    @objc func spicyLyricsTranslationSource() -> Int
    @objc(spicyLyricsSetTranslationSource:)
    func spicyLyricsSetTranslationSource(_ source: Int)
    @objc func spicyLyricsMeaningsLevel() -> Int
    @objc func spicyLyricsGeminiAPIKey() -> String?
    @objc func spicyLyricsTargetLanguageCode() -> String
    @objc func spicyLyricsTargetLanguageName() -> String
    @objc(spicyLyricsCachedTranslationsForTrackID:langCode:)
    func spicyLyricsCachedTranslations(forTrackID trackID: String, langCode: String) -> [String: String]?
    @objc(spicyLyricsSaveTranslations:forTrackID:langCode:)
    func spicyLyricsSaveTranslations(_ translations: [String: String], forTrackID trackID: String, langCode: String)
    @objc(spicyLyricsLoadMeaningsForTrackID:completion:)
    func spicyLyricsLoadMeanings(forTrackID trackID: String, completion: @escaping ([NSNumber]) -> Void)
    @objc(spicyLyricsMeaningFragmentsForLineAtIndex:)
    func spicyLyricsMeaningFragments(forLineAtIndex index: Int) -> [String]
    @objc(spicyLyricsOpenMeaningForLineAtIndex:lineText:)
    func spicyLyricsOpenMeaning(forLineAtIndex index: Int, lineText: String) -> Bool
    @objc func spicyLyricsIsPowerThrottled() -> Bool
    @objc func spicyLyricsIsAppBackgrounded() -> Bool
    @objc func spicyLyricsIsReduceMotionEnabled() -> Bool
    @objc func spicyLyricsTransitionEndTime() -> CFTimeInterval
    @objc(spicyLyricsDidTapSeekToMs:)
    func spicyLyricsDidTapSeek(toMs ms: Int)
    @objc func spicyLyricsDidTriggerHaptic()
    @objc(spicyLyricsDidLongPressLineAtIndex:lineText:)
    func spicyLyricsDidLongPressLine(atIndex index: Int, lineText: String)
    @objc(spicyLyricsReportDisplayLinkActive:)
    func spicyLyricsReportDisplayLinkActive(_ active: Bool)
    @objc func spicyLyricsReportDisplayLinkTick()
}

// MARK: - 1:1 Port of SpringSimulation.kt (Fractality's spr.lua, MIT)

private struct SpicySpringSimulation {
    private static let eps: Double = 1e-5

    var frequency: Double   // Stored in Hz; converted to rad/s (× 2π) inside step()
    var damping: Double
    private(set) var current: Double
    private(set) var goal: Double
    private(set) var velocity: Double = 0.0

    init(startPosition: Double, frequency: Double, damping: Double) {
        self.current = startPosition
        self.goal = startPosition
        self.frequency = frequency
        self.damping = damping
    }

    mutating func setGoal(_ target: Double, replacePosition: Bool = false) {
        goal = target
        if replacePosition {
            current = target
            velocity = 0.0
        }
    }

    mutating func resetTo(_ value: Double) {
        current = value
        velocity = 0.0
    }

    @discardableResult
    mutating func step(_ dt: Double) -> Double {
        guard dt > 0.0 else { return current }
        let d = damping
        let f = frequency * (2.0 * .pi)
        let g = goal
        var p = current
        var v = velocity

        if abs(d - 1.0) < 1e-6 {
            // Critically damped
            let q = exp(-f * dt)
            let w = dt * q
            let c0 = q + w * f
            let c2 = q - w * f
            let c3 = w * f * f
            let o = p - g
            p = o * c0 + v * w + g
            v = v * c2 - o * c3
        } else if d < 1.0 {
            // Underdamped
            let q = exp(-d * f * dt)
            let c = sqrt(max(0.0, 1.0 - d * d))
            let i = cos(dt * f * c)
            let j = sin(dt * f * c)

            let z: Double
            if c > Self.eps {
                z = j / c
            } else {
                let a = dt * f
                z = a + ((a * a) * (c * c) * (c * c) / 20.0 - c * c) * (a * a * a) / 6.0
            }

            let y: Double
            if f * c > Self.eps {
                y = j / (f * c)
            } else {
                let b = f * c
                y = dt + ((dt * dt) * (b * b) * (b * b) / 20.0 - b * b) * (dt * dt * dt) / 6.0
            }

            let o = p - g
            p = (o * (i + z * d) + v * y) * q + g
            v = (v * (i - z * d) - o * (z * f)) * q
        } else {
            // Overdamped
            let c = sqrt(max(1e-12, d * d - 1.0))
            let r1 = -f * (d + c)
            let r2 = -f * (d - c)
            let ec1 = exp(r1 * dt)
            let ec2 = exp(r2 * dt)
            let o = p - g
            let co2 = (v - o * r1) / (2.0 * f * c)
            let co1 = ec1 * (o - co2)
            p = co1 + co2 * ec2 + g
            v = co1 * r1 + co2 * ec2 * r2
        }

        current = p
        velocity = v
        return p
    }

    func isAtRest(positionTolerance: Double = 0.0025, velocityTolerance: Double = 0.015) -> Bool {
        abs(current - goal) <= positionTolerance && abs(velocity) <= velocityTolerance
    }
}

// MARK: - 1:1 Port of CubicSplineInterpolator.kt & CubicBezier Easing Curves

private final class SpicyCubicSpline {
    private let xs: [Double]
    private let ys: [Double]
    private let ks: [Double]

    init(_ points: [(Double, Double)]) {
        let sorted = points.sorted { $0.0 < $1.0 }
        let xArr = sorted.map(\.0)
        let yArr = sorted.map(\.1)
        self.xs = xArr
        self.ys = yArr
        self.ks = Self.naturalSplineCoefficients(xs: xArr, ys: yArr)
    }

    func at(_ t: Double) -> Double {
        guard !xs.isEmpty else { return 0.0 }
        if xs.count == 1 { return ys[0] }
        let clamped = min(max(t, xs[0]), xs[xs.count - 1])
        var i = 1
        while i < xs.count - 1 && xs[i] < clamped {
            i += 1
        }
        let seg = i - 1
        let dx = xs[seg + 1] - xs[seg]
        if dx == 0.0 { return ys[seg] }

        let localT = (clamped - xs[seg]) / dx
        let dy = ys[seg + 1] - ys[seg]
        let a = ks[seg] * dx - dy
        let b = -ks[seg + 1] * dx + dy
        return (1.0 - localT) * ys[seg]
             + localT * ys[seg + 1]
             + localT * (1.0 - localT) * (a * (1.0 - localT) + b * localT)
    }

    private static func naturalSplineCoefficients(xs: [Double], ys: [Double]) -> [Double] {
        let n = xs.count
        var ks = Array(repeating: 0.0, count: n)
        guard n >= 2 else { return ks }
        if n == 2 {
            let dx = xs[1] - xs[0]
            let slope = dx != 0 ? (ys[1] - ys[0]) / dx : 0.0
            ks[0] = slope
            ks[1] = slope
            return ks
        }

        var a = Array(repeating: 0.0, count: n)
        var b = Array(repeating: 0.0, count: n)
        var c = Array(repeating: 0.0, count: n)
        var d = Array(repeating: 0.0, count: n)

        let dxFirst = max(1e-9, xs[1] - xs[0])
        b[0] = 2.0 / dxFirst
        c[0] = 1.0 / dxFirst
        d[0] = 3.0 * (ys[1] - ys[0]) / (dxFirst * dxFirst)

        for i in 1..<(n - 1) {
            let dx0 = max(1e-9, xs[i] - xs[i - 1])
            let dx1 = max(1e-9, xs[i + 1] - xs[i])
            a[i] = 1.0 / dx0
            b[i] = 2.0 * (1.0 / dx0 + 1.0 / dx1)
            c[i] = 1.0 / dx1
            d[i] = 3.0 * ((ys[i] - ys[i - 1]) / (dx0 * dx0) + (ys[i + 1] - ys[i]) / (dx1 * dx1))
        }

        let last = n - 1
        let dxLast = max(1e-9, xs[last] - xs[last - 1])
        a[last] = 1.0 / dxLast
        b[last] = 2.0 / dxLast
        d[last] = 3.0 * (ys[last] - ys[last - 1]) / (dxLast * dxLast)

        for i in 1..<n {
            let m = a[i] / b[i - 1]
            b[i] -= m * c[i - 1]
            d[i] -= m * d[i - 1]
        }

        ks[last] = d[last] / b[last]
        for i in stride(from: n - 2, through: 0, by: -1) {
            ks[i] = (d[i] - c[i] * ks[i + 1]) / b[i]
        }
        return ks
    }
}

private struct SpicyCubicBezier {
    let x1: Double
    let y1: Double
    let x2: Double
    let y2: Double

    func transform(_ x: Double) -> Double {
        if x <= 0.0 { return 0.0 }
        if x >= 1.0 { return 1.0 }

        var u = x
        for _ in 0..<6 {
            let bx = sampleCurve(a: x1, b: x2, t: u) - x
            if abs(bx) < 1e-6 {
                return sampleCurve(a: y1, b: y2, t: u)
            }
            let dbx = sampleCurveDerivative(a: x1, b: x2, t: u)
            if abs(dbx) < 1e-6 { break }
            u = min(1.0, max(0.0, u - bx / dbx))
        }

        var lo = 0.0
        var hi = 1.0
        u = x
        for _ in 0..<12 {
            let bx = sampleCurve(a: x1, b: x2, t: u)
            if abs(bx - x) < 1e-6 { break }
            if x > bx { lo = u } else { hi = u }
            u = (lo + hi) * 0.5
        }
        return sampleCurve(a: y1, b: y2, t: u)
    }

    private func sampleCurve(a: Double, b: Double, t: Double) -> Double {
        let inv = 1.0 - t
        return 3.0 * inv * inv * t * a + 3.0 * inv * t * t * b + t * t * t
    }

    private func sampleCurveDerivative(a: Double, b: Double, t: Double) -> Double {
        let inv = 1.0 - t
        return 3.0 * inv * inv * a + 6.0 * inv * t * (b - a) + 3.0 * t * t * (1.0 - b)
    }
}

// MARK: - Reference Constants & Splines from LyricsAnimator.kt / RenderConfig.kt / LyricsRenderer.kt

private enum SpicyReference {
    // Word & letter spring constants (LyricsAnimator.kt lines 86-91)
    static let scaleFrequency: Double = 0.88
    static let scaleDamping: Double = 0.64
    static let yOffsetFrequency: Double = 1.45
    static let yOffsetDamping: Double = 0.40
    static let glowFrequency: Double = 1.18
    static let glowDamping: Double = 0.56

    // Interlude 3-dot spring constants (LyricsAnimator.kt lines 94-101)
    static let dotScaleFrequency: Double = 0.70
    static let dotScaleDamping: Double = 0.60
    static let dotYOffsetFrequency: Double = 1.25
    static let dotYOffsetDamping: Double = 0.40
    static let dotGlowFrequency: Double = 1.00
    static let dotGlowDamping: Double = 0.50
    static let dotOpacityFrequency: Double = 1.00
    static let dotOpacityDamping: Double = 0.50

    // Whole-line glow spring (line-synced mode)
    static let lineGlowFrequency: Double = 1.00
    static let lineGlowDamping: Double = 0.50

    // Held-word letter synthesis constants (LetterSynthesizer.kt & LyricsRenderer.kt)
    static let letterDurationThresholdMs: Int = 1000
    static let letterTailTrimMs: Int = 250
    static let letterMaxGraphemes: Int = 14
    static let sungLetterGlowInput: Double = 0.20
    static let heldLetterGlowOpacityMultiplier: Double = 1.85
    static let referenceDesktopLyricPx: Double = 56.0

    // Opacity & gradient constants (RenderConfig.kt & LyricsRenderer.kt)
    static let gradientAlphaBright: CGFloat = 0.95
    static let gradientAlphaDim: CGFloat = 0.50
    static let lineModeAlphaDim: CGFloat = 0.35
    static let backgroundAlphaBright: CGFloat = 0.62
    static let backgroundAlphaDim: CGFloat = 0.30

    static let lineOpacityActive: CGFloat = 1.00
    static let lineOpacityNotSung: CGFloat = 0.51
    static let lineOpacitySung: CGFloat = 0.497
    static let lineTransitionSec: Double = 0.20

    // Interlude timing constants (LyricsTimelineBuilder.kt & LyricsAnimator.kt)
    static let interludeThresholdMs: Int = 2200
    static let interludeTimePaddingMs: Double = 550.0
    static let preHiddenDotLineMs: Double = 500.0
    static let dotGroupExpansionMs: Double = 300.0
    static let dotGroupCollapseMs: Double = 400.0

    // Reference splines
    static let wordScaleSpline = SpicyCubicSpline([(0.0, 0.95), (0.7, 1.0505), (1.0, 1.0)])
    static let wordYOffsetSpline = SpicyCubicSpline([(0.0, 0.01), (0.9, -1.0 / 60.0), (1.0, 0.0)])
    static let wordGlowSpline = SpicyCubicSpline([(0.0, 0.0), (0.15, 1.0), (0.6, 1.0), (1.0, 0.0)])
    static let letterScaleSpline = SpicyCubicSpline([(0.0, 0.95), (0.7, 1.175), (1.0, 1.0)])
    static let letterYOffsetSpline = SpicyCubicSpline([(0.0, 0.01), (0.9, -1.0 / 56.0), (1.0, 0.0)])
    static let lineGlowSpline = SpicyCubicSpline([(0.0, 0.0), (0.5, 1.0), (1.0, 0.0)])
    static let dotScaleSpline = SpicyCubicSpline([(0.0, 0.75), (0.7, 1.05), (1.0, 1.0)])
    static let dotYOffsetSpline = SpicyCubicSpline([(0.0, 0.0), (0.9, -0.12), (1.0, 0.0)])
    static let dotGlowSpline = SpicyCubicSpline([(0.0, 0.0), (0.6, 1.0), (1.0, 1.0)])
    static let dotOpacitySpline = SpicyCubicSpline([(0.0, 0.35), (0.6, 1.0), (1.0, 1.0)])

    // Reference easings
    static let lineOpacityEasing = SpicyCubicBezier(x1: 0.61, y1: 1.0, x2: 0.88, y2: 1.0)
    static let dotExpandEasing = SpicyCubicBezier(x1: 0.37, y1: 0.0, x2: 0.63, y2: 1.0)
    static let scrollGlideEasing = SpicyCubicBezier(x1: 0.4, y1: 0.0, x2: 0.0, y2: 1.0)

    // Mixed.css .pre-hidden .dotGroup 0.4s collapse curve (dips to -0.189 so 1 - y swells to 1.189x before 0.0x)
    private static let dotCollapseStops: [Double] = [
        0.0, 0.0, 0.094, -0.006, 0.18, -0.029, 0.433, -0.157,
        0.514, -0.185, 0.559, -0.189, 0.60, -0.182, 0.639, -0.163,
        0.676, -0.133, 0.723, -0.074, 0.767, 0.006, 0.85, 0.238,
        0.927, 0.566, 1.0, 1.0,
    ]

    static func dotGroupCollapseEasing(_ fraction: Double) -> Double {
        let f = min(1.0, max(0.0, fraction))
        let stops = dotCollapseStops
        var idx = 0
        while idx < stops.count - 4 && f > stops[idx + 2] {
            idx += 2
        }
        let x0 = stops[idx]
        let y0 = stops[idx + 1]
        let x1 = stops[idx + 2]
        let y1 = stops[idx + 3]
        return y0 + (y1 - y0) * ((f - x0) / max(0.0001, x1 - x0))
    }

    static func easeSinOut(_ t: Double) -> Double {
        sin(min(1.0, max(0.0, t)) * (.pi * 0.5))
    }

    static func boostedScale(_ scale: Double, boost: Double) -> CGFloat {
        if boost <= 0.001 { return 1.0 }
        let val = scale > 1.0 ? (1.0 + (scale - 1.0) * boost) : scale
        return CGFloat(val)
    }

    static func boostedLift(_ yOffset: Double, boost: Double) -> Double {
        if boost <= 0.001 { return 0.0 }
        return yOffset < 0.0 ? (yOffset * boost) : yOffset
    }
}

// MARK: - Choreography Configuration & Element State

private enum SpicyRendererMode: Int {
    case spicy = 0      // 1:1 Spicy Lyrics Mobile engine
    case standard = 1   // Low-overhead Apple Music / Chroma word-by-word sweep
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
}

private enum SpicyElementState: Int {
    case notSung = 0
    case active = 1
    case sung = 2
}

private struct SpicyChoreographyConfig: Equatable {
    let rendererMode: SpicyRendererMode
    let syncPriority: SpicySyncPriorityMode
    let scrollPreset: SpicyScrollPreset
    let effectStrength: Double
    let showInstrumentalDots: Bool
    let simulateWords: Bool
    let simulateSyllables: Bool
    let fontSizeScale: Double
    let fontWeightIndex: Int
    let lineSpacingScale: Double
    let blurIntensity: Double
    let textAlignment: Int // 0 = Left, 1 = Center
    let showRomanization: Bool
    let translationSource: Int // 0 = Off, 1 = Native Source, 2 = Gemini
    let targetLanguageCode: String

    static func current(from delegate: SGRSpicyLyricsHostDelegate?) -> SpicyChoreographyConfig {
        let mode = SpicyRendererMode(rawValue: delegate?.spicyLyricsRendererMode() ?? 0) ?? .spicy
        let sync = SpicySyncPriorityMode(rawValue: delegate?.spicyLyricsSyncPriority() ?? 0) ?? .syllable
        let scroll = SpicyScrollPreset(rawValue: delegate?.spicyLyricsScrollSpeed() ?? 0) ?? .slowGraceful
        let rawStrength = delegate?.spicyLyricsEffectStrength() ?? 1.0
        let strength = mode == .standard ? 0.0 : max(0.0, min(2.4, rawStrength))
        let dots = delegate?.spicyLyricsShouldShowInstrumentalDots() ?? true
        let sim = delegate?.spicyLyricsShouldSimulateWords() ?? false
        let simSyl = delegate?.spicyLyricsShouldSimulateSyllables() ?? false
        let fontScale = max(0.75, min(1.40, delegate?.spicyLyricsFontSizeScale() ?? 1.0))
        let weightIdx = max(0, min(4, delegate?.spicyLyricsFontWeightIndex() ?? 3))
        let spacingScale = max(0.60, min(1.80, delegate?.spicyLyricsLineSpacingScale() ?? 1.0))
        let blur = max(0.0, min(1.0, delegate?.spicyLyricsBlurIntensity() ?? 0.50))
        let align = (delegate?.spicyLyricsTextAlignmentIndex() ?? 0) == 1 ? 1 : 0
        let showRoman = delegate?.spicyLyricsShouldShowPronunciation() ?? false
        let transSrc = max(0, min(2, delegate?.spicyLyricsTranslationSource() ?? 0))
        let langCode = delegate?.spicyLyricsTargetLanguageCode() ?? "en"
        return SpicyChoreographyConfig(
            rendererMode: mode,
            syncPriority: sync,
            scrollPreset: scroll,
            effectStrength: strength,
            showInstrumentalDots: dots,
            simulateWords: sim,
            simulateSyllables: simSyl,
            fontSizeScale: fontScale,
            fontWeightIndex: weightIdx,
            lineSpacingScale: spacingScale,
            blurIntensity: blur,
            textAlignment: align,
            showRomanization: showRoman,
            translationSource: transSrc,
            targetLanguageCode: langCode
        )
    }

    func matchesLayout(of other: SpicyChoreographyConfig) -> Bool {
        return rendererMode == other.rendererMode
            && syncPriority == other.syncPriority
            && scrollPreset == other.scrollPreset
            && abs(effectStrength - other.effectStrength) < 0.001
            && showInstrumentalDots == other.showInstrumentalDots
            && simulateWords == other.simulateWords
            && simulateSyllables == other.simulateSyllables
            && abs(fontSizeScale - other.fontSizeScale) < 0.001
            && fontWeightIndex == other.fontWeightIndex
            && abs(lineSpacingScale - other.lineSpacingScale) < 0.001
            && textAlignment == other.textAlignment
            && showRomanization == other.showRomanization
            && translationSource == other.translationSource
            && targetLanguageCode == other.targetLanguageCode
    }
}

// MARK: - Direction, CJK & Word-Run Helpers (LineWrapper.kt & LetterSynthesizer.kt)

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

private enum SpicyScriptRules {
    private static let noBreakBefore: Set<Character> = Set("。、，．！？；：）」』】〉》〕］｝”’…—〜ー・,.!?;:)]}%'")
    private static let noBreakAfter: Set<Character> = Set("（「『【〈《〔［｛“‘([{")
    private static let wordJoiners: Set<Character> = Set("-‐‑‒–—―/")

    static func isUnspacedScalar(_ v: UInt32) -> Bool {
        (0x0E00...0x0EFF).contains(v) || (0x1000...0x109F).contains(v) || (0x1780...0x17FF).contains(v) ||
        (0x2E80...0x2FDF).contains(v) || (0x3005...0x3007).contains(v) || (0x3021...0x3029).contains(v) ||
        (0x3038...0x303B).contains(v) || (0x3040...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v) ||
        (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) ||
        (0xFF66...0xFF9F).contains(v) || (0x20000...0x323AF).contains(v)
    }

    static func containsUnspaced(_ text: String) -> Bool {
        text.unicodeScalars.contains { isUnspacedScalar($0.value) }
    }

    /// LineWrapper.kt: glued syllables OR CJK punctuation forbidden at line start/end stay bound for line wrapping.
    static func forbidsLineBreakBetween(_ prev: String, and next: String) -> Bool {
        guard let lastCh = prev.last, let firstCh = next.first else { return false }
        return noBreakAfter.contains(lastCh) || noBreakBefore.contains(firstCh)
    }

    /// LetterSynthesizer.startsNewWord: across a hyphen/dash/slash or unspaced CJK character, glued parts
    /// remain distinct word units rather than merging into one multi-syllable word run.
    static func startsNewWordBetween(_ prevText: String, and nextText: String) -> Bool {
        let b = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = nextText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastCh = b.last, let firstCh = a.first else { return true }
        if wordJoiners.contains(lastCh) || wordJoiners.contains(firstCh) { return true }
        let lastUnspaced = lastCh.unicodeScalars.contains { isUnspacedScalar($0.value) }
        let firstUnspaced = firstCh.unicodeScalars.contains { isUnspacedScalar($0.value) }
        return lastUnspaced || firstUnspaced
    }
}

// MARK: - 1:1 Port of RippleScroll.kt (Per-Row Staggered Critically-Damped Springs)

private final class SpicyRippleScroll {
    private struct RowState {
        var p: CGFloat
        var v: CGFloat = 0
        var goal: CGFloat
        var next: CGFloat
        var wait: Double = 0

        init(_ y: CGFloat) {
            self.p = y
            self.goal = y
            self.next = y
        }
    }

    private var rows: [RowState] = []
    private var scroll: CGFloat = 0
    private var target: Int? = nil
    private(set) var isActive: Bool = false

    func clear(at y: CGFloat, lineCount: Int = 0) {
        scroll = y
        target = nil
        isActive = false
        rows = lineCount > 0 ? Array(repeating: RowState(y), count: lineCount) : []
    }

    /// Steps per-row critically-damped springs (`w = 2π * 2.1`) with staggered `42ms` row delay.
    /// Note: `scrollView.contentOffset.y` is at `to`; each row's visual shift in content space is `scroll - row.p`
    /// so rows below the lead line trail behind and catch up smoothly just like RippleScroll.kt!
    @discardableResult
    func update(
        from: CGFloat,
        to: CGFloat,
        targetIndex: Int?,
        layout: SpicyDocumentLayout,
        viewportHeight: CGFloat,
        dt: Double,
        snap: Bool,
        userScrolling: Bool,
        staggerScale: Double
    ) -> Bool {
        let count = layout.lines.count
        guard count > 0 else {
            isActive = false
            return false
        }
        let elapsed = min(0.1, max(0.0, dt))
        if snap || abs(to - from) > viewportHeight * 0.7 || staggerScale <= 0.001 {
            clear(at: to, lineCount: count)
            target = targetIndex
            return false
        }
        if rows.count != count {
            rows = Array(repeating: RowState(from), count: count)
        }
        if userScrolling {
            let delta = to - scroll
            for i in 0..<count {
                rows[i].p += delta
                rows[i].goal = to
                rows[i].next = to
                rows[i].wait = 0
                rows[i].v = 0
            }
            scroll = to
            isActive = false
            return false
        }

        let scrollDelta = abs(to - scroll)
        if !isActive && scrollDelta < 0.05 {
            return false
        }

        if scrollDelta >= 0.05 {
            var delay: Double = 0.0
            var step: Double = 0.042 * min(1.35, max(0.45, staggerScale))
            let changed = (targetIndex != target)
            let tIdx = targetIndex ?? 0
            for i in 0..<count {
                rows[i].next = to
                let lineBottomOnScreen = (layout.lines[i].top + layout.lines[i].height) - from
                let lineTopOnScreen = layout.lines[i].top - min(from, to)
                if lineBottomOnScreen <= 0 || lineTopOnScreen > viewportHeight + 140 {
                    rows[i].goal = to
                    rows[i].wait = 0
                } else if changed {
                    rows[i].wait = delay
                    if delay == 0.0 {
                        rows[i].goal = to
                    }
                    delay += step
                    if i >= tIdx {
                        step *= 0.9
                    }
                } else if rows[i].wait <= 0.0 {
                    rows[i].goal = to
                }
            }
            target = targetIndex
        }

        scroll = to
        var anyMoving = false
        let w = CGFloat(2.0 * .pi * 2.1)
        let dtCG = CGFloat(elapsed)
        let q = exp(-w * dtCG)

        for i in 0..<count {
            if rows[i].wait > 0.0 {
                rows[i].wait = max(0.0, rows[i].wait - elapsed)
                if rows[i].wait == 0.0 {
                    rows[i].goal = rows[i].next
                }
            }
            let o = rows[i].p - rows[i].goal
            let k = rows[i].v + w * o
            rows[i].p = (o + k * dtCG) * q + rows[i].goal
            rows[i].v = (rows[i].v - w * k * dtCG) * q

            if rows[i].wait == 0.0 && rows[i].goal == to && abs(rows[i].p - to) < 0.2 && abs(rows[i].v) < 4.0 {
                rows[i].p = to
                rows[i].v = 0
            } else {
                anyMoving = true
            }
        }
        isActive = anyMoving
        return anyMoving
    }

    /// Screen-equivalent vertical lag in content coordinates (`scroll - row.p`):
    /// when `scroll` advances downward (`to > from`), trailing rows have `row.p < scroll` -> positive Y shift
    /// so they visually lag downward and glide upward into place!
    func contentYShift(for index: Int) -> CGFloat {
        guard index >= 0, index < rows.count else { return 0 }
        return max(-56.0, min(56.0, scroll - rows[index].p))
    }
}

// MARK: - Precomputed Off-Thread Layout Models

private struct SpicyLetterPlacement {
    let char: String
    let frame: CGRect
}

private struct SpicySyllablePlacement {
    let frame: CGRect
    let glyphMinX: CGFloat
    let glyphMaxX: CGFloat
    let wordRunId: Int
    let scaleAnchorX: CGFloat
    let letterPlacements: [SpicyLetterPlacement]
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
    let slotX: CGFloat
    let slotWidth: CGFloat
    let alignRight: Bool
    let centerAlign: Bool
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
    let slotX: CGFloat
    let slotWidth: CGFloat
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

// MARK: - Local Syllable Splitter (100% Offline, Background Thread)

private enum SpicySyllableSplitter {
    private static let minSplitDurationMs = 90
    private static let finalSyllableHoldWeight = 1.125 // +12.5% hold weight on final syllable

    private static let cjkScalarSet: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: Unicode.Scalar(0x3040)!...Unicode.Scalar(0x30FF)!) // Hiragana & Katakana
        set.insert(charactersIn: Unicode.Scalar(0x3400)!...Unicode.Scalar(0x4DBF)!) // CJK Unified Ext A
        set.insert(charactersIn: Unicode.Scalar(0x4E00)!...Unicode.Scalar(0x9FFF)!) // CJK Unified Ideographs
        set.insert(charactersIn: Unicode.Scalar(0xAC00)!...Unicode.Scalar(0xD7A3)!) // Hangul Syllables
        set.insert(charactersIn: Unicode.Scalar(0xF900)!...Unicode.Scalar(0xFAFF)!) // CJK Compatibility Ideographs
        set.insert(charactersIn: Unicode.Scalar(0xFF66)!...Unicode.Scalar(0xFF9D)!) // Halfwidth Katakana
        return set
    }()

    private static let baseVowels: Set<Character> = Set("aeiouyøæœаеёиоуыэюя")
    private static let vowelDigraphs: Set<String> = [
        "ea", "ee", "oo", "ou", "ai", "ay", "oa", "oi", "oy", "au", "aw", "eu", "ei", "ie", "ue", "ui", "ey"
    ]

    private static func isVowel(_ ch: Character) -> Bool {
        let folded = String(ch).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        guard let first = folded.first else { return false }
        return baseVowels.contains(first)
    }

    private static let cachedHyphenLocale: CFLocale? = {
        if let current = CFLocaleCopyCurrent(), CFStringIsHyphenationAvailableForLocale(current) {
            return current
        }
        let fallback = Locale(identifier: "en_US") as CFLocale
        if CFStringIsHyphenationAvailableForLocale(fallback) {
            return fallback
        }
        return nil
    }()

    private static func containsLetterOrDigit(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func isCJKCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { cjkScalarSet.contains($0) }
    }

    /// True only when a meaningful share of the track already carries native intra-word syllable joins
    /// (prevents a single contraction or hyphenated word from disabling simulation for the whole song).
    static func hasNativeSyllableTiming(_ document: SGSpicyLyricDocument) -> Bool {
        var syllableLines = 0
        var linesWithJoins = 0
        var totalJoinedPairs = 0
        func groupJoinedPairs(_ group: SGSpicyVocalGroup) -> Int {
            let syls = group.syllables
            guard syls.count >= 2 else { return 0 }
            var pairs = 0
            for i in 1..<syls.count {
                let glued = syls[i].joinedToPrevious || syls[i - 1].isPartOfWord
                if glued && containsLetterOrDigit(syls[i - 1].text) && containsLetterOrDigit(syls[i].text) {
                    pairs += 1
                }
            }
            return pairs
        }
        for line in document.lines where line.syncType == .syllable {
            syllableLines += 1
            var linePairs = groupJoinedPairs(line.lead)
            for bg in line.backgrounds { linePairs += groupJoinedPairs(bg) }
            if linePairs > 0 {
                linesWithJoins += 1
                totalJoinedPairs += linePairs
            }
        }
        guard syllableLines > 0 else { return false }
        return totalJoinedPairs >= 6 && (linesWithJoins * 4 >= syllableLines)
    }

    /// Estimates word-level timestamps on line-only documents so Simulate syllable timing can chain
    /// cleanly after Simulate word timing (line -> simulated words -> simulated syllables).
    static func simulateWords(document: SGSpicyLyricDocument) -> SGSpicyLyricDocument {
        guard !document.isInstrumental, document.syncType == .line else { return document }

        func expandLineGroup(_ group: SGSpicyVocalGroup, lineStartMs: Int, lineEndMs: Int) -> SGSpicyVocalGroup {
            let rawText = group.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty, lineEndMs > lineStartMs else { return group }
            let parts = tokenizeLineForWords(rawText)
            guard parts.count >= 2 else { return group }

            let totalMs = max(1, lineEndMs - lineStartMs)
            let weights = parts.map { max(1.0, Double($0.text.count)) }
            let totalWeight = weights.reduce(0.0, +)
            guard totalWeight > 0 else { return group }

            var cursor = lineStartMs
            var out: [SGSpicySyllable] = []
            out.reserveCapacity(parts.count)
            for (idx, tok) in parts.enumerated() {
                let isLast = (idx == parts.count - 1)
                let endMs: Int
                if isLast {
                    endMs = lineEndMs
                } else {
                    let share = Int((Double(totalMs) * weights[idx] / totalWeight).rounded())
                    endMs = min(lineEndMs, max(cursor + 1, cursor + max(1, share)))
                }
                out.append(SGSpicySyllable(
                    text: tok.text,
                    startTimeMs: cursor,
                    endTimeMs: max(cursor, endMs),
                    isPartOfWord: false,
                    joinedToPrevious: tok.joinedToPrev,
                    romanizedText: nil
                ))
                cursor = max(cursor, endMs)
            }
            return SGSpicyVocalGroup(
                syllables: out,
                startTimeMs: lineStartMs,
                endTimeMs: lineEndMs,
                isBackground: group.isBackground,
                romanizedSyllables: group.romanizedSyllables,
                romanizedPlain: group.romanizedPlain,
                translation: group.translation
            )
        }

        func tokenizeLineForWords(_ text: String) -> [(text: String, joinedToPrev: Bool)] {
            var tokens: [(text: String, joinedToPrev: Bool)] = []
            var buffer = ""
            var sawSpace = false
            func flushBuffer() {
                guard !buffer.isEmpty else { return }
                tokens.append((text: buffer, joinedToPrev: tokens.isEmpty ? false : !sawSpace))
                buffer = ""
                sawSpace = false
            }
            for ch in text {
                if ch.isWhitespace {
                    flushBuffer()
                    sawSpace = true
                } else if isCJKCharacter(ch) {
                    let hadText = !buffer.isEmpty
                    flushBuffer()
                    tokens.append((text: String(ch), joinedToPrev: tokens.isEmpty ? false : (!sawSpace || hadText)))
                    sawSpace = false
                } else {
                    buffer.append(ch)
                }
            }
            flushBuffer()
            return tokens
        }

        let newLines = document.lines.map { line -> SGSpicyLyricLine in
            guard line.syncType == .line else { return line }
            let lead = expandLineGroup(line.lead, lineStartMs: line.startTimeMs, lineEndMs: line.endTimeMs)
            let bgs = line.backgrounds.map { expandLineGroup($0, lineStartMs: $0.startTimeMs, lineEndMs: max($0.endTimeMs, line.endTimeMs)) }
            return SGSpicyLyricLine(
                startTimeMs: line.startTimeMs,
                endTimeMs: line.endTimeMs,
                syncType: lead.syllables.count >= 2 ? .syllable : line.syncType,
                agent: line.agent,
                isOppositeAligned: line.isOppositeAligned,
                isBackgroundLine: line.isBackgroundLine,
                lead: lead,
                backgrounds: bgs
            )
        }
        let anyPromoted = newLines.contains { $0.syncType == .syllable }
        return SGSpicyLyricDocument(
            trackURI: document.trackURI,
            sourceId: document.sourceId,
            sourceName: document.sourceName,
            syncType: anyPromoted ? .syllable : document.syncType,
            lines: newLines,
            songwriters: document.songwriters,
            mapperCredit: document.mapperCredit,
            uploaderName: document.uploaderName,
            uploaderURL: document.uploaderURL,
            makerName: document.makerName,
            makerURL: document.makerURL,
            isInstrumental: document.isInstrumental,
            isrc: document.isrc,
            title: document.title,
            artist: document.artist,
            album: document.album
        )
    }

    static func simulate(document: SGSpicyLyricDocument) -> SGSpicyLyricDocument {
        guard !document.isInstrumental,
              document.syncType == .syllable,
              !hasNativeSyllableTiming(document) else {
            return document
        }

        let splitLines = document.lines.map { line -> SGSpicyLyricLine in
            guard line.syncType == .syllable else { return line }
            let lead = splitGroup(line.lead)
            let bgs = line.backgrounds.map { splitGroup($0) }
            return SGSpicyLyricLine(
                startTimeMs: line.startTimeMs,
                endTimeMs: line.endTimeMs,
                syncType: line.syncType,
                agent: line.agent,
                isOppositeAligned: line.isOppositeAligned,
                isBackgroundLine: line.isBackgroundLine,
                lead: lead,
                backgrounds: bgs
            )
        }

        return SGSpicyLyricDocument(
            trackURI: document.trackURI,
            sourceId: document.sourceId,
            sourceName: document.sourceName,
            syncType: document.syncType,
            lines: splitLines,
            songwriters: document.songwriters,
            mapperCredit: document.mapperCredit,
            uploaderName: document.uploaderName,
            uploaderURL: document.uploaderURL,
            makerName: document.makerName,
            makerURL: document.makerURL,
            isInstrumental: document.isInstrumental,
            isrc: document.isrc,
            title: document.title,
            artist: document.artist,
            album: document.album
        )
    }

    private static func splitGroup(_ group: SGSpicyVocalGroup) -> SGSpicyVocalGroup {
        let src = group.syllables
        var expanded: [SGSpicySyllable] = []
        expanded.reserveCapacity(src.count * 2)
        for (i, syl) in src.enumerated() {
            // Infer positive word duration when a word-synced source omits endTimeMs (0 or == start).
            let effectiveSyl: SGSpicySyllable
            if syl.endTimeMs <= syl.startTimeMs {
                let nextStart = (i + 1 < src.count) ? src[i + 1].startTimeMs : group.endTimeMs
                let inferredEnd = max(syl.startTimeMs, max(nextStart, group.endTimeMs > syl.startTimeMs ? syl.startTimeMs + 160 : syl.startTimeMs))
                effectiveSyl = SGSpicySyllable(
                    text: syl.text,
                    startTimeMs: syl.startTimeMs,
                    endTimeMs: inferredEnd,
                    isPartOfWord: syl.isPartOfWord,
                    joinedToPrevious: syl.joinedToPrevious,
                    romanizedText: syl.romanizedText
                )
            } else {
                effectiveSyl = syl
            }
            expanded.append(contentsOf: splitSyllable(effectiveSyl))
        }
        return SGSpicyVocalGroup(
            syllables: expanded,
            startTimeMs: group.startTimeMs,
            endTimeMs: group.endTimeMs,
            isBackground: group.isBackground,
            romanizedSyllables: group.romanizedSyllables,
            romanizedPlain: group.romanizedPlain,
            translation: group.translation
        )
    }

    private static func splitSyllable(_ syl: SGSpicySyllable) -> [SGSpicySyllable] {
        // Skip fast words (< 180ms) and words already joined natively.
        guard syl.durationMs >= minSplitDurationMs,
              !syl.isPartOfWord,
              !syl.joinedToPrevious,
              syl.text.count >= 2 else {
            return [syl]
        }

        let parts = splitWordPreservingPunctuation(syl.text)
        guard parts.count >= 2 else { return [syl] }

        // Weight each syllable's share by character length, with +12.5% hold weight on the final syllable.
        let weights: [Double] = parts.enumerated().map { idx, part in
            let base = max(1.0, Double(part.count))
            return (idx == parts.count - 1) ? (base * finalSyllableHoldWeight) : base
        }
        let totalWeight = weights.reduce(0.0, +)
        guard totalWeight > 0 else { return [syl] }

        let totalMs = syl.durationMs
        let hardEnd = syl.endTimeMs
        var cursorMs = syl.startTimeMs
        var out: [SGSpicySyllable] = []
        out.reserveCapacity(parts.count)

        for (idx, part) in parts.enumerated() {
            let isLast = (idx == parts.count - 1)
            let endMs: Int
            if isLast {
                endMs = hardEnd
            } else {
                let share = Int((Double(totalMs) * weights[idx] / totalWeight).rounded())
                endMs = min(hardEnd, max(cursorMs, cursorMs + max(1, share)))
            }
            out.append(SGSpicySyllable(
                text: part,
                startTimeMs: cursorMs,
                endTimeMs: max(cursorMs, endMs),
                isPartOfWord: !isLast,
                joinedToPrevious: idx > 0,
                romanizedText: idx == 0 ? syl.romanizedText : nil
            ))
            cursorMs = max(cursorMs, endMs)
        }
        return out
    }

    private static func splitWordPreservingPunctuation(_ raw: String) -> [String] {
        let chars = Array(raw)
        guard let firstCore = chars.firstIndex(where: { $0.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } }),
              let lastCore = chars.lastIndex(where: { $0.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } }),
              firstCore <= lastCore else {
            return [raw]
        }

        let leading = firstCore > 0 ? String(chars[0..<firstCore]) : ""
        let trailing = lastCore + 1 < chars.count ? String(chars[(lastCore + 1)..<chars.count]) : ""
        let core = String(chars[firstCore...lastCore])
        guard core.count >= 2 else { return [raw] }

        var parts = splitCoreRuns(core)
        guard parts.count >= 2 else { return [raw] }
        if !leading.isEmpty { parts[0] = leading + parts[0] }
        if !trailing.isEmpty { parts[parts.count - 1] += trailing }
        return parts
    }

    private static func splitCoreRuns(_ core: String) -> [String] {
        var result: [String] = []
        var buffer = ""
        var currentIsCJK: Bool? = nil

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            if currentIsCJK == true {
                for ch in buffer { result.append(String(ch)) }
            } else {
                result.append(contentsOf: splitNonCJKWord(buffer))
            }
            buffer = ""
        }

        for ch in core {
            let isCJK = isCJKCharacter(ch)
            if let active = currentIsCJK, active != isCJK {
                flushBuffer()
            }
            currentIsCJK = isCJK
            buffer.append(ch)
        }
        flushBuffer()

        guard result.count >= 2, result.joined() == core else { return [core] }
        return result
    }

    private static func splitNonCJKWord(_ word: String) -> [String] {
        guard word.count >= 3 else { return [word] }
        let hyphenated = splitWithCoreFoundationHyphenation(word)
        if hyphenated.count >= 2 {
            return hyphenated
        }
        return splitWithVowelClusterFallback(word)
    }

    private static func splitWithCoreFoundationHyphenation(_ word: String) -> [String] {
        guard let locale = cachedHyphenLocale else { return [word] }
        // Apple's hyphenator often returns no breaks on ALL-CAPS words ("FOREVER", "BEAUTIFUL");
        // probe the lowercased copy when UTF-16 lengths match, then slice the original word so
        // original capitalization and accents are preserved untouched.
        let lowered = word.lowercased()
        let probe = (lowered.utf16.count == word.utf16.count) ? lowered : word
        let cfStr = probe as CFString
        let length = CFStringGetLength(cfStr)
        guard length >= 3 else { return [word] }

        let limit = CFRangeMake(0, length)
        var breaks: [CFIndex] = []
        var idx = length
        while idx > 0 {
            let loc = CFStringGetHyphenationLocationBeforeIndex(cfStr, idx, limit, 0, locale, nil)
            if loc == kCFNotFound || loc <= 0 || loc >= idx { break }
            breaks.append(loc)
            idx = loc
        }
        guard !breaks.isEmpty else { return [word] }
        breaks.reverse()

        let utf16 = word.utf16
        let totalUnits = utf16.count
        var pieces: [String] = []
        var prev = 0
        for b in breaks {
            guard b > prev, b < totalUnits,
                  let start = utf16.index(utf16.startIndex, offsetBy: prev, limitedBy: utf16.endIndex),
                  let end = utf16.index(utf16.startIndex, offsetBy: b, limitedBy: utf16.endIndex),
                  let sIdx = start.samePosition(in: word),
                  let eIdx = end.samePosition(in: word),
                  sIdx < eIdx else {
                continue
            }
            pieces.append(String(word[sIdx..<eIdx]))
            prev = b
        }
        if prev < totalUnits,
           let start = utf16.index(utf16.startIndex, offsetBy: prev, limitedBy: utf16.endIndex),
           let sIdx = start.samePosition(in: word),
           sIdx < word.endIndex {
            pieces.append(String(word[sIdx...]))
        }

        guard pieces.count >= 2, pieces.joined() == word else { return [word] }
        return pieces
    }

    private static func splitWithVowelClusterFallback(_ word: String) -> [String] {
        let chars = Array(word)
        let n = chars.count
        guard n >= 3 else { return [word] }

        var clusters: [(start: Int, end: Int)] = []
        var i = 0
        while i < n {
            if isVowel(chars[i]) {
                let start = i
                // Split adjacent vowel hiatus pairs (e.g. "radio", "piano", "giant", "being") while
                // keeping common digraphs (ea, ee, oo, ou, ai, oa, ie, ...) together in one cluster.
                while i + 1 < n && isVowel(chars[i + 1]) {
                    let pair = String([chars[i], chars[i + 1]])
                        .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                    if vowelDigraphs.contains(pair) {
                        i += 1
                    } else {
                        break
                    }
                }
                clusters.append((start: start, end: i))
            }
            i += 1
        }

        // Ignore a lone silent trailing 'e' preceded by a consonant (e.g. "love", "make", "time").
        if clusters.count >= 2,
           let last = clusters.last,
           last.start == n - 1,
           last.end == n - 1,
           (chars[n - 1] == "e" || chars[n - 1] == "E") {
            let prevChar = chars[n - 2]
            if prevChar != "l" && prevChar != "L" {
                clusters.removeLast()
            }
        }

        guard clusters.count >= 2 else { return [word] }

        var breakIndices: [Int] = []
        for idx in 0..<(clusters.count - 1) {
            let currEnd = clusters[idx].end
            let nextStart = clusters[idx + 1].start
            let consonants = nextStart - currEnd - 1
            let splitAt: Int
            if consonants <= 0 {
                // Vowel hiatus split right between the two vowel clusters.
                splitAt = nextStart
            } else if consonants == 1 {
                splitAt = nextStart
            } else {
                splitAt = currEnd + 2
            }
            if splitAt > 0 && splitAt < n && breakIndices.last != splitAt {
                breakIndices.append(splitAt)
            }
        }
        guard !breakIndices.isEmpty else { return [word] }

        var pieces: [String] = []
        var prev = 0
        for b in breakIndices {
            if b > prev {
                pieces.append(String(chars[prev..<b]))
                prev = b
            }
        }
        if prev < n {
            pieces.append(String(chars[prev..<n]))
        }
        guard pieces.count >= 2, pieces.joined() == word else { return [word] }
        return pieces
    }
}

// MARK: - Layout Engine (Thread-Safe CoreText Word-Cluster, Scale Anchor & Held-Letter Layout)

private enum SpicyLayoutBuilder {
    static let rowTighten: CGFloat = 2.0
    static let bgScale: CGFloat = 0.66
    static let bgGap: CGFloat = 4.0
    static let partGap: CGFloat = 5.0

    private struct SyllableMetrics {
        let advanceWidth: CGFloat
        let standaloneWidth: CGFloat
        let rightOverhang: CGFloat
        let inkMinX: CGFloat
        let inkMaxX: CGFloat
    }

    private static func measureSingleText(_ text: String, font: UIFont) -> SyllableMetrics {
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let ctLine = CTLineCreateWithAttributedString(attr as CFAttributedString)
        let typoW = max(1.0, CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
        let uiKitW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let standaloneW = max(typoW, uiKitW)
        let img = CTLineGetImageBounds(ctLine, nil)
        if !img.isNull && !img.isEmpty && img.width.isFinite && img.width > 0.2 {
            let minX = max(0.0, floor(img.minX * 2.0) * 0.5)
            let maxX = max(minX + 1.0, ceil(img.maxX * 2.0) * 0.5)
            let overhang = max(0.0, maxX - typoW)
            return SyllableMetrics(
                advanceWidth: typoW,
                standaloneWidth: max(standaloneW, maxX),
                rightOverhang: overhang,
                inkMinX: minX,
                inkMaxX: maxX
            )
        }
        return SyllableMetrics(
            advanceWidth: typoW,
            standaloneWidth: standaloneW,
            rightOverhang: 0.0,
            inkMinX: 0.0,
            inkMaxX: ceil(typoW)
        )
    }

    private static func measureLetterPlacements(
        for text: String,
        font: UIFont,
        lineH: CGFloat,
        allowLetters: Bool
    ) -> [SpicyLetterPlacement] {
        guard allowLetters else { return [] }
        let graphemes = text.map { String($0) }
        guard graphemes.count >= 2 && graphemes.count <= SpicyReference.letterMaxGraphemes else {
            return []
        }
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let ctLine = CTLineCreateWithAttributedString(attr as CFAttributedString)
        var cursorUTF16 = 0
        var out: [SpicyLetterPlacement] = []
        out.reserveCapacity(graphemes.count)
        for chStr in graphemes {
            let uLen = (chStr as NSString).length
            let x0 = CGFloat(CTLineGetOffsetForStringIndex(ctLine, cursorUTF16, nil))
            let x1 = CGFloat(CTLineGetOffsetForStringIndex(ctLine, cursorUTF16 + uLen, nil))
            cursorUTF16 += uLen
            let single = measureSingleText(chStr, font: font)
            let adv = max(1.0, abs(x1 - x0))
            let w = max(1.0, ceil(max(adv, single.standaloneWidth) + single.rightOverhang) + 3.0)
            out.append(SpicyLetterPlacement(
                char: chStr,
                frame: CGRect(x: min(x0, x1), y: 0, width: w, height: lineH)
            ))
        }
        return out
    }

    private static func flowSyllableClusters(
        syllables: [SGSpicySyllable],
        font: UIFont,
        maxWidth: CGFloat,
        topOffset: CGFloat,
        lineH: CGFloat,
        rowStep: CGFloat,
        isRTL: Bool,
        alignRight: Bool,
        centerAlign: Bool,
        enableHeldLetters: Bool
    ) -> (placements: [SpicySyllablePlacement], bottom: CGFloat) {
        guard !syllables.isEmpty else { return ([], topOffset) }

        let spaceAttr = NSAttributedString(string: " ", attributes: [.font: font])
        let spaceLine = CTLineCreateWithAttributedString(spaceAttr as CFAttributedString)
        let spaceW = max(3.0, ceil(CGFloat(CTLineGetTypographicBounds(spaceLine, nil, nil, nil))))

        // 1. Determine glue between adjacent syllables (no space rendered between i-1 and i)
        var gluedToPrev = Array(repeating: false, count: syllables.count)
        for i in 1..<syllables.count {
            gluedToPrev[i] = syllables[i].joinedToPrevious || syllables[i - 1].isPartOfWord
        }

        // 2. Semantic word runs (LetterSynthesizer.runs: glued alphabetic/Korean syllables merge into one run;
        //    hyphens/slashes and unspaced CJK characters start their own run)
        var wordRunIds = Array(repeating: 0, count: syllables.count)
        var currentRun = 0
        for i in 1..<syllables.count {
            if gluedToPrev[i] && !SpicyScriptRules.startsNewWordBetween(syllables[i - 1].text, and: syllables[i].text) {
                wordRunIds[i] = currentRun
            } else {
                currentRun += 1
                wordRunIds[i] = currentRun
            }
        }

        // 3. Layout wrap clusters (glued syllables OR CJK no-break punctuation stay indivisible on line wrap!)
        var wrapRanges: [Range<Int>] = []
        var clusterStart = 0
        for i in 1..<syllables.count {
            let bindForWrap = (gluedToPrev[i] && !SpicyScriptRules.containsUnspaced(syllables[i - 1].text + syllables[i].text))
                || SpicyScriptRules.forbidsLineBreakBetween(syllables[i - 1].text, and: syllables[i].text)
            if !bindForWrap {
                wrapRanges.append(clusterStart..<i)
                clusterStart = i
            }
        }
        wrapRanges.append(clusterStart..<syllables.count)

        // 4. Kerning-aware advances & optical ink bounds across glued runs
        var metrics = Array(repeating: SyllableMetrics(advanceWidth: 1, standaloneWidth: 1, rightOverhang: 0, inkMinX: 0, inkMaxX: 1), count: syllables.count)
        var gIdx = 0
        while gIdx < syllables.count {
            var gEnd = gIdx + 1
            while gEnd < syllables.count && gluedToPrev[gEnd] {
                gEnd += 1
            }
            let range = gIdx..<gEnd
            if !isRTL && range.count > 1 {
                let joinedStr = syllables[range].map(\.text).joined()
                let ct = CTLineCreateWithAttributedString(NSAttributedString(string: joinedStr, attributes: [.font: font]) as CFAttributedString)
                var uCursor = 0
                for idx in range {
                    let sText = syllables[idx].text
                    let uLen = (sText as NSString).length
                    let x0 = CTLineGetOffsetForStringIndex(ct, uCursor, nil)
                    let x1 = CTLineGetOffsetForStringIndex(ct, uCursor + uLen, nil)
                    uCursor += uLen
                    let adv = max(1.0, CGFloat(abs(x1 - x0)))
                    let single = measureSingleText(sText, font: font)
                    let cMin = min(adv - 0.5, single.inkMinX)
                    let cMax = max(cMin + 1.0, min(adv + single.rightOverhang, single.inkMaxX))
                    metrics[idx] = SyllableMetrics(
                        advanceWidth: adv,
                        standaloneWidth: single.standaloneWidth,
                        rightOverhang: single.rightOverhang,
                        inkMinX: max(0.0, cMin),
                        inkMaxX: cMax
                    )
                }
            } else {
                for idx in range {
                    metrics[idx] = measureSingleText(syllables[idx].text, font: font)
                }
            }
            gIdx = gEnd
        }

        // 5. Flow indivisible wrap clusters across rows
        struct PlacedDraft {
            let x: CGFloat
            let advanceW: CGFloat
            let standaloneW: CGFloat
            let overhangW: CGFloat
            let inkMinX: CGFloat
            let inkMaxX: CGFloat
            let row: Int
            let runId: Int
        }
        var drafts: [PlacedDraft] = []
        drafts.reserveCapacity(syllables.count)

        var x: CGFloat = 0
        var row = 0

        for range in wrapRanges {
            let firstIdx = range.lowerBound
            var leadGap: CGFloat = (x > 0 && firstIdx > 0 && !gluedToPrev[firstIdx]) ? spaceW : 0
            let clusterAdv = range.reduce(CGFloat(0)) { $0 + metrics[$1].advanceWidth }
            let clusterVis = clusterAdv + metrics[range.upperBound - 1].rightOverhang

            if clusterVis <= maxWidth {
                if x > 0 && (x + leadGap + clusterVis > maxWidth) {
                    row += 1
                    x = 0
                    leadGap = 0
                }
                x += leadGap
                for idx in range {
                    let m = metrics[idx]
                    drafts.append(PlacedDraft(
                        x: x,
                        advanceW: m.advanceWidth,
                        standaloneW: m.standaloneWidth,
                        overhangW: m.rightOverhang,
                        inkMinX: m.inkMinX,
                        inkMaxX: m.inkMaxX,
                        row: row,
                        runId: wordRunIds[idx]
                    ))
                    x += m.advanceWidth
                }
            } else {
                let clusterText = syllables[range].map(\.text).joined()
                if x > 0 && !SpicyScriptRules.containsUnspaced(clusterText) {
                    row += 1
                    x = 0
                    leadGap = 0
                }
                x += leadGap
                var splitRunOffset = 0
                for idx in range {
                    let m = metrics[idx]
                    if x > 0 && (x + m.advanceWidth > maxWidth) {
                        row += 1
                        x = 0
                        splitRunOffset += 10_000
                    }
                    drafts.append(PlacedDraft(
                        x: x,
                        advanceW: m.advanceWidth,
                        standaloneW: m.standaloneWidth,
                        overhangW: m.rightOverhang,
                        inkMinX: m.inkMinX,
                        inkMaxX: m.inkMaxX,
                        row: row,
                        runId: wordRunIds[idx] + splitRunOffset
                    ))
                    x += m.advanceWidth
                }
            }
        }

        let rowCount = row + 1
        var rects: [CGRect] = drafts.map {
            let w = isRTL ? ceil($0.advanceW) : $0.advanceW
            return CGRect(x: $0.x, y: topOffset + CGFloat($0.row) * rowStep, width: max(1.0, w), height: lineH)
        }
        settleRowAlignment(&rects, rows: drafts.map(\.row), rowCount: rowCount, maxWidth: maxWidth, isRTL: isRTL, alignRight: alignRight, centerAlign: centerAlign)

        // 6. Compute LyricsRenderer.scaleAnchor & held-word letter placements
        var placements: [SpicySyllablePlacement] = []
        placements.reserveCapacity(drafts.count)

        for i in 0..<drafts.count {
            let item = drafts[i]
            var frame = rects[i]
            // Give each syllable's label frame >= standalone glyph width + 4pt horizontal slack without
            // disturbing x-cursor spacing, so UILabel never truncates short syllables like "lit" to "...".
            let safeW = max(1.0, ceil(max(item.advanceW, item.standaloneW) + item.overhangW) + 4.0)
            if !isRTL {
                frame.size.width = safeW
            } else if safeW > frame.size.width {
                let delta = safeW - frame.size.width
                frame.origin.x -= delta
                frame.size.width = safeW
            }
            let gMin = max(0.0, min(frame.size.width - 0.5, isRTL ? (frame.size.width - item.inkMaxX) : item.inkMinX))
            let gMax = max(gMin + 0.5, min(frame.size.width, isRTL ? (frame.size.width - item.inkMinX) : item.inkMaxX))

            let sameRunPrev = (i > 0) && (drafts[i - 1].runId == item.runId) && (drafts[i - 1].row == item.row)
            let sameRunNext = (i + 1 < drafts.count) && (drafts[i + 1].runId == item.runId) && (drafts[i + 1].row == item.row)

            // Exact LyricsRenderer.scaleAnchor: first syllable scales from 1.0 (right join), middle/whole from 0.5, last from 0.0 (left join)
            let ltrAnchor: CGFloat
            if sameRunPrev && sameRunNext {
                ltrAnchor = 0.5
            } else if sameRunNext {
                ltrAnchor = 1.0
            } else if sameRunPrev {
                ltrAnchor = 0.0
            } else {
                ltrAnchor = 0.5
            }
            let scaleAnchorX = isRTL ? (1.0 - ltrAnchor) : ltrAnchor

            // Held-word letter placements (any word or sustained syllable >= 1000ms, non-RTL, non-CJK-unspaced)
            let syl = syllables[i]
            let canSplitLetters = enableHeldLetters
                && !isRTL
                && syl.durationMs >= SpicyReference.letterDurationThresholdMs
                && !SpicyScriptRules.containsUnspaced(syl.text)
            let letterPlacements = measureLetterPlacements(for: syl.text, font: font, lineH: lineH, allowLetters: canSplitLetters)

            placements.append(SpicySyllablePlacement(
                frame: frame,
                glyphMinX: gMin,
                glyphMaxX: gMax,
                wordRunId: item.runId,
                scaleAnchorX: scaleAnchorX,
                letterPlacements: letterPlacements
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
        alignRight: Bool,
        centerAlign: Bool,
        enableHeldLetters: Bool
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
            alignRight: alignRight,
            centerAlign: centerAlign,
            enableHeldLetters: enableHeldLetters
        )
        var currentBottom: CGFloat = syllables.isEmpty ? 0 : leadFlow.bottom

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
                    alignRight: alignRight,
                    centerAlign: centerAlign,
                    enableHeldLetters: false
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
        alignRight: Bool,
        centerAlign: Bool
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
            let shift: CGFloat
            if centerAlign {
                shift = round((maxWidth - extent.width) * 0.5) - extent.minX
            } else {
                shift = alignRight ? (maxWidth - extent.maxX) : (-extent.minX)
                if alignRight && shift < 0 { continue }
                if !alignRight && shift > 0 { continue }
            }
            if abs(shift) < 0.01 { continue }
            for i in 0..<rects.count where rows[i] == r {
                rects[i].origin.x += shift
            }
        }
    }

    private static func resolveLeadWeight(_ index: Int) -> UIFont.Weight {
        switch index {
        case 0:  return .regular
        case 1:  return .medium
        case 2:  return .semibold
        case 4:  return .heavy
        default: return .bold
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
        config: SpicyChoreographyConfig,
        attributionText: String?
    ) -> SpicyDocumentLayout {
        let fullSlotWidth = max(120, viewportSize.width - margin * 2)
        let anchorRatio: CGFloat = 0.27
        let centerAlign = (config.textAlignment == 1)
        let hasDuet = !centerAlign && document.lines.contains { $0.isOppositeAligned }
        let duetColumnInset: CGFloat = hasDuet ? round(min(42.0, viewportSize.width * 0.085)) : 0.0

        let leadWeight = resolveLeadWeight(config.fontWeightIndex)
        let sizes: [CGFloat] = [baseFontSize, round(baseFontSize * 0.65), round(baseFontSize * 0.54)]
        var lyricsFont = UIFont.systemFont(ofSize: baseFontSize, weight: leadWeight)
        var romanFont: UIFont? = nil
        var transFont: UIFont? = nil

        var activeSlot = 0
        for item in textOrder {
            if item == 1 && !showPronunciation { continue }
            if item == 2 && !showTranslation { continue }
            let pt = sizes[min(activeSlot, sizes.count - 1)]
            activeSlot += 1
            if item == 0 {
                lyricsFont = UIFont.systemFont(ofSize: pt, weight: leadWeight)
            } else if item == 1 {
                romanFont = UIFont.systemFont(ofSize: pt, weight: .semibold)
            } else if item == 2 {
                transFont = UIFont.systemFont(ofSize: pt, weight: .semibold)
            }
        }

        let bgLeadFont = UIFont.systemFont(ofSize: round(lyricsFont.pointSize * bgScale), weight: leadWeight)
        let bgRomanFont = romanFont.map { UIFont.systemFont(ofSize: round($0.pointSize * bgScale), weight: .semibold) }
        let dynamicBreakRowHeight = round(ceil(lyricsFont.lineHeight) * 0.96 + lineGap * 0.62)

        var yCursor: CGFloat = round(viewportSize.height * anchorRatio)
        var lineLayouts: [SpicyLineLayout] = []
        lineLayouts.reserveCapacity(document.lines.count)
        var breakSlots: [SpicyBreakSlot] = []

        var sungToMs = 0
        let isTimed = (document.syncType != .none)
        let allowHeldLetters = isTimed
            && config.rendererMode == .spicy
            && config.syncPriority == .syllable
            && config.effectStrength > 0.01

        for (idx, line) in document.lines.enumerated() {
            let leadText = line.lead.plainText
            let isRTL = sgIsRightToLeftText(leadText)
            let alignRight = (line.isOppositeAligned != isRTL)

            // Duet column slot (LyricsLayoutMetrics.contentSlot): two singers read as clean opposing columns
            let slotX: CGFloat = hasDuet ? (alignRight ? (margin + duetColumnInset) : margin) : margin
            let slotWidth: CGFloat = hasDuet ? max(110, fullSlotWidth - duetColumnInset) : fullSlotWidth

            if line.isBackgroundLine && idx > 0 {
                yCursor = max(0, yCursor - lineGap * 0.42)
            }

            if isTimed && config.showInstrumentalDots && (line.startTimeMs - sungToMs >= SpicyReference.interludeThresholdMs) {
                breakSlots.append(SpicyBreakSlot(
                    startMs: sungToMs,
                    endMs: line.startTimeMs,
                    beforeLine: idx,
                    baseY: yCursor,
                    rowHeight: dynamicBreakRowHeight,
                    slotX: slotX,
                    slotWidth: slotWidth,
                    alignRight: alignRight
                ))
            }
            sungToMs = max(sungToMs, line.sungEndTimeMs)

            let effectiveLeadFont = line.isBackgroundLine ? bgLeadFont : lyricsFont
            let effectiveRomanFont = line.isBackgroundLine ? bgRomanFont : romanFont
            let lineHeldLetters = allowHeldLetters && !line.isBackgroundLine && line.syncType == .syllable

            let leadGroupLayout = measureGroup(
                syllables: line.lead.syllables,
                font: effectiveLeadFont,
                romanSyllables: effectiveRomanFont != nil ? line.lead.romanizedSyllables : [],
                romanPlain: effectiveRomanFont != nil ? line.lead.romanizedPlain : nil,
                romanFont: effectiveRomanFont,
                maxWidth: slotWidth,
                alignRight: alignRight,
                centerAlign: centerAlign,
                enableHeldLetters: lineHeldLetters
            )

            var localY: CGFloat = 0
            let leadTop: CGFloat = 0
            localY += leadGroupLayout.height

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
                    maxWidth: slotWidth,
                    alignRight: alignRight,
                    centerAlign: centerAlign,
                    enableHeldLetters: false
                )
                bgLayouts.append((top: bgTop, layout: measuredBg))
                localY += measuredBg.height
            }

            var transRect: CGRect? = nil
            if let tFont = transFont, let trans = line.translation, !trans.isEmpty {
                localY += partGap
                let bounds = (trans as NSString).boundingRect(
                    with: CGSize(width: slotWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: tFont],
                    context: nil
                )
                let th = ceil(bounds.height)
                transRect = CGRect(x: 0, y: localY, width: slotWidth, height: th)
                localY += th
            }

            lineLayouts.append(SpicyLineLayout(
                top: yCursor,
                height: localY,
                slotX: slotX,
                slotWidth: slotWidth,
                alignRight: alignRight,
                centerAlign: centerAlign,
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

        let footerTop = yCursor + 14
        var footerHeight: CGFloat = 0
        if let attr = attributionText, !attr.isEmpty {
            let footerFont = UIFont.systemFont(ofSize: 12.5, weight: .medium)
            let rect = (attr as NSString).boundingRect(
                with: CGSize(width: fullSlotWidth, height: .greatestFiniteMagnitude),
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

// MARK: - Masked Glyph Fragment View (Used for Syllables and Held-Word Letters)

private final class SpicyGlyphFragmentView: UIView {
    let baseFrame: CGRect
    let glyphMinX: CGFloat
    let glyphMaxX: CGFloat

    private let isRTL: Bool
    private let dimLabel: UILabel
    private let glowContainerView: UIView
    private let litLabel: UILabel
    private let maskGradient: CAGradientLayer
    private let solidMaskWidth: CGFloat

    private var configuredFeather: CGFloat = -1
    private var lastStopLocalX: CGFloat = .nan
    private var lastTranslateY: CGFloat = 0
    private var lastScale: CGFloat = 1
    private var lastShadowOpacity: Float = 0
    private var lastShadowRadius: CGFloat = 0

    init(
        text: String,
        frame: CGRect,
        glyphMinX: CGFloat,
        glyphMaxX: CGFloat,
        anchorX: CGFloat,
        font: UIFont,
        dimAlpha: CGFloat,
        brightAlpha: CGFloat,
        isRTL: Bool
    ) {
        self.baseFrame = frame
        self.glyphMinX = glyphMinX
        self.glyphMaxX = glyphMaxX
        self.isRTL = isRTL

        let localBounds = CGRect(origin: .zero, size: frame.size)
        self.dimLabel = UILabel(frame: localBounds)
        self.glowContainerView = UIView(frame: localBounds)
        self.litLabel = UILabel(frame: localBounds)
        self.maskGradient = CAGradientLayer()
        self.solidMaskWidth = max(6.0, localBounds.width + 64.0)
        super.init(frame: frame)
        self.isUserInteractionEnabled = false
        self.clipsToBounds = false

        layer.anchorPoint = CGPoint(x: anchorX, y: 0.5)
        self.frame = frame

        Self.configureLabel(dimLabel, text: text, font: font, color: UIColor(white: 1.0, alpha: dimAlpha), isRTL: isRTL)
        Self.configureLabel(litLabel, text: text, font: font, color: UIColor(white: 1.0, alpha: brightAlpha), isRTL: isRTL)

        // Re-verify width against the actual post-swizzle UILabel.font so custom/global fonts never clip or truncate.
        let renderedFont = dimLabel.font ?? font
        let renderedW = ceil((text as NSString).size(withAttributes: [.font: renderedFont]).width) + 4.0
        if renderedW > localBounds.width {
            let widened = CGRect(x: isRTL ? (localBounds.width - renderedW) : 0.0, y: 0.0, width: renderedW, height: localBounds.height)
            dimLabel.frame = widened
            litLabel.frame = CGRect(origin: .zero, size: widened.size)
            glowContainerView.frame = widened
        }

        glowContainerView.backgroundColor = .clear
        glowContainerView.isUserInteractionEnabled = false
        glowContainerView.clipsToBounds = false
        glowContainerView.isHidden = true

        addSubview(dimLabel)
        glowContainerView.addSubview(litLabel)
        addSubview(glowContainerView)

        maskGradient.colors = [
            UIColor.white.cgColor,
            UIColor.white.cgColor,
            UIColor.clear.cgColor,
        ]
        maskGradient.startPoint = CGPoint(x: isRTL ? 1.0 : 0.0, y: 0.5)
        maskGradient.endPoint = CGPoint(x: isRTL ? 0.0 : 1.0, y: 0.5)
        configureMaskFeather(8.0)
        litLabel.layer.mask = maskGradient

        // Glow halo sits on glowContainerView so only the currently swept lit silhouette casts a halo!
        glowContainerView.layer.shadowColor = UIColor.white.cgColor
        glowContainerView.layer.shadowOffset = .zero
        glowContainerView.layer.shadowOpacity = 0
        glowContainerView.layer.shadowRadius = 4
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func configureLabel(_ label: UILabel, text: String, font: UIFont, color: UIColor, isRTL: Bool) {
        label.font = font
        label.textColor = color
        label.backgroundColor = .clear
        label.clipsToBounds = false
        label.lineBreakMode = .byClipping
        label.allowsDefaultTighteningForTruncation = false
        label.adjustsFontSizeToFitWidth = false
        if isRTL {
            let style = NSMutableParagraphStyle()
            style.baseWritingDirection = .rightToLeft
            style.alignment = .right
            style.lineBreakMode = .byClipping
            label.attributedText = NSAttributedString(string: text, attributes: [
                .font: label.font ?? font,
                .foregroundColor: color,
                .paragraphStyle: style,
            ])
        } else {
            label.text = text
        }
    }

    private func configureMaskFeather(_ feather: CGFloat) {
        let safeF = max(1.0, feather)
        guard abs(safeF - configuredFeather) > 0.12 else { return }
        configuredFeather = safeF
        let totalW = solidMaskWidth + safeF
        let solidStop = max(0.0, min(0.996, Double(solidMaskWidth / totalW)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskGradient.locations = [0.0, NSNumber(value: solidStop), 1.0]
        CATransaction.commit()
    }

    /// Maps spicylyrics/mobile's `gradientPositionPercent` in `[-20, 100]` (`stop1 = pos/100`, `stop2 = (pos+20)/100`)
    /// across `[wordOriginX, wordOriginX + fullWordSpan]` directly onto this fragment's CAGradientLayer mask!
    func applyGradientPosition(
        percent: Double,
        wordOriginGroupX: CGFloat,
        fullWordSpan: CGFloat
    ) {
        if percent <= -19.95 {
            if !glowContainerView.isHidden {
                glowContainerView.isHidden = true
            }
            lastStopLocalX = .nan
            return
        }
        if glowContainerView.isHidden {
            glowContainerView.isHidden = false
        }

        // Fully swept words need no offscreen CAGradientLayer mask pass.
        if percent >= 99.95 {
            if litLabel.layer.mask != nil {
                litLabel.layer.mask = nil
            }
            lastStopLocalX = isRTL ? -12.0 : (bounds.width + 12.0)
            return
        }
        if litLabel.layer.mask == nil {
            litLabel.layer.mask = maskGradient
        }

        let span = max(2.0, fullWordSpan)
        let bandW = max(2.0, span * 0.20)   // Exact 20% gradient transition band (stop2 - stop1 = 0.20)
        configureMaskFeather(bandW)

        let w = bounds.width
        let h = bounds.height
        let stop1Local: CGFloat
        let stop1Dist = span * CGFloat(percent / 100.0)
        if isRTL {
            let rawLocal = (wordOriginGroupX - stop1Dist) - baseFrame.origin.x
            stop1Local = max(-12.0, min(w + configuredFeather + 12.0, rawLocal))
        } else {
            let rawLocal = (wordOriginGroupX + stop1Dist) - baseFrame.origin.x
            stop1Local = max(-configuredFeather - 12.0, min(w + 12.0, rawLocal))
        }

        guard abs(stop1Local - lastStopLocalX) > 0.05 || lastStopLocalX.isNaN else { return }
        lastStopLocalX = stop1Local

        let totalW = solidMaskWidth + configuredFeather
        let maskX: CGFloat
        if isRTL {
            // Solid covers [maskX + bandW, maskX + totalW]; fade covers [maskX, maskX + bandW]
            maskX = stop1Local - configuredFeather
        } else {
            // Solid covers [maskX, maskX + solidMaskWidth]; fade covers [maskX + solidMaskWidth, maskX + totalW]
            maskX = stop1Local - solidMaskWidth
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskGradient.frame = CGRect(x: maskX, y: -20.0, width: totalW, height: h + 40.0)
        CATransaction.commit()
    }

    func applyPose(translateY: CGFloat, scale: CGFloat, glowRadius: CGFloat, glowAlpha: Float) {
        if abs(translateY - lastTranslateY) > 0.03 || abs(scale - lastScale) > 0.001 {
            lastTranslateY = translateY
            lastScale = scale
            if abs(translateY) < 0.02 && abs(scale - 1.0) < 0.0008 {
                transform = .identity
            } else {
                // Translate then scale about layer.anchorPoint (exact LyricsRenderer pivot semantics)
                transform = CGAffineTransform(translationX: 0, y: translateY).scaledBy(x: scale, y: scale)
            }
        }

        let cleanAlpha = glowContainerView.isHidden ? Float(0) : glowAlpha
        if abs(cleanAlpha - lastShadowOpacity) > 0.012 || (cleanAlpha > 0 && abs(glowRadius - lastShadowRadius) > 0.25) {
            lastShadowOpacity = cleanAlpha
            lastShadowRadius = glowRadius
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glowContainerView.layer.shadowOpacity = cleanAlpha
            if cleanAlpha > 0 {
                glowContainerView.layer.shadowRadius = glowRadius
            }
            CATransaction.commit()
        }
    }
}

// MARK: - Animated Syllable / Held-Word Unit (WordSprings & LetterSprings from LyricsAnimator.kt)

private final class SpicySyllableUnit {
    private struct LetterSpringTriplet {
        let startMs: Double
        let endMs: Double
        let view: SpicyGlyphFragmentView
        var scale: SpicySpringSimulation
        var yOffset: SpicySpringSimulation
        var glow: SpicySpringSimulation
    }

    let syllable: SGSpicySyllable
    let placement: SpicySyllablePlacement
    let fontSizePt: Double
    let isBackground: Bool
    let isRTL: Bool

    private let mainFragment: SpicyGlyphFragmentView?
    private var letterUnits: [LetterSpringTriplet] = []

    private var scaleSpring: SpicySpringSimulation
    private var yOffsetSpring: SpicySpringSimulation
    private var glowSpring: SpicySpringSimulation

    private let letterWindowStartMs: Double
    private let letterWindowEndMs: Double

    init(
        syllable: SGSpicySyllable,
        placement: SpicySyllablePlacement,
        font: UIFont,
        dimAlpha: CGFloat,
        brightAlpha: CGFloat,
        isBackground: Bool,
        isRTL: Bool,
        parentView: UIView
    ) {
        self.syllable = syllable
        self.placement = placement
        self.fontSizePt = Double(font.pointSize)
        self.isBackground = isBackground
        self.isRTL = isRTL

        let initScale = SpicyReference.wordScaleSpline.at(0.0)
        let initY = SpicyReference.wordYOffsetSpline.at(0.0)
        self.scaleSpring = SpicySpringSimulation(
            startPosition: initScale,
            frequency: SpicyReference.scaleFrequency,
            damping: SpicyReference.scaleDamping
        )
        self.yOffsetSpring = SpicySpringSimulation(
            startPosition: initY,
            frequency: SpicyReference.yOffsetFrequency,
            damping: SpicyReference.yOffsetDamping
        )
        self.glowSpring = SpicySpringSimulation(
            startPosition: 0.0,
            frequency: SpicyReference.glowFrequency,
            damping: SpicyReference.glowDamping
        )

        if !placement.letterPlacements.isEmpty {
            self.mainFragment = nil
            let wStart = Double(syllable.startTimeMs)
            let wEnd = max(wStart + 1.0, Double(syllable.endTimeMs - SpicyReference.letterTailTrimMs))
            self.letterWindowStartMs = wStart
            self.letterWindowEndMs = wEnd
            let span = (wEnd - wStart) / Double(placement.letterPlacements.count)
            let lInitScale = SpicyReference.letterScaleSpline.at(0.0)
            let lInitY = SpicyReference.letterYOffsetSpline.at(0.0)

            var builtLetters: [LetterSpringTriplet] = []
            builtLetters.reserveCapacity(placement.letterPlacements.count)
            for (idx, lp) in placement.letterPlacements.enumerated() {
                let absFrame = lp.frame.offsetBy(dx: placement.frame.origin.x, dy: placement.frame.origin.y)
                let lv = SpicyGlyphFragmentView(
                    text: lp.char,
                    frame: absFrame,
                    glyphMinX: 0,
                    glyphMaxX: absFrame.width,
                    anchorX: 0.5,
                    font: font,
                    dimAlpha: dimAlpha,
                    brightAlpha: brightAlpha,
                    isRTL: false
                )
                parentView.addSubview(lv)
                let ls = wStart + Double(idx) * span
                let le = wStart + Double(idx + 1) * span
                builtLetters.append(LetterSpringTriplet(
                    startMs: ls,
                    endMs: le,
                    view: lv,
                    scale: SpicySpringSimulation(startPosition: lInitScale, frequency: SpicyReference.scaleFrequency, damping: SpicyReference.scaleDamping),
                    yOffset: SpicySpringSimulation(startPosition: lInitY, frequency: SpicyReference.yOffsetFrequency, damping: SpicyReference.yOffsetDamping),
                    glow: SpicySpringSimulation(startPosition: 0.0, frequency: SpicyReference.glowFrequency, damping: SpicyReference.glowDamping)
                ))
            }
            self.letterUnits = builtLetters
        } else {
            self.letterWindowStartMs = Double(syllable.startTimeMs)
            self.letterWindowEndMs = Double(syllable.endTimeMs)
            let frag = SpicyGlyphFragmentView(
                text: syllable.text,
                frame: placement.frame,
                glyphMinX: placement.glyphMinX,
                glyphMaxX: placement.glyphMaxX,
                anchorX: placement.scaleAnchorX,
                font: font,
                dimAlpha: dimAlpha,
                brightAlpha: brightAlpha,
                isRTL: isRTL
            )
            parentView.addSubview(frag)
            self.mainFragment = frag
        }
    }

    var isLetterGroup: Bool { !letterUnits.isEmpty }

    func applyWholeLineState(gradientPercent: Double, glowRadius: CGFloat, glowAlpha: Float) {
        if isLetterGroup {
            for i in 0..<letterUnits.count {
                let lv = letterUnits[i].view
                lv.applyGradientPosition(
                    percent: gradientPercent,
                    wordOriginGroupX: lv.baseFrame.origin.x,
                    fullWordSpan: max(2.0, lv.baseFrame.width)
                )
                lv.applyPose(translateY: 0, scale: 1.0, glowRadius: glowRadius, glowAlpha: glowAlpha)
            }
        } else if let frag = mainFragment {
            frag.applyGradientPosition(
                percent: gradientPercent,
                wordOriginGroupX: frag.baseFrame.origin.x,
                fullWordSpan: max(2.0, frag.baseFrame.width)
            )
            frag.applyPose(translateY: 0, scale: 1.0, glowRadius: glowRadius, glowAlpha: glowAlpha)
        }
    }

    func resetToState(
        _ state: SpicyElementState,
        standardMode: Bool,
        effectStrength: Double,
        wordOriginGroupX: CGFloat,
        fullWordSpan: CGFloat
    ) {
        let grad: Double = (state == .sung) ? 100.0 : -20.0
        let splineT: Double = (state == .sung) ? 1.0 : 0.0
        let boost = standardMode ? 0.0 : effectStrength

        if isLetterGroup {
            let sVal = SpicyReference.letterScaleSpline.at(splineT)
            let yVal = SpicyReference.letterYOffsetSpline.at(splineT)
            for i in 0..<letterUnits.count {
                letterUnits[i].scale.setGoal(sVal, replacePosition: true)
                letterUnits[i].yOffset.setGoal(yVal, replacePosition: true)
                letterUnits[i].glow.setGoal(0.0, replacePosition: true)
                letterUnits[i].view.applyGradientPosition(
                    percent: grad,
                    wordOriginGroupX: letterUnits[i].view.baseFrame.origin.x,
                    fullWordSpan: max(2.0, letterUnits[i].view.baseFrame.width)
                )
                let sc: CGFloat = standardMode ? 1.0 : SpicyReference.boostedScale(sVal, boost: boost)
                let ty: CGFloat = standardMode ? 0.0 : CGFloat(SpicyReference.boostedLift(yVal, boost: boost) * fontSizePt * 2.0)
                letterUnits[i].view.applyPose(translateY: ty, scale: sc, glowRadius: 0, glowAlpha: 0)
            }
        } else if let frag = mainFragment {
            let sVal = SpicyReference.wordScaleSpline.at(splineT)
            let yVal = SpicyReference.wordYOffsetSpline.at(splineT)
            scaleSpring.setGoal(sVal, replacePosition: true)
            yOffsetSpring.setGoal(yVal, replacePosition: true)
            glowSpring.setGoal(0.0, replacePosition: true)
            frag.applyGradientPosition(percent: grad, wordOriginGroupX: wordOriginGroupX, fullWordSpan: fullWordSpan)
            let sc: CGFloat = standardMode ? 1.0 : SpicyReference.boostedScale(sVal, boost: boost)
            let ty: CGFloat = standardMode ? 0.0 : CGFloat(SpicyReference.boostedLift(yVal, boost: boost) * fontSizePt * 2.1)
            frag.applyPose(translateY: ty, scale: sc, glowRadius: 0, glowAlpha: 0)
        }
    }

    /// Steps this syllable/held-word for one frame. Returns `true` when all springs have settled (`checkNextLine`).
    @discardableResult
    func stepFrame(
        nowMs: Double,
        dt: Double,
        wordGradientPercent: Double,
        wordOriginGroupX: CGFloat,
        fullWordSpan: CGFloat,
        rangeStartMs: Double,
        rangeEndMs: Double,
        forceFinalSungTargets: Bool,
        standardMode: Bool,
        effectStrength: Double
    ) -> Bool {
        // Lightweight Standard (Word-by-Word) mode or Effect Strength Off:
        // full progressive word/syllable wipe with ZERO spring bounce and ZERO glow shadows!
        if standardMode || effectStrength <= 0.001 {
            let pct = forceFinalSungTargets ? 100.0 : wordGradientPercent
            if isLetterGroup {
                for i in 0..<letterUnits.count {
                    letterUnits[i].view.applyGradientPosition(
                        percent: pct,
                        wordOriginGroupX: wordOriginGroupX,
                        fullWordSpan: fullWordSpan
                    )
                    letterUnits[i].view.applyPose(translateY: 0, scale: 1.0, glowRadius: 0, glowAlpha: 0)
                }
            } else {
                mainFragment?.applyGradientPosition(
                    percent: pct,
                    wordOriginGroupX: wordOriginGroupX,
                    fullWordSpan: fullWordSpan
                )
                mainFragment?.applyPose(translateY: 0, scale: 1.0, glowRadius: 0, glowAlpha: 0)
            }
            return true
        }

        let cssPx = fontSizePt / SpicyReference.referenceDesktopLyricPx
        let glowBoost = min(1.85, effectStrength)

        // Held-word per-letter emphasis (LyricsAnimator.animateLetters & finalizeLetters)
        if isLetterGroup {
            return stepHeldLetters(
                nowMs: nowMs,
                dt: dt,
                forceFinalSungTargets: forceFinalSungTargets,
                effectStrength: effectStrength,
                cssPx: cssPx,
                glowBoost: glowBoost
            )
        }

        guard let frag = mainFragment else { return true }
        let grad = forceFinalSungTargets ? 100.0 : wordGradientPercent
        frag.applyGradientPosition(percent: grad, wordOriginGroupX: wordOriginGroupX, fullWordSpan: fullWordSpan)

        let targetScale: Double
        let targetY: Double
        let targetGlow: Double

        if forceFinalSungTargets || nowMs > rangeEndMs {
            targetScale = SpicyReference.wordScaleSpline.at(1.0)
            targetY = SpicyReference.wordYOffsetSpline.at(1.0)
            targetGlow = SpicyReference.wordGlowSpline.at(1.0)
        } else if nowMs < rangeStartMs {
            targetScale = SpicyReference.wordScaleSpline.at(0.0)
            targetY = SpicyReference.wordYOffsetSpline.at(0.0)
            targetGlow = SpicyReference.wordGlowSpline.at(0.0)
        } else {
            let dur = max(1.0, rangeEndMs - rangeStartMs)
            let p = min(1.0, max(0.0, (nowMs - rangeStartMs) / dur))
            targetScale = SpicyReference.wordScaleSpline.at(p)
            targetY = SpicyReference.wordYOffsetSpline.at(p)
            targetGlow = isBackground ? (SpicyReference.wordGlowSpline.at(p) * 0.45) : SpicyReference.wordGlowSpline.at(p)
        }

        scaleSpring.setGoal(targetScale)
        yOffsetSpring.setGoal(targetY)
        glowSpring.setGoal(targetGlow)

        let curScale = scaleSpring.step(dt)
        let curY = yOffsetSpring.step(dt)
        let curGlow = max(0.0, glowSpring.step(dt))

        let boostedSc = SpicyReference.boostedScale(curScale, boost: effectStrength)
        let boostedTy = CGFloat(SpicyReference.boostedLift(curY, boost: effectStrength) * fontSizePt * 2.1)

        // LyricsRenderer.kt lines 318-321: blurRadius = (4 + 2 * glow) * cssPx, alpha = glow * 0.35
        let gAlpha: Float = curGlow > 0.015 ? Float(min(0.92, curGlow * 0.38 * glowBoost)) : 0
        let gRadius = CGFloat((4.0 + 2.0 * curGlow) * cssPx * 1.65)

        frag.applyPose(translateY: boostedTy, scale: boostedSc, glowRadius: gRadius, glowAlpha: gAlpha)

        return scaleSpring.isAtRest() && yOffsetSpring.isAtRest(positionTolerance: 0.0008, velocityTolerance: 0.006) && curGlow < 0.015
    }

    private func stepHeldLetters(
        nowMs: Double,
        dt: Double,
        forceFinalSungTargets: Bool,
        effectStrength: Double,
        cssPx: Double,
        glowBoost: Double
    ) -> Bool {
        let count = letterUnits.count
        var activeIdx = -1
        var activePct = 0.0

        if !forceFinalSungTargets && nowMs >= letterWindowStartMs && nowMs <= letterWindowEndMs {
            for k in 0..<count {
                let lu = letterUnits[k]
                if nowMs >= lu.startMs && (nowMs <= lu.endMs || k == count - 1) {
                    activeIdx = k
                    activePct = min(1.0, max(0.0, (nowMs - lu.startMs) / max(1.0, lu.endMs - lu.startMs)))
                    break
                }
            }
        }

        let baseActiveScale = activeIdx >= 0 ? SpicyReference.letterScaleSpline.at(activePct) : 1.0
        let baseActiveY = activeIdx >= 0 ? SpicyReference.letterYOffsetSpline.at(activePct) : 0.0
        let baseActiveGlow = activeIdx >= 0 ? SpicyReference.wordGlowSpline.at(activePct) : 0.0
        let wordStillHoldingTail = !forceFinalSungTargets && nowMs > letterWindowEndMs && nowMs < Double(syllable.endTimeMs)

        var allSettled = true

        for k in 0..<count {
            let lv = letterUnits[k].view
            let lSpan = max(2.0, lv.baseFrame.width)

            let grad: Double
            let tScale: Double
            let tY: Double
            let tGlow: Double

            if forceFinalSungTargets || nowMs >= Double(syllable.endTimeMs) {
                grad = 100.0
                tScale = 1.0
                tY = 0.0
                tGlow = 0.0
            } else if nowMs < letterWindowStartMs {
                grad = -20.0
                tScale = SpicyReference.letterScaleSpline.at(0.0)
                tY = SpicyReference.letterYOffsetSpline.at(0.0)
                tGlow = 0.0
            } else if activeIdx >= 0 {
                if k < activeIdx {
                    grad = 100.0
                } else if k > activeIdx {
                    grad = -20.0
                } else {
                    grad = -20.0 + 120.0 * SpicyReference.easeSinOut(activePct)
                }
                let dist = Double(abs(k - activeIdx))
                let falloff = 1.0 / (1.0 + pow(dist, 2.8))
                let glowFalloff = 1.0 / (1.0 + dist * 0.9)
                tScale = 1.0 + (baseActiveScale - 1.0) * falloff
                tY = baseActiveY * falloff
                tGlow = baseActiveGlow * glowFalloff
            } else {
                // In the 250ms tail after the letter emphasis window while the singer finishes holding the note
                grad = 100.0
                tScale = 1.0
                tY = 0.0
                tGlow = wordStillHoldingTail ? SpicyReference.wordGlowSpline.at(SpicyReference.sungLetterGlowInput) : 0.0
            }

            lv.applyGradientPosition(percent: grad, wordOriginGroupX: lv.baseFrame.origin.x, fullWordSpan: lSpan)

            letterUnits[k].scale.setGoal(tScale)
            letterUnits[k].yOffset.setGoal(tY)
            letterUnits[k].glow.setGoal(tGlow)

            let curS = letterUnits[k].scale.step(dt)
            let curY = letterUnits[k].yOffset.step(dt)
            let curG = max(0.0, letterUnits[k].glow.step(dt))

            let sc = SpicyReference.boostedScale(curS, boost: effectStrength)
            // LyricsRenderer.kt line 445: letter yOffset is multiplied by 2 * lyricSizePx
            let ty = CGFloat(SpicyReference.boostedLift(curY, boost: effectStrength) * fontSizePt * 2.0)

            // LyricsRenderer.kt lines 400-402: blur = (4 + 12 * glow) * cssPx, alpha = glow * 1.85
            let gAlpha: Float = curG > 0.015
                ? Float(min(0.96, curG * 0.36 * SpicyReference.heldLetterGlowOpacityMultiplier * glowBoost))
                : 0
            let gRadius = CGFloat((4.0 + 12.0 * curG) * cssPx * 1.55)

            lv.applyPose(translateY: ty, scale: sc, glowRadius: gRadius, glowAlpha: gAlpha)

            if !letterUnits[k].scale.isAtRest() || !letterUnits[k].yOffset.isAtRest(positionTolerance: 0.0008, velocityTolerance: 0.006) || curG >= 0.015 {
                allSettled = false
            }
        }

        return allSettled
    }
}

// MARK: - Word Run Coordinator (Exact -20..100% Wipe Across Joined Multi-Syllable Words)

private final class SpicyWordRunCoordinator {
    let units: [SpicySyllableUnit]
    let runStartMs: Double
    let runEndMs: Double
    let mergeSyllables: Bool
    private let isRTL: Bool
    private let wordOriginGroupX: CGFloat
    private let fullWordSpan: CGFloat
    private let syllableEndRatios: [Double]

    init(units: [SpicySyllableUnit], isRTL: Bool, mergeSyllables: Bool) {
        self.units = units
        self.isRTL = isRTL
        self.mergeSyllables = mergeSyllables

        let first = units[0]
        let last = units[units.count - 1]
        let sMs = Double(first.syllable.startTimeMs)
        var eMs = sMs
        for u in units {
            eMs = max(eMs, Double(u.syllable.endTimeMs))
        }
        self.runStartMs = sMs
        self.runEndMs = max(sMs, eMs)

        let origX: CGFloat
        let farX: CGFloat
        if isRTL {
            origX = first.placement.frame.origin.x + first.placement.glyphMaxX
            farX = last.placement.frame.origin.x + last.placement.glyphMinX
            self.wordOriginGroupX = origX
            self.fullWordSpan = max(2.0, origX - farX)
        } else {
            origX = first.placement.frame.origin.x + first.placement.glyphMinX
            farX = last.placement.frame.origin.x + last.placement.glyphMaxX
            self.wordOriginGroupX = origX
            self.fullWordSpan = max(2.0, farX - origX)
        }

        var ratios: [Double] = []
        ratios.reserveCapacity(units.count)
        let spanD = Double(self.fullWordSpan)
        for (idx, u) in units.enumerated() {
            if idx == units.count - 1 {
                ratios.append(1.0)
            } else {
                let nxt = units[idx + 1]
                let boundaryDist: CGFloat
                if isRTL {
                    let curLeft = u.placement.frame.origin.x + u.placement.glyphMinX
                    let nxtRight = nxt.placement.frame.origin.x + nxt.placement.glyphMaxX
                    boundaryDist = origX - (curLeft + nxtRight) * 0.5
                } else {
                    let curRight = u.placement.frame.origin.x + u.placement.glyphMaxX
                    let nxtLeft = nxt.placement.frame.origin.x + nxt.placement.glyphMinX
                    boundaryDist = (curRight + nxtLeft) * 0.5 - origX
                }
                ratios.append(min(1.0, max(0.0, Double(boundaryDist) / spanD)))
            }
        }
        self.syllableEndRatios = ratios
    }

    private func gradientPercent(at nowMs: Double) -> Double {
        if nowMs < runStartMs { return -20.0 }
        if nowMs >= runEndMs { return 100.0 }

        if mergeSyllables || units.count == 1 {
            let pct = (nowMs - runStartMs) / max(1.0, runEndMs - runStartMs)
            return -20.0 + 120.0 * min(1.0, max(0.0, pct))
        }

        // Piece-accurate continuous progress across multi-syllable joined word
        var prevRatio = 0.0
        for (idx, u) in units.enumerated() {
            let s = Double(u.syllable.startTimeMs)
            let e = Double(u.syllable.endTimeMs)
            let endRatio = syllableEndRatios[idx]
            if nowMs < s {
                return -20.0 + 120.0 * prevRatio
            }
            if nowMs <= e {
                let local = (nowMs - s) / max(1.0, e - s)
                let ratio = prevRatio + (endRatio - prevRatio) * min(1.0, max(0.0, local))
                return -20.0 + 120.0 * ratio
            }
            prevRatio = endRatio
        }
        return 100.0
    }

    func resetToState(_ state: SpicyElementState, standardMode: Bool, effectStrength: Double) {
        for u in units {
            u.resetToState(
                state,
                standardMode: standardMode,
                effectStrength: effectStrength,
                wordOriginGroupX: wordOriginGroupX,
                fullWordSpan: fullWordSpan
            )
        }
    }

    func stepFrame(
        nowMs: Double,
        dt: Double,
        forceFinalSungTargets: Bool,
        standardMode: Bool,
        effectStrength: Double
    ) -> Bool {
        let gradPct = forceFinalSungTargets ? 100.0 : gradientPercent(at: nowMs)
        var settled = true
        for u in units {
            let rStart = mergeSyllables ? runStartMs : Double(u.syllable.startTimeMs)
            let rEnd = mergeSyllables ? runEndMs : Double(u.syllable.endTimeMs)
            let unitSettled = u.stepFrame(
                nowMs: nowMs,
                dt: dt,
                wordGradientPercent: gradPct,
                wordOriginGroupX: wordOriginGroupX,
                fullWordSpan: fullWordSpan,
                rangeStartMs: rStart,
                rangeEndMs: rEnd,
                forceFinalSungTargets: forceFinalSungTargets,
                standardMode: standardMode,
                effectStrength: effectStrength
            )
            if !unitSettled {
                settled = false
            }
        }
        return settled
    }
}

// MARK: - Vocal Group Track (Coordinates Word Runs or Whole-Line Sync Mode)

private final class SpicyVocalGroupTrack {
    private let units: [SpicySyllableUnit]
    private let wordRuns: [SpicyWordRunCoordinator]
    private let wholeLineRangeMs: (start: Double, end: Double)?
    private var lineGlowSpring = SpicySpringSimulation(
        startPosition: 0.0,
        frequency: SpicyReference.lineGlowFrequency,
        damping: SpicyReference.lineGlowDamping
    )

    init(
        units: [SpicySyllableUnit],
        isRTL: Bool,
        wholeLineRangeMs: (start: Double, end: Double)?,
        mergeSyllables: Bool
    ) {
        self.units = units
        self.wholeLineRangeMs = wholeLineRangeMs
        if wholeLineRangeMs != nil || units.isEmpty {
            self.wordRuns = []
            return
        }

        var built: [SpicyWordRunCoordinator] = []
        var bucket: [SpicySyllableUnit] = []
        var currentRunId = units[0].placement.wordRunId

        for u in units {
            if u.placement.wordRunId != currentRunId && !bucket.isEmpty {
                built.append(SpicyWordRunCoordinator(units: bucket, isRTL: isRTL, mergeSyllables: mergeSyllables))
                bucket.removeAll(keepingCapacity: true)
            }
            currentRunId = u.placement.wordRunId
            bucket.append(u)
        }
        if !bucket.isEmpty {
            built.append(SpicyWordRunCoordinator(units: bucket, isRTL: isRTL, mergeSyllables: mergeSyllables))
        }
        self.wordRuns = built
    }

    func resetToState(_ state: SpicyElementState, standardMode: Bool, effectStrength: Double) {
        lineGlowSpring.setGoal(0.0, replacePosition: true)
        if wholeLineRangeMs != nil {
            for u in units {
                u.resetToState(
                    state,
                    standardMode: true,
                    effectStrength: 0.0,
                    wordOriginGroupX: u.placement.frame.origin.x,
                    fullWordSpan: max(2.0, u.placement.frame.width)
                )
            }
        } else {
            for run in wordRuns {
                run.resetToState(state, standardMode: standardMode, effectStrength: effectStrength)
            }
        }
    }

    func stepFrame(
        nowMs: Double,
        dt: Double,
        forceFinalSungTargets: Bool,
        standardMode: Bool,
        effectStrength: Double
    ) -> Bool {
        if let whole = wholeLineRangeMs {
            let lit = forceFinalSungTargets || nowMs >= whole.start
            let grad = lit ? 100.0 : -20.0

            let targetGlow: Double
            if standardMode || effectStrength <= 0.001 || forceFinalSungTargets || nowMs > whole.end || nowMs < whole.start {
                targetGlow = 0.0
            } else {
                let p = min(1.0, max(0.0, (nowMs - whole.start) / max(1.0, whole.end - whole.start)))
                targetGlow = SpicyReference.lineGlowSpline.at(p)
            }
            lineGlowSpring.setGoal(targetGlow)
            let curGlow = (standardMode || effectStrength <= 0.001) ? 0.0 : max(0.0, lineGlowSpring.step(dt))
            let gAlpha: Float = curGlow > 0.015 ? Float(min(0.85, curGlow * 0.34 * min(1.8, effectStrength))) : 0
            let cssPx = (units.first?.fontSizePt ?? 30.0) / SpicyReference.referenceDesktopLyricPx
            let gRadius = CGFloat((4.0 + 4.0 * curGlow) * cssPx * 1.5)

            for u in units {
                u.applyWholeLineState(gradientPercent: grad, glowRadius: gRadius, glowAlpha: gAlpha)
            }
            return curGlow < 0.015
        }

        var allSettled = true
        for run in wordRuns {
            let s = run.stepFrame(
                nowMs: nowMs,
                dt: dt,
                forceFinalSungTargets: forceFinalSungTargets,
                standardMode: standardMode,
                effectStrength: effectStrength
            )
            if !s { allSettled = false }
        }
        return allSettled
    }
}

// MARK: - Line View (3-State Lifecycle: NotSung 0.51 -> Active 1.0 -> Sung 0.497 + checkNextLine Settle)

private final class SpicyLineView: UIView {
    let lineIndex: Int
    let line: SGSpicyLyricLine
    let alignRight: Bool

    private var baseLayerPosition: CGPoint = .zero
    private var tracks: [SpicyVocalGroupTrack] = []
    private var staticAuxLabels: [UILabel] = []

    private(set) var elementState: SpicyElementState = .notSung
    private(set) var needsSungSettle: Bool = false

    private var opacityFrom: CGFloat = SpicyReference.lineOpacityNotSung
    private var opacityTo: CGFloat = SpicyReference.lineOpacityNotSung
    private var opacityElapsed: Double = SpicyReference.lineTransitionSec
    private var currentOpacity: CGFloat = SpicyReference.lineOpacityNotSung
    private var isUserBrowsing: Bool = false
    private var appliedVerticalShift: CGFloat = 0
    private var appliedBlurRadius: CGFloat = 0
    private var hasGaussianFilter = false
    private let leadPlacements: [SpicySyllablePlacement]
    private let leadTopOffset: CGFloat
    private var meaningUnderlineLayer: CAShapeLayer?
    private(set) var meaningHitRects: [CGRect] = []
    private(set) var hasMeaningUnderline: Bool = false

    private static func normalizeForMatch(_ text: String) -> String {
        let lower = text.lowercased()
        let allowed = CharacterSet.alphanumerics
        var out = ""
        out.reserveCapacity(lower.count)
        var lastWasSpace = true
        for scalar in lower.unicodeScalars {
            if allowed.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace && (scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "-" || scalar == "—") {
                out.append(" ")
                lastWasSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    func setMeaningFragments(_ fragments: [String], hasMeaning: Bool) {
        guard hasMeaning, !leadPlacements.isEmpty else {
            meaningUnderlineLayer?.removeFromSuperlayer()
            meaningUnderlineLayer = nil
            meaningHitRects.removeAll()
            hasMeaningUnderline = false
            return
        }

        let syllables = line.lead.syllables
        let usableCount = min(syllables.count, leadPlacements.count)
        var matchedIndices = Set<Int>()

        if !fragments.isEmpty && usableCount > 0 {
            var joined = ""
            var tokenRanges: [(index: Int, range: Range<String.Index>)] = []
            for i in 0..<usableCount {
                let norm = Self.normalizeForMatch(syllables[i].text)
                guard !norm.isEmpty else { continue }
                if !joined.isEmpty && !syllables[i].isPartOfWord && !syllables[i].joinedToPrevious {
                    joined.append(" ")
                }
                let start = joined.endIndex
                joined.append(norm)
                let end = joined.endIndex
                tokenRanges.append((index: i, range: start..<end))
            }

            let compactJoined = joined.replacingOccurrences(of: " ", with: "")
            for rawFrag in fragments {
                let normFrag = Self.normalizeForMatch(rawFrag)
                guard !normFrag.isEmpty else { continue }
                var found = false
                if let matchRange = joined.range(of: normFrag) {
                    for entry in tokenRanges where entry.range.overlaps(matchRange) {
                        matchedIndices.insert(entry.index)
                        found = true
                    }
                }
                if !found {
                    // Fallback: match ignoring spaces (handles word-join differences across providers)
                    let compactFrag = normFrag.replacingOccurrences(of: " ", with: "")
                    if compactFrag.count >= 4, let cRange = compactJoined.range(of: compactFrag) {
                        let startOffset = compactJoined.distance(from: compactJoined.startIndex, to: cRange.lowerBound)
                        let endOffset = compactJoined.distance(from: compactJoined.startIndex, to: cRange.upperBound)
                        var cursor = 0
                        for i in 0..<usableCount {
                            let len = Self.normalizeForMatch(syllables[i].text).replacingOccurrences(of: " ", with: "").count
                            if len == 0 { continue }
                            if cursor < endOffset && cursor + len > startOffset {
                                matchedIndices.insert(i)
                            }
                            cursor += len
                        }
                    }
                }
            }
        }

        let targetIndices: [Int]
        if matchedIndices.isEmpty {
            targetIndices = Array(0..<usableCount)
        } else {
            targetIndices = matchedIndices.sorted()
        }

        // Group contiguous matched placements by visual row so each phrase draws a clean dotted underline.
        struct RowSeg {
            var midY: CGFloat
            var minX: CGFloat
            var maxX: CGFloat
            var minY: CGFloat
            var maxY: CGFloat
        }
        var segments: [RowSeg] = []
        for idx in targetIndices where idx < leadPlacements.count {
            let p = leadPlacements[idx]
            let left = p.frame.minX + p.glyphMinX
            let right = p.frame.minX + p.glyphMaxX
            guard right > left + 0.5 else { continue }
            let top = leadTopOffset + p.frame.minY
            let bottom = leadTopOffset + p.frame.maxY
            let midY = (top + bottom) * 0.5
            let rowTol = max(8.0, p.frame.height * 0.45)

            if let last = segments.last, abs(last.midY - midY) < rowTol, left <= last.maxX + 26.0 {
                var merged = last
                merged.minX = min(last.minX, left)
                merged.maxX = max(last.maxX, right)
                merged.minY = min(last.minY, top)
                merged.maxY = max(last.maxY, bottom)
                segments[segments.count - 1] = merged
            } else {
                segments.append(RowSeg(midY: midY, minX: left, maxX: right, minY: top, maxY: bottom))
            }
        }

        guard !segments.isEmpty else {
            meaningUnderlineLayer?.removeFromSuperlayer()
            meaningUnderlineLayer = nil
            meaningHitRects.removeAll()
            hasMeaningUnderline = false
            return
        }

        let path = UIBezierPath()
        var hits: [CGRect] = []
        hits.reserveCapacity(segments.count)
        for seg in segments {
            let y = seg.maxY - 1.5
            path.move(to: CGPoint(x: seg.minX, y: y))
            path.addLine(to: CGPoint(x: seg.maxX, y: y))
            hits.append(CGRect(
                x: seg.minX - 4.0,
                y: seg.minY - 4.0,
                width: (seg.maxX - seg.minX) + 8.0,
                height: (seg.maxY - seg.minY) + 10.0
            ))
        }

        let shape: CAShapeLayer
        if let existing = meaningUnderlineLayer {
            shape = existing
        } else {
            let created = CAShapeLayer()
            created.fillColor = nil
            created.strokeColor = UIColor(white: 1.0, alpha: 0.24).cgColor
            created.lineWidth = 2.6
            created.lineCap = .round
            created.lineDashPattern = [0.05, 11.5]
            layer.addSublayer(created)
            meaningUnderlineLayer = created
            shape = created
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = path.cgPath
        CATransaction.commit()
        meaningHitRects = hits
        hasMeaningUnderline = true
    }

    private static let caFilterClass: AnyClass? = NSClassFromString("CAFilter")
    private static let filterWithTypeSel = Selector(("filterWithType:"))

    func applyDepthBlur(radius: CGFloat, animated: Bool) {
        // Quantize blur to 0.5pt discrete levels capped at 4.0pt to avoid continuous GPU filter churn.
        let quantized: CGFloat = radius <= 0.35 ? 0.0 : min(4.0, (radius * 2.0).rounded() / 2.0)
        guard abs(quantized - appliedBlurRadius) > 0.01 || (quantized == 0.0 && hasGaussianFilter) else { return }
        let prev = appliedBlurRadius
        appliedBlurRadius = quantized

        guard let filterCls = Self.caFilterClass as? NSObject.Type,
              filterCls.responds(to: Self.filterWithTypeSel) else {
            return
        }

        if quantized <= 0.0 {
            if hasGaussianFilter {
                layer.removeAnimation(forKey: "depthBlur")
                layer.filters = nil
                hasGaussianFilter = false
            }
            // Keep active/crisp line unrasterized so word-by-word sweep stays sharp without texture thrash.
            if layer.shouldRasterize {
                layer.shouldRasterize = false
            }
            return
        }

        if !hasGaussianFilter {
            guard let filter = filterCls.perform(Self.filterWithTypeSel, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else {
                return
            }
            filter.setValue("gaussianBlur", forKey: "name")
            filter.setValue(NSNumber(value: false), forKey: "inputNormalizeEdges")
            filter.setValue(NSNumber(value: Double(animated ? prev : quantized)), forKey: "inputRadius")
            layer.filters = [filter]
            hasGaussianFilter = true
        }

        if animated && !isUserBrowsing {
            let anim = CABasicAnimation(keyPath: "filters.gaussianBlur.inputRadius")
            anim.fromValue = prev
            anim.toValue = quantized
            anim.duration = 0.20
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(anim, forKey: "depthBlur")
        } else {
            layer.removeAnimation(forKey: "depthBlur")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(NSNumber(value: Double(quantized)), forKeyPath: "filters.gaussianBlur.inputRadius")
        CATransaction.commit()

        // Cache static blurred inactive lines in a rasterized backing store to cut GPU overheating.
        let targetScale = window?.screen.scale ?? UIScreen.main.scale
        if layer.rasterizationScale != targetScale {
            layer.rasterizationScale = targetScale
        }
        if !layer.shouldRasterize {
            layer.shouldRasterize = true
        }
    }

    init(
        lineIndex: Int,
        line: SGSpicyLyricLine,
        layout: SpicyLineLayout,
        config: SpicyChoreographyConfig,
        isStaticDocument: Bool,
        initialStandardMode: Bool
    ) {
        self.lineIndex = lineIndex
        self.line = line
        self.alignRight = layout.alignRight
        self.leadPlacements = layout.leadLayout.syllablePlacements
        self.leadTopOffset = layout.leadTop
        let targetFrame = CGRect(x: layout.slotX, y: layout.top, width: layout.slotWidth, height: layout.height)
        super.init(frame: targetFrame)

        let anchorX: CGFloat = layout.centerAlign ? 0.5 : (layout.alignRight ? 1.0 : 0.0)
        layer.anchorPoint = CGPoint(x: anchorX, y: 0.5)
        self.frame = targetFrame
        self.baseLayerPosition = layer.position

        let sweepEnabled: Bool
        let mergeWords: Bool
        if config.syncPriority == .line {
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
            isBackground: line.isBackgroundLine,
            alignRight: layout.alignRight,
            centerAlign: layout.centerAlign,
            sweepEnabled: sweepEnabled,
            mergeWords: mergeWords,
            isStaticDocument: isStaticDocument
        )

        // 2. Attached x-bg vocal tracks
        for (bIdx, bgEntry) in layout.bgLayouts.enumerated() where bIdx < line.backgrounds.count {
            mountVocalGroup(
                group: line.backgrounds[bIdx],
                groupLayout: bgEntry.layout,
                topOffset: bgEntry.top,
                leadFont: layout.bgLeadFont,
                romanFont: layout.bgRomanFont,
                isBackground: true,
                alignRight: layout.alignRight,
                centerAlign: layout.centerAlign,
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
            lbl.textColor = UIColor(white: 1.0, alpha: isStaticDocument ? 0.72 : 0.62)
            lbl.textAlignment = layout.centerAlign ? .center : (layout.alignRight ? .right : .left)
            lbl.text = trans
            addSubview(lbl)
            staticAuxLabels.append(lbl)
        }

        if isStaticDocument {
            for track in tracks {
                track.resetToState(.sung, standardMode: true, effectStrength: 0)
            }
            alpha = 0.92
            currentOpacity = 0.92
            opacityFrom = 0.92
            opacityTo = 0.92
        } else {
            for track in tracks {
                track.resetToState(.notSung, standardMode: initialStandardMode, effectStrength: config.effectStrength)
            }
            alpha = SpicyReference.lineOpacityNotSung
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
        centerAlign: Bool,
        sweepEnabled: Bool,
        mergeWords: Bool,
        isStaticDocument: Bool
    ) {
        let dimAlpha: CGFloat = isBackground
            ? SpicyReference.backgroundAlphaDim
            : (sweepEnabled ? SpicyReference.gradientAlphaDim : SpicyReference.lineModeAlphaDim)
        let brightAlpha: CGFloat = isBackground
            ? SpicyReference.backgroundAlphaBright
            : SpicyReference.gradientAlphaBright

        var units: [SpicySyllableUnit] = []
        units.reserveCapacity(group.syllables.count)
        for (i, syl) in group.syllables.enumerated() where i < groupLayout.syllablePlacements.count {
            let rawP = groupLayout.syllablePlacements[i]
            let p = SpicySyllablePlacement(
                frame: rawP.frame.offsetBy(dx: 0, dy: topOffset),
                glyphMinX: rawP.glyphMinX,
                glyphMaxX: rawP.glyphMaxX,
                wordRunId: rawP.wordRunId,
                scaleAnchorX: rawP.scaleAnchorX,
                letterPlacements: rawP.letterPlacements
            )
            units.append(SpicySyllableUnit(
                syllable: syl,
                placement: p,
                font: leadFont,
                dimAlpha: dimAlpha,
                brightAlpha: brightAlpha,
                isBackground: isBackground,
                isRTL: groupLayout.isRTL,
                parentView: self
            ))
        }
        if !units.isEmpty {
            let wholeRange: (Double, Double)? = (!isStaticDocument && sweepEnabled)
                ? nil
                : (Double(group.startTimeMs), Double(max(group.startTimeMs + 300, group.endTimeMs)))
            tracks.append(SpicyVocalGroupTrack(
                units: units,
                isRTL: groupLayout.isRTL,
                wholeLineRangeMs: wholeRange,
                mergeSyllables: mergeWords
            ))
        }

        if let rFont = romanFont {
            if !group.romanizedSyllables.isEmpty && groupLayout.romanPlacements.count == group.romanizedSyllables.count {
                var rUnits: [SpicySyllableUnit] = []
                for (i, rs) in group.romanizedSyllables.enumerated() {
                    let rawRP = groupLayout.romanPlacements[i]
                    let rp = SpicySyllablePlacement(
                        frame: rawRP.frame.offsetBy(dx: 0, dy: topOffset),
                        glyphMinX: rawRP.glyphMinX,
                        glyphMaxX: rawRP.glyphMaxX,
                        wordRunId: rawRP.wordRunId,
                        scaleAnchorX: rawRP.scaleAnchorX,
                        letterPlacements: []
                    )
                    rUnits.append(SpicySyllableUnit(
                        syllable: rs,
                        placement: rp,
                        font: rFont,
                        dimAlpha: SpicyReference.backgroundAlphaDim,
                        brightAlpha: SpicyReference.backgroundAlphaBright,
                        isBackground: true,
                        isRTL: false,
                        parentView: self
                    ))
                }
                if !rUnits.isEmpty {
                    let wholeRange: (Double, Double)? = (!isStaticDocument && sweepEnabled)
                        ? nil
                        : (Double(group.startTimeMs), Double(max(group.startTimeMs + 300, group.endTimeMs)))
                    tracks.append(SpicyVocalGroupTrack(
                        units: rUnits,
                        isRTL: false,
                        wholeLineRangeMs: wholeRange,
                        mergeSyllables: mergeWords
                    ))
                }
            } else if let plainRect = groupLayout.romanPlainFrame, let rPlain = group.romanizedPlain {
                let lbl = UILabel(frame: plainRect.offsetBy(dx: 0, dy: topOffset))
                lbl.numberOfLines = 0
                lbl.font = rFont
                lbl.textColor = UIColor(white: 1.0, alpha: isStaticDocument ? 0.72 : 0.62)
                lbl.textAlignment = centerAlign ? .center : (alignRight ? .right : .left)
                lbl.text = rPlain
                addSubview(lbl)
                staticAuxLabels.append(lbl)
            }
        }
    }

    private func targetOpacity(for state: SpicyElementState, browsing: Bool) -> CGFloat {
        if browsing && state != .active {
            return 0.85
        }
        switch state {
        case .active:  return SpicyReference.lineOpacityActive
        case .notSung: return SpicyReference.lineOpacityNotSung
        case .sung:    return SpicyReference.lineOpacitySung
        }
    }

    func transitionToState(
        _ newState: SpicyElementState,
        userBrowsing: Bool,
        animated: Bool,
        standardMode: Bool,
        effectStrength: Double
    ) {
        let stateChanged = (newState != elementState)
        let browsingChanged = (userBrowsing != isUserBrowsing)
        guard stateChanged || browsingChanged || !animated else { return }

        let prevState = elementState
        elementState = newState
        isUserBrowsing = userBrowsing

        if stateChanged {
            switch newState {
            case .notSung:
                needsSungSettle = false
                for track in tracks {
                    track.resetToState(.notSung, standardMode: standardMode, effectStrength: effectStrength)
                }
            case .active:
                needsSungSettle = false
                if prevState == .sung {
                    // Backward seek into active line: reset to NotSung baseline before stepping to nowMs
                    for track in tracks {
                        track.resetToState(.notSung, standardMode: standardMode, effectStrength: effectStrength)
                    }
                }
            case .sung:
                if animated && !standardMode && effectStrength > 0.001 && prevState == .active {
                    // LyricsAnimator checkNextLine pass: keep stepping springs until settled at 1.0 / 0.0 / 0.0!
                    needsSungSettle = true
                } else {
                    needsSungSettle = false
                    for track in tracks {
                        track.resetToState(.sung, standardMode: standardMode, effectStrength: effectStrength)
                    }
                }
            }
        }

        let goalAlpha = targetOpacity(for: newState, browsing: userBrowsing)
        if !animated {
            opacityFrom = goalAlpha
            opacityTo = goalAlpha
            opacityElapsed = SpicyReference.lineTransitionSec
            currentOpacity = goalAlpha
            alpha = goalAlpha
        } else if abs(goalAlpha - opacityTo) > 0.002 {
            opacityFrom = currentOpacity
            opacityTo = goalAlpha
            opacityElapsed = 0.0
        }
    }

    func stepLineOpacity(dt: Double) {
        guard opacityElapsed < SpicyReference.lineTransitionSec else { return }
        opacityElapsed = min(SpicyReference.lineTransitionSec, opacityElapsed + dt)
        let u = opacityElapsed / SpicyReference.lineTransitionSec
        let eased = CGFloat(SpicyReference.lineOpacityEasing.transform(u))
        let nextAlpha = opacityFrom + (opacityTo - opacityFrom) * eased
        currentOpacity = nextAlpha
        if abs(alpha - nextAlpha) > 0.003 {
            alpha = nextAlpha
        }
    }

    func stepAnimation(
        nowMs: Double,
        dt: Double,
        standardMode: Bool,
        effectStrength: Double
    ) {
        stepLineOpacity(dt: dt)

        if elementState == .active {
            for track in tracks {
                _ = track.stepFrame(
                    nowMs: nowMs,
                    dt: dt,
                    forceFinalSungTargets: false,
                    standardMode: standardMode,
                    effectStrength: effectStrength
                )
            }
        } else if elementState == .sung && needsSungSettle {
            var allDone = true
            for track in tracks {
                let done = track.stepFrame(
                    nowMs: nowMs,
                    dt: dt,
                    forceFinalSungTargets: true,
                    standardMode: standardMode,
                    effectStrength: effectStrength
                )
                if !done { allDone = false }
            }
            if allDone {
                needsSungSettle = false
            }
        }
    }

    func applyDynamicVerticalShift(_ shiftY: CGFloat) {
        guard abs(shiftY - appliedVerticalShift) > 0.04 else { return }
        appliedVerticalShift = shiftY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.position = CGPoint(x: baseLayerPosition.x, y: baseLayerPosition.y + shiftY)
        CATransaction.commit()
    }
}

// MARK: - 1:1 Port of 3-Dot Interlude Indicator (DotSprings + PRE_HIDDEN_DOT_LINE_MS 400ms Collapse)

private final class SpicyBreakDotsView: UIView {
    private struct DotSpringQuad {
        var scale: SpicySpringSimulation
        var yOffset: SpicySpringSimulation
        var glow: SpicySpringSimulation
        var opacity: SpicySpringSimulation
    }

    private let dotLayers: [CALayer]
    private let groupLayer = CALayer()
    private let fontSizePt: Double
    private let dotSide: CGFloat
    private let dotGap: CGFloat
    private var dotSprings: [DotSpringQuad] = []
    private var activeSlotStartMs: Int = -1

    var alignRight = false {
        didSet { if oldValue != alignRight { setNeedsLayout() } }
    }

    init(fontSize: CGFloat) {
        self.fontSizePt = Double(fontSize)
        let side = max(8.0, round(fontSize * 0.36))
        let gap = max(6.0, round(fontSize * 0.26))
        self.dotSide = side
        self.dotGap = gap

        var layers: [CALayer] = []
        var quads: [DotSpringQuad] = []
        let dotShadowPath = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: side, height: side)).cgPath
        for i in 0..<3 {
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            dot.position = CGPoint(x: side * 0.5 + CGFloat(i) * (side + gap), y: side * 0.5)
            dot.cornerRadius = side * 0.5
            dot.backgroundColor = UIColor.white.cgColor
            dot.opacity = 0.35
            dot.shadowColor = UIColor.white.cgColor
            dot.shadowOffset = .zero
            dot.shadowOpacity = 0
            dot.shadowRadius = 4
            dot.shadowPath = dotShadowPath
            groupLayer.addSublayer(dot)
            layers.append(dot)

            quads.append(DotSpringQuad(
                scale: SpicySpringSimulation(
                    startPosition: SpicyReference.dotScaleSpline.at(0.0),
                    frequency: SpicyReference.dotScaleFrequency,
                    damping: SpicyReference.dotScaleDamping
                ),
                yOffset: SpicySpringSimulation(
                    startPosition: SpicyReference.dotYOffsetSpline.at(0.0),
                    frequency: SpicyReference.dotYOffsetFrequency,
                    damping: SpicyReference.dotYOffsetDamping
                ),
                glow: SpicySpringSimulation(
                    startPosition: 0.0,
                    frequency: SpicyReference.dotGlowFrequency,
                    damping: SpicyReference.dotGlowDamping
                ),
                opacity: SpicySpringSimulation(
                    startPosition: SpicyReference.dotOpacitySpline.at(0.0),
                    frequency: SpicyReference.dotOpacityFrequency,
                    damping: SpicyReference.dotOpacityDamping
                )
            ))
        }
        self.dotLayers = layers
        self.dotSprings = quads
        super.init(frame: CGRect(x: 0, y: 0, width: 120, height: ceil(fontSize * 1.2)))
        isUserInteractionEnabled = false

        groupLayer.bounds = CGRect(x: 0, y: 0, width: side * 3 + gap * 2, height: side)
        groupLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.addSublayer(groupLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func resetDotSprings() {
        for i in 0..<3 {
            dotSprings[i].scale.setGoal(SpicyReference.dotScaleSpline.at(0.0), replacePosition: true)
            dotSprings[i].yOffset.setGoal(SpicyReference.dotYOffsetSpline.at(0.0), replacePosition: true)
            dotSprings[i].glow.setGoal(0.0, replacePosition: true)
            dotSprings[i].opacity.setGoal(SpicyReference.dotOpacitySpline.at(0.0), replacePosition: true)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let gw = groupLayer.bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        groupLayer.position = CGPoint(
            x: alignRight ? (bounds.width - gw * 0.5) : (gw * 0.5),
            y: max(dotSide * 0.5, bounds.height * 0.48)
        )
        CATransaction.commit()
    }

    static func computeGroupScale(nowMs: Double, startMs: Int, endMs: Int) -> Double {
        let elapsed = max(0.0, nowMs - Double(startMs))
        let remain = max(0.0, Double(endMs) - nowMs)

        let enterScale: Double
        if startMs == 0 && elapsed < SpicyReference.dotGroupExpansionMs {
            enterScale = 1.0
        } else if elapsed < SpicyReference.dotGroupExpansionMs {
            enterScale = SpicyReference.dotExpandEasing.transform(elapsed / SpicyReference.dotGroupExpansionMs)
        } else {
            enterScale = 1.0
        }

        if remain <= SpicyReference.preHiddenDotLineMs {
            let collapseProgress = min(1.0, max(0.0, (SpicyReference.preHiddenDotLineMs - remain) / SpicyReference.dotGroupCollapseMs))
            let collapseScale = max(0.0, 1.0 - SpicyReference.dotGroupCollapseEasing(collapseProgress))
            return enterScale * collapseScale
        }
        return enterScale
    }

    func update(
        nowMs: Double,
        dt: Double,
        startMs: Int,
        endMs: Int,
        collapsedRowHeight: CGFloat,
        standardMode: Bool,
        effectStrength: Double
    ) {
        if startMs != activeSlotStartMs {
            activeSlotStartMs = startMs
            resetDotSprings()
        }

        let groupScaleRaw = Self.computeGroupScale(nowMs: nowMs, startMs: startMs, endMs: endMs)
        let groupOpacity = Float(min(1.0, max(0.0, groupScaleRaw)))
        let groupScale = CGFloat(max(0.001, groupScaleRaw))

        // LyricsTimelineBuilder.kt: INTERLUDE_TIME_PADDING_MS = -550ms across 3 dots
        let rawSpan = Double(max(1, endMs - startMs))
        let activeSpan = max(400.0, rawSpan - SpicyReference.interludeTimePaddingMs)
        let perDotMs = activeSpan / 3.0
        let elapsed = max(0.0, nowMs - Double(startMs))
        let cssPx = fontSizePt / SpicyReference.referenceDesktopLyricPx
        let allowMotionAndGlow = !standardMode && effectStrength > 0.001

        let gw = groupLayer.bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        groupLayer.position = CGPoint(
            x: alignRight ? (bounds.width - gw * 0.5) : (gw * 0.5),
            y: max(dotSide * 0.35, collapsedRowHeight * 0.46)
        )
        groupLayer.opacity = groupOpacity
        groupLayer.setAffineTransform(CGAffineTransform(scaleX: groupScale, y: groupScale))

        for i in 0..<3 {
            let dStart = Double(i) * perDotMs
            let dEnd = Double(i + 1) * perDotMs
            let segT: Double
            if elapsed <= dStart {
                segT = 0.0
            } else if elapsed >= dEnd {
                segT = 1.0
            } else {
                segT = (elapsed - dStart) / max(1.0, perDotMs)
            }

            let dot = dotLayers[i]
            if !allowMotionAndGlow {
                // Lightweight Standard / Low Power 3-dot fill: clean progressive illumination without bounce or glow
                let smooth = segT * segT * (3.0 - 2.0 * segT)
                dot.opacity = Float(0.35 + 0.65 * smooth)
                dot.position = CGPoint(x: dotSide * 0.5 + CGFloat(i) * (dotSide + dotGap), y: dotSide * 0.5)
                dot.setAffineTransform(.identity)
                dot.shadowOpacity = 0
                continue
            }

            dotSprings[i].scale.setGoal(SpicyReference.dotScaleSpline.at(segT))
            dotSprings[i].yOffset.setGoal(SpicyReference.dotYOffsetSpline.at(segT))
            dotSprings[i].glow.setGoal(SpicyReference.dotGlowSpline.at(segT))
            dotSprings[i].opacity.setGoal(SpicyReference.dotOpacitySpline.at(segT))

            let curScale = CGFloat(max(0.1, dotSprings[i].scale.step(dt)))
            let curY = CGFloat(dotSprings[i].yOffset.step(dt) * fontSizePt * min(1.5, max(0.8, effectStrength)))
            let curGlow = max(0.0, dotSprings[i].glow.step(dt))
            let curOpacity = Float(min(1.0, max(0.1, dotSprings[i].opacity.step(dt))))

            dot.opacity = curOpacity
            dot.position = CGPoint(
                x: dotSide * 0.5 + CGFloat(i) * (dotSide + dotGap),
                y: dotSide * 0.5 + curY
            )
            dot.setAffineTransform(CGAffineTransform(scaleX: curScale, y: curScale))

            // LyricsRenderer.kt lines 265-268: haloRadius = (4 + 6 * dotGlow) * cssPx, alpha = dotGlow * 0.9
            if curGlow > 0.015 {
                let gMul = min(1.6, effectStrength)
                dot.shadowOpacity = Float(min(0.92, curGlow * 0.72 * gMul))
                dot.shadowRadius = CGFloat((4.0 + 6.0 * curGlow) * cssPx * 1.55)
            } else {
                dot.shadowOpacity = 0
            }
        }
        CATransaction.commit()
    }
}

// MARK: - Unified Shimmer Glow Indicator ("Loading lyrics..." & "Translating...")

private final class SpicyLoadingIndicatorView: UIView {
    private let baseLabel = UILabel()
    private let highlightLabel = UILabel()
    private let shimmerMask = CAGradientLayer()
    private let showsPill: Bool
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private var animating = false

    init(text: String = "Loading Lyrics...", showsPill: Bool = false) {
        self.showsPill = showsPill
        self.horizontalPadding = showsPill ? 12.0 : 0.0
        self.verticalPadding = showsPill ? 6.0 : 0.0
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        overrideUserInterfaceStyle = .dark
        backgroundColor = showsPill ? UIColor(white: 1.0, alpha: 0.12) : .clear
        clipsToBounds = false
        layer.masksToBounds = false
        layer.shouldRasterize = false
        if showsPill {
            layer.cornerCurve = .continuous
        }

        let font = UIFont.systemFont(ofSize: showsPill ? 13.0 : 13.5, weight: .medium)

        baseLabel.text = text
        baseLabel.font = font
        baseLabel.textColor = UIColor(white: 1.0, alpha: 0.42)
        baseLabel.isUserInteractionEnabled = false
        baseLabel.clipsToBounds = false
        baseLabel.layer.masksToBounds = false
        baseLabel.layer.shouldRasterize = false
        addSubview(baseLabel)

        highlightLabel.text = text
        highlightLabel.font = font
        highlightLabel.textColor = UIColor.white
        highlightLabel.isUserInteractionEnabled = false
        highlightLabel.clipsToBounds = false
        highlightLabel.layer.masksToBounds = false
        highlightLabel.layer.shouldRasterize = false
        // Clip the animated gradient strictly to the text glyphs via layer.mask with no unmasked
        // shadow/glow box so CoreAnimation never draws a hard rectangular outline around the shimmer.
        highlightLabel.layer.shadowOpacity = 0
        highlightLabel.layer.shadowRadius = 0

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
        shimmerMask.shouldRasterize = false
        highlightLabel.layer.mask = shimmerMask
        addSubview(highlightLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func updateText(_ newText: String) {
        guard baseLabel.text != newText else { return }
        // Update text & mask geometry without stopping or resetting the continuous shimmer sweep animation.
        UIView.performWithoutAnimation {
            baseLabel.text = newText
            highlightLabel.text = newText
            setNeedsLayout()
            layoutIfNeeded()
        }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let textFit = baseLabel.sizeThatFits(size)
        return CGSize(
            width: ceil(textFit.width) + horizontalPadding * 2.0 + 4.0,
            height: max(ceil(textFit.height) + verticalPadding * 2.0, showsPill ? 30.0 : 20.0)
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if showsPill {
            layer.cornerRadius = bounds.height * 0.5
        }
        let availW = max(0, bounds.width - horizontalPadding * 2.0)
        let textFit = baseLabel.sizeThatFits(CGSize(width: availW, height: bounds.height))
        let textW = ceil(textFit.width)
        let textH = ceil(textFit.height)
        let textX = horizontalPadding
        let textY = round((bounds.height - textH) * 0.5)
        let textFrame = CGRect(x: textX, y: textY, width: textW, height: textH)
        baseLabel.frame = textFrame
        highlightLabel.frame = textFrame

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerMask.frame = highlightLabel.bounds
        CATransaction.commit()
    }

    func startAnimating() {
        if animating { return }
        animating = true
        if UIAccessibility.isReduceMotionEnabled {
            highlightLabel.isHidden = true
            baseLabel.textColor = UIColor(white: 1.0, alpha: 0.68)
            return
        }
        baseLabel.textColor = UIColor(white: 1.0, alpha: 0.42)
        highlightLabel.isHidden = false

        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = [-0.45, -0.30, -0.15, 0.0, 0.15]
        sweep.toValue = [1.0, 1.15, 1.30, 1.45, 1.60]
        sweep.duration = 1.60
        sweep.autoreverses = false
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.isRemovedOnCompletion = false
        shimmerMask.add(sweep, forKey: "appleShimmerSweep")
    }

    func stopAnimating() {
        guard animating else { return }
        animating = false
        shimmerMask.removeAnimation(forKey: "appleShimmerSweep")
    }
}

// MARK: - Weak CADisplayLink Proxy (prevents retain cycle on dismissed views)

private final class SpicyDisplayLinkProxy: NSObject {
    weak var target: SGRSpicyLyricsView?

    init(target: SGRSpicyLyricsView) {
        self.target = target
        super.init()
    }

    @objc func onTick(_ link: CADisplayLink) {
        guard let target else {
            link.invalidate()
            return
        }
        target.tick(link)
    }
}

// MARK: - Main View: SGRSpicyLyricsView

@objc(SGRSpicyLyricsView)
public final class SGRSpicyLyricsView: UIView, UIScrollViewDelegate {
    @objc public weak var hostDelegate: SGRSpicyLyricsHostDelegate?

    private let maskContainerView = UIView()
    private let edgeFadeMask = CAGradientLayer()
    private let scrollView = UIScrollView()
    private let attributionLabel = UITextView()
    private let loadingIndicator = SpicyLoadingIndicatorView(text: "Loading Lyrics...")
    private let translatingIndicator = SpicyLoadingIndicatorView(text: "Translating...", showsPill: true)
    private let emptyStateStack = UIStackView()
    private let emptyStateLabel = UILabel()
    private let searchAllButton = UIButton(type: .system)
    private let statusToastLabel = UILabel()
    private var toastHideWorkItem: DispatchWorkItem?
    private var extrasGlassView: UIVisualEffectView?
    private var extrasButton: UIButton?
    private var breakDotsView: SpicyBreakDotsView?

    private static let autoResumeDelay: TimeInterval = 2.5

    private var displayLink: CADisplayLink?
    private var displayLinkDelayWorkItem: DispatchWorkItem?
    private var pausedSettleUntil: CFTimeInterval = 0
    private var wasPausedLastTick = false
    private var currentTrackID: String?
    private var currentDocument: SGSpicyLyricDocument?
    private var renderedDocument: SGSpicyLyricDocument?
    private var simulatedDocument: SGSpicyLyricDocument?
    private var simulatedSourceDocID: ObjectIdentifier?
    private var simulatedForTrackID: String?
    private var simulatedConfigKey: String?
    private var romanizedDoc: SGSpicyLyricDocument?
    private var romanizedSourceDocID: ObjectIdentifier?
    private var geminiTranslations: [Int: String] = [:]
    private var geminiTranslationsKey: String?
    private var userRequestedGeminiForTrackKey: String?
    private var translationTask: Task<Void, Never>?
    private var fetchDebounceWorkItem: DispatchWorkItem?
    private var annotatedLineIndices: Set<Int> = []
    private var meaningsLoadedKey: String?
    private var fetchGeneration: UInt64 = 0
    private var activeFetchTrackID: String?
    private var docLayout: SpicyDocumentLayout?
    private var activeConfig = SpicyChoreographyConfig(
        rendererMode: .spicy,
        syncPriority: .syllable,
        scrollPreset: .slowGraceful,
        effectStrength: 1.0,
        showInstrumentalDots: true,
        simulateWords: false,
        simulateSyllables: false,
        fontSizeScale: 1.0,
        fontWeightIndex: 3,
        lineSpacingScale: 1.0,
        blurIntensity: 0.50,
        textAlignment: 0,
        showRomanization: false,
        translationSource: 0,
        targetLanguageCode: "en"
    )
    private var layoutGeneration = 0
    private var lastBuiltSize: CGSize = .zero
    private var lastKnownThrottled = false
    private var lastDisplayLinkWasPaused = false
    private var lastDisplayLinkHighRate = false
    private var lastRenderedNowMs: Double = -1.0
    private var lastKnownReduceMotion = UIAccessibility.isReduceMotionEnabled

    // Strictly virtualized visible line views (~5–7 mounted in viewport)
    private var mountedLines: [Int: SpicyLineView] = [:]
    private var activeIndices: [Int] = []
    private var lastStartedLineIndex: Int = -1
    private var focusLineIndex: Int = -1
    private var activeBreakIndex: Int = -1
    private var activeBreakPreHidden: Bool = false
    private var lastEvaluatedBreakIndex: Int = -1
    private var lastEvaluatedPreHidden: Bool = false
    private var activeBreakBeforeLine: Int = Int.max
    private var activeBreakPushHeight: CGFloat = 0
    private var isShowingLyrics = false
    private var isShowingLoading = false
    private var isShowingTranslating = false
    private var isShowingEmpty = false

    // Smoothed playback clock, ScrollManager (spring + cubic-bezier glide) & RippleScroll per-row stagger
    private var predictedClockMs: Double = 0
    private var lastReportedRawMs: Int = -1
    private var lastClockTimestamp: CFTimeInterval = 0

    private var targetScrollOffsetY: CGFloat = 0
    private var currentAutoScrollY: CGFloat = 0
    private var scrollSpring = SpicySpringSimulation(startPosition: 0.0, frequency: 1.0, damping: 1.0)
    private var glideFromY: CGFloat = 0
    private var glideToY: CGFloat = 0
    private var glideElapsed: Double = 0
    private var glideDuration: Double = 0
    private var rippleScroll = SpicyRippleScroll()

    private var isAutoScrollAnimating = false
    private var isUserScrolling = false
    private var manualScrollIdleDeadline: CFTimeInterval = 0
    private var autoResumeWorkItem: DispatchWorkItem?

    @objc public override init(frame: CGRect) {
        super.init(frame: frame)
        overrideUserInterfaceStyle = .dark
        isHidden = true
        backgroundColor = .clear
        clipsToBounds = true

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
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.scrollsToTop = false
        scrollView.delegate = self
        maskContainerView.addSubview(scrollView)

        attributionLabel.backgroundColor = .clear
        attributionLabel.isEditable = false
        attributionLabel.isSelectable = true
        attributionLabel.isScrollEnabled = false
        attributionLabel.textContainerInset = .zero
        attributionLabel.textContainer.lineFragmentPadding = 0
        attributionLabel.dataDetectorTypes = []
        attributionLabel.textAlignment = .left
        attributionLabel.linkTextAttributes = [
            .foregroundColor: UIColor(white: 1.0, alpha: 0.68),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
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

        translatingIndicator.isHidden = true
        translatingIndicator.alpha = 0
        addSubview(translatingIndicator)

        emptyStateStack.axis = .vertical
        emptyStateStack.alignment = .center
        emptyStateStack.distribution = .fill
        emptyStateStack.spacing = 16
        emptyStateStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateStack.isHidden = true
        emptyStateStack.alpha = 0
        addSubview(emptyStateStack)

        NSLayoutConstraint.activate([
            emptyStateStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyStateStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyStateStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            emptyStateStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
        ])

        emptyStateLabel.text = "No lyrics available for this track."
        emptyStateLabel.font = UIFont.systemFont(ofSize: 16, weight: .medium)
        emptyStateLabel.textColor = UIColor(white: 1.0, alpha: 0.56)
        emptyStateLabel.textAlignment = .center
        emptyStateLabel.numberOfLines = 0
        emptyStateLabel.isUserInteractionEnabled = false
        emptyStateStack.addArrangedSubview(emptyStateLabel)

        var btnCfg = UIButton.Configuration.filled()
        btnCfg.title = "Search All Sources"
        btnCfg.image = UIImage(systemName: "magnifyingglass", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold))
        btnCfg.imagePadding = 6
        btnCfg.cornerStyle = .capsule
        btnCfg.baseBackgroundColor = UIColor(white: 1.0, alpha: 0.14)
        btnCfg.baseForegroundColor = UIColor(white: 1.0, alpha: 0.90)
        btnCfg.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16)
        btnCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
            return out
        }
        searchAllButton.configuration = btnCfg
        searchAllButton.isHidden = true
        searchAllButton.addTarget(self, action: #selector(handleSearchAllSourcesTapped), for: .touchUpInside)
        emptyStateStack.addArrangedSubview(searchAllButton)

        statusToastLabel.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
        statusToastLabel.textColor = UIColor(white: 1.0, alpha: 0.92)
        statusToastLabel.backgroundColor = UIColor(white: 0.14, alpha: 0.90)
        statusToastLabel.textAlignment = .center
        statusToastLabel.numberOfLines = 2
        statusToastLabel.layer.cornerRadius = 14
        statusToastLabel.layer.cornerCurve = .continuous
        statusToastLabel.clipsToBounds = true
        statusToastLabel.isHidden = true
        statusToastLabel.alpha = 0
        statusToastLabel.isUserInteractionEnabled = false
        addSubview(statusToastLabel)
    }

    private func setTranslatingIndicatorVisible(_ visible: Bool) {
        guard visible != isShowingTranslating else { return }
        isShowingTranslating = visible
        if visible {
            translatingIndicator.isHidden = false
            bringSubviewToFront(translatingIndicator)
            setNeedsLayout()
            translatingIndicator.startAnimating()
            UIView.animate(withDuration: 0.20, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.translatingIndicator.alpha = 1.0
            }
        } else {
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                self.translatingIndicator.alpha = 0.0
            }, completion: { _ in
                if !self.isShowingTranslating {
                    self.translatingIndicator.stopAnimating()
                    self.translatingIndicator.isHidden = true
                }
            })
        }
    }

    private func showStatusToast(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        toastHideWorkItem?.cancel()
        statusToastLabel.text = "  \(trimmed)  "
        statusToastLabel.isHidden = false
        bringSubviewToFront(statusToastLabel)
        setNeedsLayout()
        layoutIfNeeded()
        UIView.animate(withDuration: 0.22) {
            self.statusToastLabel.alpha = 1.0
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UIView.animate(withDuration: 0.28, animations: {
                self.statusToastLabel.alpha = 0
            }) { finished in
                if finished { self.statusToastLabel.isHidden = true }
            }
        }
        toastHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: item)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        fetchGeneration &+= 1
        activeFetchTrackID = nil
        fetchDebounceWorkItem?.cancel()
        fetchDebounceWorkItem = nil
        translationTask?.cancel()
        translationTask = nil
        toastHideWorkItem?.cancel()
        autoResumeWorkItem?.cancel()
        displayLinkDelayWorkItem?.cancel()
        if displayLink != nil {
            displayLink?.invalidate()
            displayLink = nil
            hostDelegate?.spicyLyricsReportDisplayLinkActive(false)
        }
        NotificationCenter.default.removeObserver(self)
    }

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
            UIAccessibility.reduceMotionStatusDidChangeNotification,
            Notification.Name("spotifyglass.power.throttleDidChange"),
            Notification.Name("spotifyglass.playerTransition"),
            Notification.Name("spotifyglass.playerTransitionEnded"),
        ]
        for name in lifecycleNames {
            nc.addObserver(self, selector: #selector(handleLifecycleNotification(_:)), name: name, object: nil)
        }
        nc.addObserver(
            self,
            selector: #selector(handlePlayerStateChanged),
            name: Notification.Name("spotifyglass.spicy.playerStateDidChange"),
            object: nil
        )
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
        nc.addObserver(
            self,
            selector: #selector(handleTimingOffsetChanged),
            name: Notification.Name("spotifyglass.lyricsTimingOffsetDidChange"),
            object: nil
        )
    }

    @objc private func handleSearchAllSourcesTapped() {
        guard let tid = currentTrackID, !tid.isEmpty, let delegate = hostDelegate else { return }
        delegate.spicyLyricsDidTriggerHaptic()
        currentDocument = nil
        renderedDocument = nil
        resetDocumentViews()
        delegate.spicyLyricsForceSearchAllSources(forTrackID: tid)
        updateStatusOverlay(trackID: tid)
    }

    @objc private func handleTimingOffsetChanged() {
        guard let doc = currentDocument, doc.syncType != .none, docLayout != nil else { return }
        let rawMs = hostDelegate?.spicyLyricsCurrentPositionMs() ?? -1
        guard rawMs >= 0 else { return }
        predictedClockMs = Double(rawMs)
        lastReportedRawMs = rawMs
        lastClockTimestamp = 0
        pausedSettleUntil = CACurrentMediaTime() + 1.1
        let standard = isEffectiveStandardMode()
        updateBreakProgress(nowMs: predictedClockMs, dt: 1.0 / 60.0, standardMode: standard)
        evaluateActiveLines(nowMs: predictedClockMs, initialSnap: false, standardMode: standard)
        for idx in activeIndices {
            mountedLines[idx]?.stepAnimation(
                nowMs: predictedClockMs,
                dt: 1.0 / 60.0,
                standardMode: standard,
                effectStrength: activeConfig.effectStrength
            )
        }
        wakeDisplayLinkIfNeeded()
    }

    // MARK: - Effective Standard (Word-by-Word) Check (Manual Setting OR Power Throttling)

    private func isEffectiveStandardMode(throttled: Bool? = nil, reduceMotion: Bool? = nil) -> Bool {
        if activeConfig.rendererMode == .standard { return true }
        let pwr = throttled ?? lastKnownThrottled
        if pwr { return true }
        if reduceMotion ?? lastKnownReduceMotion { return true }
        return false
    }

    // MARK: - Public Host Interface

    @objc public func syncSiblings() {
        guard isShowingLyrics, let parent = superview else { return }
        for sibling in parent.subviews where sibling !== self {
            if sibling.alpha != 0 {
                sibling.alpha = 0
            }
        }
    }

    private func handleTrackChange(to newTrackID: String?) {
        let prevTrackID = currentTrackID
        fetchGeneration &+= 1
        activeFetchTrackID = nil
        fetchDebounceWorkItem?.cancel()
        fetchDebounceWorkItem = nil
        translationTask?.cancel()
        translationTask = nil
        setTranslatingIndicatorVisible(false)
        if let prev = prevTrackID, !prev.isEmpty, prev != newTrackID {
            hostDelegate?.spicyLyricsCancelFetch(forTrackID: prev)
        }
        currentTrackID = newTrackID
        currentDocument = nil
        renderedDocument = nil
        simulatedDocument = nil
        simulatedSourceDocID = nil
        simulatedForTrackID = nil
        simulatedConfigKey = nil
        romanizedDoc = nil
        romanizedSourceDocID = nil
        geminiTranslations.removeAll()
        geminiTranslationsKey = nil
        userRequestedGeminiForTrackKey = nil
        annotatedLineIndices.removeAll()
        meaningsLoadedKey = nil
        resetDocumentViews()
    }

    private func scheduleFetchTask(forTrackID tid: String) {
        guard !tid.isEmpty else { return }
        if activeFetchTrackID == tid { return }
        fetchDebounceWorkItem?.cancel()
        fetchDebounceWorkItem = nil
        fetchGeneration &+= 1
        let gen = fetchGeneration
        activeFetchTrackID = tid

        // Instant hit when lyrics are already warm in memory; otherwise debounce 350ms so rapid
        // track skips never kick off redundant lyrics fetches or Gemini translation tasks.
        if currentDocument == nil, let delegate = hostDelegate, let doc = delegate.spicyLyricsDocument(forTrackID: tid) {
            activeFetchTrackID = nil
            currentDocument = doc
            renderedDocument = doc
            activeConfig = SpicyChoreographyConfig.current(from: delegate)
            if bounds.width > 80 {
                rebuildDocumentLayout()
            }
            updateStatusOverlay(trackID: tid)
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.fetchGeneration == gen,
                  tid == self.currentTrackID,
                  let delegate = self.hostDelegate else { return }
            self.fetchDebounceWorkItem = nil
            defer {
                if self.activeFetchTrackID == tid {
                    self.activeFetchTrackID = nil
                }
            }
            if self.currentDocument == nil, let doc = delegate.spicyLyricsDocument(forTrackID: tid) {
                guard self.fetchGeneration == gen, tid == self.currentTrackID else { return }
                self.currentDocument = doc
                self.renderedDocument = doc
                self.activeConfig = SpicyChoreographyConfig.current(from: delegate)
                if self.bounds.width > 80 {
                    self.rebuildDocumentLayout()
                }
            } else if self.currentDocument == nil {
                let isFetching = delegate.spicyLyricsIsFetching(forTrackID: tid)
                let isExhausted = delegate.spicyLyricsDidExhaust(forTrackID: tid)
                if !isFetching && !isExhausted {
                    delegate.spicyLyricsRequestRefresh()
                }
            }
            self.updateStatusOverlay(trackID: tid)
        }
        fetchDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    @objc public func reloadCurrentTrack() {
        handleTrackChange(to: nil)
        updateStatusOverlay(trackID: hostDelegate?.spicyLyricsCurrentTrackID())
    }

    @objc public func refreshLyricsIfNeeded() {
        guard let delegate = hostDelegate else { return }
        let activeTrack = delegate.spicyLyricsCurrentTrackID()
        if activeTrack != currentTrackID {
            handleTrackChange(to: activeTrack)
        }
        let latestCfg = SpicyChoreographyConfig.current(from: delegate)
        if let tid = activeTrack, !tid.isEmpty {
            let latestDoc = delegate.spicyLyricsDocument(forTrackID: tid)
            if let doc = latestDoc, doc !== currentDocument {
                guard tid == currentTrackID else { return }
                currentDocument = doc
                renderedDocument = doc
                activeConfig = latestCfg
                if bounds.width > 80 {
                    rebuildDocumentLayout()
                }
            } else if latestDoc == nil && currentDocument != nil {
                // Provider switch or manual "Search All Sources" cleared the previous document.
                currentDocument = nil
                renderedDocument = nil
                resetDocumentViews()
            } else if currentDocument == nil {
                scheduleFetchTask(forTrackID: tid)
            } else if latestCfg != activeConfig && bounds.width > 80 {
                activeConfig = latestCfg
                rebuildDocumentLayout()
            }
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
        if let requested = trackID, requested != currentTrackID { return }
        let tid = trackID ?? currentTrackID
        let hasTrack = (tid.map { !$0.isEmpty } ?? false)
        let activeDoc = renderedDocument ?? currentDocument
        let hasLyrics = activeDoc.map { !$0.isInstrumental && !$0.lines.isEmpty } ?? false
        let isFetching = hasTrack && !hasLyrics && (tid.flatMap { hostDelegate?.spicyLyricsIsFetching(forTrackID: $0) } ?? false)
        let isExhausted = hasTrack && !hasLyrics && !isFetching && (tid.flatMap { hostDelegate?.spicyLyricsDidExhaust(forTrackID: $0) } ?? false)
        let showEmpty = !hasLyrics && (!hasTrack || isExhausted)
        let showLoading = !hasLyrics && hasTrack && !showEmpty

        if showLoading {
            let showSource = hostDelegate?.spicyLyricsShouldShowLoadingSource() ?? true
            let activeProvider = showSource ? tid.flatMap { hostDelegate?.spicyLyricsActiveLoadingProvider(forTrackID: $0) } : nil
            let desiredLoadingText: String
            if let prov = activeProvider, !prov.isEmpty {
                desiredLoadingText = "Loading Lyrics... (\(prov))"
            } else {
                desiredLoadingText = "Loading Lyrics..."
            }
            loadingIndicator.updateText(desiredLoadingText)
            if !loadingIndicator.isHidden {
                layoutLoadingIndicator()
            }
        }

        if showEmpty {
            let desiredEmpty = "No lyrics available for this track."
            if emptyStateLabel.text != desiredEmpty {
                emptyStateLabel.text = desiredEmpty
                setNeedsLayout()
            }
        }
        let showSearchBtn = showEmpty && hasTrack

        setShowing(hasLyrics || showLoading || showEmpty)

        // Hide the floating Liquid Glass Translate button whenever lyrics are loading or unavailable.
        if !hasLyrics || showLoading || showEmpty {
            extrasButton?.isHidden = true
            extrasGlassView?.isHidden = true
        } else if let btn = extrasButton, btn.isHidden {
            btn.alpha = 0
            extrasGlassView?.alpha = 0
            btn.isHidden = false
            extrasGlassView?.isHidden = false
            setNeedsLayout()
            UIView.animate(withDuration: 0.20, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                btn.alpha = 1
                self.extrasGlassView?.alpha = 1
            }
        }

        if showLoading != isShowingLoading {
            isShowingLoading = showLoading
            if showLoading {
                loadingIndicator.isHidden = false
                setNeedsLayout()
                syncLoadingIndicatorMotion()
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

        if showEmpty != isShowingEmpty {
            isShowingEmpty = showEmpty
            if showEmpty {
                emptyStateStack.isHidden = false
                searchAllButton.isHidden = !showSearchBtn
                bringSubviewToFront(emptyStateStack)
                setNeedsLayout()
                UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.emptyStateStack.alpha = 1
                }
            } else {
                UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                    self.emptyStateStack.alpha = 0
                }, completion: { _ in
                    if !self.isShowingEmpty {
                        self.emptyStateStack.isHidden = true
                        self.searchAllButton.isHidden = true
                    }
                })
            }
        } else if showEmpty {
            searchAllButton.isHidden = !showSearchBtn
        }
    }

    // MARK: - Layout & Adaptive Sizing (LyricsLayoutMetrics.kt)

    private var currentMargin: CGFloat {
        bounds.width < 360 ? 18.0 : 22.0
    }

    private var currentBaseFontSize: CGFloat {
        let base: CGFloat = bounds.height < 430 ? 24.0 : 30.0
        return max(16.0, min(48.0, round(base * CGFloat(activeConfig.fontSizeScale))))
    }

    private var currentLineGap: CGFloat {
        // LyricsLayoutMetrics.kt: SPRING_GAP_EM ≈ 0.58 * fontSize (distinct separation between lines vs wrapped rows)
        let base: CGFloat = bounds.height < 430 ? 17.0 : 22.0
        return max(10.0, min(44.0, round(base * CGFloat(activeConfig.lineSpacingScale))))
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            fetchGeneration &+= 1
            activeFetchTrackID = nil
            translationTask?.cancel()
            translationTask = nil
            autoResumeWorkItem?.cancel()
            autoResumeWorkItem = nil
            manualScrollIdleDeadline = 0
            isUserScrolling = false
            loadingIndicator.stopAnimating()
            translatingIndicator.stopAnimating()
        } else {
            if !transform.isIdentity { transform = .identity }
            if bounds.origin != .zero { bounds.origin = .zero }
            if abs(scrollView.contentOffset.x) > 0.01 {
                scrollView.contentOffset = CGPoint(x: 0, y: scrollView.contentOffset.y)
            }
            lastClockTimestamp = 0
            lastReportedRawMs = -1
            refreshLyricsIfNeeded()
            syncLoadingIndicatorMotion()
        }
        scheduleDisplayLink()
    }

    private func layoutLoadingIndicator() {
        let loadingBottomInset: CGFloat = bounds.height < 430 ? 10.0 : (max(safeAreaInsets.bottom, 12.0) + 12.0)
        let loadingMaxW = max(120, bounds.width - 36.0)
        let loadingFit = loadingIndicator.sizeThatFits(CGSize(width: loadingMaxW, height: 28))
        let loadingH = ceil(loadingFit.height)
        let target = CGRect(
            x: 18.0,
            y: max(8.0, bounds.height - loadingBottomInset - loadingH),
            width: min(loadingMaxW, ceil(loadingFit.width)),
            height: loadingH
        )
        if !loadingIndicator.frame.equalTo(target) {
            UIView.performWithoutAnimation {
                loadingIndicator.frame = target
                loadingIndicator.layoutIfNeeded()
            }
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if !transform.isIdentity { transform = .identity }
        if bounds.origin != .zero { bounds.origin = .zero }
        if !maskContainerView.frame.equalTo(bounds) {
            maskContainerView.frame = bounds
        }
        if !scrollView.frame.equalTo(maskContainerView.bounds) {
            scrollView.frame = maskContainerView.bounds
        }
        if bounds.width > 0 && abs(scrollView.contentSize.width - bounds.width) > 0.5 {
            scrollView.contentSize = CGSize(width: bounds.width, height: scrollView.contentSize.height)
        }
        if abs(scrollView.contentOffset.x) > 0.01 {
            scrollView.contentOffset = CGPoint(x: 0, y: scrollView.contentOffset.y)
        }
        if !edgeFadeMask.frame.equalTo(maskContainerView.bounds) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            edgeFadeMask.frame = maskContainerView.bounds
            CATransaction.commit()
        }

        if !loadingIndicator.isHidden {
            layoutLoadingIndicator()
        }

        if let extras = extrasButton, !extras.isHidden {
            let btnFrame = CGRect(x: currentMargin, y: bounds.height - 54, width: 42, height: 42)
            if !extras.frame.equalTo(btnFrame) {
                extras.frame = btnFrame
            }
            if let glass = extrasGlassView {
                if glass.isHidden { glass.isHidden = false }
                if !glass.frame.equalTo(btnFrame) {
                    glass.frame = btnFrame
                }
                let radius = btnFrame.height * 0.5
                if abs(glass.layer.cornerRadius - radius) > 0.1 {
                    glass.layer.cornerRadius = radius
                }
            }
            if !translatingIndicator.isHidden {
                let maxW = max(90, bounds.width - btnFrame.maxX - currentMargin - 12.0)
                let fit = translatingIndicator.sizeThatFits(CGSize(width: maxW, height: 34))
                let w = min(maxW, ceil(fit.width))
                let h = max(30, ceil(fit.height))
                let target = CGRect(
                    x: btnFrame.maxX + 10.0,
                    y: round(btnFrame.midY - h * 0.5),
                    width: w,
                    height: h
                )
                if !translatingIndicator.frame.equalTo(target) {
                    translatingIndicator.frame = target
                }
            }
        } else {
            if let glass = extrasGlassView, !glass.isHidden {
                glass.isHidden = true
            }
            if !translatingIndicator.isHidden {
                let maxW = max(90, bounds.width - currentMargin * 2.0)
                let fit = translatingIndicator.sizeThatFits(CGSize(width: maxW, height: 34))
                let w = min(maxW, ceil(fit.width))
                let h = max(30, ceil(fit.height))
                let target = CGRect(
                    x: currentMargin,
                    y: round((bounds.height - 54) + (42 - h) * 0.5),
                    width: w,
                    height: h
                )
                if !translatingIndicator.frame.equalTo(target) {
                    translatingIndicator.frame = target
                }
            }
        }

        if !statusToastLabel.isHidden {
            let maxW = max(120, bounds.width - 116)
            let fit = statusToastLabel.sizeThatFits(CGSize(width: maxW, height: 60))
            let toastW = min(maxW, ceil(fit.width) + 24)
            let toastH = max(30, ceil(fit.height) + 12)
            let target = CGRect(
                x: round((bounds.width - toastW) * 0.5),
                y: max(12, bounds.height - toastH - 58),
                width: toastW,
                height: toastH
            )
            if !statusToastLabel.frame.equalTo(target) {
                statusToastLabel.frame = target
            }
        }

        if currentDocument != nil &&
           (abs(bounds.width - lastBuiltSize.width) > 1.0 || abs(bounds.height - lastBuiltSize.height) > 2.0) &&
           bounds.width > 80 && bounds.height > 80 {
            rebuildDocumentLayout()
        }
    }

    // MARK: - DisplayLink & Battery / Thermal Guardrails

    private func canRunDisplayLink() -> Bool {
        guard window != nil else { return false }
        if hostDelegate?.spicyLyricsIsAppBackgrounded() == true { return false }
        return UIApplication.shared.applicationState == .active
    }

    private func shouldTickDisplayLink() -> Bool {
        guard canRunDisplayLink() else { return false }
        guard let doc = currentDocument, doc.syncType != .none, docLayout != nil else { return false }
        let paused = hostDelegate?.spicyLyricsIsPaused() ?? false
        if !paused { return true }
        if isAutoScrollAnimating || rippleScroll.isActive || isUserScrolling { return true }
        if CACurrentMediaTime() < pausedSettleUntil { return true }
        for lv in mountedLines.values where lv.needsSungSettle {
            return true
        }
        return false
    }

    private func wakeDisplayLinkIfNeeded() {
        guard canRunDisplayLink() else {
            stopDisplayLink()
            return
        }
        if displayLink == nil && shouldTickDisplayLink() {
            scheduleDisplayLink()
        }
    }

    private func stopDisplayLink() {
        displayLinkDelayWorkItem?.cancel()
        displayLinkDelayWorkItem = nil
        let wasRunning = (displayLink != nil)
        displayLink?.invalidate()
        displayLink = nil
        lastClockTimestamp = 0
        if wasRunning {
            hostDelegate?.spicyLyricsReportDisplayLinkActive(false)
        }
    }

    private func syncLoadingIndicatorMotion() {
        let front = window != nil && !(hostDelegate?.spicyLyricsIsAppBackgrounded() ?? false)
            && UIApplication.shared.applicationState == .active
        let canAnimate = front && !lastKnownThrottled && !lastKnownReduceMotion
        if isShowingLoading && canAnimate {
            loadingIndicator.startAnimating()
        } else {
            loadingIndicator.stopAnimating()
        }
        if isShowingTranslating && canAnimate {
            translatingIndicator.startAnimating()
        } else {
            translatingIndicator.stopAnimating()
        }
    }

    @objc private func handlePlayerStateChanged() {
        guard window != nil, !(hostDelegate?.spicyLyricsIsAppBackgrounded() ?? false) else { return }
        let paused = hostDelegate?.spicyLyricsIsPaused() ?? false
        if paused {
            pausedSettleUntil = CACurrentMediaTime() + 1.1
        }
        refreshLyricsIfNeeded()
        if let doc = currentDocument, doc.syncType != .none, docLayout != nil {
            if paused {
                // Snap immediately on seek-while-paused even if the display link was asleep.
                let rawMs = hostDelegate?.spicyLyricsCurrentPositionMs() ?? -1
                if rawMs >= 0 && abs(Double(rawMs) - predictedClockMs) > 250.0 {
                    predictedClockMs = Double(rawMs)
                    lastReportedRawMs = rawMs
                    lastClockTimestamp = 0
                    pausedSettleUntil = CACurrentMediaTime() + 1.1
                    let standard = isEffectiveStandardMode()
                    updateBreakProgress(nowMs: predictedClockMs, dt: 1.0 / 60.0, standardMode: standard)
                    evaluateActiveLines(nowMs: predictedClockMs, initialSnap: false, standardMode: standard)
                }
            } else {
                lastClockTimestamp = 0
            }
        }
        wakeDisplayLinkIfNeeded()
    }

    @objc private func handleLifecycleNotification(_ note: Notification) {
        lastKnownReduceMotion = hostDelegate?.spicyLyricsIsReduceMotionEnabled() ?? UIAccessibility.isReduceMotionEnabled
        if note.name == UIApplication.didBecomeActiveNotification || note.name == UIApplication.willEnterForegroundNotification {
            lastKnownThrottled = hostDelegate?.spicyLyricsIsPowerThrottled() ?? false
            lastClockTimestamp = 0
            refreshLyricsIfNeeded()
        } else if note.name == UIApplication.didEnterBackgroundNotification || note.name == UIApplication.willResignActiveNotification {
            stopDisplayLink()
            loadingIndicator.stopAnimating()
            translatingIndicator.stopAnimating()
            return
        }
        if note.name.rawValue == "spotifyglass.power.throttleDidChange" {
            let nowThrottled = hostDelegate?.spicyLyricsIsPowerThrottled() ?? false
            if nowThrottled != lastKnownThrottled {
                lastKnownThrottled = nowThrottled
                if let layout = docLayout {
                    rippleScroll.clear(at: scrollView.contentOffset.y, lineCount: layout.lines.count)
                    for (idx, lv) in mountedLines {
                        let pushY: CGFloat = idx >= activeBreakBeforeLine ? activeBreakPushHeight : 0
                        lv.applyDynamicVerticalShift(pushY)
                    }
                    applyDepthBlurToMountedLines(animated: true)
                }
            }
        }
        syncLoadingIndicatorMotion()
        scheduleDisplayLink()
    }

    @objc private func handleLyricsStatusChanged() {
        let tid = hostDelegate?.spicyLyricsCurrentTrackID()
        if tid != currentTrackID {
            handleTrackChange(to: tid)
        }
        if let tid, !tid.isEmpty, let doc = hostDelegate?.spicyLyricsDocument(forTrackID: tid), doc !== currentDocument {
            guard tid == currentTrackID else { return }
            currentDocument = doc
            renderedDocument = doc
            activeConfig = SpicyChoreographyConfig.current(from: hostDelegate)
            if bounds.width > 80 {
                rebuildDocumentLayout()
            }
        }
        updateStatusOverlay(trackID: tid)
        wakeDisplayLinkIfNeeded()
    }

    @objc private func handleChoreographySettingsChanged() {
        let nextCfg = SpicyChoreographyConfig.current(from: hostDelegate)
        guard nextCfg != activeConfig else { return }
        let needsLayout = !nextCfg.matchesLayout(of: activeConfig)
        activeConfig = nextCfg
        if !needsLayout {
            applyDepthBlurToMountedLines(animated: true)
            return
        }
        if currentDocument != nil && bounds.width > 80 {
            rebuildDocumentLayout()
        }
    }

    private func scheduleDisplayLink() {
        stopDisplayLink()
        guard shouldTickDisplayLink() else { return }

        let transitionEnd = hostDelegate?.spicyLyricsTransitionEndTime() ?? 0
        let wait = transitionEnd - CACurrentMediaTime()
        if wait <= 0 {
            startDisplayLinkNow()
        } else {
            let item = DispatchWorkItem { [weak self] in
                self?.startDisplayLinkNow()
            }
            displayLinkDelayWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.05, execute: item)
        }
    }

    private func startDisplayLinkNow() {
        guard shouldTickDisplayLink(), displayLink == nil else { return }
        lastClockTimestamp = 0
        let proxy = SpicyDisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(SpicyDisplayLinkProxy.onTick(_:)))
        let throttled = hostDelegate?.spicyLyricsIsPowerThrottled() ?? false
        let paused = hostDelegate?.spicyLyricsIsPaused() ?? false
        lastKnownThrottled = throttled
        lastDisplayLinkWasPaused = paused
        lastKnownReduceMotion = hostDelegate?.spicyLyricsIsReduceMotionEnabled() ?? UIAccessibility.isReduceMotionEnabled
        let highRate = isUserScrolling || isAutoScrollAnimating || rippleScroll.isActive
        lastDisplayLinkHighRate = highRate
        if throttled {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        } else if highRate {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        } else {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
        hostDelegate?.spicyLyricsReportDisplayLinkActive(true)
    }

    // MARK: - Document Rebuilding & Extras Corner Menu

    @objc private func handleTextSettingsChanged() {
        refreshExtrasMenu()
        if let doc = currentDocument, bounds.width > 80 {
            let nextCfg = SpicyChoreographyConfig.current(from: hostDelegate)
            if nextCfg.syncPriority == .syllable && doc.syncType != .syllable {
                hostDelegate?.spicyLyricsRequestRefresh()
            }
            rebuildDocumentLayout()
        }
    }

    private func configureScrollSpringFrequency() {
        switch activeConfig.scrollPreset {
        case .slowGraceful:
            scrollSpring.frequency = 1.0    // Exact ScrollManager.SMOOTH_SCROLL_FREQUENCY = 1.0 Hz (~0.8s)
            scrollSpring.damping = 1.0
        case .balanced:
            scrollSpring.frequency = 1.45   // ~0.55s critically-damped glide
            scrollSpring.damping = 1.0
        case .snappy:
            scrollSpring.frequency = 2.1
            scrollSpring.damping = 1.0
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
        lastStartedLineIndex = -1
        focusLineIndex = -1
        activeBreakIndex = -1
        activeBreakPreHidden = false
        lastEvaluatedBreakIndex = -1
        lastEvaluatedPreHidden = false
        activeBreakBeforeLine = Int.max
        activeBreakPushHeight = 0
        rippleScroll.clear(at: 0)
        glideElapsed = 0
        glideDuration = 0
        autoResumeWorkItem?.cancel()
        autoResumeWorkItem = nil
        manualScrollIdleDeadline = 0
        isUserScrolling = false
        isAutoScrollAnimating = false
        currentAutoScrollY = 0
        targetScrollOffsetY = 0
        scrollSpring.setGoal(0.0, replacePosition: true)
        glideFromY = 0
        glideToY = 0
        lastClockTimestamp = 0
        lastReportedRawMs = -1
        predictedClockMs = 0
        lastRenderedNowMs = 0
        scrollView.contentOffset = .zero
        if bounds.width > 0 {
            scrollView.contentSize = CGSize(width: bounds.width, height: max(bounds.height, 1))
        }
        layoutGeneration &+= 1
    }

    private func rebuildDocumentLayout() {
        guard let doc = currentDocument, bounds.width > 80, bounds.height > 80 else { return }
        resetDocumentViews()
        lastBuiltSize = bounds.size
        activeConfig = SpicyChoreographyConfig.current(from: hostDelegate)
        configureScrollSpringFrequency()
        let cfg = activeConfig
        let gen = layoutGeneration
        let fetchedTrackID = currentTrackID
        let rawDocID = ObjectIdentifier(doc)
        let simWords = cfg.simulateWords && doc.syncType == .line && cfg.syncPriority != .line && !doc.isInstrumental
        let simSyllables = cfg.simulateSyllables && cfg.syncPriority == .syllable && (doc.syncType == .syllable || simWords) && !doc.isInstrumental
        let needsSim = simWords || simSyllables
        let simKey = "\(simWords):\(simSyllables):\(cfg.syncPriority.rawValue)"
        let cachedSim = (needsSim && simulatedForTrackID == fetchedTrackID && simulatedSourceDocID == rawDocID && simulatedConfigKey == simKey)
            ? simulatedDocument
            : nil

        let viewport = bounds.size
        let margin = currentMargin
        let fontSize = currentBaseFontSize
        let gap = currentLineGap
        let wantPron = cfg.showRomanization
        let wantSourceTrans = (cfg.translationSource == 1)
        let wantGeminiTrans = (cfg.translationSource == 2)
        let activeGeminiKey = fetchedTrackID.map { "\($0)::\(cfg.targetLanguageCode)" }
        let activeGemini: [Int: String] = (wantGeminiTrans && geminiTranslationsKey == activeGeminiKey) ? geminiTranslations : [:]
        let cachedRom = (wantPron && !needsSim && romanizedSourceDocID == rawDocID) ? romanizedDoc : nil
        let orderNums = hostDelegate?.spicyLyricsTextOrder() ?? [0, 1, 2]
        let order = orderNums.map(\.intValue)

        let showCredit = hostDelegate?.spicyLyricsShouldShowAttribution() ?? true
        let attrText: String? = showCredit
            ? (hostDelegate?.spicyLyricsAttribution(forTrackID: fetchedTrackID ?? "") ?? doc.attributionFooterText)
            : nil

        refreshExtrasMenu()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var simDoc: SGSpicyLyricDocument?
            var renderDoc: SGSpicyLyricDocument
            if let cachedSim {
                simDoc = cachedSim
                renderDoc = cachedSim
            } else if needsSim {
                var staged = doc
                if simWords && staged.syncType == .line {
                    staged = SpicySyllableSplitter.simulateWords(document: staged)
                }
                if simSyllables && staged.syncType == .syllable {
                    staged = SpicySyllableSplitter.simulate(document: staged)
                }
                simDoc = staged
                renderDoc = staged
            } else {
                renderDoc = doc
            }
            if wantPron {
                if let cachedRom {
                    renderDoc = cachedRom
                } else {
                    renderDoc = SGLyricsTranslateHelper.applyOfflineRomanization(to: renderDoc)
                }
            }
            if wantGeminiTrans && !activeGemini.isEmpty {
                renderDoc = SGLyricsTranslateHelper.applyTranslations(activeGemini, to: renderDoc, overrideExisting: true)
            }
            let effectiveShowPron = wantPron && renderDoc.hasPronunciation
            let effectiveShowTrans = (wantGeminiTrans && !activeGemini.isEmpty) || (wantSourceTrans && doc.hasTranslation)
            let computed = SpicyLayoutBuilder.buildDocumentLayout(
                document: renderDoc,
                viewportSize: viewport,
                margin: margin,
                baseFontSize: fontSize,
                lineGap: gap,
                showPronunciation: effectiveShowPron,
                showTranslation: effectiveShowTrans,
                textOrder: order,
                config: cfg,
                attributionText: attrText
            )
            DispatchQueue.main.async {
                guard let self,
                      self.layoutGeneration == gen,
                      fetchedTrackID == self.currentTrackID else { return }
                if needsSim && cachedSim == nil, let simDoc {
                    self.simulatedDocument = simDoc
                    self.simulatedSourceDocID = rawDocID
                    self.simulatedForTrackID = fetchedTrackID
                    self.simulatedConfigKey = simKey
                }
                if wantPron && !needsSim && cachedRom == nil {
                    self.romanizedDoc = renderDoc
                    self.romanizedSourceDocID = rawDocID
                }
                self.renderedDocument = renderDoc
                self.applyBuiltLayout(computed, attributionText: attrText)
                if let tid = fetchedTrackID, !tid.isEmpty {
                    self.loadMeaningsIfNeeded(forTrackID: tid)
                    if wantGeminiTrans {
                        self.loadGeminiTranslationsIfNeeded(forTrackID: tid, document: doc, langCode: cfg.targetLanguageCode)
                    }
                }
            }
        }
    }

    private func applyBuiltLayout(_ built: SpicyDocumentLayout, attributionText: String?) {
        // Ensure scrollView matches current viewport bounds before computing anchorY / scroll offsets.
        if !transform.isIdentity { transform = .identity }
        if bounds.origin != .zero { bounds.origin = .zero }
        if !maskContainerView.frame.equalTo(bounds) { maskContainerView.frame = bounds }
        if !scrollView.frame.equalTo(maskContainerView.bounds) { scrollView.frame = maskContainerView.bounds }
        docLayout = built
        updateContentSizeAndFooter(built: built, attributionText: attributionText, extraPush: 0)
        updateStatusOverlay(trackID: currentTrackID)

        if let doc = currentDocument, doc.syncType != .none {
            let rawMs = hostDelegate?.spicyLyricsCurrentPositionMs() ?? 0
            predictedClockMs = Double(max(0, rawMs))
            lastReportedRawMs = rawMs
            let nowTs = CACurrentMediaTime()
            lastClockTimestamp = nowTs
            let standard = isEffectiveStandardMode()
            updateBreakProgress(nowMs: predictedClockMs, dt: 1.0 / 60.0, standardMode: standard)
            evaluateActiveLines(nowMs: predictedClockMs, initialSnap: true, standardMode: standard)
            rippleScroll.clear(at: scrollView.contentOffset.y, lineCount: built.lines.count)
            applyDynamicOffsetsToMountedLines()
            for idx in activeIndices {
                mountedLines[idx]?.stepAnimation(
                    nowMs: predictedClockMs,
                    dt: 1.0 / 60.0,
                    standardMode: standard,
                    effectStrength: activeConfig.effectStrength
                )
            }
            pausedSettleUntil = CACurrentMediaTime() + 1.1
            wakeDisplayLinkIfNeeded()
        } else {
            scrollView.contentOffset = .zero
            currentAutoScrollY = 0
            targetScrollOffsetY = 0
            scrollSpring.setGoal(0.0, replacePosition: true)
            rippleScroll.clear(at: 0, lineCount: built.lines.count)
            virtualizeVisibleLines(animatedStyle: false, standardMode: true)
            stopDisplayLink()
        }
    }

    private func updateContentSizeAndFooter(built: SpicyDocumentLayout, attributionText: String?, extraPush: CGFloat) {
        let targetH = built.contentHeight + extraPush
        if abs(scrollView.contentSize.height - targetH) > 0.5 || abs(scrollView.contentSize.width - built.width) > 0.5 {
            scrollView.contentSize = CGSize(width: built.width, height: targetH)
        }
        let activeDoc = currentDocument
        if let text = attributionText, !text.isEmpty {
            let maxW = max(120, built.width - currentMargin * 2)
            let desiredAttributed: NSAttributedString
            if let doc = activeDoc, doc.hasUploadAttributionLinks {
                desiredAttributed = doc.attributionFooterAttributedText
            } else {
                desiredAttributed = NSAttributedString(
                    string: text,
                    attributes: [
                        .font: UIFont.systemFont(ofSize: 12.5, weight: .medium),
                        .foregroundColor: UIColor(white: 1.0, alpha: 0.46),
                    ]
                )
            }
            if attributionLabel.attributedText != desiredAttributed {
                attributionLabel.attributedText = desiredAttributed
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

    private func applyMeaningUnderline(to lineView: SpicyLineView, atIndex idx: Int) {
        guard annotatedLineIndices.contains(idx) else {
            lineView.setMeaningFragments([], hasMeaning: false)
            return
        }
        let frags = hostDelegate?.spicyLyricsMeaningFragments(forLineAtIndex: idx) ?? []
        lineView.setMeaningFragments(frags, hasMeaning: true)
    }

    private func loadMeaningsIfNeeded(forTrackID tid: String) {
        let level = hostDelegate?.spicyLyricsMeaningsLevel() ?? 0
        let loadKey = "\(tid)::\(level)"
        guard meaningsLoadedKey != loadKey else { return }
        meaningsLoadedKey = loadKey
        guard level > 0 else {
            annotatedLineIndices.removeAll()
            for (_, lv) in mountedLines {
                lv.setMeaningFragments([], hasMeaning: false)
            }
            return
        }
        hostDelegate?.spicyLyricsLoadMeanings(forTrackID: tid) { [weak self] indices in
            guard let self, tid == self.currentTrackID, self.meaningsLoadedKey == loadKey else { return }
            self.annotatedLineIndices = Set(indices.map(\.intValue))
            for (idx, lv) in self.mountedLines {
                self.applyMeaningUnderline(to: lv, atIndex: idx)
            }
        }
    }

    private func loadGeminiTranslationsIfNeeded(forTrackID tid: String, document doc: SGSpicyLyricDocument, langCode: String) {
        let key = "\(tid)::\(langCode)"
        if geminiTranslationsKey == key {
            if geminiTranslations.isEmpty && userRequestedGeminiForTrackKey == key {
                userRequestedGeminiForTrackKey = nil
                let langName = hostDelegate?.spicyLyricsTargetLanguageName() ?? "English"
                showStatusToast("Already in \(langName).")
            }
            return
        }
        let lineTexts = doc.lines.map { $0.lead.plainText }
        // Check local persistent cache first (and drop any legacy duplicate entries).
        if let cached = hostDelegate?.spicyLyricsCachedTranslations(forTrackID: tid, langCode: langCode), !cached.isEmpty {
            var parsed: [Int: String] = [:]
            for (k, v) in cached {
                if let idx = Int(k) { parsed[idx] = v }
            }
            let cleaned = SGLyricsTranslateHelper.filterDuplicateTranslations(parsed, originalLines: lineTexts)
            if !cleaned.isEmpty {
                geminiTranslations = cleaned
                geminiTranslationsKey = key
                rebuildDocumentLayout()
                return
            }
        }
        guard let apiKey = hostDelegate?.spicyLyricsGeminiAPIKey()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else {
            showStatusToast("Add a Gemini API key in Lyrics settings")
            return
        }
        let langName = hostDelegate?.spicyLyricsTargetLanguageName() ?? "English"
        let expectedGen = fetchGeneration
        translationTask?.cancel()
        setTranslatingIndicatorVisible(true)
        // Run off-main on explicit .utility priority so network calls never inherit .userInitiated
        // onto Swift Concurrency's cooperative pool. Guard against stale track skips via fetchGeneration.
        translationTask = Task.detached(priority: .utility) { [weak self] in
            // 350ms settle window before issuing Gemini network call on track skips.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            let fetchedTrackID = tid
            let result = await SGLyricsTranslateHelper.translateBatchWithGemini(
                lines: lineTexts,
                targetLanguageName: langName,
                targetLanguageCode: langCode,
                apiKey: apiKey
            )
            guard !Task.isCancelled else {
                await MainActor.run {
                    if let self, fetchedTrackID == self.currentTrackID {
                        self.setTranslatingIndicatorVisible(false)
                    }
                }
                return
            }
            await MainActor.run {
                guard let self,
                      !Task.isCancelled,
                      self.fetchGeneration == expectedGen,
                      fetchedTrackID == self.currentTrackID else { return }
                self.setTranslatingIndicatorVisible(false)
                if let translated = result.translations {
                    if !translated.isEmpty {
                        var strDict: [String: String] = [:]
                        for (k, v) in translated { strDict[String(k)] = v }
                        self.hostDelegate?.spicyLyricsSaveTranslations(strDict, forTrackID: fetchedTrackID, langCode: langCode)
                        self.geminiTranslations = translated
                        self.geminiTranslationsKey = key
                        if self.activeConfig.translationSource == 2 {
                            self.rebuildDocumentLayout()
                        }
                    } else {
                        self.geminiTranslations = [:]
                        self.geminiTranslationsKey = key
                        if self.userRequestedGeminiForTrackKey == key {
                            self.userRequestedGeminiForTrackKey = nil
                            self.showStatusToast("Already in \(langName).")
                        }
                    }
                } else if let err = result.errorMessage, !err.isEmpty {
                    self.showStatusToast(err)
                }
            }
        }
    }

    private func refreshExtrasMenu() {
        guard !isShowingLoading, !isShowingEmpty,
              let doc = currentDocument, !doc.isInstrumental, !doc.lines.isEmpty else {
            extrasButton?.isHidden = true
            extrasGlassView?.isHidden = true
            return
        }
        if extrasButton == nil {
            let glassEffect: UIVisualEffect
            if #available(iOS 26.0, *) {
                let g = UIGlassEffect(style: .regular)
                g.isInteractive = true
                glassEffect = g
            } else {
                glassEffect = UIBlurEffect(style: .systemThinMaterialDark)
            }
            let glass = UIVisualEffectView(effect: glassEffect)
            glass.overrideUserInterfaceStyle = .dark
            glass.isUserInteractionEnabled = false
            glass.clipsToBounds = true
            glass.layer.cornerCurve = .continuous
            addSubview(glass)
            extrasGlassView = glass

            var cfg = UIButton.Configuration.plain()
            cfg.baseForegroundColor = UIColor(white: 1.0, alpha: 0.94)
            cfg.image = UIImage(
                systemName: "translate",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            )
            let btn = UIButton(configuration: cfg)
            btn.overrideUserInterfaceStyle = .dark
            btn.backgroundColor = .clear
            btn.showsMenuAsPrimaryAction = true
            btn.accessibilityLabel = "Romanization and translation"
            addSubview(btn)
            extrasButton = btn
        }
        let currentSource = hostDelegate?.spicyLyricsTranslationSource() ?? 0
        let showRoman = hostDelegate?.spicyLyricsShouldShowPronunciation() ?? false
        let hasGeminiKey = !(hostDelegate?.spicyLyricsGeminiAPIKey()?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let targetLang = hostDelegate?.spicyLyricsTargetLanguageName() ?? "English"

        func sourceAction(title: String, subtitle: String? = nil, symbol: String, source: Int, disabled: Bool = false) -> UIAction {
            let action = UIAction(
                title: title,
                subtitle: subtitle,
                image: UIImage(systemName: symbol),
                attributes: disabled ? [.disabled] : [],
                state: (!disabled && currentSource == source) ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                if source == 2, let tid = self.currentTrackID {
                    let langCode = self.hostDelegate?.spicyLyricsTargetLanguageCode() ?? "en"
                    self.userRequestedGeminiForTrackKey = "\(tid)::\(langCode)"
                } else {
                    self.userRequestedGeminiForTrackKey = nil
                }
                self.hostDelegate?.spicyLyricsSetTranslationSource(source)
            }
            return action
        }

        let translationMenu = UIMenu(
            title: "Translation",
            options: .displayInline,
            children: [
                sourceAction(title: "Off", symbol: "text.alignleft", source: 0),
                sourceAction(
                    title: "Source Translation",
                    subtitle: doc.hasTranslation ? nil : "Unavailable",
                    symbol: "character.bubble",
                    source: 1,
                    disabled: !doc.hasTranslation
                ),
                sourceAction(
                    title: "Gemini Translation",
                    subtitle: hasGeminiKey ? targetLang : "API key required",
                    symbol: "sparkles",
                    source: 2
                ),
            ]
        )

        let romanToggle = UIAction(
            title: "Romanization",
            subtitle: doc.hasPronunciation ? "Source" : "Offline (local)",
            image: UIImage(systemName: "character.phonetic"),
            state: showRoman ? .on : .off
        ) { [weak self] _ in
            self?.hostDelegate?.spicyLyricsTogglePronunciation()
        }
        let romanMenu = UIMenu(options: .displayInline, children: [romanToggle])

        extrasButton?.menu = UIMenu(children: [translationMenu, romanMenu])
        extrasButton?.isHidden = false
        extrasGlassView?.isHidden = false
        setNeedsLayout()
    }

    // MARK: - Strict Viewport Virtualization (~5–7 Visible Lines Mounted & Ticked)

    private func elementStateForLine(_ index: Int) -> SpicyElementState {
        if activeIndices.contains(index) { return .active }
        if index <= lastStartedLineIndex { return .sung }
        return .notSung
    }

    private func visualTop(for index: Int, in layout: SpicyDocumentLayout) -> CGFloat {
        let baseTop = layout.lines[index].top
        return index >= activeBreakBeforeLine ? (baseTop + activeBreakPushHeight) : baseTop
    }

    private func virtualizeVisibleLines(animatedStyle: Bool, standardMode: Bool) {
        guard let doc = renderedDocument ?? currentDocument, let layout = docLayout, !layout.lines.isEmpty else { return }

        let viewH = max(1, scrollView.bounds.height)
        let offsetY = scrollView.contentOffset.y
        let mountMinY = offsetY - 90.0
        let mountMaxY = offsetY + viewH + 90.0
        let unmountSlack: CGFloat = 55.0

        var toRemove: [Int] = []
        for (idx, lv) in mountedLines {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            let bottom = vTop + l.height
            let keepMounted = activeIndices.contains(idx) || lv.needsSungSettle
            if !keepMounted && (bottom < mountMinY - unmountSlack || vTop > mountMaxY + unmountSlack) {
                toRemove.append(idx)
            }
        }
        for idx in toRemove {
            mountedLines[idx]?.removeFromSuperview()
            mountedLines.removeValue(forKey: idx)
        }

        let isStatic = (doc.syncType == .none)
        let strength = activeConfig.effectStrength
        var createdThisFrame = 0

        for idx in 0..<layout.lines.count {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            let bottom = vTop + l.height
            if bottom < mountMinY || vTop > mountMaxY { continue }

            let desiredState = elementStateForLine(idx)

            if let existing = mountedLines[idx] {
                if !isStatic {
                    existing.transitionToState(
                        desiredState,
                        userBrowsing: isUserScrolling,
                        animated: animatedStyle,
                        standardMode: standardMode,
                        effectStrength: strength
                    )
                }
                continue
            }

            if createdThisFrame >= 5 { continue }
            createdThisFrame += 1

            let view = SpicyLineView(
                lineIndex: idx,
                line: doc.lines[idx],
                layout: l,
                config: activeConfig,
                isStaticDocument: isStatic,
                initialStandardMode: standardMode
            )
            let pushY: CGFloat = idx >= activeBreakBeforeLine ? activeBreakPushHeight : 0
            let rippleY: CGFloat = (!standardMode && !isUserScrolling) ? rippleScroll.contentYShift(for: idx) : 0
            view.applyDynamicVerticalShift(pushY + rippleY)
            scrollView.addSubview(view)
            mountedLines[idx] = view
            applyMeaningUnderline(to: view, atIndex: idx)
            view.applyDepthBlur(radius: depthBlurRadius(forLineIndex: idx), animated: false)

            if !isStatic {
                view.transitionToState(
                    desiredState,
                    userBrowsing: isUserScrolling,
                    animated: false,
                    standardMode: standardMode,
                    effectStrength: strength
                )
                if desiredState == .active {
                    view.stepAnimation(
                        nowMs: predictedClockMs,
                        dt: 1.0 / 60.0,
                        standardMode: standardMode,
                        effectStrength: strength
                    )
                }
            }
        }
    }

    // MARK: - Frame Tick, Smoothed Clock, ScrollManager + RippleScroll & 3-Dot Collapse

    private func advanceSmoothedClock(link: CADisplayLink) -> Double {
        let rawMs = hostDelegate?.spicyLyricsCurrentPositionMs() ?? -1
        if rawMs < 0 {
            return predictedClockMs
        }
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

    private func updateBreakProgress(nowMs: Double, dt: Double, standardMode: Bool) {
        guard let layout = docLayout, activeConfig.showInstrumentalDots else {
            activeBreakIndex = -1
            activeBreakPreHidden = false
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
                activeBreakPreHidden = false
                activeBreakBeforeLine = Int.max
                activeBreakPushHeight = 0
                breakDotsView?.removeFromSuperview()
                updateContentSizeAndFooter(built: layout, attributionText: nil, extraPush: 0)
            }
            return
        }

        let slot = layout.breakSlots[foundIdx]
        let remain = max(0.0, Double(slot.endMs) - nowMs)
        let groupScaleRaw = SpicyBreakDotsView.computeGroupScale(nowMs: nowMs, startMs: slot.startMs, endMs: slot.endMs)
        // LyricsView.kt line 473: accumulatedY += interludeRoom * scale.coerceIn(0f, 1f)
        let openRoomFraction = CGFloat(min(1.0, max(0.0, groupScaleRaw)))

        activeBreakIndex = foundIdx
        activeBreakPreHidden = (remain <= SpicyReference.preHiddenDotLineMs)
        activeBreakBeforeLine = slot.beforeLine
        activeBreakPushHeight = slot.rowHeight * openRoomFraction

        if breakDotsView == nil {
            breakDotsView = SpicyBreakDotsView(fontSize: currentBaseFontSize)
        }
        if let dots = breakDotsView {
            dots.alignRight = slot.alignRight
            let targetFrame = CGRect(
                x: slot.slotX,
                y: slot.baseY,
                width: slot.slotWidth,
                height: max(1.0, slot.rowHeight)
            )
            if !dots.frame.equalTo(targetFrame) {
                dots.frame = targetFrame
            }
            if dots.superview !== scrollView {
                scrollView.addSubview(dots)
            }
            let viewH = scrollView.bounds.height
            let visMinY = scrollView.contentOffset.y - 50.0
            let visMaxY = scrollView.contentOffset.y + viewH + 50.0
            if dots.frame.maxY >= visMinY && dots.frame.minY <= visMaxY {
                dots.update(
                    nowMs: nowMs,
                    dt: dt,
                    startMs: slot.startMs,
                    endMs: slot.endMs,
                    collapsedRowHeight: max(12.0, activeBreakPushHeight),
                    standardMode: standardMode,
                    effectStrength: activeConfig.effectStrength
                )
            }
        }
        updateContentSizeAndFooter(built: layout, attributionText: nil, extraPush: activeBreakPushHeight)
    }

    private func stepAutoScroll(dt: Double, reduceMotion: Bool) {
        guard !isUserScrolling && isAutoScrollAnimating else { return }

        if reduceMotion {
            currentAutoScrollY = targetScrollOffsetY
            scrollSpring.setGoal(Double(targetScrollOffsetY), replacePosition: true)
            isAutoScrollAnimating = false
            scrollView.contentOffset = CGPoint(x: 0, y: currentAutoScrollY)
            return
        }

        if activeConfig.scrollPreset == .snappy {
            // Exact ScrollManager.kt Chromium programmatic smooth scroll: cubic-bezier(0.4, 0, 0, 1)
            // over min(sqrt(referencePx), 90) / 60 seconds
            if abs(targetScrollOffsetY - glideToY) > 0.5 {
                glideFromY = currentAutoScrollY
                glideToY = targetScrollOffsetY
                glideElapsed = 0.0
                let pxScale = Double(currentBaseFontSize) / SpicyReference.referenceDesktopLyricPx
                let refPx = Double(abs(glideToY - glideFromY)) / max(0.2, pxScale)
                glideDuration = max(0.18, min(sqrt(refPx), 90.0) / 60.0 * 0.72)
            }
            glideElapsed += dt
            if glideElapsed >= glideDuration {
                currentAutoScrollY = glideToY
                isAutoScrollAnimating = false
            } else {
                let u = min(1.0, max(0.0, glideElapsed / max(0.001, glideDuration)))
                let eased = CGFloat(SpicyReference.scrollGlideEasing.transform(u))
                currentAutoScrollY = glideFromY + (glideToY - glideFromY) * eased
            }
            scrollView.contentOffset = CGPoint(x: 0, y: currentAutoScrollY)
            return
        }

        // ScrollManager.kt Smooth Scrolling: critically-damped SpringSimulation preserving velocity across retargets!
        scrollSpring.setGoal(Double(targetScrollOffsetY))
        let stepped = CGFloat(scrollSpring.step(min(0.05, dt)))
        currentAutoScrollY = stepped
        if abs(stepped - targetScrollOffsetY) < 0.25 && abs(scrollSpring.velocity) < 1.5 {
            currentAutoScrollY = targetScrollOffsetY
            scrollSpring.setGoal(Double(targetScrollOffsetY), replacePosition: true)
            isAutoScrollAnimating = false
        }
        scrollView.contentOffset = CGPoint(x: 0, y: currentAutoScrollY)
    }

    private func depthBlurRadius(forLineIndex idx: Int) -> CGFloat {
        let intensity = activeConfig.blurIntensity
        guard intensity > 0.01,
              !isUserScrolling,
              !lastKnownThrottled,
              (renderedDocument ?? currentDocument)?.syncType != SGSpicySyncType.none,
              focusLineIndex >= 0 else {
            return 0.0
        }
        if activeIndices.contains(idx) || idx == focusLineIndex {
            return 0.0
        }
        let distance = abs(idx - focusLineIndex)
        guard distance >= 1 else { return 0.0 }
        // Quantized discrete blur buckets (1.0, 2.0, 3.5pt scaled by intensity, capped at 4.0pt)
        // so inactive lines share stable rasterized GPU layers instead of continuous blur churn.
        let bucket: Double
        if distance == 1 { bucket = 1.0 }
        else if distance == 2 { bucket = 2.0 }
        else { bucket = 3.5 }
        return CGFloat(min(4.0, bucket * intensity))
    }

    private func applyDepthBlurToMountedLines(animated: Bool) {
        for (idx, lineView) in mountedLines {
            lineView.applyDepthBlur(radius: depthBlurRadius(forLineIndex: idx), animated: animated)
        }
    }

    private func applyDynamicOffsetsToMountedLines() {
        let rippleOn = rippleScroll.isActive && !isUserScrolling
        for (idx, lineView) in mountedLines {
            let pushY: CGFloat = idx >= activeBreakBeforeLine ? activeBreakPushHeight : 0.0
            let rippleY: CGFloat = rippleOn ? rippleScroll.contentYShift(for: idx) : 0.0
            lineView.applyDynamicVerticalShift(pushY + rippleY)
        }
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard let delegate = hostDelegate else {
            stopDisplayLink()
            return
        }
        delegate.spicyLyricsReportDisplayLinkTick()

        let trackID = delegate.spicyLyricsCurrentTrackID()
        let trackChanged = (trackID != currentTrackID)
        if trackChanged {
            handleTrackChange(to: trackID)
        }

        if (currentDocument == nil || trackChanged), let tid = trackID, !tid.isEmpty {
            if let latestDoc = delegate.spicyLyricsDocument(forTrackID: tid), latestDoc !== currentDocument {
                guard tid == currentTrackID else { return }
                currentDocument = latestDoc
                renderedDocument = latestDoc
                if bounds.width > 80 {
                    rebuildDocumentLayout()
                }
            } else if trackChanged && currentDocument == nil {
                scheduleFetchTask(forTrackID: tid)
            }
        }

        if currentDocument == nil {
            updateStatusOverlay(trackID: trackID)
            stopDisplayLink()
            return
        }

        guard let doc = currentDocument, let layout = docLayout else { return }

        if attributionLabel.isHidden, delegate.spicyLyricsShouldShowAttribution() {
            if let attr = delegate.spicyLyricsAttribution(forTrackID: trackID ?? ""), !attr.isEmpty {
                updateContentSizeAndFooter(built: layout, attributionText: attr, extraPush: activeBreakPushHeight)
            }
        }

        if doc.syncType == .none {
            virtualizeVisibleLines(animatedStyle: false, standardMode: true)
            stopDisplayLink()
            return
        }

        let paused = delegate.spicyLyricsIsPaused()
        if paused && !wasPausedLastTick {
            pausedSettleUntil = CACurrentMediaTime() + 1.1
        }
        wasPausedLastTick = paused

        let animInFlight = isAutoScrollAnimating || isUserScrolling || rippleScroll.isActive
        let throttled = lastKnownThrottled
        let reduceMotion = lastKnownReduceMotion
        if paused != lastDisplayLinkWasPaused || animInFlight != lastDisplayLinkHighRate {
            lastDisplayLinkWasPaused = paused
            lastDisplayLinkHighRate = animInFlight
            if throttled {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
            } else if animInFlight {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            } else {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let nowMs = advanceSmoothedClock(link: link)
        // Suspend the display link cleanly to 0 Hz once paused and settled (wakes via player state / scroll / tap).
        if paused && !trackChanged && !shouldTickDisplayLink() {
            lastRenderedNowMs = nowMs
            stopDisplayLink()
            return
        }
        lastRenderedNowMs = nowMs

        let frameTs = link.targetTimestamp
        let dt = max(1.0 / 240.0, min(1.0 / 20.0, frameTs - link.timestamp))
        let standardMode = isEffectiveStandardMode(throttled: throttled, reduceMotion: reduceMotion)

        let prevScrollY = scrollView.contentOffset.y
        updateBreakProgress(nowMs: nowMs, dt: dt, standardMode: standardMode)
        evaluateActiveLines(nowMs: nowMs, initialSnap: false, standardMode: standardMode, virtualize: false)
        stepAutoScroll(dt: dt, reduceMotion: reduceMotion)

        // Step RippleScroll per-row cascade stagger (zero in Standard / Low Power / Reduce Motion / Effect Off)
        let staggerScale: Double = (!standardMode && !reduceMotion && activeConfig.effectStrength > 0.01)
            ? activeConfig.effectStrength
            : 0.0
        _ = rippleScroll.update(
            from: prevScrollY,
            to: scrollView.contentOffset.y,
            targetIndex: focusLineIndex >= 0 ? focusLineIndex : nil,
            layout: layout,
            viewportHeight: max(1.0, scrollView.bounds.height),
            dt: dt,
            snap: false,
            userScrolling: isUserScrolling,
            staggerScale: staggerScale
        )

        virtualizeVisibleLines(animatedStyle: true, standardMode: standardMode)
        applyDynamicOffsetsToMountedLines()

        // Only tick mounted visible lines (~5–7 lines in viewport); offscreen lines sleep at 0 CPU/GPU cost!
        let viewH = scrollView.bounds.height
        let visMinY = scrollView.contentOffset.y - 50.0
        let visMaxY = scrollView.contentOffset.y + viewH + 50.0
        let strength = activeConfig.effectStrength

        for (idx, lineView) in mountedLines {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            if (vTop + l.height) >= visMinY && vTop <= visMaxY {
                lineView.stepAnimation(
                    nowMs: nowMs,
                    dt: dt,
                    standardMode: standardMode,
                    effectStrength: strength
                )
            }
        }

        // Suspend the 120 Hz display link cleanly once playback is paused and animations have settled;
        // wakes immediately via handlePlayerStateChanged / scroll / tap-to-seek.
        if paused && !shouldTickDisplayLink() {
            stopDisplayLink()
        }
    }

    private func evaluateActiveLines(nowMs: Double, initialSnap: Bool, standardMode: Bool, virtualize: Bool = true) {
        guard let doc = renderedDocument ?? currentDocument, let layout = docLayout, !doc.lines.isEmpty else { return }
        let nowInt = Int(floor(nowMs))
        let openBreak = activeBreakIndex
        let preHidden = activeBreakPreHidden

        // Binary search for the last line with startTimeMs <= nowInt.
        var lo = 0
        var hi = doc.lines.count - 1
        var lastStarted = -1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if doc.lines[mid].startTimeMs <= nowInt {
                lastStarted = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        var newlySung: [Int] = []
        if lastStarted >= 0 {
            let scanStart = max(0, lastStarted - 16)
            for i in scanStart...lastStarted {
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
        let changed = initialSnap
            || newFocus != prevFocus
            || lastStarted != lastStartedLineIndex
            || openBreak != lastEvaluatedBreakIndex
            || preHidden != lastEvaluatedPreHidden
            || newlySung != activeIndices
        guard changed else { return }

        lastEvaluatedBreakIndex = openBreak
        lastEvaluatedPreHidden = preHidden
        lastStartedLineIndex = lastStarted
        activeIndices = newlySung
        focusLineIndex = newFocus

        let bigJump = initialSnap || (prevFocus >= 0 && abs(newFocus - prevFocus) > 4)
        let strength = activeConfig.effectStrength

        for (idx, lv) in mountedLines {
            lv.transitionToState(
                elementStateForLine(idx),
                userBrowsing: isUserScrolling,
                animated: !bigJump,
                standardMode: standardMode,
                effectStrength: strength
            )
            lv.applyDepthBlur(radius: depthBlurRadius(forLineIndex: idx), animated: !bigJump)
        }

        // Settled target Y (LyricsView.kt settledYScratch): because slot.baseY == layout.lines[slot.beforeLine].top,
        // the scroll target remains identical across the 3-dot pre-hidden collapse into the incoming line!
        let anchorY = scrollView.bounds.height * layout.anchorRatio
        let focusTopY: CGFloat
        if openBreak >= 0 && openBreak < layout.breakSlots.count {
            focusTopY = layout.breakSlots[openBreak].baseY
        } else if newFocus >= 0 && newFocus < layout.lines.count {
            focusTopY = layout.lines[newFocus].top
        } else {
            focusTopY = anchorY
        }

        let settledExtraPush: CGFloat = (openBreak >= 0 && !preHidden && openBreak < layout.breakSlots.count)
            ? layout.breakSlots[openBreak].rowHeight
            : 0.0
        let maxScrollY = max(0, layout.contentHeight + settledExtraPush - scrollView.bounds.height)
        let desiredOffset = max(0, min(maxScrollY, focusTopY - anchorY))
        targetScrollOffsetY = desiredOffset

        if isUserScrolling && !scrollView.isDragging && !scrollView.isDecelerating && CACurrentMediaTime() >= manualScrollIdleDeadline {
            snapBackToSync()
        } else if !isUserScrolling {
            if bigJump {
                currentAutoScrollY = desiredOffset
                scrollSpring.setGoal(Double(desiredOffset), replacePosition: true)
                glideFromY = desiredOffset
                glideToY = desiredOffset
                isAutoScrollAnimating = false
                scrollView.contentOffset = CGPoint(x: 0, y: desiredOffset)
                rippleScroll.clear(at: desiredOffset, lineCount: layout.lines.count)
            } else {
                if !isAutoScrollAnimating {
                    currentAutoScrollY = scrollView.contentOffset.y
                    scrollSpring.setGoal(Double(currentAutoScrollY), replacePosition: true)
                }
                scrollSpring.setGoal(Double(desiredOffset))
                isAutoScrollAnimating = true
            }
        }

        if virtualize {
            virtualizeVisibleLines(animatedStyle: !bigJump, standardMode: standardMode)
        }
    }

    // MARK: - Manual Scroll Yield & Automatic Idle Re-Sync

    private func snapBackToSync() {
        autoResumeWorkItem?.cancel()
        autoResumeWorkItem = nil
        manualScrollIdleDeadline = 0
        guard isUserScrolling else { return }
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        isUserScrolling = false

        currentAutoScrollY = scrollView.contentOffset.y
        scrollSpring.setGoal(Double(currentAutoScrollY), replacePosition: true)
        scrollSpring.setGoal(Double(targetScrollOffsetY))
        glideToY = .nan
        if let layout = docLayout {
            rippleScroll.clear(at: currentAutoScrollY, lineCount: layout.lines.count)
        }
        isAutoScrollAnimating = true
        pausedSettleUntil = CACurrentMediaTime() + 1.1
        virtualizeVisibleLines(animatedStyle: true, standardMode: isEffectiveStandardMode())
        applyDepthBlurToMountedLines(animated: true)
        wakeDisplayLinkIfNeeded()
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
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            if let layout = docLayout {
                rippleScroll.clear(at: scrollView.contentOffset.y, lineCount: layout.lines.count)
            }
            for (idx, lineView) in mountedLines {
                let pushY: CGFloat = idx >= activeBreakBeforeLine ? activeBreakPushHeight : 0
                lineView.applyDynamicVerticalShift(pushY)
            }
            virtualizeVisibleLines(animatedStyle: true, standardMode: isEffectiveStandardMode())
            applyDepthBlurToMountedLines(animated: true)
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if abs(scrollView.contentOffset.x) > 0.01 {
            scrollView.contentOffset.x = 0
        }
        if isUserScrolling || currentDocument?.syncType == SGSpicySyncType.none {
            virtualizeVisibleLines(animatedStyle: false, standardMode: isEffectiveStandardMode())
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
        if !attributionLabel.isHidden && attributionLabel.frame.contains(pt) {
            return
        }
        let halfGap = currentLineGap * 0.5

        for (idx, lineView) in mountedLines {
            let l = layout.lines[idx]
            let vTop = visualTop(for: idx, in: layout)
            let hitRect = CGRect(x: 0, y: vTop - halfGap, width: layout.width, height: l.height + currentLineGap)
            if hitRect.contains(pt) {
                let targetMs = doc.lines[idx].startTimeMs
                UIView.animate(withDuration: 0.12) {
                    lineView.alpha = 1.0
                }
                hostDelegate?.spicyLyricsDidTriggerHaptic()
                hostDelegate?.spicyLyricsDidTapSeek(toMs: targetMs)

                predictedClockMs = Double(targetMs)
                lastReportedRawMs = targetMs
                autoResumeWorkItem?.cancel()
                autoResumeWorkItem = nil
                manualScrollIdleDeadline = 0
                scrollView.setContentOffset(scrollView.contentOffset, animated: false)
                isUserScrolling = false
                currentAutoScrollY = scrollView.contentOffset.y
                scrollSpring.setGoal(Double(currentAutoScrollY), replacePosition: true)
                glideToY = .nan
                rippleScroll.clear(at: currentAutoScrollY, lineCount: layout.lines.count)
                let standard = isEffectiveStandardMode()
                updateBreakProgress(nowMs: Double(targetMs), dt: 1.0 / 60.0, standardMode: standard)
                evaluateActiveLines(nowMs: Double(targetMs), initialSnap: false, standardMode: standard)
                isAutoScrollAnimating = true
                pausedSettleUntil = CACurrentMediaTime() + 1.1
                wakeDisplayLinkIfNeeded()
                return
            }
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, let doc = currentDocument, let layout = docLayout else { return }
        let pt = recognizer.location(in: scrollView)
        if !attributionLabel.isHidden && attributionLabel.frame.contains(pt) {
            return
        }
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
