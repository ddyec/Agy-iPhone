import Foundation
import Dispatch

@main struct AGYFilePresentationTests {
    static func main() {
        precondition(AGYFilePresentation.label(scope: "workspace", folder: "资料", name: "合同 空格.pdf", directory: false) == "资料/合同 空格.pdf")
        precondition(AGYFilePresentation.label(scope: "workspace", folder: "项目", name: "src", directory: true) == "项目/src/")
        precondition(AGYFilePresentation.label(scope: "uploads", folder: "", name: "图片.png", directory: false) == "上传/图片.png")
        precondition(AGYFilePresentation.label(scope: "artifacts", folder: "", name: "结果.md", directory: false) == "产物/结果.md")
        precondition(AGYFilePresentation.opensMention(old: "分析 ", new: "分析 @"))
        precondition(!AGYFilePresentation.opensMention(old: "分析 @", new: "分析 @"))
        precondition(!AGYFilePresentation.opensMention(old: "", new: "abc@example.com"))

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        precondition(AGYFilePresentation.modifiedText(1_763_472_300, calendar: utc) == "2025-11-18 13:25")
        let ts2026 = DateComponents(calendar: utc, year: 2026, month: 11, day: 18, hour: 13, minute: 25).date!.timeIntervalSince1970
        precondition(AGYFilePresentation.modifiedText(ts2026, calendar: utc) == "2026-11-18 13:25")
        // Repeated calls reuse cached formatter and produce identical output
        for _ in 0..<20 {
            precondition(AGYFilePresentation.modifiedText(ts2026, calendar: utc) == "2026-11-18 13:25")
        }

        // Distinct time zones (named and fixed-offset) do not collide in cache
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        precondition(AGYFilePresentation.modifiedText(ts2026, calendar: shanghai) == "2026-11-18 21:25")

        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        precondition(AGYFilePresentation.modifiedText(ts2026, calendar: newYork) == "2026-11-18 08:25")

        var gmtPlus1 = Calendar(identifier: .gregorian)
        gmtPlus1.timeZone = TimeZone(secondsFromGMT: 3600)!
        var gmtPlus2 = Calendar(identifier: .gregorian)
        gmtPlus2.timeZone = TimeZone(secondsFromGMT: 7200)!
        precondition(AGYFilePresentation.modifiedText(ts2026, calendar: gmtPlus1) == "2026-11-18 14:25")
        precondition(AGYFilePresentation.modifiedText(ts2026, calendar: gmtPlus2) == "2026-11-18 15:25")

        // Invalid timestamps return nil
        precondition(AGYFilePresentation.modifiedText(0, calendar: utc) == nil)
        precondition(AGYFilePresentation.modifiedText(-10, calendar: utc) == nil)
        precondition(AGYFilePresentation.modifiedText(.nan, calendar: utc) == nil)
        precondition(AGYFilePresentation.modifiedText(.infinity, calendar: utc) == nil)
        precondition(AGYFilePresentation.modifiedText(-.infinity, calendar: utc) == nil)

        // Thread safety across concurrent callers and distinct calendars
        let calendars = [utc, shanghai, newYork, gmtPlus1, gmtPlus2]
        let expected = [
            "2026-11-18 13:25",
            "2026-11-18 21:25",
            "2026-11-18 08:25",
            "2026-11-18 14:25",
            "2026-11-18 15:25",
        ]
        DispatchQueue.concurrentPerform(iterations: 200) { idx in
            let slot = idx % calendars.count
            let formatted = AGYFilePresentation.modifiedText(ts2026, calendar: calendars[slot])
            precondition(formatted == expected[slot])
        }

        precondition(AGYFilePresentation.metadataLine(directory: true, size: 0, modified: ts2026, calendar: utc) == "文件夹 · 2026-11-18 13:25")
        precondition(AGYFilePresentation.metadataLine(directory: false, size: 2048, modified: ts2026, calendar: utc).hasSuffix(" · 2026-11-18 13:25"))
        precondition(AGYFilePresentation.metadataLine(directory: true, size: 0, modified: 0, calendar: utc) == "文件夹")

        // visibleEntries filtering and sorting tests
        let sampleEntries: [AGYFileEntry] = [
            AGYFileEntry(name: ".git", path: "/w/.git", directory: true, size: 0, modified: 500),
            AGYFileEntry(name: ".env", path: "/w/.env", directory: false, size: 64, modified: 600),
            AGYFileEntry(name: "docs", path: "/w/docs", directory: true, size: 0, modified: 100),
            AGYFileEntry(name: "Assets", path: "/w/Assets", directory: true, size: 0, modified: 300),
            AGYFileEntry(name: "file10.txt", path: "/w/file10.txt", directory: false, size: 100, modified: 400),
            AGYFileEntry(name: "file2.txt", path: "/w/file2.txt", directory: false, size: 200, modified: 200),
            AGYFileEntry(name: "Report.pdf", path: "/w/Report.pdf", directory: false, size: 300, modified: 900),
        ]

        // Default: hide hidden, folders first, natural name sort
        let defaultVisible = AGYFilePresentation.visibleEntries(sampleEntries, showHidden: false, search: "", newest: false)
        precondition(defaultVisible.map(\.name) == ["Assets", "docs", "file2.txt", "file10.txt", "Report.pdf"])

        // Show hidden files: folders first (including .git), then files (including .env)
        let withHidden = AGYFilePresentation.visibleEntries(sampleEntries, showHidden: true, search: "", newest: false)
        precondition(withHidden.map(\.name) == [".git", "Assets", "docs", ".env", "file2.txt", "file10.txt", "Report.pdf"])

        // Newest sorting: folders still first (sorted by modified desc), then files (sorted by modified desc)
        let byNewest = AGYFilePresentation.visibleEntries(sampleEntries, showHidden: false, search: "", newest: true)
        precondition(byNewest.map(\.name) == ["Assets", "docs", "Report.pdf", "file10.txt", "file2.txt"])

        // Case-insensitive search matching
        let searchReport = AGYFilePresentation.visibleEntries(sampleEntries, showHidden: false, search: "report", newest: false)
        precondition(searchReport.map(\.name) == ["Report.pdf"])

        let searchFile = AGYFilePresentation.visibleEntries(sampleEntries, showHidden: false, search: "FILE", newest: true)
        precondition(searchFile.map(\.name) == ["file10.txt", "file2.txt"])

        // Hidden entry only matched when showHidden is true
        precondition(AGYFilePresentation.visibleEntries(sampleEntries, showHidden: false, search: "env", newest: false).isEmpty)
        precondition(AGYFilePresentation.visibleEntries(sampleEntries, showHidden: true, search: "env", newest: false).map(\.name) == [".env"])

        // Synthetic 1,000-entry benchmark
        let synthetic: [AGYFileEntry] = (0..<1000).map { i in
            let hidden = i % 10 == 0
            let dir = i % 5 == 0
            let name = (hidden ? "." : "") + (dir ? "folder_\(i)" : "document_\(i).txt")
            return AGYFileEntry(
                name: name,
                path: "/workspace/\(name)",
                directory: dir,
                size: Int64(i * 1024),
                modified: 1_760_000_000.0 + Double(i * 60)
            )
        }
        let formatStart = ContinuousClock.now
        var formattedCount = 0
        for entry in synthetic {
            if AGYFilePresentation.modifiedText(entry.modified, calendar: utc) != nil {
                formattedCount += 1
            }
        }
        let formatElapsed = formatStart.duration(to: .now)
        precondition(formattedCount == 1000)

        let filterStart = ContinuousClock.now
        let visibleSynthetic = AGYFilePresentation.visibleEntries(synthetic, showHidden: false, search: "", newest: false)
        let filterElapsed = filterStart.duration(to: .now)
        precondition(visibleSynthetic.count == 900)
        precondition(visibleSynthetic.first?.directory == true)
        precondition(visibleSynthetic.last?.directory == false)

        print("File and directory mention presentation passed (1000-entry format: \(formatElapsed), filter+sort: \(filterElapsed))")
    }
}
