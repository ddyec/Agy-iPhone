import Foundation

/// Phone labels never use the server's absolute path as display text.
enum AGYFilePresentation {
    private final class FormatterCache: @unchecked Sendable {
        private struct Key: Hashable {
            let calendar: Calendar.Identifier
            let timeZone: String
        }

        private let lock = NSLock()
        private var formatters: [Key: DateFormatter] = [:]

        func string(from date: Date, calendar: Calendar) -> String {
            let key = Key(calendar: calendar.identifier, timeZone: calendar.timeZone.identifier)
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateFormatter
            if let cached = formatters[key] {
                formatter = cached
            } else {
                let created = DateFormatter()
                created.locale = Locale(identifier: "en_US_POSIX")
                created.calendar = calendar
                created.timeZone = calendar.timeZone
                created.dateFormat = "yyyy-MM-dd HH:mm"
                formatters[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }

    private static let modifiedFormatterCache = FormatterCache()

    static func label(scope: String, folder: String, name: String, directory: Bool) -> String {
        let relative = [folder, name].filter { !$0.isEmpty }.joined(separator: "/")
        let prefix = scope == "uploads" ? "上传/" : scope == "artifacts" ? "产物/" : ""
        return prefix + relative + (directory && !relative.hasSuffix("/") ? "/" : "")
    }

    static func opensMention(old: String, new: String) -> Bool {
        new.hasSuffix("@") && !old.hasSuffix("@")
    }

    static func modifiedText(_ timestamp: Double, calendar: Calendar = .current) -> String? {
        guard timestamp.isFinite, timestamp > 0 else { return nil }
        return modifiedFormatterCache.string(from: Date(timeIntervalSince1970: timestamp), calendar: calendar)
    }

    static func metadataLine(directory: Bool, size: Int64, modified: Double, calendar: Calendar = .current) -> String {
        let base = directory ? "文件夹" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        guard let mod = modifiedText(modified, calendar: calendar) else { return base }
        return "\(base) · \(mod)"
    }
    static func visibleEntries(
        _ entries: [AGYFileEntry],
        showHidden: Bool,
        search: String,
        newest: Bool
    ) -> [AGYFileEntry] {
        entries.filter {
            (showHidden || !$0.name.hasPrefix(".")) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
        }.sorted {
            if $0.directory != $1.directory { return $0.directory }
            return newest ? $0.modified > $1.modified : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
