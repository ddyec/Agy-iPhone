import Foundation
#if canImport(UIKit)
import UIKit
#endif

final class AGYRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
final class AGYSSEStreamDelegate: NSObject, URLSessionDataDelegate {
    private let continuation: AsyncThrowingStream<AGYSession, Error>.Continuation
    private let decoder = JSONDecoder()
    private var parser = SSEParser()
    private var lineBuffer = Data()
    private var previousCR = false
    private var validated = false
    private var finished = false

    init(continuation: AsyncThrowingStream<AGYSession, Error>.Continuation) {
        self.continuation = continuation
        self.lineBuffer.reserveCapacity(4096)
    }

    private func finish(throwing error: Error? = nil) {
        guard !finished else { return }
        finished = true
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(throwing: AGYError.message("服务器响应无效"))
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = http.statusCode == 401 ? "连接密钥已失效，请重新连接。" : "服务器返回 HTTP \(http.statusCode)"
            finish(throwing: AGYError.message(msg))
            completionHandler(.cancel)
            return
        }
        guard http.mimeType == "text/event-stream" else {
            finish(throwing: AGYError.message("服务器没有返回事件流"))
            completionHandler(.cancel)
            return
        }
        validated = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard validated, !finished else { return }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
                let count = rawBuffer.count
                var segStart = 0
                var i = 0
                while i < count {
                    let byte = base[i]
                    if previousCR {
                        previousCR = false
                        if byte == 10 {
                            i += 1
                            segStart = i
                            continue
                        }
                    }
                    if byte == 10 || byte == 13 {
                        if i > segStart {
                            let chunkLen = i - segStart
                            guard lineBuffer.count + chunkLen < 20 * 1024 * 1024 else {
                                throw AGYError.message("事件内容过大")
                            }
                            lineBuffer.append(base.advanced(by: segStart), count: chunkLen)
                        }
                        previousCR = (byte == 13)
                        let lineStr = String(decoding: lineBuffer, as: UTF8.self)
                        lineBuffer.removeAll(keepingCapacity: true)
                        if let payload = try parser.consume(lineStr) {
                            let snapshot = try decoder.decode(AGYSession.self, from: Data(payload.utf8))
                            continuation.yield(snapshot)
                        }
                        i += 1
                        segStart = i
                    } else {
                        i += 1
                    }
                }
                if segStart < count {
                    let rem = count - segStart
                    guard lineBuffer.count + rem < 20 * 1024 * 1024 else {
                        throw AGYError.message("事件内容过大")
                    }
                    lineBuffer.append(base.advanced(by: segStart), count: rem)
                }
            }
        } catch {
            finish(throwing: error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(throwing: error)
        } else {
            finish()
        }
    }
}

