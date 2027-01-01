import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Validates external download/preview URLs against loopback, private, link-local,
/// local-network, single-label, and gateway hosts.
///
/// Residual limitation: iOS `URLSession` does not expose a pre-connect resolved-IP
/// callback, so DNS rebinding from a public hostname to a private or loopback IP
/// cannot be pinned or blocked at the socket layer here.
enum NativeExternalHostPolicy {
    static func normalizedHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host.removeFirst()
            host.removeLast()
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    static func isSafeExternalURL(_ url: URL, gatewayHost: String = NativeDownloadLinks.host) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let rawHost = url.host,
              !rawHost.isEmpty else {
            return false
        }
        return isSafeExternalHost(rawHost, gatewayHost: gatewayHost)
    }

    static func isSafeExternalHost(_ rawHost: String, gatewayHost: String = NativeDownloadLinks.host) -> Bool {
        guard !rawHost.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        let host = normalizedHost(rawHost)
        guard !host.isEmpty else { return false }

        let normalizedGateway = normalizedHost(gatewayHost)
        if !normalizedGateway.isEmpty && host == normalizedGateway {
            return false
        }
        let defaultGateway = normalizedHost(NativeDownloadLinks.host)
        if !defaultGateway.isEmpty && host == defaultGateway {
            return false
        }

        // IPv6 literal (with or without brackets or %zone scope ID).
        if host.contains(":") {
            guard let bytes = parseIPv6(host) else { return false }
            return !isBlockedIPv6(bytes)
        }

        // IPv4 literal (dotted-quad as well as non-canonical numeric/octal/hex forms like 127.1 or 0177.0.0.1).
        if let ipv4 = parseNumericIPv4(host) {
            return !isBlockedIPv4(ipv4)
        }

        // Reject localhost, .local, .internal, single-label hostnames, and malformed empty labels.
        if host == "localhost" || host.hasSuffix(".localhost") { return false }
        if host == "local" || host.hasSuffix(".local") { return false }
        if host == "internal" || host.hasSuffix(".internal") { return false }
        guard host.contains(".") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }) else { return false }
        return true
    }

    private static func isBlockedIPv4(_ address: UInt32) -> Bool {
        let a = UInt8((address >> 24) & 0xFF)
        let b = UInt8((address >> 16) & 0xFF)
        // 0.0.0.0/8 (unspecified / "this network")
        if a == 0 { return true }
        // 10.0.0.0/8 (RFC 1918 private)
        if a == 10 { return true }
        // 100.64.0.0/10 (RFC 6598 CGNAT)
        if a == 100 && (b & 0xC0) == 64 { return true }
        // 127.0.0.0/8 (loopback)
        if a == 127 { return true }
        // 169.254.0.0/16 (link-local / cloud metadata)
        if a == 169 && b == 254 { return true }
        // 172.16.0.0/12 (RFC 1918 private)
        if a == 172 && (b & 0xF0) == 16 { return true }
        // 192.168.0.0/16 (RFC 1918 private)
        if a == 192 && b == 168 { return true }
        // 198.18.0.0/15 (benchmarking)
        if a == 198 && (b == 18 || b == 19) { return true }
        // 224.0.0.0/4 (multicast) and 240.0.0.0/4 (reserved / broadcast 255.255.255.255)
        if a >= 224 { return true }
        return false
    }

    private static func isBlockedIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        let allZero = bytes.allSatisfy { $0 == 0 }
        // ::/128 (unspecified)
        if allZero { return true }
        // ::1/128 (loopback)
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        // ::/96 (IPv4-compatible)
        if bytes[0..<12].allSatisfy({ $0 == 0 }) { return true }
        // ::ffff:0:0/96 (IPv4-mapped)
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF { return true }
        // 64:ff9b::/96 and 64:ff9b:1::/48 (NAT64 / IPv4-embedded)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B { return true }
        // 100::/64 (discard-only)
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) { return true }
        // fc00::/7 (unique local addresses)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (link-local) and fec0::/10 (deprecated site-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return true }
        // ff00::/8 (multicast)
        if bytes[0] == 0xFF { return true }
        return false
    }

    private static func parseNumericIPv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt64] = []
        values.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty else { return nil }
            guard let parsed = parseIPv4Number(part) else { return nil }
            values.append(parsed)
        }
        switch values.count {
        case 1:
            guard values[0] <= 0xFFFF_FFFF else { return nil }
            return UInt32(values[0])
        case 2:
            guard values[0] <= 0xFF, values[1] <= 0xFF_FFFF else { return nil }
            return UInt32((values[0] << 24) | values[1])
        case 3:
            guard values[0] <= 0xFF, values[1] <= 0xFF, values[2] <= 0xFFFF else { return nil }
            return UInt32((values[0] << 24) | (values[1] << 16) | values[2])
        case 4:
            guard values.allSatisfy({ $0 <= 0xFF }) else { return nil }
            return UInt32((values[0] << 24) | (values[1] << 16) | (values[2] << 8) | values[3])
        default:
            return nil
        }
    }

    private static func parseIPv4Number(_ part: Substring) -> UInt64? {
        if part.hasPrefix("0x") {
            let digits = part.dropFirst(2)
            guard !digits.isEmpty else { return nil }
            return UInt64(digits, radix: 16)
        }
        if part.count > 1 && part.hasPrefix("0") {
            return UInt64(part, radix: 8)
        }
        return UInt64(part, radix: 10)
    }

    private static func parseDottedQuadIPv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let byte = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private static func parseIPv6(_ raw: String) -> [UInt8]? {
        var text = raw
        if let zoneIndex = text.firstIndex(of: "%") {
            text = String(text[..<zoneIndex])
        }
        guard !text.isEmpty else { return nil }

        let doubleColonParts = text.components(separatedBy: "::")
        guard doubleColonParts.count <= 2 else { return nil }

        func parseGroupList(_ segment: String, allowEmbeddedIPv4: Bool) -> [UInt16]? {
            if segment.isEmpty { return [] }
            let tokens = segment.split(separator: ":", omittingEmptySubsequences: false)
            var groups: [UInt16] = []
            for (index, token) in tokens.enumerated() {
                if token.isEmpty { return nil }
                if token.contains(".") {
                    guard allowEmbeddedIPv4 && index == tokens.count - 1,
                          let ipv4 = parseDottedQuadIPv4(String(token)) else { return nil }
                    groups.append(UInt16((ipv4 >> 16) & 0xFFFF))
                    groups.append(UInt16(ipv4 & 0xFFFF))
                } else {
                    guard token.count <= 4, let value = UInt16(token, radix: 16) else { return nil }
                    groups.append(value)
                }
            }
            return groups
        }

        let groups: [UInt16]
        if doubleColonParts.count == 1 {
            guard let parsed = parseGroupList(doubleColonParts[0], allowEmbeddedIPv4: true),
                  parsed.count == 8 else { return nil }
            groups = parsed
        } else {
            guard let head = parseGroupList(doubleColonParts[0], allowEmbeddedIPv4: false),
                  let tail = parseGroupList(doubleColonParts[1], allowEmbeddedIPv4: true),
                  head.count + tail.count < 8 else { return nil }
            let zeros = [UInt16](repeating: 0, count: 8 - head.count - tail.count)
            groups = head + zeros + tail
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for group in groups {
            bytes.append(UInt8((group >> 8) & 0xFF))
            bytes.append(UInt8(group & 0xFF))
        }
        return bytes
    }
}

