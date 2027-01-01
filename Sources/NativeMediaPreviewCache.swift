import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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

/// Centralized gating rules for `NativeMediaPreview` so external URLs never trigger
/// zero-click outbound fetches or unprompted decode-failure refetches.
enum NativeMediaPreviewLoadPolicy {
    static func requiresUserConsent(hasURL: Bool, isGatewayURL: Bool, hasInlineContent: Bool) -> Bool {
        guard hasURL, !hasInlineContent else { return false }
        return !isGatewayURL
    }

    static func shouldAutoLoad(
        hasURL: Bool,
        isGatewayURL: Bool,
        hasInlineContent: Bool,
        userConsented: Bool
    ) -> Bool {
        if !requiresUserConsent(hasURL: hasURL, isGatewayURL: isGatewayURL, hasInlineContent: hasInlineContent) {
            return true
        }
        return userConsented
    }

    static func shouldRetryDecodeFailure(isGatewayURL: Bool, loadedFromDiskCache: Bool) -> Bool {
        isGatewayURL && loadedFromDiskCache
    }
}

enum NativeBoundedStreamError: Error, Equatable, Sendable {
    case invalidResponse
    case httpStatus(Int)
    case tooLarge(limit: Int)
}

/// Streaming `URLSessionDataDelegate` reader that validates `expectedContentLength`
/// and aborts immediately once streamed bytes exceed `maxBytes` (even when `Content-Length` is omitted).
enum NativeBoundedStreamReader {
    static func fetchData(
        for request: URLRequest,
        configuration: URLSessionConfiguration,
        maxBytes: Int,
        redirectHandler: (@Sendable (URLRequest) -> URLRequest?)? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let delegate = StreamDelegate(
            maxBytes: max(0, maxBytes),
            destinationURL: nil,
            redirectHandler: redirectHandler
        )
        let result = try await run(delegate: delegate, request: request, configuration: configuration)
        guard case .memory(let data, let response) = result else {
            throw NativeBoundedStreamError.invalidResponse
        }
        return (data, response)
    }

