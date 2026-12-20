// Native Swift decoder & parser for Kugou KRC (XOR + zlib) and QQ Music QRC (TripleDES-ECB + zlib).
// Uses only built-in Apple SDK frameworks (Foundation, CommonCrypto, Compression).

import Foundation
import CommonCrypto
import Compression

@objc(SGRegionalLyricsDecoder)
public final class SGRegionalLyricsDecoder: NSObject {

    private static let krcKey: [UInt8] = [
        0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
        0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69
    ]

    // Standard QQ Music static 24-byte TripleDES-ECB decryption key.
    private static let qrcKey: [UInt8] = Array("!@#)(*$%123ZXC!@!@#)(NHL".utf8)

    private static let krcLineRegex = try? NSRegularExpression(pattern: "^\\[(\\d+),(\\d+)\\](.*)$")
    private static let krcWordRegex = try? NSRegularExpression(pattern: "<(\\d+),(\\d+),-?\\d+>([^<]*)")
    private static let qrcLineRegex = try? NSRegularExpression(pattern: "^\\[(\\d+),(\\d+)\\](.*)$")
    private static let qrcWordRegex = try? NSRegularExpression(pattern: "([^(]*?)\\((\\d+),(\\d+)\\)")
    private static let xmlContentRegex = try? NSRegularExpression(pattern: "LyricContent=\"([^\"]*)\"", options: [.dotMatchesLineSeparators])
    private static let lrcLineRegex = try? NSRegularExpression(pattern: "\\[(\\d{1,3}):(\\d{1,2})(?:[.:](\\d{1,3}))?\\](.*)")

    // MARK: - Shared Helpers

