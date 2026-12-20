import Foundation

struct NativeCachedConversation: Codable {
    var messages: [ChatMessage]
    var context: WireValue
}

@MainActor
final class NativeCache {
    private let folder: URL
    private let ioQueue = DispatchQueue(label: "com.ddyec.agy.native-cache", qos: .utility)
    private var pendingWrites: [String: DispatchWorkItem] = [:]

    init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("NativeAGY", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
        var excluded = self.folder; var values = URLResourceValues(); values.isExcludedFromBackup = true; try? excluded.setResourceValues(values)
    }

    private nonisolated static func fileURL(in folder: URL, key: String) -> URL {
        // Encode the key, never interpret a server session id as a filesystem path.
        let name = Data(key.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return folder.appendingPathComponent(String(name.prefix(220)) + ".json")
    }

    func read<T: Decodable>(_ key: String, as: T.Type) -> T? {
        let url = Self.fileURL(in: folder, key: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Reads and decodes cached JSON off `@MainActor` on the serial `ioQueue`,
    /// preserving FIFO ordering behind queued `write`, `remove`, and `clear` calls.
    func readAsync<T: Decodable>(_ key: String, as type: T.Type) async -> T? {
        let url = Self.fileURL(in: folder, key: key)
        let queue = ioQueue
        return await withCheckedContinuation { continuation in
            queue.async {
                let value: T? = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
                continuation.resume(returning: value)
            }
        }
    }

    func write<T: Encodable>(_ value: T, key: String) {
        pendingWrites.removeValue(forKey: key)?.cancel()
        let url = Self.fileURL(in: folder, key: key)
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Coalesces frequent writes (such as SSE session snapshots) onto a background utility queue
    /// so streaming never blocks the main thread or thrashes flash storage.
    func writeThrottled<T: Encodable>(_ value: T, key: String, delay: TimeInterval = 2.0) {
        pendingWrites.removeValue(forKey: key)?.cancel()
        let url = Self.fileURL(in: folder, key: key)
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        pendingWrites[key] = work
        ioQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func remove(_ key: String) {
        pendingWrites.removeValue(forKey: key)?.cancel()
        let url = Self.fileURL(in: folder, key: key)
        ioQueue.async { try? FileManager.default.removeItem(at: url) }
    }

    func clear() {
        for work in pendingWrites.values { work.cancel() }
        pendingWrites.removeAll()
        let target = folder
        ioQueue.async {
            for url in (try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
