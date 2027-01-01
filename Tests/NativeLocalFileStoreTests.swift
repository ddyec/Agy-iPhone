import Foundation

@main struct NativeLocalFileStoreTests {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let sourceFolder = root.appendingPathComponent("temporary-network")
        try manager.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let original = sourceFolder.appendingPathComponent("response.tmp")
        let bytes = Data([0, 255, 10, 195, 0, 1])
        try bytes.write(to: original)
        let downloads = root.appendingPathComponent("手机本机下载")
        let first = try NativeLocalFileStore.persist(original, name: "中文 空格.bin", folder: downloads)
        let duplicate = try NativeLocalFileStore.persist(original, name: "中文 空格.bin", folder: downloads)
        precondition(first.lastPathComponent == "中文 空格.bin")
        precondition(duplicate.lastPathComponent == "中文 空格 (2).bin")
        try manager.removeItem(at: sourceFolder)
        let retainedBytes = try Data(contentsOf: first)
        precondition(retainedBytes == bytes, "Removing the URLSession temporary file must not remove the local download")
        let localFiles = try NativeLocalFileStore.list(folder: downloads)
        precondition(localFiles.count == 2)
        let exportFolder = root.appendingPathComponent("用户选择的文件夹")
        try manager.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        let exported = try NativeLocalFileStore.export(first, to: exportFolder)
        let exportedBytes = try Data(contentsOf: exported)
        precondition(exportedBytes == bytes && exported.deletingLastPathComponent().resolvingSymlinksInPath().path == exportFolder.resolvingSymlinksInPath().path)
        let again = try NativeLocalFileStore.export(first, to: exportFolder)
        precondition(again.lastPathComponent == "中文 空格 (2).bin")
        let firstExportBytes = try Data(contentsOf: exported)
        precondition(firstExportBytes == bytes, "Saving again must not overwrite the existing file")
        do {
            _ = try NativeLocalFileStore.export(root.appendingPathComponent("missing"), to: exportFolder)
            preconditionFailure("Missing source must report an error")
        } catch { }
        let entries = try manager.contentsOfDirectory(at: exportFolder, includingPropertiesForKeys: nil)
        precondition(entries.count == 2 && !entries.contains { $0.pathExtension == "partial" })

        // Async background-actor persistence, collision numbering, and temp cleanup
        let asyncRoot = root.appendingPathComponent("async-downloads", isDirectory: true)
        let asyncTemp = root.appendingPathComponent("async-temp", isDirectory: true)
        try manager.createDirectory(at: asyncTemp, withIntermediateDirectories: true)

        let tempA = asyncTemp.appendingPathComponent("a.tmp")
        let payloadA = Data(repeating: 0x5A, count: 64 * 1024)
        try payloadA.write(to: tempA)
        let savedA = try await runFromMainActor {
            try await NativeLocalFileStore.persistAndRemoveTemporary(tempA, name: "report.pdf", folder: asyncRoot)
        }
        let persistRanOnMain = await NativeLocalFileStore.worker.lastOperationRanOnMainThread
        precondition(!persistRanOnMain, "Async persistAndRemoveTemporary must execute off the main thread")
        precondition(savedA.lastPathComponent == "report.pdf")
        precondition(!manager.fileExists(atPath: tempA.path), "Temporary download file must be removed after persist")
        let savedABytes = try Data(contentsOf: savedA)
        precondition(savedABytes == payloadA, "Async persisted file must preserve binary integrity")

        let tempB = asyncTemp.appendingPathComponent("b.tmp")
        let payloadB = Data(repeating: 0x3C, count: 128 * 1024)
        try payloadB.write(to: tempB)
        let savedB = try await runFromMainActor {
            try await NativeLocalFileStore.persistAsync(tempB, name: "report.pdf", folder: asyncRoot)
        }
        let persistAsyncRanOnMain = await NativeLocalFileStore.worker.lastOperationRanOnMainThread
        precondition(!persistAsyncRanOnMain, "Async persistAsync must execute off the main thread")
        precondition(savedB.lastPathComponent == "report (2).pdf", "Async persist must preserve collision numbering")
        let savedBBytes = try Data(contentsOf: savedB)
        precondition(savedBBytes == payloadB)

