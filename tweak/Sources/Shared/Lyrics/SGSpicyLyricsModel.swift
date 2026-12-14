// Unified Lyric Data Model for the native Swift Spicy Lyrics engine.
// Supports syllable/word-timed (TTML & Spicy/Apple Music/Unison/BiniLyrics/Richsync JSON),
// line-timed (LRC / subtitles), and plain static lyrics, with duet opposite-alignment
// (agent="v2" / "v1000" / "v2000") and tucked/parenthesized background vocal tracks (x-bg).

import Foundation

@objc public enum SGSpicySyncType: Int, Codable {
    case syllable = 0   // Word / syllable timestamps (matches SGKaraokeTimingWords)
    case line = 1       // Line timestamps only (matches SGKaraokeTimingLine)
    case none = 2       // Static untimed text (matches SGKaraokeTimingNone)
}

@objc(SGSpicySyllable)
public final class SGSpicySyllable: NSObject, Codable {
    @objc public let text: String
    @objc public let startTimeMs: Int
    @objc public let endTimeMs: Int
    /// True when this syllable continues directly into the next syllable of the same word without whitespace.
    @objc public let isPartOfWord: Bool
    /// True when no whitespace separates this syllable from the preceding syllable.
    @objc public let joinedToPrevious: Bool
    @objc public let romanizedText: String?

    @objc public var durationMs: Int {
        max(0, endTimeMs - startTimeMs)
    }

    /// Sustained notes receive a subtle additive text glow in the Spicy Lyrics renderer.
    @objc public var isSustained: Bool {
        let duration = durationMs
        guard duration >= 720 else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
    }

    @objc public init(
        text: String,
        startTimeMs: Int,
        endTimeMs: Int,
        isPartOfWord: Bool = false,
        joinedToPrevious: Bool = false,
        romanizedText: String? = nil
    ) {
        self.text = text
        self.startTimeMs = max(0, startTimeMs)
        self.endTimeMs = max(self.startTimeMs, endTimeMs)
        self.isPartOfWord = isPartOfWord
        self.joinedToPrevious = joinedToPrevious
        self.romanizedText = romanizedText
        super.init()
    }
}

@objc(SGSpicyVocalGroup)
public final class SGSpicyVocalGroup: NSObject, Codable {
    @objc public let syllables: [SGSpicySyllable]
    @objc public let startTimeMs: Int
    @objc public let endTimeMs: Int
    @objc public let isBackground: Bool
    @objc public let romanizedSyllables: [SGSpicySyllable]
    @objc public let romanizedPlain: String?
    @objc public let translation: String?
    @objc public let plainText: String

    @objc public init(
        syllables: [SGSpicySyllable],
        startTimeMs: Int,
        endTimeMs: Int,
        isBackground: Bool = false,
        romanizedSyllables: [SGSpicySyllable] = [],
        romanizedPlain: String? = nil,
        translation: String? = nil
    ) {
        self.syllables = syllables
        let computedStart = startTimeMs >= 0 ? startTimeMs : (syllables.first?.startTimeMs ?? 0)
        let computedEnd = max(computedStart, endTimeMs >= computedStart ? endTimeMs : (syllables.last?.endTimeMs ?? computedStart))
        self.startTimeMs = computedStart
        self.endTimeMs = computedEnd
        self.isBackground = isBackground
        self.romanizedSyllables = romanizedSyllables
        self.romanizedPlain = romanizedPlain
        self.translation = translation
        self.plainText = SGSpicyVocalGroup.assembleText(from: syllables)
        super.init()
    }

    public static func assembleText(from syllables: [SGSpicySyllable]) -> String {
        guard !syllables.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(syllables.count * 5)
        for (idx, syl) in syllables.enumerated() {
            if idx > 0 && !syl.joinedToPrevious && !syllables[idx - 1].isPartOfWord {
                out.append(" ")
            }
            out.append(syl.text)
        }
        return out
    }
}

@objc(SGSpicyLyricLine)
public final class SGSpicyLyricLine: NSObject, Codable {
    @objc public let startTimeMs: Int
    @objc public let endTimeMs: Int
    @objc public let syncType: SGSpicySyncType
    @objc public let agent: String?
    @objc public let isOppositeAligned: Bool
    @objc public let isBackgroundLine: Bool
    @objc public let lead: SGSpicyVocalGroup
    @objc public let backgrounds: [SGSpicyVocalGroup]

    @objc public var sungEndTimeMs: Int {
        var latest = max(endTimeMs, lead.endTimeMs)
        for bg in backgrounds where bg.endTimeMs > latest {
            latest = bg.endTimeMs
        }
        return latest
    }