@MainActor final class AGYAPI {
    var credentials: AGYCredentials
    private let policy = AGYRedirectPolicy()
    private let session: URLSession
    private let externalConfig: URLSessionConfiguration
    private let protocolClasses: [AnyClass]?
    private let userAgent: String
    static let maxPreviewBytes = 25 * 1024 * 1024
    static let maxExternalDownloadBytes = 100 * 1024 * 1024
    init(credentials: AGYCredentials, protocolClasses: [AnyClass]? = nil) {
        self.credentials = credentials
        self.protocolClasses = protocolClasses
        #if canImport(UIKit)
        let os = UIDevice.current.systemVersion.replacingOccurrences(of: ".", with: "_")
        #else
        let os = ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: ".", with: "_")
        #endif
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.5.6"
        self.userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS \(os) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 AGY-iPhone/\(version)"
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 65
        config.timeoutIntervalForResource = 600
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses { config.protocolClasses = protocolClasses }
        session = URLSession(configuration: config, delegate: policy, delegateQueue: nil)
        let externalConfig = URLSessionConfiguration.ephemeral
        externalConfig.timeoutIntervalForRequest = 65
        externalConfig.timeoutIntervalForResource = 600
        externalConfig.httpCookieStorage = nil
        externalConfig.urlCredentialStorage = nil
        externalConfig.httpShouldSetCookies = false
        externalConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.externalConfig = externalConfig
    }
    func request(_ path: String, query: [String: String] = [:], method: String = "GET", body: WireValue? = nil) throws -> URLRequest {
        var target = URLComponents(url: credentials.url.appendingPathComponent("v1").appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { target.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: target.url!)
        request.httpMethod = method
        request.setValue("Bearer " + credentials.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Match the mobile client identity used by the existing Pi app so the
        // origin's Browser Integrity Check accepts native API requests.
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let body { request.httpBody = try JSONEncoder().encode(body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }
    func validate(_ response: URLResponse, data: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else { throw AGYError.message("服务器响应无效") }
        guard (200..<300).contains(http.statusCode) else {
            let text = data.flatMap { try? JSONDecoder().decode(WireValue.self, from: $0) }?["error"].string ?? ""
            throw AGYError.message(http.statusCode == 401 ? "连接密钥已失效，请重新连接。" : text.isEmpty ? "服务器返回 HTTP \(http.statusCode)" : text)
        }
    }
    func json<T: Decodable>(_ path: String, query: [String: String] = [:], method: String = "GET", body: WireValue? = nil) async throws -> T {
        let req = try request(path, query: query, method: method, body: body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(T.self, from: data)
        }.value
    }
    func upload(_ attachment: ImportedAttachment, sessionID: String) async throws -> AGYAttachment {
        guard attachment.data.count <= NativeAttachmentReader.maxFileBytes else { throw AttachmentImportError.tooLarge }
        var req = try request("sessions/\(sessionID)/attachments", query: ["name": attachment.name], method: "POST")
        req.setValue(attachment.mime, forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300
        let (data, response) = try await session.upload(for: req, from: attachment.data)
        try validate(response, data: data)
        return try JSONDecoder().decode(AGYAttachment.self, from: data)
    }
    func download(_ path: String, sessionID: String, name: String? = nil) async throws -> URL {
        guard !sessionID.isEmpty else { throw AGYError.message("请先选择会话") }
        var req = try request("sessions/\(sessionID)/files", query: ["path": path])
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (temporary, response) = try await session.download(for: req)
        return try await persistDownload(temporary, response: response, name: NativeFileRules.safeFilename(name ?? path))
    }

    private func persistDownload(_ temporary: URL, response: URLResponse, name: String) async throws -> URL {
        do {
            try validate(response)
        } catch {
            await NativeLocalFileStore.removeTemporaryAsync(at: temporary)
            throw error
        }
        return try await NativeLocalFileStore.persistAndRemoveTemporary(temporary, name: name)
    }

    func downloadExternal(_ url: URL) async throws -> URL {
        let gatewayHost = credentials.url.host ?? NativeDownloadLinks.host
        guard NativeDownloadLinks.isExternalFile(url, gatewayHost: gatewayHost) else { throw AGYError.message("不支持此下载地址") }
        // No gateway authorization header is ever added to external downloads.
        do {
            let (temporary, response) = try await NativeBoundedStreamReader.downloadToTemporaryFile(
                for: URLRequest(url: url),
                configuration: externalConfig,
                maxBytes: Self.maxExternalDownloadBytes,
                redirectHandler: { AGYExternalRedirectPolicy.sanitizedRedirect(for: $0, gatewayHost: gatewayHost) }
            )
            return try await NativeLocalFileStore.persistAndRemoveTemporary(
                temporary,
                name: NativeFileRules.safeFilename(response.suggestedFilename ?? url.lastPathComponent)
            )
        } catch let error as NativeBoundedStreamError {
            switch error {
            case .tooLarge:
                throw AGYError.message("文件超过 100 MB 限制")
            case .httpStatus(let code):
                throw AGYError.message("服务器返回 HTTP \(code)")
            case .invalidResponse:
                throw AGYError.message("服务器响应无效")
            }
        }
    }

    func downloadPreviewData(_ path: String, sessionID: String) async throws -> Data {
        guard !sessionID.isEmpty else { throw AGYError.message("请先选择会话") }
        var req = try request("sessions/\(sessionID)/files", query: ["path": path])
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (temporary, response) = try await session.download(for: req)
        return try await readTransientPreview(temporary, response: response)
    }

    func downloadExternalPreviewData(_ url: URL) async throws -> Data {
        let gatewayHost = credentials.url.host ?? NativeDownloadLinks.host
        guard NativeDownloadLinks.isExternalFile(url, gatewayHost: gatewayHost) else { throw AGYError.message("不支持此下载地址") }
        // No gateway authorization header is ever added to external preview downloads.
        do {
            let (data, _) = try await NativeBoundedStreamReader.fetchData(
                for: URLRequest(url: url),
                configuration: externalConfig,
                maxBytes: Self.maxPreviewBytes,
                redirectHandler: { AGYExternalRedirectPolicy.sanitizedRedirect(for: $0, gatewayHost: gatewayHost) }
            )
            return data
        } catch let error as NativeBoundedStreamError {
            switch error {
            case .tooLarge:
                throw AttachmentImportError.tooLarge
            case .httpStatus(let code):
                throw AGYError.message("服务器返回 HTTP \(code)")
            case .invalidResponse:
                throw AGYError.message("服务器响应无效")
            }
        }
    }

    private func readTransientPreview(_ temporary: URL, response: URLResponse) async throws -> Data {
        defer { try? FileManager.default.removeItem(at: temporary) }
        try validate(response)
        if response.expectedContentLength > Int64(Self.maxPreviewBytes) {
            throw AttachmentImportError.tooLarge
        }
        let values = try temporary.resourceValues(forKeys: [.fileSizeKey])
        guard (values.fileSize ?? 0) <= Self.maxPreviewBytes else {
            throw AttachmentImportError.tooLarge
        }
        let maxBytes = Self.maxPreviewBytes
        return try await Task.detached(priority: .userInitiated) {
            let data = try Data(contentsOf: temporary)
            guard data.count <= maxBytes else { throw AttachmentImportError.tooLarge }
            return data
        }.value
    }
    func sessionSnapshot(_ id: String, sinceRevision: Int? = nil) async throws -> AGYSession? {
        var query: [String: String] = [:]
        if let sinceRevision, sinceRevision > 0 {
            query["since_revision"] = String(sinceRevision)
        }
        var req = try request("sessions/\(id)", query: query)
        req.timeoutInterval = 8
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode == 304 {
            return nil
        }
        try validate(response, data: data)
        return try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(AGYSession.self, from: data)
        }.value
    }
    func events(_ id: String, sinceRevision: Int? = nil, receive: @escaping (AGYSession) -> Void) async throws {
        var query: [String: String] = [:]
        if let sinceRevision, sinceRevision > 0 {
            query["since_revision"] = String(sinceRevision)
        }
        var req = try request("sessions/\(id)/events", query: query)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 65
        config.timeoutIntervalForResource = 600
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses { config.protocolClasses = protocolClasses }

        let queue = OperationQueue()
        queue.name = "com.ddyec.agy.sse"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated

        var sseSession: URLSession?
        var dataTask: URLSessionDataTask?
        let stream = AsyncThrowingStream<AGYSession, Error> { continuation in
            let delegate = AGYSSEStreamDelegate(continuation: continuation)
            let createdSession = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
            let task = createdSession.dataTask(with: req)
            sseSession = createdSession
            dataTask = task
            continuation.onTermination = { _ in
                task.cancel()
                createdSession.invalidateAndCancel()
            }
            task.resume()
        }

        defer {
            dataTask?.cancel()
            sseSession?.invalidateAndCancel()
        }

        for try await snapshot in stream {
            try Task.checkCancellation()
            receive(snapshot)
        }
    }
    func invalidate() {
        session.invalidateAndCancel()
    }
}