    static func downloadToTemporaryFile(
        for request: URLRequest,
        configuration: URLSessionConfiguration,
        maxBytes: Int,
        redirectHandler: (@Sendable (URLRequest) -> URLRequest?)? = nil
    ) async throws -> (URL, HTTPURLResponse) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-ext-download-\(UUID().uuidString)", isDirectory: false)
        let delegate = StreamDelegate(
            maxBytes: max(0, maxBytes),
            destinationURL: tempURL,
            redirectHandler: redirectHandler
        )
        let result = try await run(delegate: delegate, request: request, configuration: configuration)
        guard case .file(let url, let response) = result else {
            try? FileManager.default.removeItem(at: tempURL)
            throw NativeBoundedStreamError.invalidResponse
        }
        return (url, response)
    }

    private enum StreamOutcome: @unchecked Sendable {
        case memory(Data, HTTPURLResponse)
        case file(URL, HTTPURLResponse)
    }

    private static func run(
        delegate: StreamDelegate,
        request: URLRequest,
        configuration: URLSessionConfiguration
    ) async throws -> StreamOutcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(continuation: continuation, request: request, configuration: configuration)
            }
        } onCancel: {
            delegate.cancelFromTask()
        }
    }

    private final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let destinationURL: URL?
        private let redirectHandler: (@Sendable (URLRequest) -> URLRequest?)?
        private let lock = NSLock()
        private var continuation: CheckedContinuation<StreamOutcome, Error>?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var cancelledBeforeStart = false
        private var finished = false

        // Accessed only on the serial delegate queue (and cleaned up under lock on terminal transition).
        private var httpResponse: HTTPURLResponse?
        private var buffer = Data()
        private var fileHandle: FileHandle?
        private var receivedBytes = 0

        init(
            maxBytes: Int,
            destinationURL: URL?,
            redirectHandler: (@Sendable (URLRequest) -> URLRequest?)?
        ) {
            self.maxBytes = maxBytes
            self.destinationURL = destinationURL
            self.redirectHandler = redirectHandler
        }

        func start(
            continuation: CheckedContinuation<StreamOutcome, Error>,
            request: URLRequest,
            configuration: URLSessionConfiguration
        ) {
            let taskToResume: URLSessionDataTask?
            lock.lock()
            if cancelledBeforeStart || finished {
                finished = true
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            let queue = OperationQueue()
            queue.name = "com.ddyec.agy.bounded-stream"
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .userInitiated
            let configCopy = (configuration.copy() as? URLSessionConfiguration) ?? configuration
            let createdSession = URLSession(configuration: configCopy, delegate: self, delegateQueue: queue)
            let createdTask = createdSession.dataTask(with: request)
            self.session = createdSession
            self.task = createdTask
            taskToResume = createdTask
            lock.unlock()
            taskToResume?.resume()
        }

        func cancelFromTask() {
            lock.lock()
            cancelledBeforeStart = true
            let activeTask = task
            let activeSession = session
            let cont = finishLocked(removeTempFile: true)
            lock.unlock()
            activeTask?.cancel()
            activeSession?.invalidateAndCancel()
            cont?.resume(throwing: CancellationError())
        }

        private func isFinished() -> Bool {
            lock.lock()
            let done = finished
            lock.unlock()
            return done
        }

        private func finishLocked(removeTempFile: Bool) -> CheckedContinuation<StreamOutcome, Error>? {
            guard !finished else { return nil }
            finished = true
            let cont = continuation
            continuation = nil
            if let handle = fileHandle {
                try? handle.close()
                fileHandle = nil
            }
            if removeTempFile, let destinationURL {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            return cont
        }

        private func fail(_ error: Error, cancelTask: URLSessionTask? = nil) {
            lock.lock()
            let activeSession = session
            let cont = finishLocked(removeTempFile: true)
            lock.unlock()
            cancelTask?.cancel()
            activeSession?.invalidateAndCancel()
            cont?.resume(throwing: error)
        }

        private func succeed(_ outcome: StreamOutcome) {
            lock.lock()
            let activeSession = session
            let cont = finishLocked(removeTempFile: false)
            lock.unlock()
            activeSession?.finishTasksAndInvalidate()
            cont?.resume(returning: outcome)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard !isFinished() else {
                completionHandler(nil)
                return
            }
            completionHandler(redirectHandler?(request))
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard !isFinished() else {
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                fail(NativeBoundedStreamError.invalidResponse)
                completionHandler(.cancel)
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                fail(NativeBoundedStreamError.httpStatus(http.statusCode))
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > Int64(maxBytes) {
                fail(NativeBoundedStreamError.tooLarge(limit: maxBytes))
                completionHandler(.cancel)
                return
            }
            httpResponse = http
            if let destinationURL {
                let created = FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
                guard created, let handle = try? FileHandle(forWritingTo: destinationURL) else {
                    fail(NativeBoundedStreamError.invalidResponse)
                    completionHandler(.cancel)
                    return
                }
                lock.lock()
                let alreadyFinished = finished
                if !alreadyFinished {
                    fileHandle = handle
                }
                lock.unlock()
                if alreadyFinished {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: destinationURL)
                    completionHandler(.cancel)
                    return
                }
            } else if http.expectedContentLength > 0 {
                let initialCapacity = min(Int(http.expectedContentLength), min(maxBytes, 1024 * 1024))
                buffer.reserveCapacity(initialCapacity)
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !isFinished() else { return }
            guard data.count <= maxBytes - receivedBytes else {
                fail(NativeBoundedStreamError.tooLarge(limit: maxBytes), cancelTask: dataTask)
                return
            }
            receivedBytes += data.count
            if destinationURL != nil {
                var writeError: Error?
                lock.lock()
                if !finished, let handle = fileHandle {
                    do {
                        try handle.write(contentsOf: data)
                    } catch {
                        writeError = error
                    }
                }
                lock.unlock()
                if let writeError {
                    fail(writeError, cancelTask: dataTask)
                }
            } else {
                buffer.append(data)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard !isFinished() else { return }
            if let error {
                fail(error)
                return
            }
            guard let httpResponse else {
                fail(NativeBoundedStreamError.invalidResponse)
                return
            }
            if let destinationURL {
                succeed(.file(destinationURL, httpResponse))
            } else {
                succeed(.memory(buffer, httpResponse))
            }
        }
    }
}
