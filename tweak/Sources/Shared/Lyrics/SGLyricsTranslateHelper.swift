// Offline romanization (100% local, zero network calls via CFStringTransform / String.applyingTransform)
// and single-batch Gemini translation helper for Prism's lyrics renderer.

import Foundation

internal enum SGLyricsTranslateHelper {

    // MARK: - Offline Romanization (Japanese, Chinese, Korean, Cyrillic, Greek, Arabic, Thai, etc.)

    /// Returns true if the text contains any non-Latin letter script worth romanizing.
    static func containsNonLatinScript(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Skip ASCII, Latin-1 Supplement, Latin Extended-A/B/Additional, punctuation, digits.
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

    /// 100% local romanization using Apple's built-in transform engine (no network calls).
    static func romanizeLine(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, containsNonLatinScript(trimmed) else { return nil }
        guard let latin = trimmed.applyingTransform(.toLatin, reverse: false) else { return nil }
        let stripped = latin.applyingTransform(.stripCombiningMarks, reverse: false) ?? latin
        let cleaned = stripped
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.lowercased() != trimmed.lowercased() else { return nil }
        return cleaned
    }

    /// Returns a copy of `document` with offline romanization populated on non-Latin lines that lack native pronunciation.
    static func applyOfflineRomanization(to document: SGSpicyLyricDocument) -> SGSpicyLyricDocument {
        guard !document.isInstrumental, !document.lines.isEmpty else { return document }
        var changed = false
        let newLines = document.lines.map { line -> SGSpicyLyricLine in
            let leadHasNative = !line.lead.romanizedSyllables.isEmpty || (line.lead.romanizedPlain?.isEmpty == false)
            guard !leadHasNative else { return line }
            guard let rom = romanizeLine(line.lead.plainText) else { return line }
            changed = true
            let updatedLead = SGSpicyVocalGroup(
                syllables: line.lead.syllables,
                startTimeMs: line.lead.startTimeMs,
                endTimeMs: line.lead.endTimeMs,
                isBackground: line.lead.isBackground,
                romanizedSyllables: line.lead.romanizedSyllables,
                romanizedPlain: rom,
                translation: line.lead.translation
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

    /// Returns a copy of `document` with batched translations applied by line index (preserving native translations when present).
    static func applyTranslations(_ translations: [Int: String], to document: SGSpicyLyricDocument) -> SGSpicyLyricDocument {
        guard !translations.isEmpty, !document.lines.isEmpty else { return document }
        var changed = false
        let newLines = document.lines.enumerated().map { idx, line -> SGSpicyLyricLine in
            if let existing = line.lead.translation, !existing.isEmpty {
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

    // MARK: - Single-Batch Gemini Translation (Interactions API — gemini-3.5-flash-lite)

    static func translateBatchWithGemini(
        lines: [String],
        targetLanguageName: String,
        apiKey: String
    ) async -> [Int: String]? {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, !lines.isEmpty,
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions") else {
            return nil
        }

        let indexedInput: [[String: Any]] = lines.enumerated().map { idx, text in
            ["i": idx, "t": text]
        }
        guard let inputData = try? JSONSerialization.data(withJSONObject: indexedInput, options: []),
              let inputJSON = String(data: inputData, encoding: .utf8) else {
            return nil
        }

        let prompt = """
            Translate each song lyric line below into natural, poetic \(targetLanguageName). \
            Preserve exact line indices "i". If a line is already in \(targetLanguageName) or is empty/punctuation, return it unchanged. \
            Respond ONLY with a valid JSON object mapping string line indices to translated strings (no markdown fences, no commentary). \
            Example: {"0":"...","1":"..."}
            Lines: \(inputJSON)
            """

        let body: [String: Any] = [
            "model": "gemini-3.5-flash-lite",
            "input": prompt,
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            return nil
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2026-05-20", forHTTPHeaderField: "Api-Revision")
        request.httpBody = bodyData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return nil }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard let rawText = extractResponseText(from: data) else { return nil }
            return parseTranslationJSON(rawText)
        } catch {
            return nil
        }
    }

    private static func extractResponseText(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }
        // Interactions API format: { "outputs": [ { "type": "text", "text": "..." } ] }
        if let outputs = root["outputs"] as? [[String: Any]] {
            for item in outputs.reversed() {
                if let text = item["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return text
                }
            }
        }
        if let text = root["text"] as? String, !text.isEmpty {
            return text
        }
        // Fallback generateContent format: candidates[0].content.parts[0].text
        if let candidates = root["candidates"] as? [[String: Any]],
           let content = candidates.first?["content"] as? [String: Any],
           let parts = content["parts"] as? [[String: Any]],
           let text = parts.first?["text"] as? String,
           !text.isEmpty {
            return text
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
        // Slice between outermost { ... } or [ ... ] in case extra prose wrapped it.
        if let objStart = cleaned.firstIndex(of: "{"), let objEnd = cleaned.lastIndex(of: "}"), objStart < objEnd {
            let slice = String(cleaned[objStart...objEnd])
            if let data = slice.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                var result: [Int: String] = [:]
                for (k, v) in dict {
                    guard let idx = Int(k), let str = v as? String else { continue }
                    result[idx] = str
                }
                return result.isEmpty ? nil : result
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
                return result.isEmpty ? nil : result
            }
        }
        return nil
    }
}
