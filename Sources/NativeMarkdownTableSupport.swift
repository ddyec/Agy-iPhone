import CoreGraphics
import Foundation

private final class MarkdownTableCellCacheBox: NSObject {
    let attributed: AttributedString?
    init(_ attributed: AttributedString?) { self.attributed = attributed }
}

private final class MarkdownTableColumnWidthsCacheBox: NSObject {
    let widths: [CGFloat]
    init(_ widths: [CGFloat]) { self.widths = widths }
}

final class NativeMarkdownTableCache {
    enum CellContent: Equatable {
        case plain(String)
        case attributed(AttributedString)
    }

    static let shared = NativeMarkdownTableCache()

    private let cellMarkdownCache: NSCache<NSString, MarkdownTableCellCacheBox>
    private let cellWidthCache: NSCache<NSString, NSNumber>
    private let columnWidthsCache: NSCache<NSString, MarkdownTableColumnWidthsCacheBox>

    init(cellMarkdownLimit: Int = 1024, cellWidthLimit: Int = 2048, columnWidthsLimit: Int = 128) {
        let markdownCache = NSCache<NSString, MarkdownTableCellCacheBox>()
        markdownCache.countLimit = cellMarkdownLimit
        self.cellMarkdownCache = markdownCache

        let widthCache = NSCache<NSString, NSNumber>()
        widthCache.countLimit = cellWidthLimit
        self.cellWidthCache = widthCache

        let columnsCache = NSCache<NSString, MarkdownTableColumnWidthsCacheBox>()
        columnsCache.countLimit = columnWidthsLimit
        self.columnWidthsCache = columnsCache
    }

    static func hasInlineMarkdownSyntax(_ raw: String) -> Bool {
        for b in raw.utf8 {
            switch b {
            case 42, 60, 91, 92, 95, 96, 126: // * < [ \ _ ` ~
                return true
            default:
                continue
            }
        }
        return false
    }

    static func parseInlineMarkdown(_ raw: String) -> AttributedString? {
        try? AttributedString(
            markdown: NativeDownloadLinks.normalizedMarkdown(raw),
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }

    static func computeEstimatedWidth(_ raw: String) -> CGFloat {
        let stripped = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        var width: CGFloat = 0
        for scalar in stripped.unicodeScalars {
            if scalar.value >= 0x2E80 {
                width += 15.5
            } else {
                width += 8.2
            }
        }
        return width
    }

    static func columnWidthsCacheKey(for rows: [[String]]) -> NSString {
        var key = "\(rows.count)"
        key.reserveCapacity(rows.reduce(16) { total, row in
            total + row.reduce(4) { $0 + $1.utf8.count + 4 }
        })
        for row in rows {
            key.append("|")
            key.append(String(row.count))
            for cell in row {
                key.append(":")
                key.append(String(cell.utf8.count))
                key.append("#")
                key.append(cell)
            }
        }
        return key as NSString
    }

    func cellContent(
        for raw: String,
        parse: (String) -> AttributedString? = NativeMarkdownTableCache.parseInlineMarkdown
    ) -> CellContent {
        guard Self.hasInlineMarkdownSyntax(raw) else {
            return .plain(raw)
        }
        let key = raw as NSString
        if let hit = cellMarkdownCache.object(forKey: key) {
            if let attributed = hit.attributed {
                return .attributed(attributed)
            }
            return .plain(raw)
        }
        let parsed = parse(raw)
        cellMarkdownCache.setObject(MarkdownTableCellCacheBox(parsed), forKey: key)
        if let parsed {
            return .attributed(parsed)
        }
        return .plain(raw)
    }

    func estimatedWidth(
        _ raw: String,
        compute: (String) -> CGFloat = NativeMarkdownTableCache.computeEstimatedWidth
    ) -> CGFloat {
        guard !raw.isEmpty else { return 0 }
        let key = raw as NSString
        if let hit = cellWidthCache.object(forKey: key) {
            return CGFloat(hit.doubleValue)
        }
        let width = compute(raw)
        cellWidthCache.setObject(NSNumber(value: Double(width)), forKey: key)
        return width
    }

    func columnWidths(for rows: [[String]]) -> [CGFloat] {
        columnWidths(for: rows) { self.estimatedWidth($0) }
    }

    func columnWidths(
        for rows: [[String]],
        estimateCellWidth: (String) -> CGFloat
    ) -> [CGFloat] {
        let columnCount = rows.map(\.count).max() ?? 0
        guard columnCount > 0 else { return [] }
        let key = Self.columnWidthsCacheKey(for: rows)
        if let hit = columnWidthsCache.object(forKey: key) {
            return hit.widths
        }
        let widths = (0..<columnCount).map { column in
            let maxScore = rows.map { row -> CGFloat in
                guard column < row.count else { return 0 }
                return estimateCellWidth(row[column])
            }.max() ?? 0
            return min(260, max(96, ceil(maxScore) + 24))
        }
        columnWidthsCache.setObject(MarkdownTableColumnWidthsCacheBox(widths), forKey: key)
        return widths
    }
}
