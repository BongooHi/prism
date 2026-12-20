// Offline word-by-word synced romanization (Japanese-aware via CFStringTokenizer `ja` locale,
// with .toLatin fallback for other non-Latin scripts) and single-batch Gemini translation using
// the standard generateContent REST endpoint with structured error reporting.

import Foundation
import CoreFoundation

internal struct SGGeminiTranslationResult {
    let translations: [Int: String]?
    let errorMessage: String?
}

internal enum SGLyricsTranslateHelper {

    private static let japaneseLocale = Locale(identifier: "ja") as CFLocale

    // MARK: - Script Detection

    /// True if text contains Japanese Kana (Hiragana, Katakana, or Halfwidth Katakana).
    static func containsJapaneseKana(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (v >= 0x3040 && v <= 0x30FF) || (v >= 0xFF66 && v <= 0xFF9D) {
                return true
            }
        }
        return false
    }

    /// True if text contains any non-Latin letter script worth romanizing.
    static func containsNonLatinScript(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v <= 0x024F || (v >= 0x1E00 && v <= 0x1EFF) || (v >= 0x2000 && v <= 0x206F) {
                continue
            }
            if (v >= 0x0370 && v <= 0x03FF) ||   // Greek
               (v >= 0x0400 && v <= 0x052F) ||   // Cyrillic
               (v >= 0x0590 && v <= 0x06FF) ||   // Hebrew & Arabic
               (v >= 0x0900 && v <= 0x097F) ||   // Devanagari
               (v >= 0x0E00 && v <= 0x0E7F) ||   // Thai
               (v >= 0x1100 && v <= 0x11FF) ||   // Hangul Jamo
               (v >= 0x3040 && v <= 0x30FF) ||   // Hiragana & Katakana
               (v >= 0x3130 && v <= 0x318F) ||   // Hangul Compatibility Jamo
               (v >= 0x3400 && v <= 0x4DBF) ||   // CJK Ext A
               (v >= 0x4E00 && v <= 0x9FFF) ||   // CJK Unified Ideographs
               (v >= 0xAC00 && v <= 0xD7AF) ||   // Hangul Syllables
               (v >= 0xF900 && v <= 0xFAFF) ||   // CJK Compatibility
               (v >= 0xFF66 && v <= 0xFF9D) {    // Halfwidth Katakana
                return true
            }
        }
        return false
    }

    // MARK: - Word-by-Word Offline Romanization

    private static func cleanLatin(_ raw: String) -> String {
        let stripped = raw.applyingTransform(.stripCombiningMarks, reverse: false) ?? raw
        return stripped
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Transcribes a Japanese phrase/token using CFStringTokenizer with a `ja` locale
    /// so Kanji is read as Japanese Romaji instead of Chinese Pinyin.
    private static func japaneseRomanize(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cfStr = trimmed as CFString
        let fullRange = CFRangeMake(0, CFStringGetLength(cfStr))
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfStr,
            fullRange,
            kCFStringTokenizerUnitWord,
            japaneseLocale
        ) else {
            return nil
        }

        var parts: [String] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while tokenType != [] {
            let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard r.location != kCFNotFound, r.length > 0 else {
                tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
                continue
            }
            if let attr = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               !attr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(attr)
            } else if let sub = CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, r) as String? {
                let s = sub.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty {
                    parts.append(containsNonLatinScript(s) ? (s.applyingTransform(.toLatin, reverse: false) ?? s) : s)
                }
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        guard !parts.isEmpty else { return nil }
        let cleaned = cleanLatin(parts.joined(separator: " "))
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Romanizes a single word/syllable token for non-Japanese scripts via .toLatin.
    private static func genericRomanizeToken(_ text: String) -> String {
        guard containsNonLatinScript(text) else { return text }
        guard let latin = text.applyingTransform(.toLatin, reverse: false) else { return text }
        let cleaned = cleanLatin(latin)
        return cleaned.isEmpty ? text : cleaned
    }

    /// Builds word-by-word synced `romanizedSyllables` for a Japanese vocal group by running
    /// CFStringTokenizer (`ja`) across the joined line text and mapping each tokenizer word span
    /// back onto the exact `startTimeMs` and `endTimeMs` of the underlying syllables.
    private static func romanizeJapaneseGroup(_ group: SGSpicyVocalGroup) -> [SGSpicySyllable] {
        let syls = group.syllables
        guard !syls.isEmpty else { return [] }

        // Build full string while recording each original syllable's UTF-16 span.
        var fullText = ""
        var spans: [(utf16Start: Int, utf16End: Int, startMs: Int, endMs: Int)] = []
        spans.reserveCapacity(syls.count)

        var utf16Cursor = 0
        for (idx, syl) in syls.enumerated() {
            if idx > 0 && !syl.joinedToPrevious && !syls[idx - 1].isPartOfWord {
                fullText.append(" ")
                utf16Cursor += 1
            }
            let len = (syl.text as NSString).length
            spans.append((utf16Start: utf16Cursor, utf16End: utf16Cursor + len, startMs: syl.startTimeMs, endMs: syl.endTimeMs))
            fullText.append(syl.text)
            utf16Cursor += len
        }

        let cfStr = fullText as CFString
        let fullLen = CFStringGetLength(cfStr)
        guard fullLen > 0,
              let tokenizer = CFStringTokenizerCreate(
                kCFAllocatorDefault,
                cfStr,
                CFRangeMake(0, fullLen),
                kCFStringTokenizerUnitWord,
                japaneseLocale
              ) else {
            return romanizeGenericGroup(group)
        }

        var romSyls: [SGSpicySyllable] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while tokenType != [] {
            let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard r.location != kCFNotFound, r.length > 0 else {
                tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
                continue
            }
            let tokStart = r.location
            let tokEnd = r.location + r.length

            // Find all original syllables overlapping this Japanese tokenizer word range.
            var matchedStartMs: Int?
            var matchedEndMs: Int?
            for sp in spans {
                if sp.utf16End <= tokStart { continue }
                if sp.utf16Start >= tokEnd { break }
                if matchedStartMs == nil { matchedStartMs = sp.startMs }
                matchedEndMs = max(matchedEndMs ?? sp.endMs, sp.endMs)
            }

            let rawSub = (CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, r) as String?) ?? ""
            let trimmedSub = rawSub.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedSub.isEmpty {
                tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
                continue
            }

            let transcribed: String
            if containsNonLatinScript(trimmedSub) {
                if let attr = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
                   !attr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    transcribed = cleanLatin(attr)
                } else {
                    transcribed = genericRomanizeToken(trimmedSub)
                }
            } else {
                transcribed = trimmedSub
            }

            let sMs = matchedStartMs ?? group.startTimeMs
            let eMs = max(sMs, matchedEndMs ?? sMs)
            if !transcribed.isEmpty {
                romSyls.append(SGSpicySyllable(
                    text: transcribed,
                    startTimeMs: sMs,
                    endTimeMs: eMs,
                    isPartOfWord: false,
                    joinedToPrevious: false
                ))
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }

        // Preserve timing monotonically if tokenizer returned nothing usable.
        guard !romSyls.isEmpty else { return romanizeGenericGroup(group) }
        return romSyls
    }

    /// Romanizes each syllable token individually, preserving exact `startTimeMs` and `endTimeMs`.
    private static func romanizeGenericGroup(_ group: SGSpicyVocalGroup) -> [SGSpicySyllable] {
        return group.syllables.map { syl in
            let romText = genericRomanizeToken(syl.text)
            return SGSpicySyllable(
                text: romText,
                startTimeMs: syl.startTimeMs,
                endTimeMs: syl.endTimeMs,
                isPartOfWord: syl.isPartOfWord,
                joinedToPrevious: syl.joinedToPrevious
            )
        }
    }

    /// Returns a copy of `document` with word-by-word synced offline romanization populated on
    /// non-Latin lines that lack native source pronunciation. Never makes network calls.
    static func applyOfflineRomanization(to document: SGSpicyLyricDocument) -> SGSpicyLyricDocument {
        guard !document.isInstrumental, !document.lines.isEmpty else { return document }

        // Detect Japanese at the document level so pure-Kanji lines inside Japanese songs
        // still use the `ja` CFStringTokenizer instead of Chinese Pinyin.
        let isJapaneseDocument = document.lines.contains { containsJapaneseKana($0.lead.plainText) }
        var changed = false

        let newLines = document.lines.map { line -> SGSpicyLyricLine in
            let leadHasNative = !line.lead.romanizedSyllables.isEmpty || (line.lead.romanizedPlain?.isEmpty == false)
            guard !leadHasNative else { return line }
            guard containsNonLatinScript(line.lead.plainText) else { return line }

            let isJaLine = isJapaneseDocument || containsJapaneseKana(line.lead.plainText)
            let romSyls = isJaLine ? romanizeJapaneseGroup(line.lead) : romanizeGenericGroup(line.lead)
            guard !romSyls.isEmpty else { return line }

            let romPlain = SGSpicyVocalGroup.assembleText(from: romSyls)
            guard !romPlain.isEmpty, romPlain.lowercased() != line.lead.plainText.lowercased() else {
                return line
            }

            changed = true
            let updatedLead = SGSpicyVocalGroup(
                syllables: line.lead.syllables,
                startTimeMs: line.lead.startTimeMs,
                endTimeMs: line.lead.endTimeMs,
                isBackground: line.lead.isBackground,
                romanizedSyllables: romSyls,
                romanizedPlain: romPlain,
                translation: line.lead.translation
            )

            let updatedBgs = line.backgrounds.map { bg -> SGSpicyVocalGroup in
                guard bg.romanizedSyllables.isEmpty && (bg.romanizedPlain?.isEmpty != false),
                      containsNonLatinScript(bg.plainText) else {
                    return bg
                }
                let bgJa = isJapaneseDocument || containsJapaneseKana(bg.plainText)
                let bgRomSyls = bgJa ? romanizeJapaneseGroup(bg) : romanizeGenericGroup(bg)
                let bgRomPlain = SGSpicyVocalGroup.assembleText(from: bgRomSyls)
                return SGSpicyVocalGroup(
                    syllables: bg.syllables,
                    startTimeMs: bg.startTimeMs,
                    endTimeMs: bg.endTimeMs,
                    isBackground: bg.isBackground,
                    romanizedSyllables: bgRomSyls,
                    romanizedPlain: bgRomPlain.isEmpty ? nil : bgRomPlain,
                    translation: bg.translation
                )
            }

            return SGSpicyLyricLine(
                startTimeMs: line.startTimeMs,
                endTimeMs: line.endTimeMs,
                syncType: line.syncType,
                agent: line.agent,
                isOppositeAligned: line.isOppositeAligned,
                isBackgroundLine: line.isBackgroundLine,
                lead: updatedLead,
                backgrounds: updatedBgs
            )
        }

        guard changed else { return document }
        return cloneDocument(document, lines: newLines)
    }

    /// Applies batched translations by line index. When `overrideExisting` is true (explicit
    /// Gemini Translation mode), Gemini's translation replaces the source translation for display.
    static func applyTranslations(
        _ translations: [Int: String],
        to document: SGSpicyLyricDocument,
        overrideExisting: Bool = true
    ) -> SGSpicyLyricDocument {
        guard !translations.isEmpty, !document.lines.isEmpty else { return document }
        var changed = false
        let newLines = document.lines.enumerated().map { idx, line -> SGSpicyLyricLine in
            if !overrideExisting, let existing = line.lead.translation, !existing.isEmpty {
                return line
            }
            guard let translated = translations[idx]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translated.isEmpty else {
                return line
            }
            changed = true
            let updatedLead = SGSpicyVocalGroup(
                syllables: line.lead.syllables,
                startTimeMs: line.lead.startTimeMs,
                endTimeMs: line.lead.endTimeMs,
                isBackground: line.lead.isBackground,
                romanizedSyllables: line.lead.romanizedSyllables,
                romanizedPlain: line.lead.romanizedPlain,
                translation: translated
            )
            return SGSpicyLyricLine(
                startTimeMs: line.startTimeMs,
                endTimeMs: line.endTimeMs,
                syncType: line.syncType,
                agent: line.agent,
                isOppositeAligned: line.isOppositeAligned,
                isBackgroundLine: line.isBackgroundLine,
                lead: updatedLead,
                backgrounds: line.backgrounds
            )
        }
        guard changed else { return document }
        return cloneDocument(document, lines: newLines)
    }

    static func cloneDocument(_ doc: SGSpicyLyricDocument, lines: [SGSpicyLyricLine]) -> SGSpicyLyricDocument {
        return SGSpicyLyricDocument(
            trackURI: doc.trackURI,
            sourceId: doc.sourceId,
            sourceName: doc.sourceName,
            syncType: doc.syncType,
            lines: lines,
            songwriters: doc.songwriters,
            mapperCredit: doc.mapperCredit,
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

    // MARK: - Single-Batch Gemini Translation (Standard generateContent Endpoint)

    static func translateBatchWithGemini(
        lines: [String],
        targetLanguageName: String,
        apiKey: String
    ) async -> SGGeminiTranslationResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "Gemini API key not set")
        }
        guard !lines.isEmpty else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "No lyrics to translate")
        }
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent") else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "Invalid Gemini endpoint")
        }

        let indexedInput: [[String: Any]] = lines.enumerated().map { idx, text in
            ["i": idx, "t": text]
        }
        guard let inputData = try? JSONSerialization.data(withJSONObject: indexedInput, options: []),
              let inputJSON = String(data: inputData, encoding: .utf8) else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "Failed to encode lyrics")
        }

        let prompt = """
            Translate each song lyric line below into natural, poetic \(targetLanguageName). \
            Preserve exact line indices "i". If a line is already in \(targetLanguageName) or is empty/punctuation, return it unchanged. \
            Respond ONLY with a valid JSON object mapping string line indices to translated strings (no markdown fences, no commentary). \
            Example: {"0":"...","1":"..."}
            Lines: \(inputJSON)
            """

        // No deprecated sampling parameters (temperature, top_p, top_k) and no custom Api-Revision header.
        let body: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": prompt]
                    ]
                ]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "Failed to serialize request")
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else {
                return SGGeminiTranslationResult(translations: nil, errorMessage: nil)
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let apiDetail = extractAPIErrorMessage(from: data)
                if http.statusCode == 400 || http.statusCode == 401 || http.statusCode == 403 {
                    return SGGeminiTranslationResult(
                        translations: nil,
                        errorMessage: apiDetail ?? "Gemini key error (HTTP \(http.statusCode))"
                    )
                }
                if http.statusCode == 429 {
                    return SGGeminiTranslationResult(
                        translations: nil,
                        errorMessage: "Gemini quota exceeded (HTTP 429)"
                    )
                }
                return SGGeminiTranslationResult(
                    translations: nil,
                    errorMessage: apiDetail ?? "Gemini error (HTTP \(http.statusCode))"
                )
            }
            guard let rawText = extractResponseText(from: data) else {
                return SGGeminiTranslationResult(translations: nil, errorMessage: "Gemini returned empty text")
            }
            guard let parsed = parseTranslationJSON(rawText), !parsed.isEmpty else {
                return SGGeminiTranslationResult(translations: nil, errorMessage: "Could not parse Gemini translation")
            }
            return SGGeminiTranslationResult(translations: parsed, errorMessage: nil)
        } catch {
            if Task.isCancelled {
                return SGGeminiTranslationResult(translations: nil, errorMessage: nil)
            }
            return SGGeminiTranslationResult(
                translations: nil,
                errorMessage: "Gemini request failed: \(error.localizedDescription)"
            )
        }
    }

    private static func extractAPIErrorMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let err = root["error"] as? [String: Any],
              let msg = err["message"] as? String else {
            return nil
        }
        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 90 ? String(trimmed.prefix(87)) + "…" : trimmed
    }

    private static func extractResponseText(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }
        if let candidates = root["candidates"] as? [[String: Any]],
           let content = candidates.first?["content"] as? [String: Any],
           let parts = content["parts"] as? [[String: Any]] {
            let combined = parts.compactMap { $0["text"] as? String }.joined()
            if !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return combined
            }
        }
        return nil
    }

    private static func parseTranslationJSON(_ raw: String) -> [Int: String]? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if let endFence = cleaned.range(of: "```", options: .backwards) {
                cleaned = String(cleaned[..<endFence.lowerBound])
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let objStart = cleaned.firstIndex(of: "{"), let objEnd = cleaned.lastIndex(of: "}"), objStart < objEnd {
            let slice = String(cleaned[objStart...objEnd])
            if let data = slice.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                var result: [Int: String] = [:]
                for (k, v) in dict {
                    guard let idx = Int(k), let str = v as? String else { continue }
                    result[idx] = str
                }
                if !result.isEmpty { return result }
            }
        }
        if let arrStart = cleaned.firstIndex(of: "["), let arrEnd = cleaned.lastIndex(of: "]"), arrStart < arrEnd {
            let slice = String(cleaned[arrStart...arrEnd])
            if let data = slice.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data, options: []) as? [[String: Any]] {
                var result: [Int: String] = [:]
                for item in arr {
                    if let idx = item["i"] as? Int, let str = item["t"] as? String {
                        result[idx] = str
                    }
                }
                if !result.isEmpty { return result }
            }
        }
        return nil
    }
}
