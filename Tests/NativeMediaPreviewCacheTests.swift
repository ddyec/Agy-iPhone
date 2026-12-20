import Foundation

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

        print("Media preview disk cache, coalescing, retry recovery, eviction, and zero-download checks passed")
    }
}
