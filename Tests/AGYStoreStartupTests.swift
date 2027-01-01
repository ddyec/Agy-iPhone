import CryptoKit
import Foundation

private final class StartupMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)

    private static let lock = NSLock()
    private static var _handler: Handler?
    private static var _recordedPaths: [String] = []
    private static var _cancelledCount = 0

    static var handler: Handler? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    static var recordedPaths: [String] {
        lock.withLock { _recordedPaths }
    }

    static var cancelledCount: Int {
        lock.withLock { _cancelledCount }
    }

    static func reset(handler: Handler?) {
        lock.withLock {
            _handler = handler
            _recordedPaths = []
            _cancelledCount = 0
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private let stateLock = NSLock()
    private var isStopped = false

    override func startLoading() {
        let req = request
        let path = req.url?.path ?? ""
        Self.lock.withLock { Self._recordedPaths.append(path) }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (statusCode, data) = try handler(req)
                let stopped = self.stateLock.withLock { self.isStopped }
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: req.url!,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                let stopped = self.stateLock.withLock { self.isStopped }
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.withLock { isStopped = true }
        Self.lock.withLock { Self._cancelledCount += 1 }
    }
}

private final class LockedPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths = Set<String>()

    func insertAndContainsAll(_ path: String, required: Set<String>) -> Bool {
        lock.withLock {
            paths.insert(path)
            return paths.isSuperset(of: required)
        }
    }
}

