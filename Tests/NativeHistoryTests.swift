import Foundation

@main struct NativeHistoryTests {
    static func main() {
        var checks = 0
        func check(_ value: Bool, _ label: String) { precondition(value, label); checks += 1 }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = NativeSessionHistory.date("2026-10-24T00:30:00Z")!
        func session(_ id: String, _ date: String?, relation: WireValue? = nil) -> PiSession {
            PiSession(id: id, cwd: "/workspace", name: id, firstMessage: nil, modified: date, relation: relation)
        }
        let samples = [
            session("old", "2026-08-10T00:00:00Z"), session("unknown", nil),
            session("yesterday", "2026-10-23T15:59:59Z"), session("month", "2026-10-01T00:00:00Z"),
            session("today", "2026-10-23T16:00:00.000Z"), session("week", "2026-10-17T00:00:00Z"),
            session("newest", "2026-10-24T00:29:00Z")
        ]
        let groups = NativeSessionHistory.groups(samples, now: now, calendar: calendar)
        check(groups.map(\.id) == ["today", "yesterday", "week", "month", "2026-8", "unknown"], "Newest groups first, unknown last")
        check(groups.first?.sessions.map(\.id) == ["newest", "today"], "Newest sessions first within each group")
        check(groups[1].sessions.first?.id == "yesterday", "Day boundary uses device timezone, not UTC")
        check(groups.flatMap(\.sessions).count == samples.count, "Each session appears exactly once")
        check(NativeSessionHistory.date("bad") == nil, "Malformed date remains unknown")
        check(NativeSessionHistory.groups(samples, search: "  NEWEST ", now: now, calendar: calendar).flatMap(\.sessions).map(\.id) == ["newest"], "Search before grouping and trim whitespace")
        check(NativeSessionHistory.groups(samples, search: "none", now: now, calendar: calendar).isEmpty, "No empty sections after filtering")
        let child = session("child", "2026-10-24T00:30:00Z", relation: .object(["kind": .string("subagent")]))
        check(NativeSessionHistory.groups([child], now: now, calendar: calendar).isEmpty, "Subagent sessions excluded")
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let dstNow = NativeSessionHistory.date("2026-11-02T08:30:00Z")!
        let dstSessions = [session("yesterday", "2026-11-01T07:30:00Z"), session("today", "2026-11-02T08:00:00Z")]
        check(NativeSessionHistory.groups(dstSessions, now: dstNow, calendar: calendar).map(\.id) == ["today", "yesterday"], "Calendar day grouping across 25-hour DST day")

        // Direct Date grouping checks
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        struct DirectItem: Identifiable { let id: String; let modified: Date? }
        let directSamples = [
            DirectItem(id: "old", modified: NativeSessionHistory.date("2026-08-10T00:00:00Z")),
            DirectItem(id: "unknown", modified: nil),
            DirectItem(id: "yesterday", modified: NativeSessionHistory.date("2026-10-23T15:59:59Z")),
            DirectItem(id: "month", modified: NativeSessionHistory.date("2026-10-01T00:00:00Z")),
            DirectItem(id: "today", modified: NativeSessionHistory.date("2026-10-23T16:00:00.000Z")),
            DirectItem(id: "week", modified: NativeSessionHistory.date("2026-10-17T00:00:00Z")),
            DirectItem(id: "newest", modified: NativeSessionHistory.date("2026-10-24T00:29:00Z"))
        ]
        let directGroups = NativeSessionHistory.groups(directSamples, now: now, calendar: calendar, id: \.id, date: \.modified)
        check(directGroups.map(\.id) == ["today", "yesterday", "week", "month", "2026-8", "unknown"], "Direct Date grouping preserves bucket order")
        check(directGroups.map(\.title) == ["今天", "昨天", "过去 7 天", "过去 30 天", "2026年8月", "时间未知"], "Direct Date grouping preserves localized titles")
        check(directGroups.first?.sessions.map(\.id) == ["newest", "today"], "Direct Date grouping sorts newest first within bucket")

        // Deterministic ascending id tie-breaking (both non-nil and nil timestamps)
        let tiedDate = NativeSessionHistory.date("2026-10-24T00:15:00Z")!
        let tiedItems = [
            DirectItem(id: "c", modified: tiedDate),
            DirectItem(id: "a", modified: tiedDate),
            DirectItem(id: "b", modified: tiedDate),
            DirectItem(id: "u2", modified: nil),
            DirectItem(id: "u1", modified: nil)
        ]
        let tiedGroups = NativeSessionHistory.groups(tiedItems, now: now, calendar: calendar, id: \.id, date: \.modified)
        check(tiedGroups.first?.sessions.map(\.id) == ["a", "b", "c"], "Ascending id tie-breaking for equal timestamps")
        check(tiedGroups.last?.sessions.map(\.id) == ["u1", "u2"], "Ascending id tie-breaking for nil timestamps")

        // Multi-month O(1) bucketing across many months
        let multiMonthItems: [DirectItem] = (1...18).reversed().flatMap { monthsAgo -> [DirectItem] in
            let d1 = calendar.date(byAdding: .month, value: -(monthsAgo + 1), to: now)!
            let d2 = d1.addingTimeInterval(-60)
            return [DirectItem(id: "m\(monthsAgo)-b", modified: d2), DirectItem(id: "m\(monthsAgo)-a", modified: d1)]
        } + [DirectItem(id: "missing", modified: nil)]
        let multiMonthGroups = NativeSessionHistory.groups(multiMonthItems, now: now, calendar: calendar, id: \.id, date: \.modified)
        check(multiMonthGroups.count == 19, "Multi-month bucketing creates one bucket per month plus unknown")
        check(multiMonthGroups.last?.id == "unknown", "Unknown bucket remains last across multi-month history")
        check(multiMonthGroups.flatMap(\.sessions).count == multiMonthItems.count, "Multi-month bucketing preserves all items")

        // Concurrent ISO8601 parsing safety
        final class FailureCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func add(_ delta: Int) { lock.lock(); value += delta; lock.unlock() }
            var total: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        let failures = FailureCounter()
        for worker in 0..<8 {
            queue.addOperation {
                var localFailures = 0
                for i in 0..<100 {
                    let frac = NativeSessionHistory.date("2026-10-23T16:00:00.123Z")
                    let whole = NativeSessionHistory.date("2026-10-24T00:29:00Z")
                    let bad = NativeSessionHistory.date("invalid-\(worker)-\(i)")
                    if frac == nil || whole == nil || bad != nil { localFailures += 1 }
                }
                failures.add(localFailures)
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        check(failures.total == 0, "Cached ISO8601DateFormatter parsing is thread-safe")

        // 2,000-session benchmark
        let baseTimestamp = now.timeIntervalSince1970
        let benchCount = 2000
        let benchDirectItems: [DirectItem] = (0..<benchCount).map { i in
            DirectItem(id: "session-\(i)", modified: Date(timeIntervalSince1970: baseTimestamp - Double(i) * 43200.0))
        }
        let iso = ISO8601DateFormatter()
        let benchPiSessions: [PiSession] = benchDirectItems.map {
            session($0.id, iso.string(from: $0.modified!))
        }
        let directStart = Date()
        let benchDirectGroups = NativeSessionHistory.groups(benchDirectItems, now: now, calendar: calendar, id: \.id, date: \.modified)
        let directMs = Date().timeIntervalSince(directStart) * 1000.0
        let stringStart = Date()
        let benchPiGroups = NativeSessionHistory.groups(benchPiSessions, now: now, calendar: calendar)
        let stringMs = Date().timeIntervalSince(stringStart) * 1000.0
        check(benchDirectGroups.flatMap(\.sessions).count == benchCount, "Direct benchmark groups all 2,000 sessions")
        check(benchPiGroups.flatMap(\.sessions).count == benchCount, "String benchmark groups all 2,000 sessions")
        check(benchDirectGroups.map(\.id) == benchPiGroups.map(\.id), "Direct Date and PiSession grouping produce identical bucket order")

        print(String(format: "Passed %d history grouping checks (2000 sessions: direct=%.2f ms, cached-iso=%.2f ms)", checks, directMs, stringMs))
    }
}
