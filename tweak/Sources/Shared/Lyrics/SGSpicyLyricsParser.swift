// Unified Swift TTML, JSON (Spicy Lyrics, Apple Music / Paxsenix, Unison, BiniLyrics,
// Musixmatch Richsync, Spotify color-lyrics), LRC (line & enhanced word-level), and Plain parser.

import Foundation

@objc(SGSpicyLyricsParser)
public final class SGSpicyLyricsParser: NSObject {

    // MARK: - Clock & Script Helpers

    private static let unspacedCharacterSet: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: Unicode.Scalar(0x3000)!...Unicode.Scalar(0x303F)!) // CJK punctuation
        set.insert(charactersIn: Unicode.Scalar(0x3040)!...Unicode.Scalar(0x30FF)!) // Hiragana & Katakana
        set.insert(charactersIn: Unicode.Scalar(0x3400)!...Unicode.Scalar(0x4DBF)!) // CJK Ext A
        set.insert(charactersIn: Unicode.Scalar(0x4E00)!...Unicode.Scalar(0x9FFF)!) // CJK Unified
        set.insert(charactersIn: Unicode.Scalar(0xAC00)!...Unicode.Scalar(0xD7A3)!) // Hangul syllables
        set.insert(charactersIn: Unicode.Scalar(0xF900)!...Unicode.Scalar(0xFAFF)!) // CJK Compatibility
        set.insert(charactersIn: Unicode.Scalar(0xFF66)!...Unicode.Scalar(0xFF9D)!) // Halfwidth Katakana
        return set
    }()

    @objc public static func containsUnspacedScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { unspacedCharacterSet.contains($0) }
    }

    public static func isParenthesizedVocal(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return false }
        let pairs: [(Character, Character)] = [("(", ")"), ("（", "）")]
        for (open, close) in pairs {
            if trimmed.first == open && trimmed.last == close {
                // Ensure the outer pair wraps the whole phrase rather than "(a) and (b)"
                var depth = 0
                var closedBeforeEnd = false
                let chars = Array(trimmed)
                for i in 0..<chars.count {
                    if chars[i] == open { depth += 1 }
                    else if chars[i] == close {
                        depth -= 1
                        if depth == 0 && i < chars.count - 1 {
                            closedBeforeEnd = true
                            break
                        }
                    }
                }
                if !closedBeforeEnd && depth == 0 {
                    return true
                }
            }
        }
        return false
    }

    /// Parses TTML clock expressions: "0:13.148", "01:02:03.456", "13.148", "13.5s", "500ms".
    /// Returns -1 when invalid.
    @objc public static func parseClockMs(_ raw: String?) -> Int {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return -1
        }
        text = text.replacingOccurrences(of: ",", with: ".")
        var scale: Double = 1000.0
        if text.lowercased().hasSuffix("ms") {
            scale = 1.0
            text.removeLast(2)
        } else if text.lowercased().hasSuffix("h") {
            scale = 3_600_000.0
            text.removeLast(1)
        } else if text.lowercased().hasSuffix("m") {
            scale = 60_000.0
            text.removeLast(1)
        } else if text.lowercased().hasSuffix("s") {
            scale = 1000.0
            text.removeLast(1)
        }

        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return -1 }
        var total: Double = 0
        for part in parts {
            guard !part.isEmpty, let value = Double(part), value >= 0, value.isFinite else {
                return -1
            }
            total = total * 60.0 + value
        }
        let ms = total * (parts.count > 1 ? 1000.0 : scale)
        return Int( ms.rounded() )
    }

    private static func bareAlphanumeric(_ text: String) -> String {
        var out = ""
        for scalar in text.lowercased().unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    private static func isBreakText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "♪" || trimmed == "♫"
    }

    // MARK: - Word & Syllable Estimation for Line-Synced Lyrics

    private static func letterWeight(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            if unspacedCharacterSet.contains(scalar) {
                count += 3
            } else if CharacterSet.alphanumerics.contains(scalar) {
                count += 1
            }
        }
        return count
    }

    public static func tokenizePieces(_ lineText: String) -> [(text: String, joinedToPrev: Bool, isPartOfWord: Bool)] {
        var rawPieces: [(text: String, joined: Bool)] = []
        let tokens = lineText.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        for token in tokens {
            let firstIndex = rawPieces.count
            if !containsUnspacedScript(token) {
                rawPieces.append((token, false))
            } else {
                var run = ""
                for ch in token {
                    let isCJK = ch.unicodeScalars.contains { unspacedCharacterSet.contains($0) }
                    if !isCJK {
                        run.append(ch)
                    } else {
                        if !run.isEmpty {
                            rawPieces.append((run, false))
                            run = ""
                        }
                        rawPieces.append((String(ch), false))
                    }
                }
                if !run.isEmpty {
                    rawPieces.append((run, false))
                }
            }
            if rawPieces.count > firstIndex + 1 {
                for idx in (firstIndex + 1)..<rawPieces.count {
                    rawPieces[idx].joined = true
                }
            }
        }

        guard !rawPieces.isEmpty else { return [] }
        return rawPieces.enumerated().map { idx, item in
            let nextJoined = (idx + 1 < rawPieces.count) ? rawPieces[idx + 1].joined : false
            return (item.text, item.joined, nextJoined)
        }
    }

    public static func estimateSyllables(
        text: String,
        startMs: Int,
        explicitEndMs: Int?,
        gapToNextMs: Int
    ) -> (syllables: [SGSpicySyllable], endMs: Int) {
        let pieces = tokenizePieces(text)
        guard !pieces.isEmpty else { return ([], startMs) }

        var totalLetters = 0
        var totalWeight = 0
        var weights: [Int] = []
        weights.reserveCapacity(pieces.count)

        for piece in pieces {
            let l = letterWeight(piece.text)
            totalLetters += l
            let w = l + 2
            totalWeight += w
            weights.append(w)
        }

        let estimatedDuration = 350 + totalLetters * 75
        let sungDuration: Int
        if let explicitEndMs, explicitEndMs > startMs {
            sungDuration = explicitEndMs - startMs
        } else if gapToNextMs > 0 {
            // Preserve true >= 2.2s instrumental gaps when no explicit break cue was authored.
            if gapToNextMs - estimatedDuration >= 2200 {
                sungDuration = max(estimatedDuration, min(Int(Double(estimatedDuration) * 1.18), gapToNextMs - 2200))
            } else {
                let minGap = Int(Double(gapToNextMs) * 0.6)
                let maxStretch = Int(Double(estimatedDuration) * 1.8)
                sungDuration = min(gapToNextMs, min(maxStretch, max(minGap, estimatedDuration)))
            }
        } else {
            sungDuration = estimatedDuration
        }

        var cursor = Double(startMs)
        var syllables: [SGSpicySyllable] = []
        syllables.reserveCapacity(pieces.count)
        for (idx, piece) in pieces.enumerated() {
            let s = Int(cursor.rounded())
            let delta = totalWeight > 0 ? (Double(sungDuration) * Double(weights[idx]) / Double(totalWeight)) : 0
            cursor += delta
            let e = max(s, Int(cursor.rounded()))
            syllables.append(SGSpicySyllable(
                text: piece.text,
                startTimeMs: s,
                endTimeMs: e,
                isPartOfWord: piece.isPartOfWord,
                joinedToPrevious: piece.joinedToPrev
            ))
        }
        let finalEnd = max(startMs + sungDuration, syllables.last?.endTimeMs ?? startMs)
        return (syllables, finalEnd)
    }

    // MARK: - Duet / Agent Opposite Alignment Resolution

    private struct RawLineDraft {
        var startMs: Int
        var endMs: Int
        var syncType: SGSpicySyncType
        var agent: String?
        var explicitOpposite: Bool?
        var isBackgroundLine: Bool
        var lead: SGSpicyVocalGroup
        var backgrounds: [SGSpicyVocalGroup]
    }

    private static func buildAlignedLines(from drafts: [RawLineDraft], declaredAgents: [String]) -> [SGSpicyLyricLine] {
        guard !drafts.isEmpty else { return [] }

        var heardAgents: [String] = []
        for d in drafts {
            if let a = d.agent, !a.isEmpty, !heardAgents.contains(a) {
                heardAgents.append(a)
            }
        }
        let hasV1Declared = declaredAgents.contains { $0.caseInsensitiveCompare("v1") == .orderedSame }
        let allLinesAreV1000 = drafts.count >= 4 && drafts.allSatisfy { ($0.agent?.lowercased() == "v1000") } && !hasV1Declared && declaredAgents.count <= 1

        // Dynamic fallback when arbitrary agent names (e.g., "a"/"b" or "singer1"/"singer2") are used
        let hasStandardTags = heardAgents.contains {
            let low = $0.lowercased()
            return low == "v1" || low == "v2" || low == "v1000" || low == "v2000"
        }
        let secondaryDynamicAgent: String? = (!hasStandardTags && heardAgents.count >= 2) ? heardAgents[1] : nil

        return drafts.map { d in
            let opposite: Bool
            if let exp = d.explicitOpposite {
                opposite = exp
            } else if let rawAgent = d.agent?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAgent.isEmpty {
                let low = rawAgent.lowercased()
                if low == "v2" || low == "v2000" {
                    opposite = true
                } else if low == "v1000" {
                    opposite = !allLinesAreV1000
                } else if low == "v1" {
                    opposite = false
                } else if let sec = secondaryDynamicAgent {
                    opposite = (rawAgent == sec)
                } else {
                    opposite = false
                }
            } else {
                opposite = false
            }

            return SGSpicyLyricLine(
                startTimeMs: d.startMs,
                endTimeMs: d.endMs,
                syncType: d.syncType,
                agent: d.agent,
                isOppositeAligned: opposite,
                isBackgroundLine: d.isBackgroundLine,
                lead: d.lead,
                backgrounds: d.backgrounds
            )
        }
    }

    // MARK: - 0. Centralized CJK & English Instrumental Boilerplate Filter

    private static let cjkBoilerplatePhrases: [String] = [
        "此歌曲为没有填词的纯音乐",
        "纯音乐，请欣赏",
        "纯音乐，敬请欣赏",
        "纯音乐,请欣赏",
        "纯音乐,敬请欣赏",
        "该歌曲为纯音乐",
        "无歌词",
        "暂无歌词",
        "纯音乐请欣赏",
        "纯音乐敬请欣赏",
    ]

    private static let exactBoilerplateLowercased: Set<String> = [
        "instrumental",
        "no lyrics available",
        "no lyrics",
        "纯音乐",
    ]

    private static let metadataHeaderPrefixes: [String] = [
        "作词", "作曲", "编曲", "词:", "词：", "曲:", "曲：", "制作人", "混音", "录音", "演唱",
        "lyrics by", "composed by", "arranged by", "produced by", "ti:", "ar:", "al:", "by:",
    ]

    private static func stripBoilerplateNoise(_ raw: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "♪♫~～.。!！?？,，、:：;；-—–_()（）[]【】<>《》\"' ")
        )
        return raw.trimmingCharacters(in: trimSet)
    }

    @objc(isInstrumentalBoilerplateText:)
    public static func isInstrumentalBoilerplateText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\u{3000}", with: "")
        for phrase in cjkBoilerplatePhrases {
            if trimmed.contains(phrase) || compact.contains(phrase) {
                return true
            }
        }
        let cleaned = stripBoilerplateNoise(trimmed).lowercased()
        if exactBoilerplateLowercased.contains(cleaned) {
            return true
        }
        return false
    }

    private static func isCreditMetadataLine(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return true }
        for prefix in metadataHeaderPrefixes {
            if lower.hasPrefix(prefix) { return true }
        }
        return false
    }

    @objc(isBoilerplateDocument:)
    public static func isBoilerplateDocument(_ doc: SGSpicyLyricDocument?) -> Bool {
        guard let doc else { return false }
        if doc.isInstrumental { return false }
        if doc.lines.isEmpty { return true }
        var sawBoilerplate = false
        var realLyricLines = 0
        for line in doc.lines {
            let text = line.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || text == "♪" || text == "♫" { continue }
            if isInstrumentalBoilerplateText(text) {
                sawBoilerplate = true
                continue
            }
            if isCreditMetadataLine(text) { continue }
            realLyricLines += 1
        }
        // Reject when the document contains boilerplate and no real vocal lines (or only credits + boilerplate).
        if sawBoilerplate && realLyricLines == 0 {
            return true
        }
        // Also reject single-line boilerplate even if wrapped with track title metadata.
        if sawBoilerplate && doc.lines.count <= 3 && realLyricLines <= 1 {
            return true
        }
        return false
    }

    private static func rejectBoilerplate(_ doc: SGSpicyLyricDocument?) -> SGSpicyLyricDocument? {
        guard let doc else { return nil }
        return isBoilerplateDocument(doc) ? nil : doc
    }

    // MARK: - 1. TTML Parser (Apple Music, AMLL TTML DB, Unison, BiniLyrics, Custom TTML)

    @objc(parseTTML:trackURI:sourceId:sourceName:preferredTranslationLang:)
    public static func parseTTML(
        _ xml: String,
        trackURI: String,
        sourceId: String,
        sourceName: String,
        preferredTranslationLang: String?
    ) -> SGSpicyLyricDocument? {
        let trimmed = xml.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }

        let delegate = TTMLXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        _ = parser.parse()

        return rejectBoilerplate(delegate.finalizeDocument(
            trackURI: SGSpicyLyricsCache.canonicalTrackURI(trackURI),
            sourceId: sourceId,
            sourceName: sourceName,
            preferredTranslationLang: preferredTranslationLang
        ))
    }

    // MARK: - 2. JSON Parser (Spicy Lyrics, Paxsenix / Apple Music, Unison, Richsync, Spotify)

    @objc(parseJSON:trackURI:sourceId:sourceName:preferredTranslationLang:)
    public static func parseJSON(
        _ data: Data,
        trackURI: String,
        sourceId: String,
        sourceName: String,
        preferredTranslationLang: String?
    ) -> SGSpicyLyricDocument? {
        return rejectBoilerplate(parseJSONUnfiltered(
            data,
            trackURI: trackURI,
            sourceId: sourceId,
            sourceName: sourceName,
            preferredTranslationLang: preferredTranslationLang
        ))
    }

    private static func parseJSONUnfiltered(
        _ data: Data,
        trackURI: String,
        sourceId: String,
        sourceName: String,
        preferredTranslationLang: String?
    ) -> SGSpicyLyricDocument? {
        guard !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return nil
        }
        let canonicalURI = SGSpicyLyricsCache.canonicalTrackURI(trackURI)

        // Case A: Top-level JSON Array (e.g., Musixmatch richsync array or Paxsenix array)
        if let arr = root as? [[String: Any]] {
            if arr.first?["ts"] != nil || arr.first?["l"] != nil {
                return parseMusixmatchRichsyncArray(arr, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName)
            }
            if arr.first?["timestamp"] != nil || arr.first?["oppositeTurn"] != nil {
                return parsePaxsenixSyllableArray(arr, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName, mapperCredit: nil)
            }
        }

        guard let dict = root as? [String: Any] else { return nil }

        // Case B: Wrapped TTML or Paxsenix Apple Music response: { "content": "<tt ...>" }, { "lyrics": "<tt ...>" }, { "ttml": "<tt ...>" }, or { "content": [ ... ] }
        for ttmlKey in ["content", "ttml", "lyrics"] {
            if let ttmlStr = dict[ttmlKey] as? String, ttmlStr.contains("<tt") {
                if let doc = parseTTML(
                    ttmlStr,
                    trackURI: canonicalURI,
                    sourceId: sourceId,
                    sourceName: sourceName,
                    preferredTranslationLang: preferredTranslationLang
                ) {
                    return withFallbackMapper(doc, mapper: extractMapperCredit(from: dict))
                }
            }
        }
        if let contentArr = dict["content"] as? [[String: Any]] {
            let mapper = extractMapperCredit(from: dict)
            return parsePaxsenixSyllableArray(contentArr, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName, mapperCredit: mapper)
        }

        // Case C: Unison envelope: { "data": { "format": "ttml"|"lrc", "lyrics": "..." } }
        if let unisonData = dict["data"] as? [String: Any],
           let lyricsText = unisonData["lyrics"] as? String {
            let fmt = (unisonData["format"] as? String)?.lowercased() ?? ""
            let mapper = extractMapperCredit(from: unisonData) ?? extractMapperCredit(from: dict)
            if fmt == "ttml" || lyricsText.contains("<tt") {
                if let doc = parseTTML(lyricsText, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName, preferredTranslationLang: preferredTranslationLang) {
                    return withFallbackMapper(doc, mapper: mapper)
                }
            } else if fmt == "lrc" {
                if let doc = parseLRC(lyricsText, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName) {
                    return withFallbackMapper(doc, mapper: mapper)
                }
            }
        }

        // Case C2: Lyrics+ / KPOE JSON ({ "type": "Word"|"Line", "lyrics": [{ "time": ms, "duration": ms, "syllabus": [...] }], "metadata": {...} })
        if let kpoeLines = dict["lyrics"] as? [[String: Any]] {
            if let doc = parseKPOELyricsDict(dict, linesArray: kpoeLines, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName) {
                return doc
            }
        }

        // Case C3: LastWave JSON ({ "syncType": "word"|"line", "lines": [{ "start": ms, "end": ms, "words": [...] }] }) or LRCLIB-style syncedLyrics
        if let lwLines = dict["lines"] as? [[String: Any]],
           let firstLine = lwLines.first,
           (firstLine["words"] != nil || (firstLine["start"] != nil && firstLine["text"] != nil)) {
            if let doc = parseLastWaveDict(dict, linesArray: lwLines, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName) {
                return doc
            }
        }
        if let syncedLRC = dict["syncedLyrics"] as? String, !syncedLRC.isEmpty {
            if let doc = parseLRC(syncedLRC, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName) {
                return withFallbackMapper(doc, mapper: extractMapperCredit(from: dict))
            }
        }

        // Case D: Spicy Lyrics JSON schema ({ "Type"|"type": "Syllable"|"Line"|"Static", "Content"|"lines": [...] })
        if dict["Type"] != nil || dict["type"] != nil || dict["Content"] != nil {
            if let doc = parseSpicySchemaDict(dict, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName) {
                return doc
            }
        }

        // Case E: Spotify color-lyrics JSON ({ "lyrics": { "syncType": "...", "lines": [...] } }) or top-level { "syncType": "...", "lines": [...] }
        let spotifyContainer = (dict["lyrics"] as? [String: Any]) ?? dict
        if let rawLines = spotifyContainer["lines"] as? [[String: Any]] {
            // Check if lines are Spicy-style (with "Lead" or "OppositeAligned")
            if rawLines.first?["Lead"] != nil || rawLines.first?["OppositeAligned"] != nil || rawLines.first?["StartTime"] != nil {
                return parseSpicySchemaDict(dict, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName)
            }
            return parseSpotifyColorLyricsDict(spotifyContainer, trackURI: canonicalURI, sourceId: sourceId, sourceName: sourceName)
        }

        return nil
    }

    // MARK: - 3. LRC Parser (Standard [mm:ss.xx] & Enhanced Word-Level <mm:ss.xx>)

    private static let lrcLineStampRegex = try? NSRegularExpression(pattern: "\\[(\\d{1,3}):(\\d{1,2})(?:[.:](\\d{1,3}))?\\]")
    private static let lrcWordStampRegex = try? NSRegularExpression(pattern: "<(\\d{1,3}):(\\d{1,2})(?:[.:](\\d{1,3}))?>")
    private static let lrcMetaByRegex = try? NSRegularExpression(pattern: "^\\[(?:by|author|re|tool):\\s*([^\\]]+)\\]$", options: [.caseInsensitive])

    @objc(parseLRC:trackURI:sourceId:sourceName:)
    public static func parseLRC(
        _ lrc: String,
        trackURI: String,
        sourceId: String,
        sourceName: String
    ) -> SGSpicyLyricDocument? {
        guard !lrc.isEmpty else { return nil }
        let canonicalURI = SGSpicyLyricsCache.canonicalTrackURI(trackURI)

        let lineStampRegex = Self.lrcLineStampRegex
        let wordStampRegex = Self.lrcWordStampRegex
        let metaByRegex = Self.lrcMetaByRegex

        var mapperCredit: String?
        struct StampedRow {
            let startMs: Int
            let rawBody: String
        }
        var stampedRows: [StampedRow] = []

        for rawRow in lrc.components(separatedBy: .newlines) {
            let trimmedRow = rawRow.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRow.isEmpty else { continue }

            if mapperCredit == nil,
               let mMatch = metaByRegex?.firstMatch(in: trimmedRow, range: NSRange(trimmedRow.startIndex..., in: trimmedRow)),
               let valRange = Range(mMatch.range(at: 1), in: trimmedRow) {
                let candidate = String(trimmedRow[valRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    mapperCredit = candidate
                }
            }

            guard let lineStampRegex else { continue }
            let nsRow = rawRow as NSString
            let matches = lineStampRegex.matches(in: rawRow, range: NSRange(location: 0, length: nsRow.length))
            var cursorEnd = 0
            var timestamps: [Int] = []
            for m in matches {
                if m.range.location != cursorEnd { break }
                cursorEnd = m.range.location + m.range.length
                timestamps.append(extractLRCMs(nsRow: nsRow, match: m))
            }
            guard !timestamps.isEmpty else { continue }
            let body = nsRow.substring(from: cursorEnd).trimmingCharacters(in: .whitespaces)
            for ts in timestamps {
                stampedRows.append(StampedRow(startMs: ts, rawBody: body))
            }
        }

        guard !stampedRows.isEmpty else { return nil }
        stampedRows.sort { $0.startMs < $1.startMs }

        var drafts: [RawLineDraft] = []
        var hasAnyWordSync = false

        for i in 0..<stampedRows.count {
            let row = stampedRows[i]
            let nextStart = (i + 1 < stampedRows.count) ? stampedRows[i + 1].startMs : 0
            let gap = max(0, nextStart - row.startMs)
            var body = row.rawBody
            if isBreakText(body) { continue }

            // Check optional duet prefix in LRC ("v1:", "v2:", "M:", "F:", "D:")
            var agent: String?
            if body.lowercased().hasPrefix("v1:") {
                agent = "v1"
                body = String(body.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if body.lowercased().hasPrefix("v2:") {
                agent = "v2"
                body = String(body.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if body.lowercased().hasPrefix("v1000:") {
                agent = "v1000"
                body = String(body.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            }

            if isBreakText(body) { continue }

            // Check Enhanced LRC word tags (<mm:ss.xx>)
            let nsBody = body as NSString
            let wordMatches = wordStampRegex?.matches(in: body, range: NSRange(location: 0, length: nsBody.length)) ?? []
            if !wordMatches.isEmpty {
                var syllables: [SGSpicySyllable] = []
                for wIdx in 0..<wordMatches.count {
                    let wm = wordMatches[wIdx]
                    let wStart = extractLRCMs(nsRow: nsBody, match: wm)
                    let textFrom = wm.range.location + wm.range.length
                    let textTo = (wIdx + 1 < wordMatches.count) ? wordMatches[wIdx + 1].range.location : nsBody.length
                    let rawChunk = nsBody.substring(with: NSRange(location: textFrom, length: max(0, textTo - textFrom)))
                    let nextTime = (wIdx + 1 < wordMatches.count)
                        ? extractLRCMs(nsRow: nsBody, match: wordMatches[wIdx + 1])
                        : (nextStart > wStart ? min(nextStart, wStart + 1200) : wStart + 500)
                    let trimmedChunk = rawChunk.trimmingCharacters(in: .whitespaces)
                    guard !trimmedChunk.isEmpty else { continue }
                    let leadingSpace = rawChunk.first?.isWhitespace == true
                    let trailingSpace = rawChunk.last?.isWhitespace == true
                    let joinedToPrev = !syllables.isEmpty && !leadingSpace && (syllables.last?.isPartOfWord == true)
                    let isPartOfWord = (wIdx + 1 < wordMatches.count) && !trailingSpace
                    syllables.append(SGSpicySyllable(
                        text: trimmedChunk,
                        startTimeMs: wStart,
                        endTimeMs: max(wStart, nextTime),
                        isPartOfWord: isPartOfWord,
                        joinedToPrevious: joinedToPrev
                    ))
                }
                if !syllables.isEmpty {
                    hasAnyWordSync = true
                    let plain = SGSpicyVocalGroup.assembleText(from: syllables)
                    let isBg = isParenthesizedVocal(plain)
                    let group = SGSpicyVocalGroup(
                        syllables: syllables,
                        startTimeMs: min(row.startMs, syllables.first!.startTimeMs),
                        endTimeMs: syllables.last!.endTimeMs,
                        isBackground: isBg
                    )
                    drafts.append(RawLineDraft(
                        startMs: group.startTimeMs,
                        endMs: group.endTimeMs,
                        syncType: .syllable,
                        agent: agent,
                        explicitOpposite: nil,
                        isBackgroundLine: isBg,
                        lead: group,
                        backgrounds: []
                    ))
                    continue
                }
            }

            let isBg = isParenthesizedVocal(body)
            let est = estimateSyllables(text: body, startMs: row.startMs, explicitEndMs: nil, gapToNextMs: gap)
            guard !est.syllables.isEmpty else { continue }
            let group = SGSpicyVocalGroup(
                syllables: est.syllables,
                startTimeMs: row.startMs,
                endTimeMs: est.endMs,
                isBackground: isBg
            )
            drafts.append(RawLineDraft(
                startMs: row.startMs,
                endMs: est.endMs,
                syncType: .line,
                agent: agent,
                explicitOpposite: nil,
                isBackgroundLine: isBg,
                lead: group,
                backgrounds: []
            ))
        }

        let lines = buildAlignedLines(from: drafts, declaredAgents: [])
        guard !lines.isEmpty else { return nil }
        return rejectBoilerplate(SGSpicyLyricDocument(
            trackURI: canonicalURI,
            sourceId: sourceId,
            sourceName: sourceName,
            syncType: hasAnyWordSync ? .syllable : .line,
            lines: lines,
            mapperCredit: mapperCredit
        ))
    }

    // MARK: - 4. Plain Static Text Parser

    @objc(parsePlain:trackURI:sourceId:sourceName:)
    public static func parsePlain(
        _ plain: String,
        trackURI: String,
        sourceId: String,
        sourceName: String
    ) -> SGSpicyLyricDocument? {
        let canonicalURI = SGSpicyLyricsCache.canonicalTrackURI(trackURI)
        var lines: [SGSpicyLyricLine] = []
        for rawRow in plain.components(separatedBy: .newlines) {
            let trimmed = rawRow.trimmingCharacters(in: .whitespacesAndNewlines)
            if isBreakText(trimmed) { continue }
            let pieces = tokenizePieces(trimmed)
            guard !pieces.isEmpty else { continue }
            let syllables = pieces.map {
                SGSpicySyllable(text: $0.text, startTimeMs: 0, endTimeMs: 0, isPartOfWord: $0.isPartOfWord, joinedToPrevious: $0.joinedToPrev)
            }
            let isBg = isParenthesizedVocal(trimmed)
            let group = SGSpicyVocalGroup(syllables: syllables, startTimeMs: 0, endTimeMs: 0, isBackground: isBg)
            lines.append(SGSpicyLyricLine(
                startTimeMs: 0,
                endTimeMs: 0,
                syncType: .none,
                isBackgroundLine: isBg,
                lead: group
            ))
        }
        guard !lines.isEmpty else { return nil }
        return rejectBoilerplate(SGSpicyLyricDocument(
            trackURI: canonicalURI,
            sourceId: sourceId,
            sourceName: sourceName,
            syncType: .none,
            lines: lines
        ))
    }

    // MARK: - JSON Sub-Parsers

    private static func extractLRCMs(nsRow: NSString, match: NSTextCheckingResult) -> Int {
        let mins = Int(nsRow.substring(with: match.range(at: 1))) ?? 0
        let secs = Int(nsRow.substring(with: match.range(at: 2))) ?? 0
        var frac = 0
        let fracRange = match.range(at: 3)
        if fracRange.location != NSNotFound {
            let digits = nsRow.substring(with: fracRange)
            let val = Int(digits) ?? 0
            if digits.count == 1 { frac = val * 100 }
            else if digits.count == 2 { frac = val * 10 }
            else { frac = val }
        }
        return (mins * 60 + secs) * 1000 + frac
    }

    private static func extractMapperCredit(from dict: [String: Any]) -> String? {
        for key in ["mapper", "mapperCredit", "ttmlAuthorGithubLogin", "contributor", "author", "syncedBy", "createdBy"] {
            if let s = dict[key] as? String {
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
        }
        if let credits = dict["credits"] as? [String: Any] {
            return extractMapperCredit(from: credits)
        }
        return nil
    }

    private static func extractUploadAttribution(from dict: [String: Any]) -> (uploaderName: String?, uploaderURL: String?, makerName: String?, makerURL: String?) {
        let container = (dict["UploadAttribution"] as? [String: Any])
            ?? (dict["uploadAttribution"] as? [String: Any])
            ?? ((dict["metadata"] as? [String: Any])?["UploadAttribution"] as? [String: Any])
            ?? ((dict["metadata"] as? [String: Any])?["uploadAttribution"] as? [String: Any])
        guard let container else { return (nil, nil, nil, nil) }

        func parseCredit(_ raw: Any?) -> (String?, String?) {
            guard let entry = raw as? [String: Any] else { return (nil, nil) }
            let nameKeys = ["username", "Username", "name", "Name", "displayName", "login"]
            var name: String?
            for k in nameKeys {
                if let s = entry[k] as? String {
                    let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { name = clean; break }
                }
            }
            let urlKeys = ["url", "URL", "profileUrl", "profileURL"]
            var url: String?
            for k in urlKeys {
                if let s = entry[k] as? String {
                    let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { url = clean; break }
                }
            }
            if url == nil {
                if let idStr = entry["id"] as? String {
                    let cleanId = idStr.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanId.isEmpty { url = "https://spicylyrics.org/uid/\(cleanId)" }
                } else if let idNum = entry["id"] as? NSNumber {
                    url = "https://spicylyrics.org/uid/\(idNum.stringValue)"
                }
            }
            return (name, url)
        }

        let uploader = parseCredit(container["Uploader"] ?? container["uploader"])
        let maker = parseCredit(container["Maker"] ?? container["maker"])
        return (uploader.0, uploader.1, maker.0, maker.1)
    }

    private static func withFallbackMapper(_ doc: SGSpicyLyricDocument, mapper: String?) -> SGSpicyLyricDocument {
        guard doc.mapperCredit == nil, let mapper, !mapper.isEmpty else { return doc }
        return SGSpicyLyricDocument(
            trackURI: doc.trackURI,
            sourceId: doc.sourceId,
            sourceName: doc.sourceName,
            syncType: doc.syncType,
            lines: doc.lines,
            songwriters: doc.songwriters,
            mapperCredit: mapper,
            uploaderName: doc.uploaderName,
            uploaderURL: doc.uploaderURL,
            makerName: doc.makerName,
            makerURL: doc.makerURL,
            isInstrumental: doc.isInstrumental,
            isrc: doc.isrc,
            title: doc.title,
            artist: doc.artist,
            album: doc.album
        )
    }

    private static func parseTimeFlexible(_ value: Any?, assumeSeconds: Bool) -> Int? {
        guard let value else { return nil }
        let num: Double
        if let n = value as? NSNumber {
            num = n.doubleValue
        } else if let s = value as? String {
            if s.contains(":") || s.lowercased().hasSuffix("ms") || s.lowercased().hasSuffix("s") {
                let parsed = parseClockMs(s)
                return parsed >= 0 ? parsed : nil
            }
            guard let d = Double(s) else { return nil }
            num = d
        } else {
            return nil
        }
        guard num.isFinite, num >= 0 else { return nil }
        return assumeSeconds ? Int((num * 1000.0).rounded()) : Int(num.rounded())
    }

    private static func detectSecondsUnit(in items: [[String: Any]]) -> Bool {
        var maxVal: Double = 0
        var hasFraction = false
        for item in items {
            // Explicit *Ms keys are always milliseconds
            if item["startTimeMs"] != nil || item["endTimeMs"] != nil {
                return false
            }
            for key in ["StartTime", "EndTime", "startTime", "endTime"] {
                if let n = item[key] as? NSNumber {
                    let v = n.doubleValue
                    if v > maxVal { maxVal = v }
                    if abs(v - v.rounded()) > 0.0001 { hasFraction = true }
                } else if let s = item[key] as? String, let v = Double(s) {
                    if v > maxVal { maxVal = v }
                    if s.contains(".") { hasFraction = true }
                }
            }
            if let lead = (item["Lead"] ?? item["lead"]) as? [String: Any] {
                for key in ["StartTime", "EndTime", "startTime", "endTime"] {
                    if let n = lead[key] as? NSNumber {
                        let v = n.doubleValue
                        if v > maxVal { maxVal = v }
                        if abs(v - v.rounded()) > 0.0001 { hasFraction = true }
                    }
                }
            }
        }
        if hasFraction { return true }
        // A song is almost always < 3600 seconds (1 hour); in ms, even a 15s song is 15000.
        return maxVal > 0 && maxVal < 3600.0
    }

    private static func parseSpicyVocalGroup(_ dict: [String: Any], assumeSeconds: Bool, isBackground: Bool) -> SGSpicyVocalGroup? {
        let rawSyllables = (dict["Syllables"] as? [[String: Any]]) ?? (dict["syllables"] as? [[String: Any]]) ?? []
        var syllables: [SGSpicySyllable] = []
        syllables.reserveCapacity(rawSyllables.count)

        var prevPartOfWord = false
        var prevRomPartOfWord = false
        var romanizedSyllables: [SGSpicySyllable] = []

        for sDict in rawSyllables {
            guard let rawText = (sDict["Text"] as? String) ?? (sDict["text"] as? String) else { continue }
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                prevPartOfWord = false
                prevRomPartOfWord = false
                continue
            }
            let sMs = parseTimeFlexible(sDict["startTimeMs"] ?? sDict["StartTime"] ?? sDict["startTime"], assumeSeconds: sDict["startTimeMs"] == nil && assumeSeconds) ?? 0
            let eMs = max(sMs, parseTimeFlexible(sDict["endTimeMs"] ?? sDict["EndTime"] ?? sDict["endTime"], assumeSeconds: sDict["endTimeMs"] == nil && assumeSeconds) ?? sMs)
            let isPart = (sDict["IsPartOfWord"] as? Bool) ?? (sDict["isPartOfWord"] as? Bool) ?? (sDict["part"] as? Bool) ?? false
            let explicitJoined = (sDict["JoinedToPrevious"] as? Bool) ?? (sDict["joinedToPrevious"] as? Bool) ?? false
            let rom = (sDict["TransliteratedText"] as? String) ?? (sDict["romanizedText"] as? String)
            let syl = SGSpicySyllable(
                text: trimmed,
                startTimeMs: sMs,
                endTimeMs: eMs,
                isPartOfWord: isPart,
                joinedToPrevious: !syllables.isEmpty && (prevPartOfWord || explicitJoined),
                romanizedText: rom
            )
            syllables.append(syl)
            if let rom, !rom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let romPart = (sDict["TransliteratedIsPartOfWord"] as? Bool) ?? isPart
                let romJoined = (sDict["TransliteratedJoinedToPrevious"] as? Bool) ?? prevRomPartOfWord
                romanizedSyllables.append(SGSpicySyllable(
                    text: rom.trimmingCharacters(in: .whitespacesAndNewlines),
                    startTimeMs: sMs,
                    endTimeMs: eMs,
                    isPartOfWord: romPart,
                    joinedToPrevious: !romanizedSyllables.isEmpty && romJoined
                ))
                prevRomPartOfWord = romPart
            } else {
                prevRomPartOfWord = false
            }
            prevPartOfWord = isPart
        }

        guard !syllables.isEmpty else { return nil }
        let gStart = parseTimeFlexible(dict["startTimeMs"] ?? dict["StartTime"] ?? dict["startTime"], assumeSeconds: dict["startTimeMs"] == nil && assumeSeconds) ?? syllables.first!.startTimeMs
        let gEnd = max(gStart, parseTimeFlexible(dict["endTimeMs"] ?? dict["EndTime"] ?? dict["endTime"], assumeSeconds: dict["endTimeMs"] == nil && assumeSeconds) ?? syllables.last!.endTimeMs)
        let romPlain = ((dict["TransliteratedText"] as? String) ?? (dict["romanizedText"] as? String))?.nilIfEmpty
        let trans = ((dict["TranslatedText"] as? String) ?? (dict["translation"] as? String))?.nilIfEmpty

        return SGSpicyVocalGroup(
            syllables: syllables,
            startTimeMs: gStart,
            endTimeMs: gEnd,
            isBackground: isBackground,
            romanizedSyllables: romanizedSyllables,
            romanizedPlain: romPlain,
            translation: trans
        )
    }

    private static func parseSpicySchemaDict(
        _ dict: [String: Any],
        trackURI: String,
        sourceId: String,
        sourceName: String
    ) -> SGSpicyLyricDocument? {
        let typeStr = ((dict["Type"] as? String) ?? (dict["type"] as? String) ?? "Syllable").lowercased()
        let content = (dict["Content"] as? [[String: Any]])
            ?? (dict["lines"] as? [[String: Any]])
            ?? (dict["Lines"] as? [[String: Any]])
            ?? []
        guard !content.isEmpty else { return nil }

        let songwriters = (dict["SongWriters"] as? [String]) ?? (dict["songwriters"] as? [String]) ?? []
        let mapper = extractMapperCredit(from: dict)
        let uploadAttr = extractUploadAttribution(from: dict)
        let idsDict = dict["ids"] as? [String: Any]
        let isrc = (idsDict?["isrc"] as? String) ?? (dict["isrc"] as? String)

        if typeStr == "static" || typeStr == "unsynced" {
            var lines: [SGSpicyLyricLine] = []
            for item in content {
                guard let text = ((item["Text"] as? String) ?? (item["text"] as? String) ?? (item["words"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !isBreakText(text) else { continue }
                let pieces = tokenizePieces(text)
                guard !pieces.isEmpty else { continue }
                let syls = pieces.map {
                    SGSpicySyllable(text: $0.text, startTimeMs: 0, endTimeMs: 0, isPartOfWord: $0.isPartOfWord, joinedToPrevious: $0.joinedToPrev)
                }
                let rom = ((item["TransliteratedText"] as? String) ?? (item["romanizedText"] as? String))?.nilIfEmpty
                let trans = ((item["TranslatedText"] as? String) ?? (item["translation"] as? String))?.nilIfEmpty
                let isBg = isParenthesizedVocal(text)
                let group = SGSpicyVocalGroup(syllables: syls, startTimeMs: 0, endTimeMs: 0, isBackground: isBg, romanizedPlain: rom, translation: trans)
                lines.append(SGSpicyLyricLine(startTimeMs: 0, endTimeMs: 0, syncType: .none, isBackgroundLine: isBg, lead: group))
            }
            guard !lines.isEmpty else { return nil }
            return SGSpicyLyricDocument(
                trackURI: trackURI,
                sourceId: sourceId,
                sourceName: sourceName,
                syncType: .none,
                lines: lines,
                songwriters: songwriters,
                mapperCredit: mapper,
                uploaderName: uploadAttr.uploaderName,
                uploaderURL: uploadAttr.uploaderURL,
                makerName: uploadAttr.makerName,
                makerURL: uploadAttr.makerURL,
                isInstrumental: false,
                isrc: isrc,
                title: nil,
                artist: nil,
                album: nil
            )
        }

        let assumeSeconds = detectSecondsUnit(in: content)
        var drafts: [RawLineDraft] = []
        var anySyllable = false

        for idx in 0..<content.count {
            let item = content[idx]
            let opposite = (item["OppositeAligned"] as? Bool) ?? (item["oppositeAligned"] as? Bool)
            let agent = (item["agent"] as? String) ?? (item["Agent"] as? String)

            if let leadDict = (item["Lead"] as? [String: Any]) ?? (item["lead"] as? [String: Any]),
               let leadGroup = parseSpicyVocalGroup(leadDict, assumeSeconds: assumeSeconds, isBackground: false) {
                var bgGroups: [SGSpicyVocalGroup] = []
                if let bgArr = (item["Background"] as? [[String: Any]]) ?? (item["background"] as? [[String: Any]]) {
                    for bgDict in bgArr {
                        if let bgGroup = parseSpicyVocalGroup(bgDict, assumeSeconds: assumeSeconds, isBackground: true) {
                            bgGroups.append(bgGroup)
                        }
                    }
                }
                let sMs = parseTimeFlexible(item["startTimeMs"] ?? item["StartTime"] ?? item["startTime"], assumeSeconds: item["startTimeMs"] == nil && assumeSeconds) ?? leadGroup.startTimeMs
                let eMs = max(sMs, parseTimeFlexible(item["endTimeMs"] ?? item["EndTime"] ?? item["endTime"], assumeSeconds: item["endTimeMs"] == nil && assumeSeconds) ?? leadGroup.endTimeMs)
                anySyllable = true
                drafts.append(RawLineDraft(
                    startMs: sMs,
                    endMs: eMs,
                    syncType: .syllable,
                    agent: agent,
                    explicitOpposite: opposite,
                    isBackgroundLine: (item["isBackground"] as? Bool) ?? false,
                    lead: leadGroup,
                    backgrounds: bgGroups
                ))
                continue
            }

            // Line-timed item
            guard let text = ((item["Text"] as? String) ?? (item["text"] as? String) ?? (item["words"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !isBreakText(text) else { continue }
            let sMs = parseTimeFlexible(item["startTimeMs"] ?? item["StartTime"] ?? item["startTime"], assumeSeconds: item["startTimeMs"] == nil && assumeSeconds) ?? 0
            let explicitEnd = parseTimeFlexible(item["endTimeMs"] ?? item["EndTime"] ?? item["endTime"], assumeSeconds: item["endTimeMs"] == nil && assumeSeconds)
            let nextStart: Int = {
                guard idx + 1 < content.count else { return 0 }
                let nxt = content[idx + 1]
                return parseTimeFlexible(nxt["startTimeMs"] ?? nxt["StartTime"] ?? nxt["startTime"], assumeSeconds: nxt["startTimeMs"] == nil && assumeSeconds) ?? 0
            }()
            let est = estimateSyllables(text: text, startMs: sMs, explicitEndMs: explicitEnd, gapToNextMs: max(0, nextStart - sMs))
            guard !est.syllables.isEmpty else { continue }
            let rom = ((item["TransliteratedText"] as? String) ?? (item["romanizedText"] as? String))?.nilIfEmpty
            let trans = ((item["TranslatedText"] as? String) ?? (item["translation"] as? String))?.nilIfEmpty
            let isBg = (item["isBackground"] as? Bool) ?? isParenthesizedVocal(text)
            let group = SGSpicyVocalGroup(
                syllables: est.syllables,
                startTimeMs: sMs,
                endTimeMs: est.endMs,
                isBackground: isBg,
                romanizedPlain: rom,
                translation: trans
            )
            drafts.append(RawLineDraft(
                startMs: sMs,
                endMs: est.endMs,
                syncType: .line,
                agent: agent,
                explicitOpposite: opposite,
                isBackgroundLine: isBg,
                lead: group,
                backgrounds: []
            ))
        }

        let lines = buildAlignedLines(from: drafts, declaredAgents: [])
        guard !lines.isEmpty else { return nil }
        return SGSpicyLyricDocument(
            trackURI: trackURI,
            sourceId: sourceId,
            sourceName: sourceName,
            syncType: (anySyllable && typeStr != "line") ? .syllable : .line,
            lines: lines,
            songwriters: songwriters,
            mapperCredit: mapper,
            uploaderName: uploadAttr.uploaderName,
            uploaderURL: uploadAttr.uploaderURL,
            makerName: uploadAttr.makerName,
            makerURL: uploadAttr.makerURL,
            isInstrumental: false,
            isrc: isrc,
            title: nil,
            artist: nil,
            album: nil
        )
    }

    private static func parsePaxsenixSyllableArray(
        _ items: [[String: Any]],
        trackURI: String,
        sourceId: String,
        sourceName: String,
        mapperCredit: String?
    ) -> SGSpicyLyricDocument? {
        var drafts: [RawLineDraft] = []
        var anyWordTimed = false

        func parseWordList(_ list: [[String: Any]], isBackground: Bool, fallbackStart: Int, fallbackEnd: Int) -> SGSpicyVocalGroup? {
            var syls: [SGSpicySyllable] = []
            var prevPart = false
            for w in list {
                guard let raw = w["text"] as? String else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    prevPart = false
                    continue
                }
                let s = (w["timestamp"] as? NSNumber)?.intValue ?? fallbackStart
                let e = max(s, (w["endtime"] as? NSNumber)?.intValue ?? (s + ((w["duration"] as? NSNumber)?.intValue ?? 0)))
                let part = (w["part"] as? Bool) ?? false
                syls.append(SGSpicySyllable(
                    text: trimmed,
                    startTimeMs: s,
                    endTimeMs: e,
                    isPartOfWord: part,
                    joinedToPrevious: prevPart
                ))
                prevPart = part
            }
            guard !syls.isEmpty else { return nil }
            return SGSpicyVocalGroup(
                syllables: syls,
                startTimeMs: min(fallbackStart, syls.first!.startTimeMs),
                endTimeMs: max(fallbackEnd, syls.last!.endTimeMs),
                isBackground: isBackground
            )
        }

        for idx in 0..<items.count {
            let item = items[idx]
            let sMs = (item["timestamp"] as? NSNumber)?.intValue ?? 0
            let eMs = max(sMs, (item["endtime"] as? NSNumber)?.intValue ?? (sMs + ((item["duration"] as? NSNumber)?.intValue ?? 0)))
            let agent = item["agent"] as? String
            let opposite = item["oppositeTurn"] as? Bool
            let isBgLine = (item["background"] as? Bool) ?? false

            var leadGroup: SGSpicyVocalGroup?
            if let wordArr = item["text"] as? [[String: Any]],
               let g = parseWordList(wordArr, isBackground: isBgLine, fallbackStart: sMs, fallbackEnd: eMs) {
                leadGroup = g
                anyWordTimed = true
            } else if let lineStr = item["text"] as? String, !isBreakText(lineStr) {
                let nextStart = (idx + 1 < items.count) ? ((items[idx + 1]["timestamp"] as? NSNumber)?.intValue ?? 0) : 0
                let est = estimateSyllables(text: lineStr, startMs: sMs, explicitEndMs: eMs > sMs ? eMs : nil, gapToNextMs: max(0, nextStart - sMs))
                if !est.syllables.isEmpty {
                    leadGroup = SGSpicyVocalGroup(syllables: est.syllables, startTimeMs: sMs, endTimeMs: est.endMs, isBackground: isBgLine)
                }
            }

            guard let leadGroup else { continue }
            var bgs: [SGSpicyVocalGroup] = []
            if let bgWords = item["backgroundText"] as? [[String: Any]], !bgWords.isEmpty {
                if let bg = parseWordList(bgWords, isBackground: true, fallbackStart: sMs, fallbackEnd: eMs) {
                    bgs.append(bg)
                }
            }
            drafts.append(RawLineDraft(
                startMs: leadGroup.startTimeMs,
                endMs: leadGroup.endTimeMs,
                syncType: anyWordTimed ? .syllable : .line,
                agent: agent,
                explicitOpposite: opposite,
                isBackgroundLine: isBgLine,
                lead: leadGroup,
                backgrounds: bgs
            ))
        }

        let lines = buildAlignedLines(from: drafts, declaredAgents: [])
        guard !lines.isEmpty else { return nil }
        return SGSpicyLyricDocument(
            trackURI: trackURI,
            sourceId: sourceId,
            sourceName: sourceName,
            syncType: anyWordTimed ? .syllable : .line,
            lines: lines,
            mapperCredit: mapperCredit
        )
    }

    private static func parseMusixmatchRichsyncArray(
        _ entries: [[String: Any]],
        trackURI: String,
        sourceId: String,
        sourceName: String
    ) -> SGSpicyLyricDocument? {
        var drafts: [RawLineDraft] = []
        for entry in entries {
            let lineStart = Int((((entry["ts"] as? NSNumber)?.doubleValue ?? 0) * 1000.0).rounded())
            let lineEnd = max(lineStart, Int((((entry["te"] as? NSNumber)?.doubleValue ?? 0) * 1000.0).rounded()))
            guard let parts = entry["l"] as? [[String: Any]] else { continue }

            struct MutableWord {
                var text: String
                var start: Int
                var end: Int
                var joined: Bool
            }
            var built: [MutableWord] = []
            var open = false
            var spaced = true

            for part in parts {
                guard let rawText = part["c"] as? String else { continue }
                let offsetMs = Int((((part["o"] as? NSNumber)?.doubleValue ?? 0) * 1000.0).rounded())
                let at = lineStart + max(0, offsetMs)
                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    if !built.isEmpty {
                        built[built.count - 1].end = max(at, built[built.count - 1].start)
                    }
                    open = false
                    spaced = true
                    continue
                }
                if open && !containsUnspacedScript(trimmed) && !built.isEmpty {
                    built[built.count - 1].text.append(trimmed)
                    continue
                }
                if !built.isEmpty {
                    built[built.count - 1].end = max(at, built[built.count - 1].start)
                }
                built.append(MutableWord(text: trimmed, start: at, end: max(lineEnd, at), joined: !spaced))
                open = !containsUnspacedScript(trimmed)
                spaced = false
            }

            guard !built.isEmpty else { continue }
            let syllables = built.enumerated().map { idx, w in
                let nextJoined = (idx + 1 < built.count) ? built[idx + 1].joined : false
                return SGSpicySyllable(
                    text: w.text,
                    startTimeMs: w.start,
                    endTimeMs: max(w.start, w.end),
                    isPartOfWord: nextJoined,
                    joinedToPrevious: w.joined
                )
            }
            let plain = SGSpicyVocalGroup.assembleText(from: syllables)
            let isBg = isParenthesizedVocal(plain)
            let finalEnd = max(lineEnd, syllables.last!.endTimeMs)
            let group = SGSpicyVocalGroup(syllables: syllables, startTimeMs: lineStart, endTimeMs: finalEnd, isBackground: isBg)
            drafts.append(RawLineDraft(
                startMs: lineStart,
                endMs: finalEnd,
                syncType: .syllable,
                agent: nil,
                explicitOpposite: nil,
                isBackgroundLine: isBg,
                lead: group,
                backgrounds: []
            ))
        }

        let lines = buildAlignedLines(from: drafts, declaredAgents: [])
        guard !lines.isEmpty else { return nil }
        return SGSpicyLyricDocument(trackURI: trackURI, sourceId: sourceId, sourceName: sourceName, syncType: .syllable, lines: lines)
    }

    private static func parseSpotifyColorLyricsDict(
        _ lyrics: [String: Any],
        trackURI: String,
        sourceId: String,
        sourceName: String
    ) -> SGSpicyLyricDocument? {
        guard let rawLines = lyrics["lines"] as? [[String: Any]], !rawLines.isEmpty else { return nil }
        let syncTypeRaw = ((lyrics["syncType"] as? String) ?? "UNSYNCED").uppercased()
        let isUnsynced = (syncTypeRaw == "UNSYNCED")

        var drafts: [RawLineDraft] = []
        var anySyllable = false

        for idx in 0..<rawLines.count {
            let item = rawLines[idx]
            let wordsText = ((item["words"] as? String) ?? (item["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if isBreakText(wordsText) { continue }

            if isUnsynced {
                let pieces = tokenizePieces(wordsText)
                guard !pieces.isEmpty else { continue }
                let syls = pieces.map {
                    SGSpicySyllable(text: $0.text, startTimeMs: 0, endTimeMs: 0, isPartOfWord: $0.isPartOfWord, joinedToPrevious: $0.joinedToPrev)
                }
                let isBg = isParenthesizedVocal(wordsText)
                let group = SGSpicyVocalGroup(syllables: syls, startTimeMs: 0, endTimeMs: 0, isBackground: isBg)
                drafts.append(RawLineDraft(startMs: 0, endMs: 0, syncType: .none, agent: nil, explicitOpposite: nil, isBackgroundLine: isBg, lead: group, backgrounds: []))
                continue
            }

            let startMs = parseTimeFlexible(item["startTimeMs"], assumeSeconds: false) ?? 0
            let endMs = parseTimeFlexible(item["endTimeMs"], assumeSeconds: false)

            // Check Spotify SYLLABLE_SYNCED array if present
            if let rawSyls = item["syllables"] as? [[String: Any]], !rawSyls.isEmpty {
                var syls: [SGSpicySyllable] = []
                var prevPart = false
                for s in rawSyls {
                    guard let txt = ((s["text"] as? String) ?? (s["words"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !txt.isEmpty else {
                        prevPart = false
                        continue
                    }
                    let sStart = parseTimeFlexible(s["startTimeMs"], assumeSeconds: false) ?? startMs
                    let sEnd = max(sStart, parseTimeFlexible(s["endTimeMs"], assumeSeconds: false) ?? sStart)
                    let part = (s["isPartOfWord"] as? Bool) ?? false
                    syls.append(SGSpicySyllable(text: txt, startTimeMs: sStart, endTimeMs: sEnd, isPartOfWord: part, joinedToPrevious: prevPart))
                    prevPart = part
                }
                if !syls.isEmpty {
                    anySyllable = true
                    let isBg = isParenthesizedVocal(SGSpicyVocalGroup.assembleText(from: syls))
                    let finalEnd = max(endMs ?? syls.last!.endTimeMs, syls.last!.endTimeMs)
                    let group = SGSpicyVocalGroup(syllables: syls, startTimeMs: startMs, endTimeMs: finalEnd, isBackground: isBg)
                    drafts.append(RawLineDraft(startMs: startMs, endMs: finalEnd, syncType: .syllable, agent: nil, explicitOpposite: nil, isBackgroundLine: isBg, lead: group, backgrounds: []))
                    continue
                }
            }

            let nextStart = (idx + 1 < rawLines.count) ? (parseTimeFlexible(rawLines[idx + 1]["startTimeMs"], assumeSeconds: false) ?? 0) : 0
            let est = estimateSyllables(text: wordsText, startMs: startMs, explicitEndMs: (endMs != nil && endMs! > startMs) ? endMs : nil, gapToNextMs: max(0, nextStart - startMs))
            guard !est.syllables.isEmpty else { continue }
            let isBg = isParenthesizedVocal(wordsText)
            let group = SGSpicyVocalGroup(syllables: est.syllables, startTimeMs: startMs, endTimeMs: est.endMs, isBackground: isBg)
            drafts.append(RawLineDraft(startMs: startMs, endMs: est.endMs, syncType: .line, agent: nil, explicitOpposite: nil, isBackgroundLine: isBg, lead: group, backgrounds: []))
        }

        let lines = buildAlignedLines(from: drafts, declaredAgents: [])
        guard !lines.isEmpty else { return nil }
        let finalSync: SGSpicySyncType = isUnsynced ? .none : (anySyllable ? .syllable : .line)
        return SGSpicyLyricDocument(trackURI: trackURI, sourceId: sourceId, sourceName: sourceName, syncType: finalSync, lines: lines)
    }

    // Lyrics+ / KPOE JSON schema:
    // { "type": "Word"|"Line", "metadata": { "title", "artist", "album", "songWriters", "agents" },
    //   "lyrics": [{ "time": ms, "duration": ms, "text": "...", "element": { "singer": "v1", "isBackground": false },
    //                "syllabus": [{ "time": ms, "duration": ms, "text": "word ", "isBackground": false }] }] }
    private static func parseKPOELyricsDict(
        _ dict: [String: Any],
        linesArray: [[String: Any]],
        trackURI: String,
        sourceId: String,
        sourceName: String
    ) -> SGSpicyLyricDocument? {
        guard !linesArray.isEmpty else { return nil }
        let meta = dict["metadata"] as? [String: Any]
        let songwriters = (meta?["songWriters"] as? [String]) ?? (meta?["songwriters"] as? [String]) ?? []
        let title = (meta?["title"] as? String)?.nilIfEmpty
        let artist = (meta?["artist"] as? String)?.nilIfEmpty
        let album = (meta?["album"] as? String)?.nilIfEmpty
        let declaredAgents: [String] = (meta?["agents"] as? [String: Any]).map { Array($0.keys) } ?? []
        let mapper = extractMapperCredit(from: dict) ?? (meta.flatMap { extractMapperCredit(from: $0) })

        var drafts: [RawLineDraft] = []
        drafts.reserveCapacity(linesArray.count)
        var anySyllable = false

        for (idx, item) in linesArray.enumerated() {
            let lineStart = parseTimeFlexible(item["time"], assumeSeconds: false) ?? 0
            let lineDur = parseTimeFlexible(item["duration"], assumeSeconds: false) ?? 0
            let lineEnd = lineDur > 0 ? (lineStart + lineDur) : lineStart
            let elem = item["element"] as? [String: Any]
            let singer = (elem?["singer"] as? String)?.nilIfEmpty
            let lineIsBg = (elem?["isBackground"] as? Bool) ?? (item["isBackground"] as? Bool) ?? false

            if let rawSyllabus = item["syllabus"] as? [[String: Any]], !rawSyllabus.isEmpty {
                var leadRaw: [(text: String, start: Int, end: Int, hadTrailingWS: Bool, hadLeadingWS: Bool)] = []
                var bgRaw: [(text: String, start: Int, end: Int, hadTrailingWS: Bool, hadLeadingWS: Bool)] = []

                for s in rawSyllabus {
                    guard let rawText = s["text"] as? String else { continue }
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let sStart = parseTimeFlexible(s["time"], assumeSeconds: false) ?? lineStart
                    let sDur = parseTimeFlexible(s["duration"], assumeSeconds: false) ?? 0
                    let sEnd = max(sStart, sDur > 0 ? (sStart + sDur) : sStart)
                    let leadWS = rawText.first?.isWhitespace == true
                    let trailWS = rawText.last?.isWhitespace == true
                    let isBgSyl = (s["isBackground"] as? Bool) ?? false
                    if isBgSyl && !lineIsBg {
                        bgRaw.append((trimmed, sStart, sEnd, trailWS, leadWS))
                    } else {
                        leadRaw.append((trimmed, sStart, sEnd, trailWS, leadWS))
                    }
                }

                func buildSyls(_ items: [(text: String, start: Int, end: Int, hadTrailingWS: Bool, hadLeadingWS: Bool)]) -> [SGSpicySyllable] {
                    var out: [SGSpicySyllable] = []
                    out.reserveCapacity(items.count)
                    for i in 0..<items.count {
                        let cur = items[i]
                        let nextJoined = (i + 1 < items.count) && !cur.hadTrailingWS && !items[i + 1].hadLeadingWS
                        let prevJoined = (i > 0) && !items[i - 1].hadTrailingWS && !cur.hadLeadingWS
                        out.append(SGSpicySyllable(
                            text: cur.text,
                            startTimeMs: cur.start,
                            endTimeMs: max(cur.start, cur.end),
                            isPartOfWord: nextJoined,
                            joinedToPrevious: prevJoined
                        ))
                    }
                    return out
                }

                let leadSyls = buildSyls(leadRaw)
                if !leadSyls.isEmpty {
                    anySyllable = true
                    let gStart = min(lineStart > 0 ? lineStart : leadSyls.first!.startTimeMs, leadSyls.first!.startTimeMs)
                    let gEnd = max(lineEnd, leadSyls.last!.endTimeMs)
                    let leadGroup = SGSpicyVocalGroup(
                        syllables: leadSyls,
                        startTimeMs: gStart,
                        endTimeMs: gEnd,
                        isBackground: lineIsBg
                    )
                    var bgGroups: [SGSpicyVocalGroup] = []
                    let bgSyls = buildSyls(bgRaw)
                    if !bgSyls.isEmpty {
                        bgGroups.append(SGSpicyVocalGroup(
                            syllables: bgSyls,
                            startTimeMs: bgSyls.first!.startTimeMs,
                            endTimeMs: bgSyls.last!.endTimeMs,
                            isBackground: true
                        ))
                    }
                    drafts.append(RawLineDraft(
                        startMs: gStart,
                        endMs: gEnd,
                        syncType: .syllable,
                        agent: singer,
                        explicitOpposite: nil,
                        isBackgroundLine: lineIsBg,
                        lead: leadGroup,
                        backgrounds: bgGroups
                    ))
                    continue
                }
            }

            let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if isBreakText(text) { continue }
            let nextStart = (idx + 1 < linesArray.count) ? (parseTimeFlexible(linesArray[idx + 1]["time"], assumeSeconds: false) ?? 0) : 0
            let est = estimateSyllables(
                text: text,
                startMs: lineStart,
                explicitEndMs: lineEnd > lineStart ? lineEnd : nil,
                gapToNextMs: max(0, nextStart - lineStart)
            )
            guard !est.syllables.isEmpty else { continue }
            let isBg = lineIsBg || isParenthesizedVocal(text)
            let group = SGSpicyVocalGroup(syllables: est.syllables, startTimeMs: lineStart, endTimeMs: est.endMs, isBackground: isBg)
            drafts.append(RawLineDraft(
                startMs: lineStart,
                endMs: est.endMs,
                syncType: .line,
                agent: singer,
                explicitOpposite: nil,
                isBackgroundLine: isBg,
                lead: group,
                backgrounds: []
            ))
        }

        let lines = buildAlignedLines(from: drafts, declaredAgents: declaredAgents)
        guard !lines.isEmpty else { return nil }
        return SGSpicyLyricDocument(
            trackURI: trackURI,
            sourceId: sourceId,
            sourceName: sourceName,
            syncType: anySyllable ? .syllable : .line,
            lines: lines,
            songwriters: songwriters,
            mapperCredit: mapper,
            title: title,
            artist: artist,
            album: album
        )
    }

    // LastWave JSON schema (clashgram.org/v1/lyrics):
    // { "title", "artist", "album", "durationMs", "syncType": "word"|"line",
    //   "lines": [{ "start": ms, "end": ms, "text": "...", "isBg": false, "vocalist": "v1",
    //               "words": [{ "text": "...", "start": ms, "end": ms }] }] }
    private static func parseLastWaveDict(
        _ dict: [String: Any],
        linesArray: [[String: Any]],
        trackURI: String,
        sourceId: String,
        sourceName: String
    ) -> SGSpicyLyricDocument? {
        guard !linesArray.isEmpty else { return nil }
        let title = (dict["title"] as? String)?.nilIfEmpty
        let artist = (dict["artist"] as? String)?.nilIfEmpty
        let album = (dict["album"] as? String)?.nilIfEmpty
        let isrc = (dict["isrc"] as? String)?.nilIfEmpty
        let mapper = extractMapperCredit(from: dict)

        var drafts: [RawLineDraft] = []
        drafts.reserveCapacity(linesArray.count)
        var anyWordSync = false

        for (idx, item) in linesArray.enumerated() {
            let lineStart = parseTimeFlexible(item["start"], assumeSeconds: false) ?? 0
            let lineEnd = parseTimeFlexible(item["end"], assumeSeconds: false) ?? lineStart
            let lineText = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isBg = (item["isBg"] as? Bool) ?? (item["isBackground"] as? Bool) ?? false
            let vocalist = (item["vocalist"] as? String)?.nilIfEmpty ?? (item["agent"] as? String)?.nilIfEmpty

            if let rawWords = item["words"] as? [[String: Any]], !rawWords.isEmpty {
                var parsedTokens: [(text: String, start: Int, end: Int, joinedToPrev: Bool)] = []
                parsedTokens.reserveCapacity(rawWords.count)

                // Reconstruct exact sub-word joins (e.g. "e"+"nough" -> "enough") by walking lineText.
                var searchIdx = lineText.startIndex
                for w in rawWords {
                    guard let rawW = w["text"] as? String else { continue }
                    let trimmed = rawW.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let wStart = parseTimeFlexible(w["start"], assumeSeconds: false) ?? lineStart
                    let wEnd = max(wStart, parseTimeFlexible(w["end"], assumeSeconds: false) ?? wStart)
                    var joinedToPrev = false
                    if !parsedTokens.isEmpty && !lineText.isEmpty && searchIdx < lineText.endIndex {
                        if let range = lineText.range(of: trimmed, range: searchIdx..<lineText.endIndex) {
                            let between = lineText[searchIdx..<range.lowerBound]
                            joinedToPrev = between.isEmpty || !between.contains(where: { $0.isWhitespace })
                            searchIdx = range.upperBound
                        }
                    } else if parsedTokens.isEmpty && !lineText.isEmpty {
                        if let range = lineText.range(of: trimmed, range: searchIdx..<lineText.endIndex) {
                            searchIdx = range.upperBound
                        }
                    }
                    parsedTokens.append((trimmed, wStart, wEnd, joinedToPrev))
                }

                if !parsedTokens.isEmpty {
                    anyWordSync = true
                    var syls: [SGSpicySyllable] = []
                    syls.reserveCapacity(parsedTokens.count)
                    for i in 0..<parsedTokens.count {
                        let tok = parsedTokens[i]
                        let nextJoined = (i + 1 < parsedTokens.count) ? parsedTokens[i + 1].joinedToPrev : false
                        syls.append(SGSpicySyllable(
                            text: tok.text,
                            startTimeMs: tok.start,
                            endTimeMs: tok.end,
                            isPartOfWord: nextJoined,
                            joinedToPrevious: tok.joinedToPrev
                        ))
                    }
                    let gStart = min(lineStart > 0 ? lineStart : syls.first!.startTimeMs, syls.first!.startTimeMs)
                    let gEnd = max(lineEnd, syls.last!.endTimeMs)
                    let group = SGSpicyVocalGroup(syllables: syls, startTimeMs: gStart, endTimeMs: gEnd, isBackground: isBg)
                    drafts.append(RawLineDraft(
                        startMs: gStart,
                        endMs: gEnd,
                        syncType: .syllable,
                        agent: vocalist,
                        explicitOpposite: nil,
                        isBackgroundLine: isBg,
                        lead: group,
                        backgrounds: []
                    ))
                    continue
                }
            }

            if isBreakText(lineText) { continue }
            let nextStart = (idx + 1 < linesArray.count) ? (parseTimeFlexible(linesArray[idx + 1]["start"], assumeSeconds: false) ?? 0) : 0
            let est = estimateSyllables(
                text: lineText,
                startMs: lineStart,
                explicitEndMs: lineEnd > lineStart ? lineEnd : nil,
                gapToNextMs: max(0, nextStart - lineStart)
            )
            guard !est.syllables.isEmpty else { continue }
            let bgFlag = isBg || isParenthesizedVocal(lineText)
            let group = SGSpicyVocalGroup(syllables: est.syllables, startTimeMs: lineStart, endTimeMs: est.endMs, isBackground: bgFlag)
            drafts.append(RawLineDraft(
                startMs: lineStart,
                endMs: est.endMs,
                syncType: .line,
                agent: vocalist,
                explicitOpposite: nil,
                isBackgroundLine: bgFlag,
                lead: group,
                backgrounds: []
            ))
        }

        let lines = buildAlignedLines(from: drafts, declaredAgents: [])
        guard !lines.isEmpty else { return nil }
        return SGSpicyLyricDocument(
            trackURI: trackURI,
            sourceId: sourceId,
            sourceName: sourceName,
            syncType: anyWordSync ? .syllable : .line,
            lines: lines,
            mapperCredit: mapper,
            isrc: isrc,
            title: title,
            artist: artist,
            album: album
        )
    }

    // MARK: - Internal TTML XML Delegate

    private final class TTMLSpanBucket {
        struct DraftWord {
            var text: String
            var start: Int
            var end: Int
            var joinedToPrev: Bool
        }
        var words: [DraftWord] = []
        var plainBuffer = ""
        var spaced = true
        var attrStartMs = -1
        var attrEndMs = -1

        func toSyllables() -> [SGSpicySyllable] {
            guard !words.isEmpty else { return [] }
            return words.enumerated().map { idx, w in
                let nextJoined = (idx + 1 < words.count) ? words[idx + 1].joinedToPrev : false
                return SGSpicySyllable(
                    text: w.text,
                    startTimeMs: max(0, w.start),
                    endTimeMs: max(max(0, w.start), w.end),
                    isPartOfWord: nextJoined,
                    joinedToPrevious: w.joinedToPrev
                )
            }
        }
    }

    private struct TTMLHeadTextEntry {
        var leadWords: [SGSpicySyllable] = []
        var bgWords: [[SGSpicySyllable]] = []
        var plain: String = ""
    }

    private enum TTMLHeadSection {
        case none
        case translation
        case pronunciation
    }

    private enum TTMLInlineRole {
        case none
        case roman
        case translation
    }

    private final class TTMLXMLDelegate: NSObject, XMLParserDelegate {
        var declaredAgents: [String] = []
        var mapperAuthors: [String] = []
        var songwriters: [String] = []
        var isrc: String?
        var title: String?
        var artist: String?
        var album: String?
        var rootTimingHint: String?

        private var agentInheritanceStack: [String?] = []
        private var inSongwriter = false
        private var currentSongwriter = ""

        private var headSection: TTMLHeadSection = .none
        private var readingHeadText: TTMLHeadSection = .none
        private var currentHeadLang = ""
        private var translationLanguages: [String] = []
        private var pronunciationLanguages: [String] = []
        private var translationsByLang: [String: [String: TTMLHeadTextEntry]] = [:]
        private var pronunciationsByLang: [String: [String: TTMLHeadTextEntry]] = [:]

        // Current <p> or <text> state
        private var containerStack: [TTMLSpanBucket] = []
        private var bgBuckets: [TTMLSpanBucket] = []
        private var lineStartMs = -1
        private var lineEndMs = -1
        private var lineAgent: String?
        private var lineKey: String?
        private var lineIsBg = false
        private var linePlain = ""
        private var inlineRoman = ""
        private var inlineTranslation = ""

        private var spanDepth = 0
        private var bgDepth = 0
        private var inlineRoleDepth = 0
        private var inlineRole: TTMLInlineRole = .none
        private var wordDepth = 0
        private var currentWordBuffer: String?
        private var wordStartMs = -1
        private var wordEndMs = -1

        private var lineDrafts: [RawLineDraft] = []
        private var lineKeys: [String?] = []
        private var lineHadExplicitEnd: [Bool] = []
        private var skipDiv = false

        private func resetLineContainers() {
            containerStack.removeAll(keepingCapacity: true)
            containerStack.append(TTMLSpanBucket())
            bgBuckets.removeAll(keepingCapacity: true)
            spanDepth = 0
            bgDepth = 0
            inlineRoleDepth = 0
            inlineRole = .none
            wordDepth = 0
            currentWordBuffer = nil
            linePlain = ""
            inlineRoman = ""
            inlineTranslation = ""
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let elem = elementName.lowercased()

            if elem == "tt" {
                rootTimingHint = attributeDict["itunes:timing"] ?? attributeDict["lrc:timing"] ?? attributeDict["timing"]
                agentInheritanceStack.append(attributeDict["ttm:agent"] ?? attributeDict["agent"])
                return
            }

            if elem == "body" {
                let inherited = agentInheritanceStack.last ?? nil
                agentInheritanceStack.append(attributeDict["ttm:agent"] ?? attributeDict["agent"] ?? inherited)
                return
            }

            if elem == "div" {
                let part = (attributeDict["itunes:songPart"] ?? attributeDict["lrc:songPart"] ?? attributeDict["songPart"] ?? "").lowercased()
                skipDiv = (part == "instrumental")
                let inherited = agentInheritanceStack.last ?? nil
                agentInheritanceStack.append(attributeDict["ttm:agent"] ?? attributeDict["agent"] ?? inherited)
                return
            }

            if elem == "ttm:agent" || elem == "agent" {
                if let id = attributeDict["xml:id"] ?? attributeDict["id"], !id.isEmpty, !declaredAgents.contains(id) {
                    declaredAgents.append(id)
                }
                return
            }

            if elem == "amll:meta" || elem == "meta" {
                let key = (attributeDict["key"] ?? attributeDict["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let val = (attributeDict["value"] ?? attributeDict["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !val.isEmpty else { return }
                switch key.lowercased() {
                case "ttmlauthorgithublogin":
                    let formatted = val.hasPrefix("@") ? val : "@\(val)"
                    if !mapperAuthors.contains(formatted) { mapperAuthors.append(formatted) }
                case "author", "mapper", "syncedby":
                    if !mapperAuthors.contains(val) { mapperAuthors.append(val) }
                case "isrc":
                    if isrc == nil { isrc = val }
                case "musicname":
                    if title == nil { title = val }
                case "artists":
                    if artist == nil { artist = val }
                case "album":
                    if album == nil { album = val }
                default:
                    break
                }
                return
            }

            if elem == "songwriter" {
                inSongwriter = true
                currentSongwriter = ""
                return
            }

            if elem == "translation" || elem == "transliteration" {
                headSection = (elem == "translation") ? .translation : .pronunciation
                currentHeadLang = attributeDict["xml:lang"] ?? attributeDict["lang"] ?? ""
                return
            }

            if elem == "text", headSection != .none, let targetKey = attributeDict["for"], !targetKey.isEmpty {
                resetLineContainers()
                readingHeadText = headSection
                lineKey = targetKey
                return
            }

            if elem == "p" {
                if skipDiv { return }
                resetLineContainers()
                readingHeadText = .none
                lineStartMs = SGSpicyLyricsParser.parseClockMs(attributeDict["begin"])
                lineEndMs = SGSpicyLyricsParser.parseClockMs(attributeDict["end"])
                let inherited = agentInheritanceStack.last ?? nil
                lineAgent = attributeDict["ttm:agent"] ?? attributeDict["agent"] ?? inherited
                lineKey = attributeDict["itunes:key"] ?? attributeDict["lrc:key"] ?? attributeDict["key"]
                let role = (attributeDict["ttm:role"] ?? attributeDict["role"] ?? "").lowercased()
                lineIsBg = (role == "x-bg")
                return
            }

            guard elem == "span", !containerStack.isEmpty else { return }
            spanDepth += 1
            let role = (attributeDict["ttm:role"] ?? attributeDict["role"] ?? "").lowercased()

            if role == "x-roman" && inlineRole == .none {
                inlineRole = .roman
                inlineRoleDepth = spanDepth
                return
            }
            if role == "x-translation" && inlineRole == .none {
                inlineRole = .translation
                inlineRoleDepth = spanDepth
                return
            }
            if inlineRole != .none {
                return
            }

            if role == "x-bg" && bgDepth == 0 {
                let bg = TTMLSpanBucket()
                bg.attrStartMs = SGSpicyLyricsParser.parseClockMs(attributeDict["begin"])
                bg.attrEndMs = SGSpicyLyricsParser.parseClockMs(attributeDict["end"])
                bgBuckets.append(bg)
                containerStack.append(bg)
                bgDepth = spanDepth
                return
            }

            // Nested spans inside an active timed word span (e.g., ruby annotations) contribute to the same word.
            if currentWordBuffer != nil { return }

            let s = SGSpicyLyricsParser.parseClockMs(attributeDict["begin"])
            let e = SGSpicyLyricsParser.parseClockMs(attributeDict["end"])
            guard s >= 0 else { return }
            currentWordBuffer = ""
            wordStartMs = s
            wordEndMs = max(s, e)
            wordDepth = spanDepth
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inSongwriter {
                currentSongwriter.append(string)
                return
            }
            guard !containerStack.isEmpty else { return }
            if inlineRole == .roman {
                inlineRoman.append(string)
                return
            }
            if inlineRole == .translation {
                inlineTranslation.append(string)
                return
            }

            if bgDepth == 0 {
                linePlain.append(string)
            }
            containerStack.last?.plainBuffer.append(string)

            if currentWordBuffer != nil {
                currentWordBuffer?.append(string)
                return
            }

            // Whitespace between sibling spans marks a word boundary.
            if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !string.isEmpty {
                containerStack.last?.spaced = true
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let elem = elementName.lowercased()

            if elem == "tt" || elem == "body" || elem == "div" {
                if elem == "div" { skipDiv = false }
                if !agentInheritanceStack.isEmpty { agentInheritanceStack.removeLast() }
                return
            }

            if elem == "songwriter" {
                inSongwriter = false
                let clean = currentSongwriter.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && !songwriters.contains(clean) {
                    songwriters.append(clean)
                }
                return
            }

            if elem == "translation" || elem == "transliteration" {
                headSection = .none
                return
            }

            if elem == "text" && readingHeadText != .none {
                finishHeadText()
                containerStack.removeAll(keepingCapacity: true)
                readingHeadText = .none
                return
            }

            if elem == "p" {
                if !containerStack.isEmpty {
                    finishParagraph()
                    containerStack.removeAll(keepingCapacity: true)
                }
                return
            }

            guard elem == "span", !containerStack.isEmpty else { return }

            if inlineRole != .none && spanDepth == inlineRoleDepth {
                inlineRole = .none
                inlineRoleDepth = 0
                spanDepth = max(0, spanDepth - 1)
                return
            }

            if let rawWord = currentWordBuffer, spanDepth == wordDepth {
                let hadLeadingWS = rawWord.first?.isWhitespace == true
                let hadTrailingWS = rawWord.last?.isWhitespace == true
                let trimmed = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
                if let bucket = containerStack.last {
                    if hadLeadingWS { bucket.spaced = true }
                    if !trimmed.isEmpty {
                        let joined = !bucket.words.isEmpty && !bucket.spaced
                        bucket.words.append(TTMLSpanBucket.DraftWord(
                            text: trimmed,
                            start: wordStartMs,
                            end: wordEndMs,
                            joinedToPrev: joined
                        ))
                        bucket.spaced = hadTrailingWS
                    } else if !rawWord.isEmpty {
                        bucket.spaced = true
                    }
                }
                currentWordBuffer = nil
                wordDepth = 0
            }

            if bgDepth > 0 && spanDepth == bgDepth {
                _ = containerStack.popLast()
                bgDepth = 0
            }
            spanDepth = max(0, spanDepth - 1)
        }

        private func finishHeadText() {
            guard let key = lineKey, !key.isEmpty, let mainBucket = containerStack.first else { return }
            let isTrans = (readingHeadText == .translation)
            var langs = isTrans ? translationLanguages : pronunciationLanguages
            var map = isTrans ? translationsByLang : pronunciationsByLang
            if map[currentHeadLang] == nil {
                map[currentHeadLang] = [:]
                langs.append(currentHeadLang)
            }
            let normalizedPlain = linePlain
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")

            let entry = TTMLHeadTextEntry(
                leadWords: mainBucket.toSyllables(),
                bgWords: bgBuckets.map { $0.toSyllables() },
                plain: normalizedPlain
            )
            map[currentHeadLang]?[key] = entry
            if isTrans {
                translationLanguages = langs
                translationsByLang = map
            } else {
                pronunciationLanguages = langs
                pronunciationsByLang = map
            }
        }

        private func finishParagraph() {
            guard let mainBucket = containerStack.first else { return }
            let cleanRoman = inlineRoman.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ").nilIfEmpty
            let cleanTrans = inlineTranslation.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ").nilIfEmpty

            let timedSyllables = mainBucket.toSyllables()
            var syncType: SGSpicySyncType = .syllable
            var leadSyllables: [SGSpicySyllable] = timedSyllables
            var computedStart = lineStartMs
            var computedEnd = lineEndMs

            if leadSyllables.isEmpty {
                let plain = linePlain.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                if SGSpicyLyricsParser.isBreakText(plain) { return }
                let isStatic = (rootTimingHint?.lowercased() == "none") || lineStartMs < 0
                if isStatic {
                    syncType = .none
                    let pieces = SGSpicyLyricsParser.tokenizePieces(plain)
                    guard !pieces.isEmpty else { return }
                    leadSyllables = pieces.map {
                        SGSpicySyllable(text: $0.text, startTimeMs: 0, endTimeMs: 0, isPartOfWord: $0.isPartOfWord, joinedToPrevious: $0.joinedToPrev)
                    }
                    computedStart = 0
                    computedEnd = 0
                } else {
                    syncType = .line
                    let est = SGSpicyLyricsParser.estimateSyllables(
                        text: plain,
                        startMs: lineStartMs,
                        explicitEndMs: lineEndMs > lineStartMs ? lineEndMs : nil,
                        gapToNextMs: 0
                    )
                    guard !est.syllables.isEmpty else { return }
                    leadSyllables = est.syllables
                    computedStart = lineStartMs
                    computedEnd = est.endMs
                }
            } else {
                if computedStart < 0 { computedStart = leadSyllables.first!.startTimeMs }
                if computedEnd <= computedStart { computedEnd = max(computedStart, leadSyllables.last!.endTimeMs) }
            }

            let leadText = SGSpicyVocalGroup.assembleText(from: leadSyllables)
            let isBg = lineIsBg || (syncType != .syllable && SGSpicyLyricsParser.isParenthesizedVocal(leadText))

            let leadGroup = SGSpicyVocalGroup(
                syllables: leadSyllables,
                startTimeMs: max(0, computedStart),
                endTimeMs: max(max(0, computedStart), computedEnd),
                isBackground: isBg,
                romanizedPlain: cleanRoman,
                translation: cleanTrans
            )

            var bgGroups: [SGSpicyVocalGroup] = []
            for bgBucket in bgBuckets {
                let bgSyls = bgBucket.toSyllables()
                if !bgSyls.isEmpty {
                    let bs = bgBucket.attrStartMs >= 0 ? bgBucket.attrStartMs : bgSyls.first!.startTimeMs
                    let be = max(bs, bgBucket.attrEndMs > bs ? bgBucket.attrEndMs : bgSyls.last!.endTimeMs)
                    bgGroups.append(SGSpicyVocalGroup(syllables: bgSyls, startTimeMs: bs, endTimeMs: be, isBackground: true))
                } else {
                    // Untimed x-bg span text fallback
                    let bgPlain = bgBucket.plainBuffer.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                    if !bgPlain.isEmpty {
                        let bs = bgBucket.attrStartMs >= 0 ? bgBucket.attrStartMs : leadGroup.startTimeMs
                        let be = bgBucket.attrEndMs > bs ? bgBucket.attrEndMs : leadGroup.endTimeMs
                        let est = SGSpicyLyricsParser.estimateSyllables(text: bgPlain, startMs: bs, explicitEndMs: be > bs ? be : nil, gapToNextMs: 0)
                        if !est.syllables.isEmpty {
                            bgGroups.append(SGSpicyVocalGroup(syllables: est.syllables, startTimeMs: bs, endTimeMs: est.endMs, isBackground: true))
                        }
                    }
                }
            }

            lineDrafts.append(RawLineDraft(
                startMs: leadGroup.startTimeMs,
                endMs: leadGroup.endTimeMs,
                syncType: syncType,
                agent: lineAgent,
                explicitOpposite: nil,
                isBackgroundLine: isBg,
                lead: leadGroup,
                backgrounds: bgGroups
            ))
            lineKeys.append(lineKey)
            lineHadExplicitEnd.append(lineEndMs > lineStartMs)
        }

        private func pickTranslationLang(_ wanted: String?) -> String? {
            guard !translationLanguages.isEmpty else { return nil }
            guard let wanted = wanted?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty else {
                return translationLanguages.first
            }
            if let exact = translationLanguages.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) {
                return exact
            }
            let base = wanted.split(separator: "-").first?.lowercased() ?? wanted.lowercased()
            return translationLanguages.first {
                ($0.split(separator: "-").first?.lowercased() ?? $0.lowercased()) == base
            }
        }

        private func pickPronunciationLang() -> String? {
            if let latn = pronunciationLanguages.first(where: { $0.lowercased().hasSuffix("-latn") }) {
                return latn
            }
            return pronunciationLanguages.first
        }

        func finalizeDocument(
            trackURI: String,
            sourceId: String,
            sourceName: String,
            preferredTranslationLang: String?
        ) -> SGSpicyLyricDocument? {
            guard !lineDrafts.isEmpty else { return nil }

            // Re-estimate gaps for purely line-timed TTML lines that lacked an `end` attribute
            for i in 0..<lineDrafts.count where lineDrafts[i].syncType == .line {
                let cur = lineDrafts[i]
                let nextStart = (i + 1 < lineDrafts.count) ? lineDrafts[i + 1].startMs : 0
                let hadEnd = i < lineHadExplicitEnd.count ? lineHadExplicitEnd[i] : (cur.endMs > cur.startMs)
                if !hadEnd && nextStart > cur.startMs {
                    let est = SGSpicyLyricsParser.estimateSyllables(
                        text: cur.lead.plainText,
                        startMs: cur.startMs,
                        explicitEndMs: nil,
                        gapToNextMs: nextStart - cur.startMs
                    )
                    if !est.syllables.isEmpty {
                        lineDrafts[i].endMs = est.endMs
                        lineDrafts[i].lead = SGSpicyVocalGroup(
                            syllables: est.syllables,
                            startTimeMs: cur.startMs,
                            endTimeMs: est.endMs,
                            isBackground: cur.lead.isBackground,
                            romanizedPlain: cur.lead.romanizedPlain,
                            translation: cur.lead.translation
                        )
                    }
                }
            }

            // Attach <iTunesMetadata> translations & transliterations
            let transLang = pickTranslationLang(preferredTranslationLang)
            let pronLang = pickPronunciationLang()
            let transMap = transLang.flatMap { translationsByLang[$0] } ?? [:]
            let pronMap = pronLang.flatMap { pronunciationsByLang[$0] } ?? [:]

            if !transMap.isEmpty || !pronMap.isEmpty {
                for i in 0..<lineDrafts.count {
                    guard let key = lineKeys[i], !key.isEmpty else { continue }
                    let lead = lineDrafts[i].lead
                    var fullSaid = lead.plainText
                    for bg in lineDrafts[i].backgrounds {
                        fullSaid += " " + bg.plainText
                    }

                    var finalTranslation = lead.translation
                    if finalTranslation == nil, let headTrans = transMap[key]?.plain, !headTrans.isEmpty {
                        if SGSpicyLyricsParser.bareAlphanumeric(headTrans) != SGSpicyLyricsParser.bareAlphanumeric(fullSaid) {
                            finalTranslation = headTrans
                        }
                    }

                    var finalRomSyls = lead.romanizedSyllables
                    var finalRomPlain = lead.romanizedPlain
                    if let pronEntry = pronMap[key] {
                        if !pronEntry.leadWords.isEmpty {
                            let romJoined = SGSpicyVocalGroup.assembleText(from: pronEntry.leadWords)
                            if SGSpicyLyricsParser.bareAlphanumeric(romJoined) != SGSpicyLyricsParser.bareAlphanumeric(lead.plainText) {
                                finalRomSyls = pronEntry.leadWords
                                finalRomPlain = romJoined
                            }
                        } else if !pronEntry.plain.isEmpty && finalRomPlain == nil {
                            if SGSpicyLyricsParser.bareAlphanumeric(pronEntry.plain) != SGSpicyLyricsParser.bareAlphanumeric(lead.plainText) {
                                let est = SGSpicyLyricsParser.estimateSyllables(
                                    text: pronEntry.plain,
                                    startMs: lead.startTimeMs,
                                    explicitEndMs: max(lead.endTimeMs, lead.startTimeMs),
                                    gapToNextMs: 0
                                )
                                finalRomSyls = est.syllables
                                finalRomPlain = pronEntry.plain
                            }
                        }

                        // Attach background romanizations when present
                        if !pronEntry.bgWords.isEmpty {
                            var updatedBgs: [SGSpicyVocalGroup] = []
                            for (bIdx, bg) in lineDrafts[i].backgrounds.enumerated() {
                                if bIdx < pronEntry.bgWords.count, !pronEntry.bgWords[bIdx].isEmpty {
                                    let bgRomSyls = pronEntry.bgWords[bIdx]
                                    let bgRomText = SGSpicyVocalGroup.assembleText(from: bgRomSyls)
                                    if SGSpicyLyricsParser.bareAlphanumeric(bgRomText) != SGSpicyLyricsParser.bareAlphanumeric(bg.plainText) {
                                        updatedBgs.append(SGSpicyVocalGroup(
                                            syllables: bg.syllables,
                                            startTimeMs: bg.startTimeMs,
                                            endTimeMs: bg.endTimeMs,
                                            isBackground: true,
                                            romanizedSyllables: bgRomSyls,
                                            romanizedPlain: bgRomText
                                        ))
                                        continue
                                    }
                                }
                                updatedBgs.append(bg)
                            }
                            lineDrafts[i].backgrounds = updatedBgs
                        }
                    }

                    lineDrafts[i].lead = SGSpicyVocalGroup(
                        syllables: lead.syllables,
                        startTimeMs: lead.startTimeMs,
                        endTimeMs: lead.endTimeMs,
                        isBackground: lead.isBackground,
                        romanizedSyllables: finalRomSyls,
                        romanizedPlain: finalRomPlain,
                        translation: finalTranslation
                    )
                }
            }

            let alignedLines = SGSpicyLyricsParser.buildAlignedLines(from: lineDrafts, declaredAgents: declaredAgents)
            guard !alignedLines.isEmpty else { return nil }

            var finestSync: SGSpicySyncType = .none
            for l in alignedLines where l.syncType.rawValue < finestSync.rawValue {
                finestSync = l.syncType
            }

            let mapper = mapperAuthors.isEmpty ? nil : mapperAuthors.joined(separator: ", ")
            return SGSpicyLyricDocument(
                trackURI: trackURI,
                sourceId: sourceId,
                sourceName: sourceName,
                syncType: finestSync,
                lines: alignedLines,
                songwriters: songwriters,
                mapperCredit: mapper,
                isrc: isrc,
                title: title,
                artist: artist,
                album: album
            )
        }
    }
}
