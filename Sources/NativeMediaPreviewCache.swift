import CryptoKit
import Foundation

struct NativeMediaPreviewCacheResult: Sendable {
    let data: Data
    let fromDiskCache: Bool
}

enum NativeMediaPreviewCacheError: LocalizedError, Sendable {
    case invalidData

    var errorDescription: String? {
        switch self {
        case .invalidData:
            return "预览数据无效或超过大小限制。"
        }
    }
}

/// Bounded, content-addressed disk cache under Library/Caches/AGYMediaPreviewCache
/// with in-flight request coalescing for chat media previews.
actor NativeMediaPreviewCache {
    static let shared = NativeMediaPreviewCache()

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AGYMediaPreviewCache", isDirectory: true)
    }

    static func gatewayKey(sessionID: String, path: String) -> String {
        "gateway:\(sessionID):\(path)"
    }

    static func externalKey(_ url: URL) -> String {
        "external:\(url.absoluteString)"
    }

    static func digest(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    let directory: URL
    let maxBytes: Int
    let maxEntryBytes: Int

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Data, Error>
    }

    private var inFlight: [String: InFlightEntry] = [:]

    init(
        directory: URL = NativeMediaPreviewCache.defaultDirectory,
        maxBytes: Int = 100 * 1024 * 1024,
        maxEntryBytes: Int = 25 * 1024 * 1024
    ) {
        self.directory = directory
        self.maxBytes = max(0, maxBytes)
        self.maxEntryBytes = max(1, maxEntryBytes)
    }

    func fileURL(forKey key: String) -> URL {
        fileURL(forDigest: Self.digest(for: key))
    }

    func cachedData(forKey key: String, validate: (@Sendable (Data) -> Bool)? = nil) -> Data? {
        readCached(digest: Self.digest(for: key), validate: validate)
    }

    func remove(forKey key: String) {
        let target = fileURL(forDigest: Self.digest(for: key))
        try? FileManager.default.removeItem(at: target)
    }

    func data(
        forKey key: String,
        validate: (@Sendable (Data) -> Bool)? = nil,
        fetch: @escaping @Sendable () async throws -> Data
    ) async throws -> Data {
        try await load(forKey: key, validate: validate, fetch: fetch).data
    }

    func load(
        forKey key: String,
        validate: (@Sendable (Data) -> Bool)? = nil,
        fetch: @escaping @Sendable () async throws -> Data
    ) async throws -> NativeMediaPreviewCacheResult {
        let digest = Self.digest(for: key)
        if let cached = readCached(digest: digest, validate: validate) {
            return NativeMediaPreviewCacheResult(data: cached, fromDiskCache: true)
        }

        let task: Task<Data, Error>
        if let existing = inFlight[digest] {
            task = existing.task
        } else {
            let token = UUID()
            let maxEntry = maxEntryBytes
            let created = Task<Data, Error> {
                do {
                    let bytes = try await fetch()
                    guard !bytes.isEmpty, bytes.count <= maxEntry else {
                        throw NativeMediaPreviewCacheError.invalidData
                    }
                    self.store(bytes, forDigest: digest)
                    self.clearInFlight(digest: digest, id: token)
                    return bytes
                } catch {
                    self.clearInFlight(digest: digest, id: token)
                    throw error
                }
            }
            inFlight[digest] = InFlightEntry(id: token, task: created)
            task = created
        }

        let bytes = try await task.value
        try Task.checkCancellation()
        return NativeMediaPreviewCacheResult(data: bytes, fromDiskCache: false)
    }

    private func clearInFlight(digest: String, id: UUID) {
        if inFlight[digest]?.id == id {
            inFlight[digest] = nil
        }
    }

    private func fileURL(forDigest digest: String) -> URL {
        directory.appendingPathComponent(digest, isDirectory: false)
    }

    private func readCached(digest: String, validate: (@Sendable (Data) -> Bool)?) -> Data? {
        let manager = FileManager.default
        let target = fileURL(forDigest: digest)
        guard manager.fileExists(atPath: target.path) else { return nil }

        do {
            let values = try target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0,
                  size <= maxEntryBytes else {
                try? manager.removeItem(at: target)
                return nil
            }
            let bytes = try Data(contentsOf: target)
            guard !bytes.isEmpty, bytes.count <= maxEntryBytes else {
                try? manager.removeItem(at: target)
                return nil
            }
            if let validate, !validate(bytes) {
                try? manager.removeItem(at: target)
                return nil
            }
            try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
            return bytes
        } catch {
            try? manager.removeItem(at: target)
            return nil
        }
    }

    private func store(_ bytes: Data, forDigest digest: String) {
        guard !bytes.isEmpty, bytes.count <= maxEntryBytes, bytes.count <= maxBytes else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            var excluded = directory
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? excluded.setResourceValues(resourceValues)

            let tempURL = directory.appendingPathComponent(".tmp-\(digest)-\(UUID().uuidString)", isDirectory: false)
            defer {
                if manager.fileExists(atPath: tempURL.path) {
                    try? manager.removeItem(at: tempURL)
                }
            }
            try bytes.write(to: tempURL)
            #if os(iOS)
            try? manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: tempURL.path)
            #endif
            let finalURL = fileURL(forDigest: digest)
            if rename(tempURL.path, finalURL.path) != 0 {
                return
            }
            pruneIfNeeded()
        } catch {
            // Disk cache write failures are non-fatal; callers still have the in-memory bytes.
        }
    }

    private func pruneIfNeeded() {
        let manager = FileManager.default
        guard let urls = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let size: Int
            let modified: Date
        }

        var entries: [Entry] = []
        var totalBytes = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            let size = values.fileSize ?? 0
            totalBytes += size
            entries.append(Entry(url: url, size: size, modified: values.contentModificationDate ?? .distantPast))
        }

        guard totalBytes > maxBytes else { return }
        entries.sort {
            if $0.modified != $1.modified { return $0.modified < $1.modified }
            return $0.url.lastPathComponent < $1.url.lastPathComponent
        }

        for entry in entries where totalBytes > maxBytes {
            try? manager.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }
}