        // Async temp-file deletion off the main thread
        await runFromMainActor {
            await NativeLocalFileStore.removeTemporaryAsync(at: tempB)
        }
        let removeRanOnMain = await NativeLocalFileStore.worker.lastOperationRanOnMainThread
        precondition(!removeRanOnMain, "Async removeTemporaryAsync must execute off the main thread")
        precondition(!manager.fileExists(atPath: tempB.path))

        // Failed persistAndRemoveTemporary must still clean up an existing temp file off the main thread
        let failingTemp = asyncTemp.appendingPathComponent("failing.tmp")
        try Data([9, 8, 7]).write(to: failingTemp)
        let invalidFolder = root.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: invalidFolder)
        do {
            _ = try await runFromMainActor {
                try await NativeLocalFileStore.persistAndRemoveTemporary(failingTemp, name: "fail.bin", folder: invalidFolder)
            }
            preconditionFailure("Persisting into a non-directory destination must throw")
        } catch { }
        let failedPersistRanOnMain = await NativeLocalFileStore.worker.lastOperationRanOnMainThread
        precondition(!failedPersistRanOnMain, "Failed persistAndRemoveTemporary must execute off the main thread")
        precondition(!manager.fileExists(atPath: failingTemp.path), "Failed persistAndRemoveTemporary must still remove the temporary file")

        // Pre-fetched metadata listing and descending modification-date sorting off the main thread
        let olderDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newerDate = Date(timeIntervalSince1970: 1_700_010_000)
        try manager.setAttributes([.modificationDate: olderDate], ofItemAtPath: savedA.path)
        try manager.setAttributes([.modificationDate: newerDate], ofItemAtPath: savedB.path)
        try manager.createDirectory(at: asyncRoot.appendingPathComponent("ignored-subdir"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: asyncRoot.appendingPathComponent(".hidden-file"))

        let listed = try await runFromMainActor {
            try await NativeLocalFileStore.listEntriesAsync(folder: asyncRoot)
        }
        let listRanOnMain = await NativeLocalFileStore.worker.lastOperationRanOnMainThread
        precondition(!listRanOnMain, "Async listEntriesAsync must execute off the main thread")
        precondition(listed.count == 2, "Listing must include only regular non-hidden files")
        precondition(listed[0].url.lastPathComponent == "report (2).pdf", "Newest file must be listed first")
        precondition(listed[0].size == Int64(payloadB.count), "Listed entry must include pre-fetched file size")
        precondition(listed[1].url.lastPathComponent == "report.pdf", "Older file must be listed second")
        precondition(listed[1].size == Int64(payloadA.count), "Listed entry must include pre-fetched file size")
        precondition((listed[0].modified ?? .distantPast) > (listed[1].modified ?? .distantPast))

        // Async export off the main thread
        let asyncExportFolder = root.appendingPathComponent("async-export", isDirectory: true)
        try manager.createDirectory(at: asyncExportFolder, withIntermediateDirectories: true)
        let asyncExported = try await runFromMainActor {
            try await NativeLocalFileStore.exportAsync(savedA, to: asyncExportFolder)
        }
        let exportRanOnMain = await NativeLocalFileStore.worker.lastOperationRanOnMainThread
        precondition(!exportRanOnMain, "Async exportAsync must execute off the main thread")
        let asyncExportedBytes = try Data(contentsOf: asyncExported)
        precondition(asyncExportedBytes == payloadA)

        print("Persistent local downloads, selected-folder export, binary integrity, collision, and off-main-thread actor checks passed")
    }

    @MainActor
    private static func runFromMainActor<T: Sendable>(_ operation: @MainActor @Sendable () async throws -> T) async rethrows -> T {
        try await operation()
    }
}