private func sha256Scope(_ value: String) -> String {
    guard !value.isEmpty else { return "" }
    return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// Mirrors AGYStore's parallel startup orchestration using real AGYAPI + AGYStartupPolicy + NativeCache
/// so startup concurrency, cancellation, cache clearing, workspace fallback, and cold openActivity
/// can be verified deterministically with URLProtocol mocks without UIKit/ActivityKit dependencies.
@MainActor
private final class StartupHarness {
    var tab = 0
    var chatPath: [String] = []
    var connected = false
    var busy = false
    var sessions: [AGYSession] = []
    var selected: AGYSession?
    var homeConfig = AGYConfigurationMemory(model: "", approvalMode: "review", mode: "plan", workspace: "")
    var models: [AGYModel] = []
    var families: [AGYModelFamily] = []
    var approvalMode = "review"
    var queueReady = false
    var steeringReady = false
    var fileBrowserReady = false
    var gatewayReady = false
    var accountProfile = ""
    var roots: [String] = []
    var cwd = ""
    var model = ""
    var mode = "plan"
    var error: String?
    var connection = "尚未连接"
    var storedURL = ""
    var pendingSessionID: String?
    var pendingRequestID: String?
    var sessionsGeneration = 0
    var configurationScope = ""
    var defaultModel = ""
    var epoch = UUID()
    var selectionEpoch = UUID()
    var api: AGYAPI?
    var workspaceValidationTask: Task<Void, Never>?
    let cache: NativeCache
    let defaults: UserDefaults
    let credentials: AGYCredentials
    var keychainWrites = 0
    var watchedSessions: [(id: String, connectedAtWatch: Bool, profileAtWatch: String)] = []
    var reconciledSessions: [String] = []

    var liveScope: String { sha256Scope(configurationScope) }

    init(cache: NativeCache, defaults: UserDefaults, credentials: AGYCredentials) {
        self.cache = cache
        self.defaults = defaults
        self.credentials = credentials
    }

    private func restoreConfiguration() {
        let saved = AGYConfigurationMemory.load(scope: configurationScope, defaults: defaults)
            ?? AGYConfigurationMemory(model: defaultModel, approvalMode: "review", mode: "plan", workspace: roots.first ?? "")
        let valid = saved.validated(models: models.map(\.id), defaultModel: defaultModel, roots: roots)
        model = valid.model; approvalMode = valid.approvalMode; mode = valid.mode; cwd = valid.workspace
        homeConfig = valid
    }

    private func reconcilePending(_ s: AGYSession) {
        if let pid = pendingSessionID, let rid = pendingRequestID, pid == s.id,
           s.messages?.contains(where: { $0.id == rid }) == true {
            pendingSessionID = nil
            pendingRequestID = nil
            reconciledSessions.append(s.id)
        }
    }

    private func watch(_ id: String) {
        watchedSessions.append((id: id, connectedAtWatch: connected, profileAtWatch: accountProfile))
    }

    private func fetchStartupSessions(using client: AGYAPI) async -> Result<AGYSessions, Error> {
        do { return .success(try await client.json("sessions")) }
        catch { return .failure(error) }
    }

    private func fetchStartupSession(_ id: String?, using client: AGYAPI) async -> Result<AGYSession, Error>? {
        guard let id else { return nil }
        do { return .success(try await client.json("sessions/\(id)")) }
        catch { return .failure(error) }
    }

    private func applyPrefetchedSession(_ snapshot: AGYSession, id: String, account: UUID) {
        guard epoch == account else { return }
        if chatPath != [id] { chatPath = [id] }
        selectionEpoch = UUID()
        selected = snapshot; cwd = snapshot.cwd; model = snapshot.model; mode = snapshot.mode
        approvalMode = snapshot.approvalMode ?? "legacy"
        cache.write(snapshot, key: "session-" + id)
        reconcilePending(snapshot)
        watch(id)
    }

    func select(_ id: String) async {
        guard let api else { return }
        selectionEpoch = UUID(); let token = selectionEpoch, account = epoch
        if chatPath != [id] { chatPath = [id] }
        do {
            let s: AGYSession = try await api.json("sessions/\(id)")
            guard token == selectionEpoch, epoch == account else { return }
            selected = s; cwd = s.cwd; model = s.model; mode = s.mode
            approvalMode = s.approvalMode ?? "legacy"
            cache.write(s, key: "session-" + id)
            reconcilePending(s)
            watch(id)
        } catch {
            if token == selectionEpoch { self.error = error.localizedDescription }
        }
    }

    func openActivity(_ url: URL) async {
        var handledSessionID: String?
        if !connected {
            let savedProfile = defaults.string(forKey: "activeAccountProfile") ?? ""
            let candidateID = AGYStartupPolicy.candidateActivitySessionID(
                url: url,
                savedScope: sha256Scope(savedProfile)
            )
            handledSessionID = await connect(credentials, targetSessionID: candidateID)
        }
        guard connected, let id = AGYActivityPolicy.session(from: url, scope: liveScope) else { return }
        guard pendingSessionID == nil || pendingSessionID == id else { error = "请先核对待确认消息，再打开其他会话。"; return }
        tab = 0
        if handledSessionID == id {
            if chatPath != [id] { chatPath = [id] }
            return
        }
        await select(id)
    }

    @discardableResult
    func connect(_ credentials: AGYCredentials, targetSessionID: String? = nil) async -> String? {
        epoch = UUID(); let token = epoch
        workspaceValidationTask?.cancel(); workspaceValidationTask = nil
        api?.invalidate()
        let client = AGYAPI(credentials: credentials, protocolClasses: [StartupMockURLProtocol.self])
        api = client; busy = true; connection = "正在连接"; error = nil; connected = false
        defer { if epoch == token { busy = false } }
        let savedProfile = defaults.string(forKey: "activeAccountProfile")
        let speculativeSessionID = AGYStartupPolicy.speculativeSessionID(
            url: credentials.url,
            savedProfile: savedProfile,
            pendingSessionID: pendingSessionID,
            targetSessionID: targetSessionID,
            selectedSessionID: selected?.id,
            resumeSessionID: { nil }
        )
        do {
            async let statusTask: AGYStatus = client.json("status")
            async let modelsTask: AGYModels = client.json("models")
            async let sessionsTask = fetchStartupSessions(using: client)
            async let targetSessionTask = fetchStartupSession(speculativeSessionID, using: client)

            let (status, available) = try await (statusTask, modelsTask)
            guard epoch == token else { return nil }
            try AGYStartupPolicy.validate(status: status, available: available)
            roots = status.roots; cwd = roots.first ?? ""; models = available.models
            families = available.families ?? []
            queueReady = status.capabilities?.queue == true
            steeringReady = status.capabilities?.steering == true
            fileBrowserReady = status.capabilities?.fileBrowser == true && status.capabilities?.directoryMentions == true
            gatewayReady = status.capabilities?.nativeApprovals == true && status.capabilities?.separateEffort == true
            let profile = AGYStartupPolicy.accountProfile(url: credentials.url, accountProfile: status.accountProfile)
            let profileChanged = savedProfile != profile
            if profileChanged {
                sessionsGeneration &+= 1
                cache.clear(); sessions = []; selected = nil; chatPath = []; pendingSessionID = nil; pendingRequestID = nil
            }
            accountProfile = status.accountProfile ?? "legacy"
            defaults.set(profile, forKey: "activeAccountProfile")
            configurationScope = profile
            defaultModel = status.defaultModel
            restoreConfiguration()
            if fileBrowserReady, cwd != roots.first {
                let validatedCwd = cwd
                let fallbackRoot = roots.first ?? ""
                workspaceValidationTask = Task { [weak self] in
                    do { let _: AGYFileListing = try await client.json("workspace", query: ["cwd": validatedCwd]) }
                    catch {
                        guard !Task.isCancelled, let self, self.epoch == token else { return }
                        if self.selected == nil && self.cwd == validatedCwd {
                            self.cwd = fallbackRoot
                            self.homeConfig.workspace = fallbackRoot
                            self.error = AGYStartupPolicy.workspaceFallbackError
                        } else if self.homeConfig.workspace == validatedCwd {
                            self.homeConfig.workspace = fallbackRoot
                        }
                    }
                }
            }
            guard epoch == token else { return nil }
            keychainWrites += 1
            storedURL = credentials.url.absoluteString
            connected = true; connection = "已就绪"

            let sessionsResult = await sessionsTask
            guard epoch == token else { return nil }
            switch sessionsResult {
            case .success(let reply):
                sessionsGeneration &+= 1
                sessions = reply.sessions
                cache.write(sessions, key: "sessions")
            case .failure(let sessionsError):
                self.error = sessionsError.localizedDescription
            }

            let resumeID = AGYStartupPolicy.resolvedResumeSessionID(
                profileChanged: profileChanged,
                pendingSessionID: pendingSessionID,
                targetSessionID: targetSessionID,
                selectedSessionID: selected?.id,
                resumeSessionID: { nil }
            )
            if let resumeID, !profileChanged, resumeID == speculativeSessionID {
                let targetResult = await targetSessionTask
                guard epoch == token else { return nil }
                switch targetResult {
                case .success(let snapshot):
                    applyPrefetchedSession(snapshot, id: resumeID, account: token)
                case .failure(let targetError):
                    self.error = targetError.localizedDescription
                case nil:
                    await select(resumeID)
                }
                return resumeID
            }
            if let resumeID {
                await select(resumeID)
                return resumeID
            }
            return nil
        } catch {
            if epoch == token { self.error = error.localizedDescription; connection = "连接失败" }
            return nil
        }
    }
}

private func statusJSON(accountProfile: String = "default", version: Int = 1, roots: [String] = ["/workspace"]) -> Data {
    let rootsArray = roots.map { "\"\($0)\"" }.joined(separator: ",")
    return Data("""
    {
        "name": "AGY",
        "version": \(version),
        "roots": [\(rootsArray)],
        "defaultModel": "gemini-high",
        "accountProfile": "\(accountProfile)",
        "capabilities": {
            "separateEffort": true,
            "nativeApprovals": true,
            "artifacts": true,
            "fileBrowser": true,
            "directoryMentions": true,
            "queue": true,
            "steering": true
        }
    }
    """.utf8)
}

private func modelsJSON(empty: Bool = false) -> Data {
    if empty {
        return Data("""
        { "models": [], "families": [] }
        """.utf8)
    }
    return Data("""
    {
        "models": [{ "id": "gemini-high", "name": "Gemini (high)" }],
        "families": [{
            "id": "gemini",
            "name": "Gemini",
            "variants": [{ "id": "gemini-high", "effort": "high" }],
            "efforts": ["high"],
            "defaultEffort": "high"
        }]
    }
    """.utf8)
}

private func sessionJSON(id: String, name: String = "Active Chat", requestID: String? = nil) -> Data {
    let messages = requestID.map {
        "[{\"id\":\"\($0)\",\"role\":\"user\",\"text\":\"hello\"}]"
    } ?? "[]"
    return Data("""
    {
        "id": "\(id)",
        "name": "\(name)",
        "cwd": "/workspace",
        "model": "gemini-high",
        "mode": "plan",
        "modified": 100.0,
        "running": true,
        "conversationID": "conv-\(id)",
        "error": "",
        "revision": 3,
        "messages": \(messages),
        "baseModel": "gemini",
        "effort": "high",
        "approvalMode": "review"
    }
    """.utf8)
}

private func sessionsListJSON(id: String) -> Data {
    let item = String(decoding: sessionJSON(id: id), as: UTF8.self)
    return Data("{\"sessions\":[\(item)]}".utf8)
}

private func syncWaitSemaphore(_ semaphore: DispatchSemaphore, timeout: TimeInterval) -> Bool {
    semaphore.wait(timeout: .now() + timeout) == .success
}

private func waitSemaphoreAsync(_ semaphore: DispatchSemaphore, timeout: TimeInterval) async -> Bool {
    await Task.detached(priority: .userInitiated) {
        syncWaitSemaphore(semaphore, timeout: timeout)
    }.value
}

@main
struct AGYStoreStartupTests {
    @MainActor
    static func main() async throws {
        let suiteName = "com.ddyec.agy.startup-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("agy-startup-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let credentials = AGYCredentials(
            url: URL(string: "https://agy.example.com")!,
            token: String(repeating: "a", count: 32)
        )
        let sessionUUID = UUID().uuidString.lowercased()

        // 1. Parallel dispatch barrier: /v1/status, /v1/models, and /v1/sessions all arrive before the first response returns.
        do {
            let arrived = LockedPaths()
            let allDispatched = DispatchSemaphore(value: 0)
            let releaseGate = DispatchSemaphore(value: 0)

            StartupMockURLProtocol.reset { req in
                let path = req.url?.path ?? ""
                if arrived.insertAndContainsAll(path, required: ["/v1/status", "/v1/models", "/v1/sessions"]) {
                    allDispatched.signal()
                }
                _ = releaseGate.wait(timeout: .now() + 2.0)
                switch path {
                case "/v1/status": return (200, statusJSON())
                case "/v1/models": return (200, modelsJSON())
                case "/v1/sessions": return (200, sessionsListJSON(id: sessionUUID))
                default: return (404, Data("{\"error\":\"not found\"}".utf8))
                }
            }

            let cache = NativeCache(folder: tempRoot.appendingPathComponent("test1", isDirectory: true))
            let harness = StartupHarness(cache: cache, defaults: defaults, credentials: credentials)
            let connectTask = Task { await harness.connect(credentials) }

            let barrierHit = await waitSemaphoreAsync(allDispatched, timeout: 2.0)
            precondition(barrierHit, "Expected /v1/status, /v1/models, and /v1/sessions to dispatch concurrently before the first response returns")
            for _ in 0..<3 { releaseGate.signal() }
            _ = await connectTask.value

            precondition(harness.connected, "Harness should be connected after parallel startup")
            precondition(harness.keychainWrites == 1, "Credentials must be written once before connected")
            precondition(harness.sessions.count == 1 && harness.sessions[0].id == sessionUUID, "Sessions should be populated from parallel fetch")
            precondition(harness.sessionsGeneration >= 1, "sessionsGeneration must increment")
        }

        // 2. Failing /v1/status or /v1/models leaves connected == false and does not overwrite sessions.
        for failingPath in ["/v1/status", "/v1/models"] {
            StartupMockURLProtocol.reset { req in
                let path = req.url?.path ?? ""
                if path == failingPath {
                    return (500, Data("{\"error\":\"boom\"}".utf8))
                }
                switch path {
                case "/v1/status": return (200, statusJSON())
                case "/v1/models": return (200, modelsJSON())
                case "/v1/sessions": return (200, sessionsListJSON(id: sessionUUID))
                default: return (404, Data("{}".utf8))
                }
            }
            let cache = NativeCache(folder: tempRoot.appendingPathComponent("fail-\(failingPath.replacingOccurrences(of: "/", with: "_"))", isDirectory: true))
            let harness = StartupHarness(cache: cache, defaults: defaults, credentials: credentials)
            let existingSession = try JSONDecoder().decode(AGYSession.self, from: sessionJSON(id: "existing-session", name: "Existing"))
            harness.sessions = [existingSession]

            await harness.connect(credentials)
            precondition(!harness.connected, "Failing \(failingPath) must keep connected == false")
            precondition(harness.keychainWrites == 0, "Failing \(failingPath) must not persist credentials")
            precondition(harness.sessions == [existingSession], "Failing \(failingPath) must not overwrite sessions")
            precondition(harness.error != nil && harness.connection == "连接失败", "Failing \(failingPath) must expose error state")
        }

        // 3. Cold openActivity(_:) overlaps GET /v1/sessions/<id>, issues at most 1 request, reconciles pending, and starts watch(id) after connected.
        do {
            let profile = AGYStartupPolicy.accountProfile(url: credentials.url, accountProfile: "acct-1")
            defaults.set(profile, forKey: "activeAccountProfile")
            let url = AGYActivityPolicy.link(session: sessionUUID, scope: sha256Scope(profile))!
            let pendingReqID = "req-123"

            StartupMockURLProtocol.reset { req in
                switch req.url?.path ?? "" {
                case "/v1/status": return (200, statusJSON(accountProfile: "acct-1"))
                case "/v1/models": return (200, modelsJSON())
                case "/v1/sessions": return (200, sessionsListJSON(id: sessionUUID))
                case "/v1/sessions/\(sessionUUID)": return (200, sessionJSON(id: sessionUUID, requestID: pendingReqID))
                default: return (404, Data("{}".utf8))
                }
            }

            let cache = NativeCache(folder: tempRoot.appendingPathComponent("test3", isDirectory: true))
            let harness = StartupHarness(cache: cache, defaults: defaults, credentials: credentials)
            harness.pendingSessionID = sessionUUID
            harness.pendingRequestID = pendingReqID

            await harness.openActivity(url)

            let targetHits = StartupMockURLProtocol.recordedPaths.filter { $0 == "/v1/sessions/\(sessionUUID)" }.count
            precondition(targetHits == 1, "Cold openActivity must issue at most one GET /v1/sessions/<id> (got \(targetHits))")
            precondition(harness.connected && harness.selected?.id == sessionUUID, "Cold openActivity must select target session")
            precondition(harness.reconciledSessions == [sessionUUID], "Cold openActivity must run reconcilePending")
            precondition(harness.watchedSessions.count == 1, "watch(id) should be called once")
            precondition(harness.watchedSessions[0].connectedAtWatch, "watch(id) must only start after connected == true")
            precondition(harness.watchedSessions[0].profileAtWatch == "acct-1", "watch(id) must only start after activeAccountProfile validation")
            let cachedSession = await cache.readAsync("session-" + sessionUUID, as: AGYSession.self)
            precondition(cachedSession?.id == sessionUUID, "Target session must be persisted in NativeCache")
        }

        // 4. Account profile change clears local cache and discards speculatively fetched session snapshot.
        do {
            let oldProfile = AGYStartupPolicy.accountProfile(url: credentials.url, accountProfile: "acct-old")
            defaults.set(oldProfile, forKey: "activeAccountProfile")
            let url = AGYActivityPolicy.link(session: sessionUUID, scope: sha256Scope(oldProfile))!

            StartupMockURLProtocol.reset { req in
                switch req.url?.path ?? "" {
                case "/v1/status": return (200, statusJSON(accountProfile: "acct-new"))
                case "/v1/models": return (200, modelsJSON())
                case "/v1/sessions": return (200, Data("{\"sessions\":[]}".utf8))
                case "/v1/sessions/\(sessionUUID)": return (200, sessionJSON(id: sessionUUID))
                default: return (404, Data("{}".utf8))
                }
            }

            let cache = NativeCache(folder: tempRoot.appendingPathComponent("test4", isDirectory: true))
            cache.write("stale-draft", key: "draft-new")
            let harness = StartupHarness(cache: cache, defaults: defaults, credentials: credentials)

            await harness.openActivity(url)

            precondition(harness.connected, "New account should still connect")
            precondition(harness.selected == nil, "Speculatively fetched session from old profile must be discarded")
            precondition(harness.watchedSessions.isEmpty, "Must not start watch(id) for discarded stale session")
            let staleDraft = await cache.readAsync("draft-new", as: String.self)
            precondition(staleDraft == nil, "Profile change must clear NativeCache")
        }

        // 5. Invalid saved cwd falls back to roots.first asynchronously without blocking connected = true.
        do {
            let profile = AGYStartupPolicy.accountProfile(url: credentials.url, accountProfile: "acct-cwd")
            defaults.set(profile, forKey: "activeAccountProfile")
            let savedConfig = AGYConfigurationMemory(model: "gemini-high", approvalMode: "review", mode: "plan", workspace: "/workspace/deleted-subdir")
            savedConfig.save(scope: profile, defaults: defaults)

            let workspaceStarted = DispatchSemaphore(value: 0)
            let releaseWorkspace = DispatchSemaphore(value: 0)

            StartupMockURLProtocol.reset { req in
                switch req.url?.path ?? "" {
                case "/v1/status": return (200, statusJSON(accountProfile: "acct-cwd", roots: ["/workspace"]))
                case "/v1/models": return (200, modelsJSON())
                case "/v1/sessions": return (200, Data("{\"sessions\":[]}".utf8))
                case "/v1/workspace":
                    workspaceStarted.signal()
                    _ = releaseWorkspace.wait(timeout: .now() + 2.0)
                    return (404, Data("{\"error\":\"missing\"}".utf8))
                default: return (404, Data("{}".utf8))
                }
            }

            let cache = NativeCache(folder: tempRoot.appendingPathComponent("test5", isDirectory: true))
            let harness = StartupHarness(cache: cache, defaults: defaults, credentials: credentials)

            await harness.connect(credentials)
            precondition(harness.connected, "connected must become true without waiting for /v1/workspace")
            precondition(harness.cwd == "/workspace/deleted-subdir", "cwd starts at saved value before async validation completes")

            let started = await waitSemaphoreAsync(workspaceStarted, timeout: 2.0)
            precondition(started, "Async /v1/workspace validation should be dispatched")
            releaseWorkspace.signal()
            await harness.workspaceValidationTask?.value

            precondition(harness.cwd == "/workspace", "Invalid saved cwd must fall back to roots.first")
            precondition(harness.homeConfig.workspace == "/workspace", "homeConfig.workspace must fall back to roots.first")
            precondition(harness.error == AGYStartupPolicy.workspaceFallbackError, "User-facing fallback error must be set")
        }

        // 6. Stale epoch cancellation: a newer connect(_:) discards stale results from an earlier connect(_:).
        do {
            let firstStarted = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)
            let secondCredentials = AGYCredentials(
                url: URL(string: "https://agy-second.example.com")!,
                token: String(repeating: "b", count: 32)
            )

            StartupMockURLProtocol.reset { req in
                let host = req.url?.host ?? ""
                if host == "agy.example.com" {
                    if req.url?.path == "/v1/status" { firstStarted.signal() }
                    _ = releaseFirst.wait(timeout: .now() + 2.0)
                    switch req.url?.path ?? "" {
                    case "/v1/status": return (200, statusJSON(accountProfile: "stale-first"))
                    case "/v1/models": return (200, modelsJSON())
                    case "/v1/sessions": return (200, sessionsListJSON(id: "stale-session"))
                    default: return (404, Data("{}".utf8))
                    }
                }
                switch req.url?.path ?? "" {
                case "/v1/status": return (200, statusJSON(accountProfile: "fresh-second"))
                case "/v1/models": return (200, modelsJSON())
                case "/v1/sessions": return (200, sessionsListJSON(id: sessionUUID))
                default: return (404, Data("{}".utf8))
                }
            }

            let cache = NativeCache(folder: tempRoot.appendingPathComponent("test6", isDirectory: true))
            let harness = StartupHarness(cache: cache, defaults: defaults, credentials: credentials)
            let firstTask = Task { await harness.connect(credentials) }
            _ = await waitSemaphoreAsync(firstStarted, timeout: 2.0)
            await harness.connect(secondCredentials)
            for _ in 0..<3 { releaseFirst.signal() }
            _ = await firstTask.value

            precondition(harness.connected, "Second connect must succeed")
            precondition(harness.accountProfile == "fresh-second", "Stale first connect must not overwrite newer accountProfile")
            precondition(harness.storedURL == secondCredentials.url.absoluteString, "Stale first connect must not overwrite storedURL")
            precondition(harness.sessions.map(\.id) == [sessionUUID], "Stale first connect must not overwrite newer sessions")
        }

        // 7. High-latency simulated benchmark: sequential vs parallel startup.
        do {
            let profile = AGYStartupPolicy.accountProfile(url: credentials.url, accountProfile: "bench")
            defaults.set(profile, forKey: "activeAccountProfile")
            let simulatedLatencySeconds = 0.08

            StartupMockURLProtocol.reset { req in
                Thread.sleep(forTimeInterval: simulatedLatencySeconds)
                switch req.url?.path ?? "" {
                case "/v1/status": return (200, statusJSON(accountProfile: "bench"))
                case "/v1/models": return (200, modelsJSON())
                case "/v1/sessions": return (200, sessionsListJSON(id: sessionUUID))
                case "/v1/sessions/\(sessionUUID)": return (200, sessionJSON(id: sessionUUID))
                default: return (404, Data("{}".utf8))
                }
            }

            // Sequential baseline (status -> models -> sessions -> sessions/<id>).
            let seqClient = AGYAPI(credentials: credentials, protocolClasses: [StartupMockURLProtocol.self])
            let seqStart = ProcessInfo.processInfo.systemUptime
            let _: AGYStatus = try await seqClient.json("status")
            let _: AGYModels = try await seqClient.json("models")
            let _: AGYSessions = try await seqClient.json("sessions")
            let _: AGYSession = try await seqClient.json("sessions/\(sessionUUID)")
            let seqMs = (ProcessInfo.processInfo.systemUptime - seqStart) * 1000.0
            seqClient.invalidate()

            // Parallel startup with overlapped target session.
            let cache = NativeCache(folder: tempRoot.appendingPathComponent("bench", isDirectory: true))
            let harness = StartupHarness(cache: cache, defaults: defaults, credentials: credentials)
            let url = AGYActivityPolicy.link(session: sessionUUID, scope: sha256Scope(profile))!
            let parStart = ProcessInfo.processInfo.systemUptime
            await harness.openActivity(url)
            let parMs = (ProcessInfo.processInfo.systemUptime - parStart) * 1000.0

            precondition(harness.connected && harness.selected?.id == sessionUUID, "Benchmark startup must succeed")
            precondition(parMs < seqMs * 0.65, "Parallel startup (\(parMs) ms) should be substantially faster than sequential (\(seqMs) ms)")
            print(String(format: "AGYStore parallel startup tests passed (sequential=%.1f ms vs parallel=%.1f ms)", seqMs, parMs))
        }
    }
}
