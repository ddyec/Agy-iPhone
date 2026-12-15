import Foundation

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

    static func isExternalFile(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let domain = url.host,
              domain.lowercased() != host, url.user == nil, url.password == nil else { return false }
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