    @objc public var translation: String? {
        lead.translation
    }

    @objc public var plainText: String {
        lead.plainText
    }

    @objc public init(
        startTimeMs: Int,
        endTimeMs: Int,
        syncType: SGSpicySyncType,
        agent: String? = nil,
        isOppositeAligned: Bool = false,
        isBackgroundLine: Bool = false,
        lead: SGSpicyVocalGroup,
        backgrounds: [SGSpicyVocalGroup] = []
    ) {
        self.startTimeMs = max(0, startTimeMs)
        self.endTimeMs = max(self.startTimeMs, endTimeMs)
        self.syncType = syncType
        self.agent = agent
        self.isOppositeAligned = isOppositeAligned
        self.isBackgroundLine = isBackgroundLine
        self.lead = lead
        self.backgrounds = backgrounds
        super.init()
    }
}

@objc(SGSpicyLyricDocument)
public final class SGSpicyLyricDocument: NSObject, Codable {
    @objc public let trackURI: String
    @objc public let sourceId: String
    @objc public let sourceName: String
    @objc public let syncType: SGSpicySyncType
    @objc public let lines: [SGSpicyLyricLine]
    @objc public let songwriters: [String]
    @objc public let mapperCredit: String?
    @objc public let isInstrumental: Bool
    @objc public let isrc: String?
    @objc public let title: String?
    @objc public let artist: String?
    @objc public let album: String?

    @objc public var hasPronunciation: Bool {
        for line in lines {
            if !line.lead.romanizedSyllables.isEmpty || (line.lead.romanizedPlain?.isEmpty == false) {
                return true
            }
            for bg in line.backgrounds where !bg.romanizedSyllables.isEmpty || (bg.romanizedPlain?.isEmpty == false) {
                return true
            }
        }
        return false
    }

    @objc public var hasTranslation: Bool {
        lines.contains { ($0.lead.translation?.isEmpty == false) }
    }

    @objc public init(
        trackURI: String,
        sourceId: String,
        sourceName: String,
        syncType: SGSpicySyncType,
        lines: [SGSpicyLyricLine],
        songwriters: [String] = [],
        mapperCredit: String? = nil,
        isInstrumental: Bool = false,
        isrc: String? = nil,
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil
    ) {
        self.trackURI = trackURI
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.syncType = syncType
        self.lines = lines
        self.songwriters = songwriters
        self.mapperCredit = mapperCredit?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.isInstrumental = isInstrumental
        self.isrc = isrc?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.title = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.album = album?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        super.init()
    }

    @objc public static func formatAttribution(
        sourceId: String,
        sourceName: String,
        mapperCredit: String?,
        songwriters: [String] = []
    ) -> String {
        let base: String
        switch sourceId.lowercased() {
        case "local":
            base = "Synced via Local Custom TTML"
        case "unison":
            base = "Synced via Unison"
        case "amll":
            base = "Synced via AMLL TTML DB"
        case "apple_music", "applemusic", "apple music":
            base = "Synced by Apple Music"
        case "spicy":
            base = "Synced via Spicy Lyrics"
        case "binilyrics":
            base = "Synced via BiniLyrics"
        case "musixmatch":
            base = "Synced via Musixmatch"
        case "netease":
            base = "Synced via NetEase"
        case "lrclib":
            base = "Synced via LRCLIB"
        case "spotify":
            base = "Synced via Spotify"
        default:
            let label = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
            base = label.isEmpty ? "Synced via Prism" : "Synced via \(label)"
        }

        var parts: [String] = [base]
        if let mapper = mapperCredit?.trimmingCharacters(in: .whitespacesAndNewlines), !mapper.isEmpty {
            if mapper.lowercased().hasPrefix("mapped by") || mapper.lowercased().hasPrefix("synced by") {
                parts.append(mapper)
            } else {
                parts.append("Mapped by \(mapper)")
            }
        }
        parts.append("Spicy Lyrics Mobile")
        if !songwriters.isEmpty {
            let writers = songwriters
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !writers.isEmpty {
                return "Written by " + writers.joined(separator: ", ") + "\n" + parts.joined(separator: " · ")
            }
        }
        return parts.joined(separator: " · ")
    }

    @objc public var attributionFooterText: String {
        SGSpicyLyricDocument.formatAttribution(
            sourceId: sourceId,
            sourceName: sourceName,
            mapperCredit: mapperCredit,
            songwriters: songwriters
        )
    }
}

internal extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
