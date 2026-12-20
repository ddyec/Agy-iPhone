import Foundation

enum NativeSessionHistory {
    struct Section<Item>: Identifiable {
        let id: String
        let title: String
        var sessions: [Item]
    }

    typealias Group = Section<PiSession>

    private static let formatterLock = NSLock()
    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let standardFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func date(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        formatterLock.lock()
        defer { formatterLock.unlock() }
        if let date = fractionalFormatter.date(from: value) { return date }
        return standardFormatter.date(from: value)
    }

    static func groups<Item>(
        _ items: [Item],
        now: Date = Date(),
        calendar: Calendar = .current,
        id: (Item) -> String,
        date: (Item) -> Date?
    ) -> [Section<Item>] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let week = calendar.date(byAdding: .day, value: -7, to: today)!
        let month = calendar.date(byAdding: .day, value: -30, to: today)!
        let sorted = items.map { (item: $0, date: date($0)) }.sorted {
            if $0.date != $1.date { return ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            return id($0.item) < id($1.item)
        }
        var result: [Section<Item>] = []
        var bucketIndices: [String: Int] = [:]
        for entry in sorted {
            let bucketID: String
            let title: String
            if let date = entry.date {
                if date >= today { bucketID = "today"; title = "今天" }
                else if date >= yesterday { bucketID = "yesterday"; title = "昨天" }
                else if date >= week { bucketID = "week"; title = "过去 7 天" }
                else if date >= month { bucketID = "month"; title = "过去 30 天" }
                else {
                    let parts = calendar.dateComponents([.year, .month], from: date)
                    bucketID = "\(parts.year!)-\(parts.month!)"
                    title = "\(parts.year!)年\(parts.month!)月"
                }
            } else { bucketID = "unknown"; title = "时间未知" }
            if let index = bucketIndices[bucketID] {
                result[index].sessions.append(entry.item)
            } else {
                bucketIndices[bucketID] = result.count
                result.append(Section(id: bucketID, title: title, sessions: [entry.item]))
            }
        }
        return result
    }

    static func groups(_ sessions: [PiSession], search: String = "", now: Date = Date(), calendar: Calendar = .current) -> [Group] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = sessions.filter {
            $0.relation?["kind"].string != "subagent" &&
            (query.isEmpty || ($0.title + " " + $0.cwd).localizedCaseInsensitiveContains(query))
        }
        return groups(matching, now: now, calendar: calendar, id: \.id, date: { Self.date($0.modified) })
    }
}