    private static func inflateZlib(_ data: Data) -> Data? {
        guard data.count >= 6 else { return nil }
        let bytes = [UInt8](data)

        // Strip standard 2-byte zlib header (and optional 4-byte preset dictionary ID).
        var startOffset = 0
        if bytes.count >= 2 && (bytes[0] & 0x0F) == 0x08 && ((UInt16(bytes[0]) << 8 | UInt16(bytes[1])) % 31) == 0 {
            startOffset = 2
            if (bytes[1] & 0x20) != 0 {
                startOffset += 4
            }
        }
        guard startOffset < bytes.count else { return nil }

        // Strip trailing 4-byte Adler-32 checksum if present.
        let endOffset = (startOffset > 0 && bytes.count > startOffset + 4) ? (bytes.count - 4) : bytes.count
        let payload = Array(bytes[startOffset..<endOffset])
        guard !payload.isEmpty else { return nil }

        var capacity = max(4096, payload.count * 6)
        let maxCapacity = 2 * 1024 * 1024
        while capacity <= maxCapacity {
            var dest = [UInt8](repeating: 0, count: capacity)
            let decodedCount = payload.withUnsafeBufferPointer { srcPtr -> Int in
                guard let srcBase = srcPtr.baseAddress else { return 0 }
                return dest.withUnsafeMutableBufferPointer { dstPtr -> Int in
                    guard let dstBase = dstPtr.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase,
                        capacity,
                        srcBase,
                        payload.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if decodedCount == 0 {
                return nil
            }
            if decodedCount < capacity {
                return Data(dest[0..<decodedCount])
            }
            capacity *= 2
        }
        return nil
    }

    private static func hexDecode(_ hex: String) -> Data? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 16, cleaned.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return Data(out)
    }

    private static func decryptTripleDESECB(_ data: Data, key: [UInt8]) -> Data? {
        guard key.count == kCCKeySize3DES, !data.isEmpty, data.count % kCCBlockSize3DES == 0 else {
            return nil
        }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSize3DES)
        var moved = 0
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                out.withUnsafeMutableBytes { outPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithm3DES),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress,
                        key.count,
                        nil,
                        dataPtr.baseAddress,
                        data.count,
                        outPtr.baseAddress,
                        outPtr.count,
                        &moved
                    )
                }
            }
        }
        guard status == kCCSuccess, moved > 0 else { return nil }
        return Data(out[0..<moved])
    }

    private static func unescapeXML(_ raw: String) -> String {
        return raw
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#10;", with: "\n")
            .replacingOccurrences(of: "&#13;", with: "\r")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func isMetadataTag(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[") else { return true }
        let metaPrefixes = ["[id:", "[ar:", "[ti:", "[al:", "[by:", "[offset:", "[language:", "[total:", "[hash:", "[sign:", "[qq:", "[kana:"]
        let lower = trimmed.lowercased()
        return metaPrefixes.contains { lower.hasPrefix($0) }
    }

    private static func parseTranslationMap(base64LRC: String?) -> [(ms: Int, text: String)] {
        guard let b64 = base64LRC?.trimmingCharacters(in: .whitespacesAndNewlines),
              !b64.isEmpty,
              let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
              let lrc = String(data: decoded, encoding: .utf8),
              let regex = lrcLineRegex else {
            return []
        }
        var rows: [(ms: Int, text: String)] = []
        for rawRow in lrc.components(separatedBy: .newlines) {
            let ns = rawRow as NSString
            guard let m = regex.firstMatch(in: rawRow, range: NSRange(location: 0, length: ns.length)) else { continue }
            let mins = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let secs = Int(ns.substring(with: m.range(at: 2))) ?? 0
            var frac = 0
            if m.range(at: 3).location != NSNotFound {
                let digits = ns.substring(with: m.range(at: 3))
                let v = Int(digits) ?? 0
                if digits.count == 1 { frac = v * 100 }
                else if digits.count == 2 { frac = v * 10 }
                else { frac = v }
            }
            let text = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || text == "//" { continue }
            rows.append((ms: (mins * 60 + secs) * 1000 + frac, text: text))
        }
        return rows
    }

    private static func matchTranslation(forStartMs startMs: Int, in map: [(ms: Int, text: String)]) -> String? {
        guard !map.isEmpty else { return nil }
        var best: String?
        var bestDiff = 1200
        for item in map {
            let diff = abs(item.ms - startMs)
            if diff <= bestDiff {
                bestDiff = diff
                best = item.text
            }
        }
        return best
    }

    private static func appendToken(
        rawPiece: String,
        startMs: Int,
        endMs: Int,
        into syllables: inout [SGSpicySyllable],
        spacedBefore: inout Bool
    ) {
        let trimmed = rawPiece.trimmingCharacters(in: .whitespacesAndNewlines)
        let hadLeadingSpace = rawPiece.first?.isWhitespace == true
        let hadTrailingSpace = rawPiece.last?.isWhitespace == true

        guard !trimmed.isEmpty else {
            spacedBefore = true
            return
        }

        let unspaced = SGSpicyLyricsParser.containsUnspacedScript(trimmed)
        let joined = !syllables.isEmpty && !hadLeadingSpace && !spacedBefore
        if joined && !syllables.isEmpty {
            let prev = syllables.removeLast()
            syllables.append(SGSpicySyllable(
                text: prev.text,
                startTimeMs: prev.startTimeMs,
                endTimeMs: prev.endTimeMs,
                isPartOfWord: true,
                joinedToPrevious: prev.joinedToPrevious,
                romanizedText: prev.romanizedText
            ))
        }

        syllables.append(SGSpicySyllable(
            text: trimmed,
            startTimeMs: max(0, startMs),
            endTimeMs: max(max(0, startMs), endMs),
            isPartOfWord: false,
            joinedToPrevious: joined,
            romanizedText: nil
        ))
        spacedBefore = hadTrailingSpace || unspaced
    }

    // MARK: - Kugou KRC (Base64 -> strip "krc1" -> XOR -> zlib)

    @objc(decodeKRC:trackURI:)
    public static func decodeKRC(_ base64Content: String, trackURI: String) -> SGSpicyLyricDocument? {
        let cleaned = base64Content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let raw = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters),
              raw.count > 4 else {
            return nil
        }

        // Verify "krc1" magic header (0x6b, 0x72, 0x63, 0x31).
        let bytes = [UInt8](raw)
        guard bytes[0] == 0x6b, bytes[1] == 0x72, bytes[2] == 0x63, bytes[3] == 0x31 else {
            return nil
        }

        var xored = [UInt8](repeating: 0, count: bytes.count - 4)
        for i in 4..<bytes.count {
            xored[i - 4] = bytes[i] ^ krcKey[(i - 4) % krcKey.count]
        }

        guard let inflated = inflateZlib(Data(xored)),
              let text = String(data: inflated, encoding: .utf8),
              let lineRegex = krcLineRegex,
              let wordRegex = krcWordRegex else {
            return nil
        }

        var lines: [SGSpicyLyricLine] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty, !isMetadataTag(trimmedLine) else { continue }
            let ns = trimmedLine as NSString
            guard let lm = lineRegex.firstMatch(in: trimmedLine, range: NSRange(location: 0, length: ns.length)) else {
                continue
            }
            let lineStart = Int(ns.substring(with: lm.range(at: 1))) ?? 0
            let lineDur = Int(ns.substring(with: lm.range(at: 2))) ?? 0
            let lineEnd = max(lineStart, lineStart + lineDur)
            let body = ns.substring(with: lm.range(at: 3))
            let bodyNS = body as NSString
            let matches = wordRegex.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            guard !matches.isEmpty else { continue }

            var syllables: [SGSpicySyllable] = []
            var spacedBefore = true
            for wm in matches {
                let offsetMs = Int(bodyNS.substring(with: wm.range(at: 1))) ?? 0
                let durMs = Int(bodyNS.substring(with: wm.range(at: 2))) ?? 0
                let piece = bodyNS.substring(with: wm.range(at: 3))
                let wStart = lineStart + offsetMs
                let wEnd = max(wStart, wStart + durMs)
                appendToken(rawPiece: piece, startMs: wStart, endMs: wEnd, into: &syllables, spacedBefore: &spacedBefore)
            }
            guard !syllables.isEmpty else { continue }
            let group = SGSpicyVocalGroup(
                syllables: syllables,
                startTimeMs: lineStart,
                endTimeMs: max(lineEnd, syllables.last?.endTimeMs ?? lineStart),
                isBackground: false
            )
            lines.append(SGSpicyLyricLine(
                startTimeMs: group.startTimeMs,
                endTimeMs: group.endTimeMs,
                syncType: .syllable,
                lead: group
            ))
        }

        guard !lines.isEmpty else { return nil }
        return SGSpicyLyricDocument(
            trackURI: SGSpicyLyricsCache.canonicalTrackURI(trackURI),
            sourceId: "krc",
            sourceName: "Kugou",
            syncType: .syllable,
            lines: lines
        )
    }

    // MARK: - QQ Music QRC (Hex -> TripleDES-ECB -> zlib -> XML LyricContent)

    @objc(decodeQRC:trackURI:translationBase64:)
    public static func decodeQRC(
        _ hexOrPlainContent: String,
        trackURI: String,
        translationBase64: String?
    ) -> SGSpicyLyricDocument? {
        let trimmed = hexOrPlainContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var decodedText: String?
        if let encrypted = hexDecode(trimmed),
           let decrypted = decryptTripleDESECB(encrypted, key: qrcKey),
           let inflated = inflateZlib(decrypted),
           let utf8 = String(data: inflated, encoding: .utf8) {
            decodedText = utf8
        } else if trimmed.contains("[") && trimmed.contains("(") {
            // Already plaintext QRC (some API mirrors return decrypted text).
            decodedText = trimmed
        } else if let b64Data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
                  let utf8 = String(data: b64Data, encoding: .utf8),
                  utf8.contains("[") {
            decodedText = utf8
        }

        guard var qrcText = decodedText, !qrcText.isEmpty else { return nil }

        if let xmlRegex = xmlContentRegex {
            let nsXML = qrcText as NSString
            if let m = xmlRegex.firstMatch(in: qrcText, range: NSRange(location: 0, length: nsXML.length)) {
                qrcText = unescapeXML(nsXML.substring(with: m.range(at: 1)))
            }
        }

        guard let lineRegex = qrcLineRegex,
              let wordRegex = qrcWordRegex else {
            return nil
        }

        let transMap = parseTranslationMap(base64LRC: translationBase64)
        var lines: [SGSpicyLyricLine] = []

        for rawLine in qrcText.components(separatedBy: .newlines) {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty, !isMetadataTag(trimmedLine) else { continue }
            let ns = trimmedLine as NSString
            guard let lm = lineRegex.firstMatch(in: trimmedLine, range: NSRange(location: 0, length: ns.length)) else {
                continue
            }
            let lineStart = Int(ns.substring(with: lm.range(at: 1))) ?? 0
            let lineDur = Int(ns.substring(with: lm.range(at: 2))) ?? 0
            let lineEnd = max(lineStart, lineStart + lineDur)
            let body = ns.substring(with: lm.range(at: 3))
            let bodyNS = body as NSString
            let matches = wordRegex.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            guard !matches.isEmpty else { continue }

            var syllables: [SGSpicySyllable] = []
            var spacedBefore = true
            for wm in matches {
                let piece = bodyNS.substring(with: wm.range(at: 1))
                let wStart = Int(bodyNS.substring(with: wm.range(at: 2))) ?? lineStart
                let wDur = Int(bodyNS.substring(with: wm.range(at: 3))) ?? 0
                let wEnd = max(wStart, wStart + wDur)
                appendToken(rawPiece: piece, startMs: wStart, endMs: wEnd, into: &syllables, spacedBefore: &spacedBefore)
            }
            guard !syllables.isEmpty else { continue }
            let translation = matchTranslation(forStartMs: lineStart, in: transMap)
            let group = SGSpicyVocalGroup(
                syllables: syllables,
                startTimeMs: lineStart,
                endTimeMs: max(lineEnd, syllables.last?.endTimeMs ?? lineStart),
                isBackground: false,
                translation: translation
            )
            lines.append(SGSpicyLyricLine(
                startTimeMs: group.startTimeMs,
                endTimeMs: group.endTimeMs,
                syncType: .syllable,
                lead: group
            ))
        }

        guard !lines.isEmpty else { return nil }
        return SGSpicyLyricDocument(
            trackURI: SGSpicyLyricsCache.canonicalTrackURI(trackURI),
            sourceId: "qrc",
            sourceName: "QQ Music",
            syncType: .syllable,
            lines: lines
        )
    }
}
