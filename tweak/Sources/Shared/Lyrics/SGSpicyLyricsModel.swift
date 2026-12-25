// Unified Lyric Data Model for the native Swift Spicy Lyrics engine.
// Supports syllable/word-timed (TTML & Spicy/Apple Music/Unison/BiniLyrics/Richsync JSON),
// line-timed (LRC / subtitles), and plain static lyrics, with duet opposite-alignment
// (agent="v2" / "v1000" / "v2000") and tucked/parenthesized background vocal tracks (x-bg).

import Foundation
import UIKit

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
    @objc public let uploaderName: String?
    @objc public let uploaderURL: String?
    @objc public let makerName: String?
    @objc public let makerURL: String?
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

    @objc public var hasUploadAttributionLinks: Bool {
        let hasUp = (uploaderName?.isEmpty == false)
        let hasMk = (makerName?.isEmpty == false)
        return hasUp || hasMk
    }

    @objc public convenience init(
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
        self.init(
            trackURI: trackURI,
            sourceId: sourceId,
            sourceName: sourceName,
            syncType: syncType,
            lines: lines,
            songwriters: songwriters,
            mapperCredit: mapperCredit,
            uploaderName: nil,
            uploaderURL: nil,
            makerName: nil,
            makerURL: nil,
            isInstrumental: isInstrumental,
            isrc: isrc,
            title: title,
            artist: artist,
            album: album
        )
    }

    @objc public init(
        trackURI: String,
        sourceId: String,
        sourceName: String,
        syncType: SGSpicySyncType,
        lines: [SGSpicyLyricLine],
        songwriters: [String],
        mapperCredit: String?,
        uploaderName: String?,
        uploaderURL: String?,
        makerName: String?,
        makerURL: String?,
        isInstrumental: Bool,
        isrc: String?,
        title: String?,
        artist: String?,
        album: String?
    ) {
        self.trackURI = trackURI
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.syncType = syncType
        self.lines = lines
        self.songwriters = songwriters
        self.mapperCredit = mapperCredit?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.uploaderName = uploaderName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.uploaderURL = uploaderURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.makerName = makerName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.makerURL = makerURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.isInstrumental = isInstrumental
        self.isrc = isrc?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.title = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.album = album?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        super.init()
    }

    private static func providerBaseAttribution(sourceId: String, sourceName: String) -> String {
        switch sourceId.lowercased() {
        case "local":
            return "Synced via Local Custom TTML"
        case "unison":
            return "Synced via Unison"
        case "amll":
            return "Synced via AMLL TTML DB"
        case "apple_music", "applemusic", "apple music":
            return "Synced by Apple Music"
        case "spicy", "spicy_lyrics":
            return "Synced via Spicy Lyrics"
        case "lrcred":
            return "Synced via LRC.RED (lrc.red)"
        case "lyricsplus":
            return "Synced via Lyrics+"
        case "lastwave":
            return "Synced via LastWave (clashgram.org)"
        case "betterlyrics":
            return "Synced via BetterLyrics"
        case "binilyrics":
            return "Synced via BiniLyrics"
        case "musixmatch":
            return "Synced via Musixmatch"
        case "netease":
            return "Synced via NetEase"
        case "qrc":
            return "Synced via QQ Music"
        case "krc":
            return "Synced via Kugou"
        case "lrclib":
            return "Synced via LRCLIB"
        case "spotify":
            return "Synced via Spotify"
        default:
            let label = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
            return label.isEmpty ? "Synced via Prism" : "Synced via \(label)"
        }
    }

    private static func safeHTTPURL(from raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    @objc public static func formatAttribution(
        sourceId: String,
        sourceName: String,
        mapperCredit: String?,
        songwriters: [String] = []
    ) -> String {
        var parts: [String] = [providerBaseAttribution(sourceId: sourceId, sourceName: sourceName)]
        if let mapper = mapperCredit?.trimmingCharacters(in: .whitespacesAndNewlines), !mapper.isEmpty {
            if mapper.lowercased().hasPrefix("mapped by") || mapper.lowercased().hasPrefix("synced by") {
                parts.append(mapper)
            } else {
                parts.append("Mapped by \(mapper)")
            }
        }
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
        if hasUploadAttributionLinks {
            var parts: [String] = [SGSpicyLyricDocument.providerBaseAttribution(sourceId: sourceId, sourceName: sourceName)]
            if let uploader = uploaderName, !uploader.isEmpty {
                parts.append("Uploaded by \(uploader)")
            }
            if let maker = makerName, !maker.isEmpty {
                parts.append("Made by \(maker)")
            }
            let writers = songwriters
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !writers.isEmpty {
                return "Written by " + writers.joined(separator: ", ") + "\n" + parts.joined(separator: " · ")
            }
            return parts.joined(separator: " · ")
        }
        return SGSpicyLyricDocument.formatAttribution(
            sourceId: sourceId,
            sourceName: sourceName,
            mapperCredit: mapperCredit,
            songwriters: songwriters
        )
    }

    @objc public var attributionFooterAttributedText: NSAttributedString {
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: UIColor(white: 1.0, alpha: 0.46),
        ]
        let out = NSMutableAttributedString()
        let writers = songwriters
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !writers.isEmpty {
            out.append(NSAttributedString(string: "Written by " + writers.joined(separator: ", ") + "\n", attributes: baseAttrs))
        }

        out.append(NSAttributedString(string: SGSpicyLyricDocument.providerBaseAttribution(sourceId: sourceId, sourceName: sourceName), attributes: baseAttrs))

        func appendLinkedCredit(prefix: String, name: String, rawURL: String?) {
            out.append(NSAttributedString(string: " · \(prefix) ", attributes: baseAttrs))
            var attrs = baseAttrs
            if let url = SGSpicyLyricDocument.safeHTTPURL(from: rawURL) {
                attrs[.link] = url
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attrs[.foregroundColor] = UIColor(white: 1.0, alpha: 0.68)
            }
            out.append(NSAttributedString(string: name, attributes: attrs))
        }

        if hasUploadAttributionLinks {
            if let uploader = uploaderName, !uploader.isEmpty {
                appendLinkedCredit(prefix: "Uploaded by", name: uploader, rawURL: uploaderURL)
            }
            if let maker = makerName, !maker.isEmpty {
                appendLinkedCredit(prefix: "Made by", name: maker, rawURL: makerURL)
            }
        } else if let mapper = mapperCredit?.trimmingCharacters(in: .whitespacesAndNewlines), !mapper.isEmpty {
            let text = (mapper.lowercased().hasPrefix("mapped by") || mapper.lowercased().hasPrefix("synced by"))
                ? mapper
                : "Mapped by \(mapper)"
            out.append(NSAttributedString(string: " · \(text)", attributes: baseAttrs))
        }
        return out
    }
}

internal extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
