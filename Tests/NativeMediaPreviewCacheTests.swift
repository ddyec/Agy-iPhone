import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class StubStreamURLProtocol: URLProtocol {
    enum Mode {
        case declaredOversized(contentLength: Int64)
        case chunkedNoLength(chunkSize: Int, totalChunks: Int)
        case exactPayload(Data)
    }

    static let lock = NSLock()
    static var routes: [String: Mode] = [:]
    static var deliveredBytesByPath: [String: Int] = [:]

    static func configureRoutes(_ newRoutes: [String: Mode]) {
        lock.lock()
        defer { lock.unlock() }
        for (path, mode) in newRoutes {
            routes[path] = mode
        }
    }

    static func deliveredBytes(for path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return deliveredBytesByPath[path] ?? 0
    }

    private var cancelled = false
    private let instanceLock = NSLock()

    private var isCancelled: Bool {
        instanceLock.lock()
        defer { instanceLock.unlock() }
        return cancelled
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let path = url.path
        Self.lock.lock()
        let mode = Self.routes[path]
        Self.deliveredBytesByPath[path] = 0
        Self.lock.unlock()

        guard let mode else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        switch mode {
        case .declaredOversized(let contentLength):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(contentLength)]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Body is intentionally not sent; delegate must cancel on header inspection.
            client?.urlProtocolDidFinishLoading(self)

        case .chunkedNoLength(let chunkSize, let totalChunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [:]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            DispatchQueue.global(qos: .userInitiated).async {
                let chunk = Data(repeating: 0x5A, count: chunkSize)
                for _ in 0..<totalChunks {
                    if self.isCancelled { return }
                    Self.lock.lock()
                    Self.deliveredBytesByPath[path, default: 0] += chunk.count
                    Self.lock.unlock()
                    self.client?.urlProtocol(self, didLoad: chunk)
                    Thread.sleep(forTimeInterval: 0.005)
                }
                if !self.isCancelled {
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            }

        case .exactPayload(let payload):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [:]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            Self.lock.lock()
            Self.deliveredBytesByPath[path, default: 0] += payload.count
            Self.lock.unlock()
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        instanceLock.lock()
        cancelled = true
        instanceLock.unlock()
    }
}

private actor FetchCounter {
    private var count = 0

    func increment() -> Int {
        count += 1
        return count
    }

    func value() -> Int {
        count
    }
}

private enum TestFetchError: Error {
    case transient
}

@main struct NativeMediaPreviewCacheTests {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("agy-preview-cache-tests-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let cacheDir = root.appendingPathComponent("AGYMediaPreviewCache", isDirectory: true)
        let downloadsDir = root.appendingPathComponent("下载", isDirectory: true)
        try manager.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

        // 1. Canonical keys and SHA-256 hex digest format
        let gatewayKey = NativeMediaPreviewCache.gatewayKey(sessionID: "session-1", path: "/workspace/chart.png")
        let externalKey = NativeMediaPreviewCache.externalKey(URL(string: "https://example.org/assets/photo.png")!)
        let gatewayDigest = NativeMediaPreviewCache.digest(for: gatewayKey)
        let externalDigest = NativeMediaPreviewCache.digest(for: externalKey)
        precondition(gatewayDigest.count == 64 && gatewayDigest.allSatisfy { $0.isHexDigit && !$0.isUppercase }, "Digest must be 64 lowercase hex chars")
        precondition(gatewayDigest != externalDigest, "Distinct canonical keys must produce distinct digests")

        // 2. Disk cache hit across memory eviction / app restart
        let sampleImage = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])
        let restartCounter = FetchCounter()
        let cacheBeforeRestart = NativeMediaPreviewCache(directory: cacheDir, maxBytes: 1024 * 1024)
        let firstLoad = try await cacheBeforeRestart.load(forKey: gatewayKey) {
            _ = await restartCounter.increment()
            return sampleImage
        }
        precondition(!firstLoad.fromDiskCache, "Initial load must fetch from network")
        precondition(firstLoad.data == sampleImage, "Initial load must return fetched bytes")
        let restartCount1 = await restartCounter.value()
        precondition(restartCount1 == 1, "Initial load must invoke fetch once")

        let cacheAfterRestart = NativeMediaPreviewCache(directory: cacheDir, maxBytes: 1024 * 1024)
        let secondLoad = try await cacheAfterRestart.load(forKey: gatewayKey) {
            _ = await restartCounter.increment()
            return sampleImage
        }
        precondition(secondLoad.fromDiskCache, "Post-restart load must hit disk cache")
        precondition(secondLoad.data == sampleImage, "Post-restart load must return cached bytes")
        let restartCount2 = await restartCounter.value()
        precondition(restartCount2 == 1, "Disk cache hit must not trigger another network fetch")

        let cacheEntries = try manager.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        precondition(!cacheEntries.contains { $0.lastPathComponent.hasPrefix(".tmp-") }, "Atomic rename must not leave temporary files behind")

        // 3. Concurrent in-flight request coalescing
        let coalesceCounter = FetchCounter()
        let externalPayload = Data(repeating: 0xAB, count: 512)
        let coalescedResults: [Data] = try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await cacheAfterRestart.data(forKey: externalKey) {
                        _ = await coalesceCounter.increment()
                        try await Task.sleep(nanoseconds: 40_000_000)
                        return externalPayload
                    }
                }
            }
            var collected: [Data] = []
            for try await item in group {
                collected.append(item)
            }
            return collected
        }
        precondition(coalescedResults.count == 8, "All concurrent callers must receive a result")
        precondition(coalescedResults.allSatisfy { $0 == externalPayload }, "All concurrent callers must receive the fetched bytes")
        let coalesceCount = await coalesceCounter.value()
        precondition(coalesceCount == 1, "Concurrent duplicate requests must coalesce into one fetch")

        // 4. Failed fetch must not poison subsequent retries
        let retryKey = NativeMediaPreviewCache.gatewayKey(sessionID: "session-2", path: "/workspace/retry.png")
        let retryCounter = FetchCounter()
        do {
            _ = try await cacheAfterRestart.data(forKey: retryKey) {
                _ = await retryCounter.increment()
                throw TestFetchError.transient
            }
            preconditionFailure("Transient network failure must throw")
        } catch TestFetchError.transient { }
        let recoveredBytes = Data([1, 2, 3, 4, 5, 6])
        let retryResult = try await cacheAfterRestart.load(forKey: retryKey) {
            _ = await retryCounter.increment()
            return recoveredBytes
        }
        precondition(!retryResult.fromDiskCache && retryResult.data == recoveredBytes, "Retry after transient error must succeed")
        let retryCount = await retryCounter.value()
        precondition(retryCount == 2, "Failed task must be removed from in-flight map so retry executes")

        // 5. Empty and truncated/corrupt cache files are treated as misses, removed, and re-fetched cleanly
        let corruptKey = NativeMediaPreviewCache.gatewayKey(sessionID: "session-3", path: "/workspace/corrupt.png")
        let corruptURL = await cacheAfterRestart.fileURL(forKey: corruptKey)
        try Data().write(to: corruptURL)
        let corruptCounter = FetchCounter()
        let healedBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x99, 0x88])
        let healedFromEmpty = try await cacheAfterRestart.load(forKey: corruptKey) {
            _ = await corruptCounter.increment()
            return healedBytes
        }
        precondition(!healedFromEmpty.fromDiskCache && healedFromEmpty.data == healedBytes, "Empty cache file must be treated as miss and re-fetched")
        let corruptCount1 = await corruptCounter.value()
        precondition(corruptCount1 == 1)

        // Write truncated bytes and reject via validator
        try Data([0x00, 0x01]).write(to: corruptURL)
        let healedFromTruncated = try await cacheAfterRestart.load(
            forKey: corruptKey,
            validate: { $0.starts(with: [0x89, 0x50, 0x4E, 0x47]) }
        ) {
            _ = await corruptCounter.increment()
            return healedBytes
        }
        precondition(!healedFromTruncated.fromDiskCache && healedFromTruncated.data == healedBytes, "Truncated cache file must be removed and re-fetched")
        let corruptCount2 = await corruptCounter.value()
        precondition(corruptCount2 == 2)

        // 6. Byte-limit eviction (oldest modification date evicted first, hits refresh recency)
        let boundedDir = root.appendingPathComponent("BoundedCache", isDirectory: true)
        let boundedCache = NativeMediaPreviewCache(directory: boundedDir, maxBytes: 250)
        let keyA = "bounded:a"
        let keyB = "bounded:b"
        let keyC = "bounded:c"
        let keyD = "bounded:d"
        let payloadA = Data(repeating: 0x0A, count: 100)
        let payloadB = Data(repeating: 0x0B, count: 100)
        let payloadC = Data(repeating: 0x0C, count: 100)
        let payloadD = Data(repeating: 0x0D, count: 100)

        _ = try await boundedCache.data(forKey: keyA) { payloadA }
        let urlA = await boundedCache.fileURL(forKey: keyA)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: urlA.path)
        _ = try await boundedCache.data(forKey: keyB) { payloadB }
        let urlB = await boundedCache.fileURL(forKey: keyB)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)], ofItemAtPath: urlB.path)
        _ = try await boundedCache.data(forKey: keyC) { payloadC }

        let cachedA = await boundedCache.cachedData(forKey: keyA)
        let cachedB1 = await boundedCache.cachedData(forKey: keyB)
        let cachedC1 = await boundedCache.cachedData(forKey: keyC)
        precondition(cachedA == nil, "Oldest entry must be evicted when exceeding byte cap")
        precondition(cachedB1 == payloadB, "Newer entry B must remain cached")
        precondition(cachedC1 == payloadC, "Newest entry C must remain cached")

        // Make C older than B by refreshing B (above) and aging C, then insert D
        let urlC = await boundedCache.fileURL(forKey: keyC)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500)], ofItemAtPath: urlC.path)
        _ = try await boundedCache.data(forKey: keyD) { payloadD }
        let cachedC2 = await boundedCache.cachedData(forKey: keyC)
        let cachedB2 = await boundedCache.cachedData(forKey: keyB)
        let cachedD = await boundedCache.cachedData(forKey: keyD)
        precondition(cachedC2 == nil, "Least recently used entry C must be evicted")
        precondition(cachedB2 == payloadB, "Recently accessed entry B must survive eviction")
        precondition(cachedD == payloadD, "Newly cached entry D must be present")

        let remainingFiles = try manager.contentsOfDirectory(at: boundedDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        let totalSize = remainingFiles.reduce(0) { sum, url in
            sum + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        precondition(totalSize <= 250, "Total disk cache size must stay within configured maxBytes")

        // 7. Preview caching must never write to Documents/下载/
        let downloadedFiles = try NativeLocalFileStore.list(folder: downloadsDir)
        precondition(downloadedFiles.isEmpty, "Preview cache operations must write zero files into Documents/下载/")

        // 8. External URL previews must not fetch until user taps; gateway & inline content load automatically
        precondition(NativeMediaPreviewLoadPolicy.requiresUserConsent(hasURL: true, isGatewayURL: false, hasInlineContent: false), "External URL preview must require user consent")
        precondition(!NativeMediaPreviewLoadPolicy.shouldAutoLoad(hasURL: true, isGatewayURL: false, hasInlineContent: false, userConsented: false), "External URL preview must not auto-load without consent")
        precondition(NativeMediaPreviewLoadPolicy.shouldAutoLoad(hasURL: true, isGatewayURL: false, hasInlineContent: false, userConsented: true), "External URL preview must load after user tap")
        precondition(!NativeMediaPreviewLoadPolicy.requiresUserConsent(hasURL: true, isGatewayURL: true, hasInlineContent: false), "Gateway URL preview must load automatically")
        precondition(NativeMediaPreviewLoadPolicy.shouldAutoLoad(hasURL: true, isGatewayURL: true, hasInlineContent: false, userConsented: false), "Gateway URL preview must auto-load")
        precondition(!NativeMediaPreviewLoadPolicy.requiresUserConsent(hasURL: false, isGatewayURL: false, hasInlineContent: true), "Inline base64/data/SVG preview must load automatically")
        precondition(!NativeMediaPreviewLoadPolicy.shouldRetryDecodeFailure(isGatewayURL: false, loadedFromDiskCache: true), "External URL decode failure must not trigger unprompted refetch")
        precondition(NativeMediaPreviewLoadPolicy.shouldRetryDecodeFailure(isGatewayURL: true, loadedFromDiskCache: true), "Gateway URL decode failure from disk cache may retry once")

        let gatedCounter = FetchCounter()
        let gatedExternalKey = NativeMediaPreviewCache.externalKey(URL(string: "https://example.org/gated-photo.png")!)
        if NativeMediaPreviewLoadPolicy.shouldAutoLoad(hasURL: true, isGatewayURL: false, hasInlineContent: false, userConsented: false) {
            _ = try await cacheAfterRestart.load(forKey: gatedExternalKey) {
                _ = await gatedCounter.increment()
                return sampleImage
            }
        }
        let preTapFetches = await gatedCounter.value()
        precondition(preTapFetches == 0, "External preview must perform zero fetches before user tap")

        if NativeMediaPreviewLoadPolicy.shouldAutoLoad(hasURL: true, isGatewayURL: false, hasInlineContent: false, userConsented: true) {
            _ = try await cacheAfterRestart.load(forKey: gatedExternalKey) {
                _ = await gatedCounter.increment()
                return sampleImage
            }
        }
        let postTapFetches = await gatedCounter.value()
        precondition(postTapFetches == 1, "External preview must fetch once after user tap")

        // 9. Streaming preview fetch aborts immediately when declared or streamed bytes exceed 25 MiB
        let previewCap = 25 * 1024 * 1024
        let stubConfig = URLSessionConfiguration.ephemeral
        stubConfig.protocolClasses = [StubStreamURLProtocol.self]

        StubStreamURLProtocol.configureRoutes([
            "/oversized-header.png": .declaredOversized(contentLength: Int64(previewCap + 1)),
            "/oversized-stream.png": .chunkedNoLength(chunkSize: 1024 * 1024, totalChunks: 40),
            "/valid-stream.png": .exactPayload(sampleImage),
            "/oversized-file.bin": .chunkedNoLength(chunkSize: 16 * 1024, totalChunks: 16),
            "/valid-file.bin": .exactPayload(sampleImage)
        ])

        // 9a. Declared Content-Length > 25 MiB aborts on headers
        do {
            _ = try await NativeBoundedStreamReader.fetchData(
                for: URLRequest(url: URL(string: "https://example.org/oversized-header.png")!),
                configuration: stubConfig,
                maxBytes: previewCap
            )
            preconditionFailure("Declared oversized preview must throw tooLarge")
        } catch let error as NativeBoundedStreamError {
            precondition(error == .tooLarge(limit: previewCap), "Expected tooLarge for declared oversized preview")
        }

        // 9b. Omitted Content-Length (-1) streaming > 25 MiB aborts mid-stream
        do {
            _ = try await NativeBoundedStreamReader.fetchData(
                for: URLRequest(url: URL(string: "https://example.org/oversized-stream.png")!),
                configuration: stubConfig,
                maxBytes: previewCap
            )
            preconditionFailure("Unbounded chunked preview stream exceeding 25 MiB must throw tooLarge")
        } catch let error as NativeBoundedStreamError {
            precondition(error == .tooLarge(limit: previewCap), "Expected tooLarge for chunked stream exceeding 25 MiB")
        }
        let streamedBytesBeforeAbort = StubStreamURLProtocol.deliveredBytes(for: "/oversized-stream.png")
        precondition(streamedBytesBeforeAbort < 40 * 1024 * 1024, "Streaming reader must abort before downloading the full 40 MiB body (delivered: \(streamedBytesBeforeAbort))")

        // 9c. Valid chunked preview without Content-Length succeeds
        let (streamedData, streamedResp) = try await NativeBoundedStreamReader.fetchData(
            for: URLRequest(url: URL(string: "https://example.org/valid-stream.png")!),
            configuration: stubConfig,
            maxBytes: previewCap
        )
        precondition(streamedResp.statusCode == 200 && streamedData == sampleImage, "Valid chunked stream must return exact bytes")

        // 9d. Bounded temporary file download aborts on overflow and succeeds within cap
        do {
            _ = try await NativeBoundedStreamReader.downloadToTemporaryFile(
                for: URLRequest(url: URL(string: "https://example.org/oversized-file.bin")!),
                configuration: stubConfig,
                maxBytes: 64 * 1024
            )
            preconditionFailure("Oversized file stream must throw tooLarge")
        } catch let error as NativeBoundedStreamError {
            precondition(error == .tooLarge(limit: 64 * 1024), "Expected tooLarge for oversized file download")
        }
        let (tempFileURL, fileResp) = try await NativeBoundedStreamReader.downloadToTemporaryFile(
            for: URLRequest(url: URL(string: "https://example.org/valid-file.bin")!),
            configuration: stubConfig,
            maxBytes: 64 * 1024
        )
        defer { try? manager.removeItem(at: tempFileURL) }
        let downloadedFileBytes = try Data(contentsOf: tempFileURL)
        precondition(fileResp.statusCode == 200 && downloadedFileBytes == sampleImage, "Valid bounded file download must write exact bytes to temp file")

        print("Media preview disk cache, coalescing, retry recovery, eviction, gating, streaming cap, and zero-download checks passed")
    }
}
