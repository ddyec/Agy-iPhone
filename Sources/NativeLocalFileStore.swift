import Foundation

enum NativeLocalFileError: LocalizedError {
    case missingSource, missingDestination, incompleteCopy
    var errorDescription: String? {
        switch self {
        case .missingSource: return "本地下载文件不存在，请重新下载后再保存。"
        case .missingDestination: return "没有选择保存文件夹，文件尚未另存。"
        case .incompleteCopy: return "保存后的文件校验失败，请重新选择文件夹保存。"
        }
    }
}
enum NativeLocalFileStore {
    static var downloads: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("下载", isDirectory: true)
    }
    static func persist(_ source: URL, name: String, folder: URL = downloads) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try copyVerified(source, name: name, folder: folder)
    }
    static func export(_ source: URL, to folder: URL) throws -> URL {
        let sourceAccess = source.startAccessingSecurityScopedResource()
        defer { if sourceAccess { source.stopAccessingSecurityScopedResource() } }
        let folderAccess = folder.startAccessingSecurityScopedResource()
        defer { if folderAccess { folder.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &coordinationError) { writable in
            result = Result { try copyVerified(source, name: source.lastPathComponent, folder: writable) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw NativeLocalFileError.missingDestination }
        return try result.get()
    }
    private static func regularFileSize(_ url: URL) throws -> Int {
        let fresh = URL(fileURLWithPath: url.path)
        let values = try fresh.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw NativeLocalFileError.missingSource }
        if let size = values.fileSize { return size }
        let attrs = try FileManager.default.attributesOfItem(atPath: fresh.path)
        if let size = (attrs[.size] as? NSNumber)?.intValue { return size }
        throw NativeLocalFileError.missingSource
    }
    private static func copyVerified(_ source: URL, name: String, folder: URL) throws -> URL {
        let manager = FileManager.default
        let expected = try regularFileSize(source)
        let leaf = (name as NSString).lastPathComponent
        let clean = leaf.isEmpty || [".", ".."].contains(leaf) ? "下载文件" : leaf
        let ext = (clean as NSString).pathExtension
        let stem = (clean as NSString).deletingPathExtension

        // Prefer atomic staging + rename; fall back to direct non-hidden copy for strict
        // File Providers (e.g., certain cloud/SMB providers that reject hidden dotfiles).
        let hiddenStaging = folder.appendingPathComponent(".agy-" + UUID().uuidString + ".partial")
        let fallbackStaging = folder.appendingPathComponent("agy-tmp-" + UUID().uuidString)
        var activeStaging: URL?
        defer {
            if let activeStaging { try? manager.removeItem(at: activeStaging) }
        }
        do {
            try manager.copyItem(at: source, to: hiddenStaging)
            activeStaging = hiddenStaging
        } catch {
            do {
                try manager.copyItem(at: source, to: fallbackStaging)
                activeStaging = fallbackStaging
            } catch {
                activeStaging = nil
            }
        }

        if let staging = activeStaging {
            let stagedSize = try regularFileSize(staging)
            guard stagedSize == expected else { throw NativeLocalFileError.incompleteCopy }
            for index in 1...10000 {
                let filename = index == 1 ? clean : stem + " (\(index))" + (ext.isEmpty ? "" : "." + ext)
                let destination = folder.appendingPathComponent(filename)
                if manager.fileExists(atPath: destination.path) { continue }
                do {
                    try manager.moveItem(at: staging, to: destination)
                    activeStaging = nil
                    guard try regularFileSize(destination) == expected else { throw NativeLocalFileError.incompleteCopy }
                    #if os(iOS)
                    try? manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
                    #endif
                    return destination
                } catch {
                    if manager.fileExists(atPath: staging.path), manager.fileExists(atPath: destination.path) { continue }
                    throw error
                }
            }
            throw CocoaError(.fileWriteFileExists)
        }

        for index in 1...10000 {
            let filename = index == 1 ? clean : stem + " (\(index))" + (ext.isEmpty ? "" : "." + ext)
            let destination = folder.appendingPathComponent(filename)
            if manager.fileExists(atPath: destination.path) { continue }
            do {
                try manager.copyItem(at: source, to: destination)
                guard try regularFileSize(destination) == expected else {
                    try? manager.removeItem(at: destination)
                    throw NativeLocalFileError.incompleteCopy
                }
                #if os(iOS)
                try? manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
                #endif
                return destination
            } catch {
                if manager.fileExists(atPath: destination.path) { continue }
                throw error
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }
    static func list(folder: URL = downloads) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey], options: [.skipsHiddenFiles])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted {
                let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left > right
            }
    }
}
