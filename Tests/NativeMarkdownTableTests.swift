import CoreGraphics
import Foundation

@main struct NativeMarkdownTableTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            precondition(condition, label)
            checks += 1
        }

        // 1. Plain-text vs inline Markdown syntax detection (*, _, `, [, ~, \, <)
        for plain in ["", "Status", "200 OK", "12.4 ms", "中文表头", "a/b:c (1)", "foo-bar+baz=1"] {
            check(!NativeMarkdownTableCache.hasInlineMarkdownSyntax(plain), "Plain text should bypass Markdown: \(plain)")
        }
        for markdown in ["*italic*", "**bold**", "_em_", "`code`", "[link](https://example.com)", "~~old~~", "a\\*b", "<https://example.com>"] {
            check(NativeMarkdownTableCache.hasInlineMarkdownSyntax(markdown), "Inline Markdown syntax should be detected: \(markdown)")
        }

        // 2. Plain-text and empty-cell fast path never invokes Markdown parser
        let cache = NativeMarkdownTableCache()
        var parseCalls = 0
        let countingParser: (String) -> AttributedString? = { raw in
            parseCalls += 1
            return NativeMarkdownTableCache.parseInlineMarkdown(raw)
        }
        check(cache.cellContent(for: "", parse: countingParser) == .plain(""), "Empty cell returns .plain(\"\")")
        check(cache.cellContent(for: "Plain Value 123", parse: countingParser) == .plain("Plain Value 123"), "Plain cell returns .plain")
        check(cache.cellContent(for: "中文普通单元格", parse: countingParser) == .plain("中文普通单元格"), "Plain CJK cell returns .plain")
        check(parseCalls == 0, "Plain-text fast path must not invoke Markdown parser")

        // 3. Inline Markdown cells parse identically and cache hits skip re-parsing
        let richCells = [
            "**Bold Header**",
            "`swiftc -O`",
            "[报告](sandbox:/workspace/my report.pdf)",
            "~~deprecated~~ & *active*",
            "<https://example.org/docs>"
        ]
        for cell in richCells {
            let expected = try AttributedString(
                markdown: NativeDownloadLinks.normalizedMarkdown(cell),
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )
            let before = parseCalls
            let first = cache.cellContent(for: cell, parse: countingParser)
            let second = cache.cellContent(for: cell, parse: countingParser)
            check(first == .attributed(expected), "First parse matches uncached AttributedString for \(cell)")
            check(second == .attributed(expected), "Cached parse matches uncached AttributedString for \(cell)")
            check(parseCalls == before + 1, "Second lookup must hit cellMarkdownCache for \(cell)")
        }

        // 4. Failed Markdown parse falls back to .plain(raw) and caches the fallback cleanly
        var failingCalls = 0
        let failingParser: (String) -> AttributedString? = { _ in
            failingCalls += 1
            return nil
        }
        let brokenCell = "**unparseable**"
        let failFirst = cache.cellContent(for: brokenCell, parse: failingParser)
        let failSecond = cache.cellContent(for: brokenCell, parse: failingParser)
        check(failFirst == .plain(brokenCell), "Failed parse must fall back to plain text")
        check(failSecond == .plain(brokenCell), "Cached failed parse must return plain text")
        check(failingCalls == 1, "Failed parse fallback must be cached without retrying")

        // 5. Cell width estimation equivalence and caching
        func referenceEstimatedWidth(_ raw: String) -> CGFloat {
            let stripped = raw
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
            var width: CGFloat = 0
            for scalar in stripped.unicodeScalars {
                width += scalar.value >= 0x2E80 ? 15.5 : 8.2
            }
            return width
        }

        var widthCalls = 0
        let countingWidth: (String) -> CGFloat = { raw in
            widthCalls += 1
            return NativeMarkdownTableCache.computeEstimatedWidth(raw)
        }
        check(cache.estimatedWidth("", compute: countingWidth) == 0, "Empty cell width is 0")
        check(widthCalls == 0, "Empty cell width bypasses computation")

        let widthSamples = ["ID", "**指标名称**", "`NativeMarkdownTable`", "__latency_ms__", "中文与ASCII混合123"]
        for sample in widthSamples {
            let expected = referenceEstimatedWidth(sample)
            let before = widthCalls
            let w1 = cache.estimatedWidth(sample, compute: countingWidth)
            let w2 = cache.estimatedWidth(sample, compute: countingWidth)
            check(w1 == expected && w2 == expected, "Estimated width matches reference for \(sample)")
            check(widthCalls == before + 1, "Second width lookup must hit cellWidthCache for \(sample)")
        }

        // 6. Column width computation equivalence, edge cases, and cache reuse
        func referenceColumnWidths(_ rows: [[String]]) -> [CGFloat] {
            let columnCount = rows.map(\.count).max() ?? 0
            guard columnCount > 0 else { return [] }
            return (0..<columnCount).map { column in
                let maxScore = rows.map { row -> CGFloat in
                    guard column < row.count else { return 0 }
                    return referenceEstimatedWidth(row[column])
                }.max() ?? 0
                return min(260, max(96, ceil(maxScore) + 24))
            }
        }

        check(cache.columnWidths(for: []).isEmpty, "Empty table has no columns")
        check(cache.columnWidths(for: [[]]).isEmpty, "Zero-cell rows have no columns")

        let unevenTable: [[String]] = [
            ["项目", "**状态**", "说明"],
            ["短"],
            ["中等长度条目", "`OK`", "这是一段非常长的中文说明用来测试最大宽度上限260是否精确一致"]
        ]
        let expectedUneven = referenceColumnWidths(unevenTable)
        check(cache.columnWidths(for: unevenTable) == expectedUneven, "Uneven CJK table widths match reference")

        // Distinct table shapes with identical flattened tokens must never collide in cache key
        let shapeA = [["a", "b"], ["c"]]
        let shapeB = [["a"], ["b", "c"]]
        check(
            NativeMarkdownTableCache.columnWidthsCacheKey(for: shapeA) != NativeMarkdownTableCache.columnWidthsCacheKey(for: shapeB),
            "Distinct row shapes must produce distinct cache keys"
        )
        check(cache.columnWidths(for: shapeA) == referenceColumnWidths(shapeA), "Shape A widths match reference")
        check(cache.columnWidths(for: shapeB) == referenceColumnWidths(shapeB), "Shape B widths match reference")

        // Identical table layout hits columnWidthsCache without touching per-cell estimator
        let layoutCache = NativeMarkdownTableCache()
        var layoutCellCalls = 0
        let firstWidths = layoutCache.columnWidths(for: unevenTable) { cell in
            layoutCellCalls += 1
            return layoutCache.estimatedWidth(cell)
        }
        let callsAfterFirst = layoutCellCalls
        let secondWidths = layoutCache.columnWidths(for: unevenTable) { cell in
            layoutCellCalls += 1
            return layoutCache.estimatedWidth(cell)
        }
        check(firstWidths == expectedUneven && secondWidths == expectedUneven, "Repeated columnWidths match reference")
        check(callsAfterFirst > 0 && layoutCellCalls == callsAfterFirst, "Repeated identical rows must hit columnWidthsCache")

        // 7. Streaming 20-row table benchmark: verify output equivalence and reduced work
        let fullRows: [[String]] = [["#", "组件", "状态", "耗时", "详情"]] + (1...20).map { i in
            [
                "\(i)",
                i.isMultiple(of: 2) ? "`TableRow_\(i)`" : "PlainRow \(i)",
                i.isMultiple(of: 3) ? "**通过**" : "已就绪",
                "\(i * 3).5 ms",
                i.isMultiple(of: 4) ? "[查看日志](https://example.org/logs/\(i).txt)" : "第 \(i) 行普通描述文本"
            ]
        }

        let benchCache = NativeMarkdownTableCache()
        var cachedParseCount = 0
        var cachedWidthCount = 0
        let benchStartCached = Date().timeIntervalSinceReferenceDate
        var lastCachedWidths: [CGFloat] = []
        var lastCachedCells: [NativeMarkdownTableCache.CellContent] = []
        for rowCount in 1...fullRows.count {
            let slice = Array(fullRows.prefix(rowCount))
            // Simulate 3 token ticks per row where completed cells stay unchanged
            for _ in 0..<3 {
                lastCachedWidths = benchCache.columnWidths(for: slice) { cell in
                    benchCache.estimatedWidth(cell) { raw in
                        cachedWidthCount += 1
                        return NativeMarkdownTableCache.computeEstimatedWidth(raw)
                    }
                }
                lastCachedCells = slice.flatMap { row in
                    row.map { cell in
                        benchCache.cellContent(for: cell) { raw in
                            cachedParseCount += 1
                            return NativeMarkdownTableCache.parseInlineMarkdown(raw)
                        }
                    }
                }
            }
        }
        let cachedElapsedMs = (Date().timeIntervalSinceReferenceDate - benchStartCached) * 1000

        var uncachedParseCount = 0
        var uncachedWidthCount = 0
        let benchStartUncached = Date().timeIntervalSinceReferenceDate
        var lastUncachedWidths: [CGFloat] = []
        var lastUncachedCells: [NativeMarkdownTableCache.CellContent] = []
        for rowCount in 1...fullRows.count {
            let slice = Array(fullRows.prefix(rowCount))
            for _ in 0..<3 {
                let colCount = slice.map(\.count).max() ?? 0
                lastUncachedWidths = (0..<colCount).map { col in
                    let maxScore = slice.map { row -> CGFloat in
                        guard col < row.count else { return 0 }
                        uncachedWidthCount += 1
                        return NativeMarkdownTableCache.computeEstimatedWidth(row[col])
                    }.max() ?? 0
                    return min(260, max(96, ceil(maxScore) + 24))
                }
                lastUncachedCells = slice.flatMap { row in
                    row.map { cell in
                        uncachedParseCount += 1
                        if let parsed = NativeMarkdownTableCache.parseInlineMarkdown(cell) {
                            return .attributed(parsed)
                        }
                        return .plain(cell)
                    }
                }
            }
        }
        let uncachedElapsedMs = (Date().timeIntervalSinceReferenceDate - benchStartUncached) * 1000

        check(lastCachedWidths == lastUncachedWidths, "Streaming 20-row table widths must match uncached baseline")
        check(lastCachedCells.count == lastUncachedCells.count, "Streaming 20-row table cell count must match")
        for (cachedCell, uncachedCell) in zip(lastCachedCells, lastUncachedCells) {
            switch (cachedCell, uncachedCell) {
            case (.attributed(let a), .attributed(let b)):
                check(a == b, "Rich cell AttributedString must match uncached baseline")
            case (.plain(let s), .attributed(let b)):
                check(String(b.characters) == s, "Plain-text fast path text must match uncached baseline")
            case (.plain(let a), .plain(let b)):
                check(a == b, "Plain fallback must match uncached baseline")
            default:
                check(false, "Unexpected cell content mismatch")
            }
        }
        check(cachedParseCount < uncachedParseCount / 10, "Cached streaming parses (\(cachedParseCount)) must be >10x fewer than uncached (\(uncachedParseCount))")
        check(cachedWidthCount < uncachedWidthCount / 10, "Cached streaming width computations (\(cachedWidthCount)) must be >10x fewer than uncached (\(uncachedWidthCount))")

        let cachedMsText = String(format: "%.2f", cachedElapsedMs)
        let uncachedMsText = String(format: "%.2f", uncachedElapsedMs)
        print(
            "Passed \(checks) NativeMarkdownTable checks (20-row streaming: cached \(cachedMsText) ms [\(cachedParseCount) parses, \(cachedWidthCount) widths] vs uncached \(uncachedMsText) ms [\(uncachedParseCount) parses, \(uncachedWidthCount) widths])"
        )
    }
}
