// Offline word-by-word synced romanization (Japanese-aware via CFStringTokenizer `ja` locale,
// with .toLatin fallback for other non-Latin scripts) and single-batch Gemini translation using
// the standard generateContent REST endpoint with structured error reporting.

import Foundation
import CoreFoundation
import NaturalLanguage
import os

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
    /// Any translation that is empty or identical to the original line (after normalization) is dropped.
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
            guard let rawTranslated = translations[idx]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTranslated.isEmpty,
                  !isSameNormalizedText(rawTranslated, line.lead.plainText) else {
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
                translation: rawTranslated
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

    // MARK: - Language Detection & Duplicate Filtering

    private static let latinTargetCodes: Set<String> = [
        "en", "es", "fr", "de", "pt", "it", "nl", "pl", "tr", "vi",
        "id", "sv", "no", "nb", "nn", "da", "fi", "ro", "cs", "hu",
        "tl", "ms", "ca", "hr", "sk", "sl", "et", "lv", "lt"
    ]

    static func normalizeForComparison(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        var out = ""
        out.reserveCapacity(folded.count)
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func isSameNormalizedText(_ a: String, _ b: String) -> Bool {
        let na = normalizeForComparison(a)
        let nb = normalizeForComparison(b)
        if na.isEmpty || nb.isEmpty { return na == nb }
        return na == nb
    }

    private static func baseLanguageCode(for code: String) -> String {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let dash = lower.firstIndex(of: "-") {
            return String(lower[..<dash])
        }
        if let under = lower.firstIndex(of: "_") {
            return String(lower[..<under])
        }
        return lower
    }

    private static func hasNonLatinLetters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0370...0x03FF).contains(v) // Greek
                || (0x0400...0x052F).contains(v) // Cyrillic
                || (0x0590...0x05FF).contains(v) // Hebrew
                || (0x0600...0x06FF).contains(v) // Arabic
                || (0x0900...0x0D7F).contains(v) // Indic (Devanagari, etc.)
                || (0x0E00...0x0EFF).contains(v) // Thai / Lao
                || (0x1100...0x11FF).contains(v) // Hangul Jamo
                || (0x3040...0x30FF).contains(v) // Hiragana / Katakana
                || (0x3130...0x318F).contains(v) // Hangul Compat
                || (0x3400...0x4DBF).contains(v) // CJK Ext A
                || (0x4E00...0x9FFF).contains(v) // CJK Unified
                || (0xAC00...0xD7AF).contains(v) // Hangul Syllables
                || (0xF900...0xFAFF).contains(v) // CJK Compat
                || (0x20000...0x2A6DF).contains(v) { // CJK Ext B
                return true
            }
        }
        return false
    }

    private static func hasMultiLetterLatinWord(_ text: String) -> Bool {
        var run = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) || (0x00C0...0x024F).contains(v) {
                run += 1
                if run >= 2 { return true }
            } else {
                run = 0
            }
        }
        return false
    }

    private static func hasTargetScriptMismatch(_ text: String, targetBase: String) -> Bool {
        if latinTargetCodes.contains(targetBase) {
            return hasNonLatinLetters(text)
        }
        switch targetBase {
        case "ja":
            if hasMultiLetterLatinWord(text) { return true }
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if (0xAC00...0xD7AF).contains(v) || (0x0400...0x052F).contains(v) || (0x0600...0x06FF).contains(v) || (0x0E00...0x0EFF).contains(v) {
                    return true
                }
            }
            return false
        case "zh":
            if hasMultiLetterLatinWord(text) { return true }
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0x0400...0x052F).contains(v) || (0x0600...0x06FF).contains(v) {
                    return true
                }
            }
            return false
        case "ko":
            if hasMultiLetterLatinWord(text) { return true }
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0x0400...0x052F).contains(v) || (0x0600...0x06FF).contains(v) {
                    return true
                }
            }
            return false
        case "ru", "uk":
            if hasMultiLetterLatinWord(text) { return true }
            return text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) }
        default:
            return hasMultiLetterLatinWord(text)
        }
    }

    static func lineNeedsTranslation(_ rawLine: String, targetLanguageCode: String) -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let letterCount = trimmed.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letterCount > 0 else { return false }

        let targetBase = baseLanguageCode(for: targetLanguageCode)
        // Fast, deterministic script check handles Japanese/Chinese/Korean/Cyrillic/Arabic/etc. and mixed lines.
        if hasTargetScriptMismatch(trimmed, targetBase: targetBase) {
            return true
        }

        // For same-script lines (e.g., Spanish/French vs English), use NLLanguageRecognizer.
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        guard let top = hypotheses.max(by: { $0.value < $1.value }) else {
            return false
        }

        let targetIsMatched: (NLLanguage) -> Bool = { lang in
            let code = baseLanguageCode(for: lang.rawValue)
            if targetBase == "zh" { return code == "zh" }
            return code == targetBase
        }

        // Very short lines are noisy for statistical detection — require higher confidence.
        let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace }).count
        let isShort = (wordCount <= 2 || letterCount < 10)
        if !targetIsMatched(top.key) {
            let threshold = isShort ? 0.65 : 0.42
            return top.value >= threshold
        }
        // Check for mixed-language same-script lines (e.g., "I want you te quiero").
        if !isShort {
            for (lang, prob) in hypotheses where !targetIsMatched(lang) {
                if prob >= 0.28 {
                    return true
                }
            }
        }
        return false
    }

    static func filterDuplicateTranslations(_ translations: [Int: String], originalLines: [String]) -> [Int: String] {
        var filtered: [Int: String] = [:]
        for (idx, rawTrans) in translations {
            guard idx >= 0, idx < originalLines.count else { continue }
            let trimmed = rawTrans.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if isSameNormalizedText(trimmed, originalLines[idx]) { continue }
            filtered[idx] = trimmed
        }
        return filtered
    }

    // MARK: - Single-Batch Gemini Translation (Standard generateContent Endpoint)

    private struct BackoffState: Sendable {
        var consecutiveFailures: Int = 0
        var nextAllowedAttemptTime: TimeInterval = 0
    }
    private static let backoffState = OSAllocatedUnfairLock(initialState: BackoffState())

    private static func checkBackoffRemaining() -> TimeInterval {
        backoffState.withLock { st in
            max(0, st.nextAllowedAttemptTime - Date().timeIntervalSinceReferenceDate)
        }
    }

    private static func recordNetworkFailure() {
        backoffState.withLock { st in
            st.consecutiveFailures = min(st.consecutiveFailures + 1, 5)
            let delay = min(30.0, pow(2.0, Double(st.consecutiveFailures))) // 2s, 4s, 8s, 16s, 30s
            st.nextAllowedAttemptTime = Date().timeIntervalSinceReferenceDate + delay
        }
    }

    private static func resetBackoff() {
        backoffState.withLock { st in
            st.consecutiveFailures = 0
            st.nextAllowedAttemptTime = 0
        }
    }

    static func translateBatchWithGemini(
        lines: [String],
        targetLanguageName: String,
        targetLanguageCode: String = "en",
        apiKey: String
    ) async -> SGGeminiTranslationResult {
        guard !Task.isCancelled else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: nil)
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "Gemini API key not set")
        }
        let cooldown = checkBackoffRemaining()
        if cooldown > 0.25 {
            return SGGeminiTranslationResult(
                translations: nil,
                errorMessage: "Translation cooling down (\(Int(ceil(cooldown)))s)"
            )
        }
        guard !lines.isEmpty else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "No lyrics to translate")
        }

        let targetIndices = lines.indices.filter { lineNeedsTranslation(lines[$0], targetLanguageCode: targetLanguageCode) }
        if targetIndices.isEmpty {
            return SGGeminiTranslationResult(translations: [:], errorMessage: nil)
        }

        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent") else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "Invalid Gemini endpoint")
        }

        let indexedInput: [[String: Any]] = targetIndices.map { idx in
            ["i": idx, "t": lines[idx]]
        }
        guard let inputData = try? JSONSerialization.data(withJSONObject: indexedInput, options: []),
              let inputJSON = String(data: inputData, encoding: .utf8) else {
            return SGGeminiTranslationResult(translations: nil, errorMessage: "Failed to encode lyrics")
        }

        let prompt = """
            Translate each song lyric line below into natural, poetic \(targetLanguageName). \
            Preserve exact line indices "i". ONLY translate lines that are in another language or contain foreign phrases mixed in. \
            Return null or "" for any line that is already entirely in \(targetLanguageName), empty, or only punctuation/vocals. \
            Respond ONLY with a valid JSON object mapping string line indices to translated strings or null (no markdown fences, no commentary). \
            Example: {"0":"...","1":null}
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
                    recordNetworkFailure()
                    return SGGeminiTranslationResult(
                        translations: nil,
                        errorMessage: "Gemini quota exceeded (HTTP 429)"
                    )
                }
                recordNetworkFailure()
                return SGGeminiTranslationResult(
                    translations: nil,
                    errorMessage: apiDetail ?? "Gemini error (HTTP \(http.statusCode))"
                )
            }
            guard let rawText = extractResponseText(from: data) else {
                return SGGeminiTranslationResult(translations: nil, errorMessage: "Gemini returned empty text")
            }
            guard let parsed = parseTranslationJSON(rawText) else {
                return SGGeminiTranslationResult(translations: nil, errorMessage: "Could not parse Gemini translation")
            }
            resetBackoff()
            let filtered = filterDuplicateTranslations(parsed, originalLines: lines)
            return SGGeminiTranslationResult(translations: filtered, errorMessage: nil)
        } catch {
            if Task.isCancelled {
                return SGGeminiTranslationResult(translations: nil, errorMessage: nil)
            }
            recordNetworkFailure()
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
                    guard let idx = Int(k) else { continue }
                    if let str = v as? String {
                        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { result[idx] = trimmed }
                    }
                    // NSNull / empty string means "already in target language" — intentionally omitted.
                }
                return result
            }
        }
        if let arrStart = cleaned.firstIndex(of: "["), let arrEnd = cleaned.lastIndex(of: "]"), arrStart < arrEnd {
            let slice = String(cleaned[arrStart...arrEnd])
            if let data = slice.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data, options: []) as? [[String: Any]] {
                var result: [Int: String] = [:]
                for item in arr {
                    if let idx = item["i"] as? Int, let str = item["t"] as? String {
                        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { result[idx] = trimmed }
                    }
                }
                return result
            }
        }
        return nil
    }
}