final class AGYExternalRedirectPolicy: NSObject, URLSessionTaskDelegate {
    let gatewayHost: String

    init(gatewayHost: String = NativeDownloadLinks.host) {
        self.gatewayHost = gatewayHost
    }

    static func sanitizedRedirect(for request: URLRequest, gatewayHost: String = NativeDownloadLinks.host) -> URLRequest? {
        guard let url = request.url,
              NativeExternalHostPolicy.isSafeExternalURL(url, gatewayHost: gatewayHost) else {
            return nil
        }
        var clean = request
        clean.setValue(nil, forHTTPHeaderField: "Authorization")
        clean.setValue(nil, forHTTPHeaderField: "Cookie")
        return clean
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.sanitizedRedirect(for: request, gatewayHost: gatewayHost))
    }
}

private final class NativeFileLinksCacheBox: NSObject {
    let urls: [URL]
    init(_ urls: [URL]) { self.urls = urls }
}

enum NativeDownloadLinks {
    static let host = "agy.yectech.uk"
    private static let allowedURLChars = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "%#[]"))
    /// Matches `](destination)` and also tolerates optional horizontal spaces between `]` and `(`.
    private static let markdownLinkRegex = try! NSRegularExpression(pattern: #"\][ \t]*\(((?:[^()\n]|\([^()\n]*\))*)\)"#)
    /// Full inline markdown link matcher `[label](destination)` used as a resilient fallback when Foundation leaves links unbound.
    static let fullMarkdownLinkRegex = try! NSRegularExpression(pattern: #"(?<!\!)\[((?:[^\[\]\n]|\[[^\[\]\n]*\])+)\][ \t]*\(((?:[^()\n]|\([^()\n]*\))+)\)"#)
    /// Bare web URLs outside markdown link syntax.
    static let bareWebURLRegex = try! NSRegularExpression(pattern: #"https?://[^\s<>\[\]()\"'，。；！？、）]+"#)
    private static let bareURLRegex = try! NSRegularExpression(pattern: #"(?:https://|sandbox:/|file:///)[^\s<>\[\])]+"#)
    private static let externalExtensions: Set<String> = ["pdf", "zip", "7z", "tar", "gz", "txt", "csv", "json", "md", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "png", "jpg", "jpeg", "gif", "heic", "webp", "svg", "mp3", "mp4", "wav", "ipa", "apk", "bin", "log"]
    private static let trimChars = CharacterSet(charactersIn: "，。；,;")
    private static let filesCache: NSCache<NSString, NativeFileLinksCacheBox> = {
        let c = NSCache<NSString, NativeFileLinksCacheBox>()
        c.countLimit = 256
        return c
    }()

    static func url(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Encode Unicode/spaces before URL.init; mixing raw Unicode with an
        // existing %20 otherwise causes Foundation to turn % into %25.
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowedURLChars) else { return nil }
        return URL(string: encoded)
    }

    static func resolveLinkDestination(_ rawDestination: String) -> URL? {
        let destination = rawDestination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !destination.isEmpty else { return nil }
        let raw: String
        if destination.hasPrefix("<"), let end = destination.firstIndex(of: ">") {
            raw = String(destination[destination.index(after: destination.startIndex)..<end])
        } else if let split = destination.range(of: " \"") {
            raw = String(destination[..<split.lowerBound])
        } else if let split = destination.range(of: " '") {
            raw = String(destination[..<split.lowerBound])
        } else {
            raw = destination
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.lowercased().hasPrefix("www.") {
            return url("https://" + cleaned)
        }
        return url(cleaned)
    }

    static func normalizedMarkdown(_ source: String) -> String {
        guard source.contains("]") && source.contains("(") else { return source }
        var result = source
        for match in markdownLinkRegex.matches(in: source, range: NSRange(source.startIndex..., in: source)).reversed() {
            guard let fullRange = Range(match.range(at: 0), in: result),
                  let destRange = Range(match.range(at: 1), in: result) else { continue }
            let destination = String(result[destRange]).trimmingCharacters(in: .whitespaces)
            let raw: String
            let title: String
            if destination.hasPrefix("<"), let end = destination.firstIndex(of: ">") {
                raw = String(destination[destination.index(after: destination.startIndex)..<end])
                title = String(destination[destination.index(after: end)...])
            } else if let split = destination.range(of: " \"") {
                raw = String(destination[..<split.lowerBound])
                title = String(destination[split.lowerBound...])
            } else {
                raw = destination
                title = ""
            }
            let normalizedRaw = raw.lowercased().hasPrefix("www.") ? "https://" + raw : raw
            guard let value = url(normalizedRaw) else { continue }
            // Wrap URLs containing parentheses in `<...>` so CommonMark never truncates at `)`.
            let escapedDest = value.absoluteString.contains("(") || value.absoluteString.contains(")")
                ? "<\(value.absoluteString)>"
                : value.absoluteString
            result.replaceSubrange(fullRange, with: "](\(escapedDest)\(title))")
        }
        return result
    }

    static func isExternalFile(_ url: URL, gatewayHost: String = host) -> Bool {
        guard NativeExternalHostPolicy.isSafeExternalURL(url, gatewayHost: gatewayHost) else { return false }
        if externalExtensions.contains(url.pathExtension.lowercased()) { return true }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
            $0.name.lowercased() == "response-content-disposition" && ($0.value?.lowercased().contains("attachment") == true)
        } == true
    }

    static func files(in text: String, cwd: String) -> [URL] {
        guard !text.isEmpty, text.contains("://") || text.contains("](") || text.contains("sandbox:/") else { return [] }
        let cacheKey = (cwd + "\u{1F}" + text) as NSString
        if let hit = filesCache.object(forKey: cacheKey) {
            return hit.urls
        }
        // Parse link destinations outside fenced code; plain code examples must
        // never turn into download requests. Preserve escaped spaces and Unicode.
        let prose = MarkdownBlock.parseCached(text).compactMap { block -> String? in
            switch block {
            case .text(let value): return value
            case .table(let rows): return rows.flatMap { $0 }.joined(separator: "\n")
            case .code: return nil
            }
        }.joined(separator: "\n")
        var urls: [URL] = []
        func append(_ url: URL) {
            if NativeFileRules.downloadPath(url, host: host, cwd: cwd) != nil || isExternalFile(url) {
                if !urls.contains(url) { urls.append(url) }
            }
        }
        if prose.contains("]") && prose.contains("("),
           let attributed = try? AttributedString(markdown: normalizedMarkdown(prose), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            for run in attributed.runs { if let url = run.link { append(url) } }
        }
        // Bare URLs are not reliably linked by inline-only Markdown parsing.
        if prose.contains("://") || prose.contains("sandbox:/") {
            for match in bareURLRegex.matches(in: prose, range: NSRange(prose.startIndex..., in: prose)) {
                guard let range = Range(match.range, in: prose) else { continue }
                let raw = String(prose[range]).trimmingCharacters(in: trimChars)
                guard let url = url(raw) else { continue }
                // Do not add a truncated bare match from a Markdown URL that
                // contains parentheses and is already handled by the parser.
                if urls.contains(where: { $0.absoluteString.hasPrefix(url.absoluteString) }) { continue }
                append(url)
            }
        }
        filesCache.setObject(NativeFileLinksCacheBox(urls), forKey: cacheKey)
        return urls
    }
}
