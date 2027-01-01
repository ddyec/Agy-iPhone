import SwiftUI
import Observation
import PhotosUI
import UIKit
import ImageIO

struct AGYDraftAttachment: Identifiable {
    let id = UUID()
    let imported: ImportedAttachment
    var uploaded: AGYAttachment?
    let thumbnail: UIImage?

    init(imported: ImportedAttachment, uploaded: AGYAttachment? = nil) {
        self.imported = imported
        self.uploaded = uploaded
        if imported.mime.hasPrefix("image/"),
           let source = CGImageSourceCreateWithData(imported.data as CFData, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 120
           ] as CFDictionary) {
            self.thumbnail = UIImage(cgImage: cg)
        } else {
            self.thumbnail = nil
        }
    }
}

@MainActor @Observable final class AGYStore {
    #if DEBUG
    @ObservationIgnored var snapshotMode = false {
        didSet {
            if snapshotMode && storedURL.isEmpty {
                storedURL = "https://agy.yectech.uk"
            }
        }
    }
    @ObservationIgnored var snapshotMockListing: AGYFileListing?
    @ObservationIgnored var snapshotMockDownloads: [URL] = []
    #endif
    var tab = 0
    var chatPath: [String] = []
    var connected = false
    var busy = false
    var sessions: [AGYSession] = []
    private(set) var selectedSessionID: String?
    var selected: AGYSession? {
        didSet {
            let nextID = selected?.id
            if selectedSessionID != nextID {
                selectedSessionID = nextID
            }
            rebuildPresentationCache()
            updateLiveActivity()
        }
    }
    private var presentationCache = NativeConversationPresentationCache()
    var cachedPresentedMessages: [ChatMessage] { presentationCache.presentedMessages }
    var cachedTurns: [NativeConversationTurn] { presentationCache.turns }
    private(set) var homeConfig = AGYConfigurationMemory(model: "", approvalMode: "review", mode: "plan", workspace: "")
    var models: [AGYModel] = []
    var families: [AGYModelFamily] = []
    var approvalMode = "review"
    var queueReady = false
    var steeringReady = false
    var fileBrowserReady = false
    var gatewayReady = false
    var approvalBusy = false
    var accountProfile = ""
    var roots: [String] = []
    var cwd = ""
    var model = ""
    var mode = "plan"
    let composer = AGYComposerState()
    var draft: String {
        get { composer.text }
        set { composer.setText(newValue) }
    }
    var error: String?
    var connection = "尚未连接"
    private(set) var storedURL = ""
    var pending: PendingSend?
    var attachments: [AGYDraftAttachment] = []
    var references: [AGYFileEntry] = []
    var importing = false
    var uploadProgress = ""
    var limits: AGYLimits?
    var limitsLoading = false
    var limitsError: String?
    var modelsLoading = false
    @ObservationIgnored private(set) var attachmentContext = UUID()
    private(set) var api: AGYAPI?
    let cache: NativeCache
    let liveActivity = AGYLiveActivity()
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored private var streamFlushTask: Task<Void, Never>?
    @ObservationIgnored private var initialHydrationTask: Task<Void, Never>?
    @ObservationIgnored private var cacheHydrationTask: Task<Void, Never>?
    @ObservationIgnored private var workspaceValidationTask: Task<Void, Never>?
    @ObservationIgnored private let protocolClasses: [AnyClass]?
    @ObservationIgnored private var pendingStreamSnapshot: AGYSession?
    @ObservationIgnored private var lastStreamApplyTime: ContinuousClock.Instant?
    @ObservationIgnored private var lastStreamEventAt: ContinuousClock.Instant?
    @ObservationIgnored private var backgroundDeadline: Task<Void, Never>?
    @ObservationIgnored private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var selectionEpoch = UUID()
    @ObservationIgnored private var draftEpoch = UUID()
    @ObservationIgnored private var sessionsGeneration = 0
    @ObservationIgnored private var networkSnapshotEpoch: UUID?
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var configurationScope = ""
    @ObservationIgnored private var defaultModel = ""
    struct PendingSend: Codable {
        let sessionID: String
        let requestID: String
        let text: String
        var attachments: [String]?
        var references: [String]?
        var delivery: String?
    }
    var canSendReady: Bool { connected && gatewayReady && (references.isEmpty || fileBrowserReady) && !busy && !importing && pending == nil && (selected?.running != true || queueReady) }
    var canSend: Bool { canSendReady && (composer.hasContent || !attachments.isEmpty || !references.isEmpty) }
    var currentFamily: AGYModelFamily? { families.first { $0.variants.contains { $0.id == model } } }
    var baseModel: String { currentFamily?.id ?? selected?.baseModel ?? model }
    var effort: String { currentFamily?.variants.first { $0.id == model }?.effort ?? selected?.effort ?? "" }
    func modelSummary(for modelID: String) -> String {
        let family = families.first { $0.variants.contains { $0.id == modelID } }
        let modelName = family?.name ?? "默认模型"
        let effortValue = family?.variants.first { $0.id == modelID }?.effort ?? ""
        let effortLabel = AGYThinking.title(effortValue)
        if effortLabel.isEmpty || effortLabel == "由模型决定" {
            return modelName
        }
        return "\(modelName) · \(effortLabel)"
    }
    var presentedMessages: [ChatMessage] { cachedPresentedMessages }


    private func rebuildPresentationCache() {
        presentationCache.update(session: selected)
    }
    var draftKey: String { "draft-" + (selected?.id ?? "new") }
    init(cache: NativeCache? = nil, protocolClasses: [AnyClass]? = nil) {
        self.cache = cache ?? NativeCache()
        self.protocolClasses = protocolClasses
        if !UserDefaults.standard.bool(forKey: "nativeTimelineV2") {
            UserDefaults.standard.set(NativeOutputMode.steps.rawValue, forKey: "nativeOutputMode")
            UserDefaults.standard.set(true, forKey: "nativeTimelineV2")
        }
        storedURL = AGYConnectionURLCache.load(read: SecureStore.read)
        if let data = SecureStore.read("pending-send") { pending = try? JSONDecoder().decode(PendingSend.self, from: data) }
        hydrateInitialCache()
    }
    private func hydrateInitialCache() {
        initialHydrationTask?.cancel()
        let account = epoch
        let selection = selectionEpoch
        let draftToken = draftEpoch
        let sessionsGen = sessionsGeneration
        initialHydrationTask = Task { [weak self] in
            guard let self else { return }
            async let savedDraft = self.cache.readAsync("draft-new", as: String.self)
            async let savedRefs = self.cache.readAsync("references-draft-new", as: [AGYFileEntry].self)
            async let savedSessions = self.cache.readAsync("sessions", as: [AGYSession].self)
            let (loadedDraft, loadedRefs, loadedSessions) = await (savedDraft, savedRefs, savedSessions)
            guard !Task.isCancelled, self.epoch == account else { return }
            if self.sessionsGeneration == sessionsGen, self.sessions.isEmpty, let loadedSessions, !loadedSessions.isEmpty {
                self.sessions = loadedSessions
            }
            guard self.selectionEpoch == selection, self.selected == nil, self.draftEpoch == draftToken else { return }
            if !self.composer.hasContent && self.draft.isEmpty, let loadedDraft, !loadedDraft.isEmpty {
                self.draft = loadedDraft
            }
            if self.references.isEmpty, let loadedRefs, !loadedRefs.isEmpty {
                self.references = loadedRefs
            }
        }
    }
    private func hydrateDraftAndReferences(key: String, selection: UUID, account: UUID) {
        cacheHydrationTask?.cancel()
        let draftToken = draftEpoch
        cacheHydrationTask = Task { [weak self] in
            guard let self else { return }
            async let savedDraft = self.cache.readAsync(key, as: String.self)
            async let savedRefs = self.cache.readAsync("references-" + key, as: [AGYFileEntry].self)
            let (loadedDraft, loadedRefs) = await (savedDraft, savedRefs)
            guard !Task.isCancelled, self.epoch == account, self.selectionEpoch == selection, self.draftEpoch == draftToken else { return }
            if !self.composer.hasContent && self.draft.isEmpty, let loadedDraft, !loadedDraft.isEmpty {
                self.draft = loadedDraft
            }
            if self.references.isEmpty, let loadedRefs, !loadedRefs.isEmpty {
                self.references = loadedRefs
            }
        }
    }
    var liveScope: String { AGYLiveActivity.scope(configurationScope) }
    #if DEBUG
    func setHomeConfigForSnapshot(_ config: AGYConfigurationMemory) {
        homeConfig = config
    }
    #endif
    func updateLiveActivity() {
        guard connected, let selected else { liveActivity.pause(); return }
        liveActivity.update(selected, scope: liveScope, foreground: foreground, backgroundSync: backgroundID != .invalid)
    }
    func openActivity(_ url: URL) async {
        var handledSessionID: String?
        if !connected {
            let savedProfile = UserDefaults.standard.string(forKey: "activeAccountProfile") ?? ""
            let candidateID = AGYStartupPolicy.candidateActivitySessionID(
                url: url,
                savedScope: AGYLiveActivity.scope(savedProfile)
            )
            handledSessionID = await restore(targetSessionID: candidateID)
        }
        guard connected, let id = AGYActivityPolicy.session(from: url, scope: liveScope) else { return }
        guard pending == nil || pending?.sessionID == id else { error = "请先核对待确认消息，再打开其他会话。"; return }
        tab = 0
        if handledSessionID == id {
            if chatPath != [id] { chatPath = [id] }
            return
        }
        await select(id)
    }
    @discardableResult
    func restore(targetSessionID: String? = nil) async -> String? {
        #if DEBUG
        if snapshotMode { return nil }
        #endif
        guard let data = SecureStore.read("connection"), let c = try? JSONDecoder().decode(AGYCredentials.self, from: data) else { return nil }
        return await connect(c, targetSessionID: targetSessionID)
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
    private func applyPrefetchedSession(_ snapshot: AGYSession, id: String, account: UUID, enterConversation: Bool = true) {
        guard epoch == account else { return }
        let switching = selected?.id != id
        if switching {
            if !draft.isEmpty || !references.isEmpty { saveDraft() }
            attachmentContext = UUID(); attachments = []; references = []; importing = false
            draft = ""
        }
        if enterConversation && chatPath != [id] { chatPath = [id] }
        selectionEpoch = UUID(); let token = selectionEpoch
        cacheHydrationTask?.cancel()
        cancelStreaming(); heartbeatTask?.cancel()
        networkSnapshotEpoch = token
        selected = snapshot; cwd = snapshot.cwd; model = snapshot.model; mode = snapshot.mode
        approvalMode = snapshot.approvalMode ?? "legacy"
        cache.write(snapshot, key: "session-" + id)
        reconcilePending(snapshot)
        if switching {
            hydrateDraftAndReferences(key: "draft-" + id, selection: token, account: account)
        }
        watch(id)
    }
    @discardableResult
    func connect(_ credentials: AGYCredentials, targetSessionID: String? = nil) async -> String? {
        epoch = UUID(); let token = epoch
        initialHydrationTask?.cancel(); cacheHydrationTask?.cancel(); workspaceValidationTask?.cancel(); workspaceValidationTask = nil; networkSnapshotEpoch = nil
        heartbeatTask?.cancel(); endBackgroundTime()
        cancelStreaming(); api?.invalidate()
        let client = AGYAPI(credentials: credentials, protocolClasses: protocolClasses)
        api = client; busy = true; connection = "正在连接"; error = nil; connected = false
        defer { if epoch == token { busy = false } }
        let savedProfile = UserDefaults.standard.string(forKey: "activeAccountProfile")
        let speculativeSessionID = AGYStartupPolicy.speculativeSessionID(
            url: credentials.url,
            savedProfile: savedProfile,
            pendingSessionID: pending?.sessionID,
            targetSessionID: targetSessionID,
            selectedSessionID: selected?.id,
            resumeSessionID: {
                guard let savedProfile, !savedProfile.isEmpty else { return nil }
                return liveActivity.resumeSession(scope: AGYLiveActivity.scope(savedProfile))
            }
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
                liveActivity.clear()
                sessionsGeneration &+= 1
                draftEpoch = UUID()
                cache.clear(); sessions = []; selected = nil; chatPath = []; draft = ""; attachments = []; references = []; pending = nil; limits = nil
                SecureStore.delete("pending-send"); attachmentContext = UUID()
                UserDefaults.standard.removeObject(forKey: "draft")
            } else {
                hydrateInitialCache()
            }
            accountProfile = status.accountProfile ?? "legacy"
            UserDefaults.standard.set(profile, forKey: "activeAccountProfile")
            configurationScope = profile
            defaultModel = status.defaultModel
            restoreConfiguration()
            if fileBrowserReady, cwd != roots.first {
                let validatedCwd = cwd
                let fallbackRoot = roots.first ?? ""
                workspaceValidationTask = Task { [weak self] in
                    do { let _: AGYFileListing = try await client.json("workspace", query: ["cwd": validatedCwd]) }
                    catch {
                        guard !Task.isCancelled, !error.isBenignCancellation, let self, self.epoch == token else { return }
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
            guard SecureStore.write(try JSONEncoder().encode(credentials), account: "connection") else { throw AGYError.message("无法将连接信息保存到钥匙串") }
            storedURL = credentials.url.absoluteString
            connected = true; connection = "已就绪"
            if !gatewayReady { error = "请先部署本包新版后端并完成独立账号登录，才能使用模型/思考强度与原生审批。历史仍可查看。" }
            let sessionsResult = await sessionsTask
            guard epoch == token else { return nil }
            switch sessionsResult {
            case .success(let reply):
                sessionsGeneration &+= 1
                sessions = reply.sessions
                cache.write(sessions, key: "sessions")
            case .failure(let sessionsError):
                if !sessionsError.isBenignCancellation {
                    self.error = sessionsError.localizedDescription
                }
            }

            let resumeID = AGYStartupPolicy.resolvedResumeSessionID(
                profileChanged: profileChanged,
                pendingSessionID: pending?.sessionID,
                targetSessionID: targetSessionID,
                selectedSessionID: selected?.id,
                resumeSessionID: { liveActivity.resumeSession(scope: liveScope) }
            )
            if let resumeID, !profileChanged, resumeID == speculativeSessionID {
                let targetResult = await targetSessionTask
                guard epoch == token else { return nil }
                switch targetResult {
                case .success(let snapshot):
                    applyPrefetchedSession(snapshot, id: resumeID, account: token)
                case .failure(let targetError):
                    if !targetError.isBenignCancellation {
                        self.error = targetError.localizedDescription
                    }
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
            if epoch == token && !error.isBenignCancellation {
                self.error = error.localizedDescription
                connection = "连接失败"
            }
            return nil
        }
    }
    func reload() async {
        guard let api else { return }
        let token = epoch
        do {
            let reply: AGYSessions = try await api.json("sessions")
            guard epoch == token else { return }
            sessionsGeneration &+= 1
            sessions = reply.sessions
            cache.write(sessions, key: "sessions")
            if gatewayReady && pending == nil {
                self.error = nil
            }
        } catch {
            if epoch == token && !error.isBenignCancellation {
                self.error = error.localizedDescription
            }
        }
    }
    func select(_ id: String, enterConversation: Bool = true) async {
        let switching = selected?.id != id
        if switching {
            saveDraft()
            attachmentContext = UUID(); attachments = []; references = []; importing = false
        }
        if enterConversation && chatPath != [id] { chatPath = [id] }
        selectionEpoch = UUID(); let token = selectionEpoch, account = epoch
        cacheHydrationTask?.cancel()
        cancelStreaming(); heartbeatTask?.cancel()
        guard let api else { return }
        busy = true; error = nil
        if switching {
            selected = nil
            draft = ""
            references = []
            let targetDraftKey = "draft-" + id
            let draftToken = draftEpoch
            cacheHydrationTask = Task { [weak self] in
                guard let self else { return }
                async let cachedSession = self.cache.readAsync("session-" + id, as: AGYSession.self)
                async let cachedDraft = self.cache.readAsync(targetDraftKey, as: String.self)
                async let cachedRefs = self.cache.readAsync("references-" + targetDraftKey, as: [AGYFileEntry].self)
                let (loadedSession, loadedDraft, loadedRefs) = await (cachedSession, cachedDraft, cachedRefs)
                guard !Task.isCancelled, self.selectionEpoch == token, self.epoch == account else { return }
                if self.networkSnapshotEpoch != token, let cached = loadedSession {
                    self.selected = cached; self.cwd = cached.cwd; self.model = cached.model; self.mode = cached.mode
                    self.approvalMode = cached.approvalMode ?? "legacy"
                    self.connection = "显示本机缓存"
                }
                if self.draftEpoch == draftToken {
                    if !self.composer.hasContent && self.draft.isEmpty, let loadedDraft, !loadedDraft.isEmpty {
                        self.draft = loadedDraft
                    }
                    if self.references.isEmpty, let loadedRefs, !loadedRefs.isEmpty {
                        self.references = loadedRefs
                    }
                }
            }
        }
        defer { if selectionEpoch == token { busy = false } }
        do {
            let fetched: AGYSession? = switching
                ? try await api.json("sessions/\(id)")
                : try await api.sessionSnapshot(id, sinceRevision: selected?.revision)
            guard token == selectionEpoch, epoch == account else { return }
            if let s = fetched {
                networkSnapshotEpoch = token
                selected = s; cwd = s.cwd; model = s.model; mode = s.mode
                approvalMode = s.approvalMode ?? "legacy"
                cache.write(s, key: "session-" + id)
                reconcilePending(s)
            }
            watch(id)
        } catch {
            if token == selectionEpoch && !error.isBenignCancellation {
                self.error = error.localizedDescription
            }
        }
    }
    func handlePoppedToHome() {
        composer.dismissKeyboard()
        guard selected != nil || busy || error != nil else { return }
        if selected != nil { saveDraft() }
        selectionEpoch = UUID()
        cacheHydrationTask?.cancel()
        cancelStreaming()
        heartbeatTask?.cancel()
        endBackgroundTime()
        selected = nil
        busy = false
        error = nil
        uploadProgress = ""
        connection = "已就绪"
        restoreConfiguration()
        draft = ""
        attachmentContext = UUID()
        attachments = []
        references = []
        importing = false
        hydrateDraftAndReferences(key: draftKey, selection: selectionEpoch, account: epoch)
        Task { await reload() }
    }
    func newConversation() {
        guard pending == nil else { error = "请先核对上一条发送结果。"; return }
        composer.dismissKeyboard()
        saveDraft(); selectionEpoch = UUID(); cacheHydrationTask?.cancel(); cancelStreaming(); heartbeatTask?.cancel(); endBackgroundTime(); selected = nil; busy = false; error = nil; uploadProgress = ""; connection = "已就绪"
        restoreConfiguration()
        draft = ""
        attachmentContext = UUID(); attachments = []; references = []; importing = false
        hydrateDraftAndReferences(key: draftKey, selection: selectionEpoch, account: epoch)
        if !chatPath.isEmpty { chatPath = [] }
    }
    private func restoreConfiguration() {
        let saved = AGYConfigurationMemory.load(scope: configurationScope)
            ?? AGYConfigurationMemory(model: defaultModel, approvalMode: "review", mode: "plan", workspace: roots.first ?? "")
        let valid = saved.validated(models: models.map(\.id), defaultModel: defaultModel, roots: roots)
        model = valid.model; approvalMode = valid.approvalMode; mode = valid.mode; cwd = valid.workspace
        homeConfig = valid
    }
    private func rememberConfiguration() {
        let memory = AGYConfigurationMemory(model: model, approvalMode: approvalMode, mode: mode, workspace: cwd)
        memory.save(scope: configurationScope)
        homeConfig = memory
    }
    func chooseWorkspace(_ path: String) {
        guard selected == nil, !busy else { return }
        workspaceValidationTask?.cancel(); workspaceValidationTask = nil
        cwd = path; references = []; saveDraft(); rememberConfiguration()
    }
    private func reconcilePending(_ s: AGYSession) {
        if let p = pending, p.sessionID == s.id, (s.messages?.contains(where: { $0.id == p.requestID }) == true || s.inbox?.contains(where: { $0.id == p.requestID }) == true) {
            if draft == p.text { draft = ""; saveDraft() }
            references.removeAll { p.references?.contains($0.path) == true }; saveDraft()
            pending = nil; SecureStore.delete("pending-send")
            attachments.removeAll { item in p.attachments?.contains(item.uploaded?.id ?? "") == true }
        }
    }
    func reference(_ entry: AGYFileEntry) {
        guard pending == nil, !busy else { return }
        guard !references.contains(where: { $0.path == entry.path }) else {
            if draft.hasSuffix("@") { draft.removeLast(); saveDraft() }; tab = 0; return
        }
        guard references.count < 8 else { error = "最多引用 8 个工作文件"; return }
        if draft.hasSuffix("@") { draft.removeLast() }
        references.append(entry); saveDraft(); tab = 0
    }
    func prepareFileSession() async throws -> String {
        guard let api, gatewayReady, !busy, pending == nil else { throw AGYError.message("请先连接新版网关，并等待当前操作完成") }
        if let id = selected?.id { return id }
        busy = true
        let account = epoch, selection = selectionEpoch
        defer { if account == epoch { busy = false } }
        let session: AGYSession = try await api.json("sessions", method: "POST", body: .object(["cwd": .string(cwd), "baseModel": .string(baseModel), "effort": .string(effort), "mode": .string(mode), "approvalMode": .string(approvalMode)]))
        guard account == epoch, selection == selectionEpoch else { throw CancellationError() }
        selected = session; saveDraft()
        cache.remove("draft-new"); cache.remove("references-draft-new")
        await reload()
        return session.id
    }
    func send(delivery: String? = nil) async {
        composer.flushActiveInput()
        guard canSend, let api else { return }
        let effectiveApproval = selected?.approvalMode ?? approvalMode
        if selected?.running == true && steeringReady && effectiveApproval != "legacy",
           draft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("/btw") {
            await btw()
            return
        }
        let selectedDelivery = delivery ?? (selected?.running == true ? "queue" : "normal")
        guard selectedDelivery != "steer" || (steeringReady && effectiveApproval != "legacy") else { error = "请先更新支持引导的网关"; return }
        guard selectedDelivery == "normal" || queueReady else { error = "请先更新支持排队的网关"; return }
        let textToSend = draft
        let sentReferences = references
        draft = ""
        references = []
        saveDraft()
        composer.dismissKeyboard()
        busy = true; error = nil
        let account = epoch, selection = selectionEpoch
        defer { if epoch == account, selection == selectionEpoch { busy = false } }
        do {
            if selected == nil {
                let s: AGYSession = try await api.json("sessions", method: "POST", body: .object(["cwd": .string(cwd), "baseModel": .string(baseModel), "effort": .string(effort), "mode": .string(mode), "approvalMode": .string(approvalMode)]))
                guard epoch == account, selection == selectionEpoch else { return }
                selected = s
                cache.remove("draft-new"); cache.remove("references-draft-new")
            }
            guard let id = selected?.id else { return }
            if chatPath != [id] { chatPath = [id] }
            for i in attachments.indices {
                if attachments[i].uploaded == nil {
                    uploadProgress = "正在上传 \(i + 1)/\(attachments.count)：\(attachments[i].imported.name)"
                    let uploaded = try await api.upload(attachments[i].imported, sessionID: id)
                    guard epoch == account, selection == selectionEpoch, selected?.id == id else { return }
                    attachments[i].uploaded = uploaded
                }
            }
            uploadProgress = ""
            let p = PendingSend(sessionID: id, requestID: UUID().uuidString.lowercased(), text: textToSend, attachments: attachments.compactMap { $0.uploaded?.id }, references: sentReferences.map(\.path), delivery: selectedDelivery)
            guard SecureStore.write(try JSONEncoder().encode(p), account: "pending-send") else { throw AGYError.message("无法保存发送编号，消息尚未发送。") }
            pending = p
            try await submit(p, api: api, account: account)
        } catch {
            if epoch == account {
                uploadProgress = ""
                if pending == nil && selection == selectionEpoch {
                    if draft.isEmpty { draft = textToSend }
                    if references.isEmpty { references = sentReferences }
                    saveDraft()
                }
                self.error = pending == nil ? error.localizedDescription : "发送结果待确认。请核对会话，或使用相同编号重试。\n" + error.localizedDescription
            }
        }
    }
    private func submit(_ p: PendingSend, api: AGYAPI, account: UUID) async throws {
        let s: AGYSession = try await api.json("sessions/\(p.sessionID)/messages", method: "POST", body: .object(["text": .string(p.text), "requestID": .string(p.requestID), "attachments": .array((p.attachments ?? []).map { .string($0) }), "references": .array((p.references ?? []).map { .string($0) }), "delivery": .string(p.delivery ?? "normal")]))
        guard epoch == account else { return }
        reconcilePending(s)
        if selected?.id == s.id { selected = s; watch(s.id) }
        await reload()
    }
    func retryPending() async {
        guard let p = pending, let api, !busy else { return }
        busy = true; let account = epoch
        defer { if epoch == account { busy = false } }
        do { try await submit(p, api: api, account: account); error = nil }
        catch { if epoch == account && !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func btw(customQuestion: String? = nil) async {
        composer.flushActiveInput()
        guard let api, let runningSession = selected, runningSession.running, pending == nil, !busy else { return }
        let effectiveApproval = runningSession.approvalMode ?? approvalMode
        guard steeringReady && effectiveApproval != "legacy" else {
            error = "当前网关或审批策略暂不支持无损 BTW 顺便询问（请确认网关支持 steering 且非旧版策略）。"
            return
        }
        let originalDraft = draft
        let originalRefs = references
        var raw = (customQuestion ?? originalDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        var clearedDraft = false
        var sentRefs: [AGYFileEntry] = []
        if customQuestion == nil && (!originalDraft.isEmpty || !originalRefs.isEmpty) {
            sentRefs = originalRefs
            draft = ""
            references = []
            saveDraft()
            clearedDraft = true
        }
        if raw.lowercased().hasPrefix("/btw") {
            raw = String(raw.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let prompt = raw.isEmpty
            ? "[BTW · 顺便询问进度（不要中断当前任务）] 请用 1-2 句话简短汇报当前做到哪一步了、接下来准备做什么，然后继续执行原任务。"
            : "[BTW · 顺便询问（不要中断当前任务）] \(raw)\n\n请先用 1-2 句话简短回答上述顺便提问，然后继续完成当前正在进行的任务。"

        composer.dismissKeyboard()
        busy = true; error = nil
        let account = epoch, sid = runningSession.id
        defer { if epoch == account { busy = false } }
        do {
            connection = "已发送 BTW 顺便询问…"
            let updated: AGYSession = try await api.json(
                "sessions/\(sid)/messages",
                method: "POST",
                body: .object([
                    "text": .string(prompt),
                    "requestID": .string(UUID().uuidString.lowercased()),
                    "attachments": .array([]),
                    "references": .array(sentRefs.map { .string($0.path) }),
                    "delivery": .string("steer")
                ])
            )
            guard epoch == account else { return }
            if selected?.id == updated.id { selected = updated; watch(updated.id) }
            await reload()
        } catch {
            if epoch == account {
                if clearedDraft && pending == nil && selected?.id == sid {
                    if draft.isEmpty { draft = originalDraft }
                    if references.isEmpty { references = originalRefs }
                    saveDraft()
                }
                if !error.isBenignCancellation {
                    self.error = error.localizedDescription
                }
            }
        }
    }
    func recallInbox(_ item: AGYInboxItem) async {
        guard let api, selected?.id == item.sessionID, !busy else { return }
        busy = true
        let account = epoch, sid = item.sessionID
        defer { if epoch == account { busy = false } }
        do {
            let updated: AGYSession = try await api.json("sessions/\(sid)/inbox/\(item.id)", method: "DELETE")
            guard epoch == account, selected?.id == sid else { return }
            selected = updated
            let restored = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !restored.isEmpty {
                let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                draft = current.isEmpty ? restored : restored + "\n" + draft
                saveDraft()
            }
            watch(sid)
        } catch { if epoch == account && !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func changeInbox(_ item: AGYInboxItem, resume: Bool) async {
        guard let api, selected?.id == item.sessionID, !busy else { return }
        busy = true
        let account = epoch, sid = item.sessionID
        defer { if epoch == account { busy = false } }
        do {
            let updated: AGYSession = try await api.json("sessions/\(sid)/inbox/\(item.id)", method: resume ? "PATCH" : "DELETE", body: resume ? .object(["action": .string("resume")]) : nil)
            guard epoch == account, selected?.id == sid else { return }
            selected = updated; watch(sid)
        } catch { if epoch == account && !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func stop() async {
        guard let id = selected?.id, let api else { return }
        do { let _: AGYSession = try await api.json("sessions/\(id)/stop", method: "POST", body: .object([:])); await select(id) }
        catch { if !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func add(_ imported: ImportedAttachment, context: UUID) throws {
        guard context == attachmentContext else { return }
        guard attachments.count < 8, attachments.reduce(0, { $0 + $1.imported.data.count }) + imported.data.count <= 50 * 1024 * 1024 else { throw AttachmentImportError.limit }
        guard imported.data.count <= NativeAttachmentReader.maxFileBytes else { throw AttachmentImportError.tooLarge }
        attachments.append(AGYDraftAttachment(imported: imported))
    }
    func importFiles(_ urls: [URL], context: UUID) async {
        guard context == attachmentContext else { return }
        importing = true
        defer { if context == attachmentContext { importing = false } }
        for url in urls {
            do { let item = try await Task.detached { try NativeAttachmentReader.read(url) }.value; try add(item, context: context) }
            catch { if context == attachmentContext { self.error = error.localizedDescription } }
        }
    }
    func importPhotos(_ photos: [PHPickerResult], context: UUID) async {
        guard context == attachmentContext else { return }
        importing = true
        defer { if context == attachmentContext { importing = false } }
        for photo in photos {
            do { let item = try await NativePhotoImport.load(photo); try add(item, context: context) }
            catch { if context == attachmentContext { self.error = error.localizedDescription } }
        }
    }
    func refreshModels() async {
        #if DEBUG
        if snapshotMode { return }
        #endif
        guard let api, !modelsLoading else { return }
        modelsLoading = true; let account = epoch
        defer { if account == epoch { modelsLoading = false } }
        do { let result: AGYModels = try await api.json("models", query: ["refresh": "1"]); if account == epoch { models = result.models; families = result.families ?? [] } }
        catch { if account == epoch && !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func setModel(_ value: String) async {
        guard let family = families.first(where: { $0.id == value }) else { return }
        let level = family.efforts.contains(effort) ? effort : family.defaultEffort
        await configure(base: family.id, thinking: level)
    }
    func setThinking(_ value: String) async { await configure(thinking: value) }
    func configure(base: String? = nil, thinking: String? = nil, agentMode: String? = nil, permission: String? = nil) async {
        guard gatewayReady, !busy, selected?.running != true, pending == nil, let api else { return }
        let base = base ?? baseModel, level = thinking ?? effort
        guard let family = families.first(where: { $0.id == base }), let variant = family.variants.first(where: { $0.effort == level }) else { error = "此模型不支持所选思考强度"; return }
        let agent = agentMode ?? mode, approval = permission ?? approvalMode
        if selected == nil { model = variant.id; mode = agent; approvalMode = approval; rememberConfiguration(); return }
        guard let id = selected?.id else { return }
        let account = epoch
        busy = true
        defer { if account == epoch { busy = false } }
        do {
            let updated: AGYSession = try await api.json("sessions/\(id)", method: "PATCH", body: .object(["baseModel": .string(base), "effort": .string(level), "mode": .string(agent), "approvalMode": .string(approval)]))
            guard account == epoch, selected?.id == id else { return }
            selected = updated; model = updated.model; mode = updated.mode; approvalMode = updated.approvalMode ?? "legacy"; rememberConfiguration(); await reload()
        } catch { if account == epoch && !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func answer(_ request: AGYApproval, allow: Bool) async {
        guard let api, selected?.id == request.sessionID, !approvalBusy else { return }
        approvalBusy = true; defer { approvalBusy = false }
        do {
            let updated: AGYSession = try await api.json("sessions/\(request.sessionID)/approvals/\(request.id)", method: "POST", body: .object(["decision": .string(allow ? "allow" : "deny")]))
            if selected?.id == updated.id, updated.revision >= (selected?.revision ?? 0) { selected = updated }
        } catch { if !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func refreshLimits() async {
        #if DEBUG
        if snapshotMode { return }
        #endif
        guard let api, !limitsLoading else { return }
        limitsLoading = true; limitsError = nil; let account = epoch
        defer { if account == epoch { limitsLoading = false } }
        do { let result: AGYLimits = try await api.json("limits", query: ["refresh": "1"]); if account == epoch { limits = result } }
        catch { if account == epoch && !error.isBenignCancellation { limitsError = error.localizedDescription } }
    }
    func rename(_ s: AGYSession, name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let api else { return }
        do { let _: AGYSession = try await api.json("sessions/\(s.id)", method: "PATCH", body: .object(["name": .string(trimmed)])); await reload(); if selected?.id == s.id { await select(s.id, enterConversation: !chatPath.isEmpty) } }
        catch { if !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    func delete(_ s: AGYSession) async {
        guard let api else { return }
        do { let _: WireValue = try await api.json("sessions/\(s.id)", method: "DELETE"); if selected?.id == s.id { newConversation() }; await reload() }
        catch { if !error.isBenignCancellation { self.error = error.localizedDescription } }
    }
    private func cancelStreaming() {
        streamTask?.cancel()
        streamTask = nil
        streamFlushTask?.cancel()
        streamFlushTask = nil
        pendingStreamSnapshot = nil
        lastStreamApplyTime = nil
        lastStreamEventAt = nil
    }

    private func applyStreamSnapshot(_ snapshot: AGYSession, id: String, token: UUID, account: UUID) {
        guard selected?.id == id, epoch == account, selectionEpoch == token else { return }
        if let current = selected, snapshot.revision <= current.revision { return }
        selected = snapshot
        reconcilePending(snapshot)
        if snapshot.running {
            cache.writeThrottled(snapshot, key: "session-" + id, delay: 2.0)
        } else {
            cache.write(snapshot, key: "session-" + id)
        }
        let nextConnection = AGYStreamSnapshotPolicy.connectionStatus(for: snapshot)
        if connection != nextConnection {
            connection = nextConnection
        }
        lastStreamApplyTime = .now
    }

    func watch(_ id: String) {
        cancelStreaming()
        guard let api, foreground || backgroundID != .invalid else { return }
        startHeartbeat(id)
        let token = selectionEpoch, account = epoch
        streamTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self, self.selected?.id == id, self.epoch == account, self.selectionEpoch == token else { return }
                do {
                    self.connection = "正在同步"
                    let sinceRev = self.selected?.revision
                    try await api.events(id, sinceRevision: sinceRev) { [weak self] snapshot in
                        guard let self, self.selected?.id == id, self.epoch == account, self.selectionEpoch == token else { return }
                        self.lastStreamEventAt = .now
                        if let current = self.selected, snapshot.revision <= current.revision { return }
                        let urgent = !snapshot.running || (snapshot.approvals?.isEmpty == false) || self.lastStreamApplyTime == nil
                        let elapsed = self.lastStreamApplyTime.map { $0.duration(to: .now) } ?? .seconds(1)
                        if urgent || elapsed >= .milliseconds(150) {
                            self.streamFlushTask?.cancel()
                            self.pendingStreamSnapshot = nil
                            self.applyStreamSnapshot(snapshot, id: id, token: token, account: account)
                        } else {
                            self.pendingStreamSnapshot = snapshot
                            if self.streamFlushTask == nil || self.streamFlushTask?.isCancelled == true {
                                self.streamFlushTask = Task { [weak self] in
                                    try? await Task.sleep(for: .milliseconds(150))
                                    guard !Task.isCancelled, let self, let pending = self.pendingStreamSnapshot else { return }
                                    self.pendingStreamSnapshot = nil
                                    self.streamFlushTask = nil
                                    self.applyStreamSnapshot(pending, id: id, token: token, account: account)
                                }
                            }
                        }
                    }
                    if let pending = self.pendingStreamSnapshot {
                        self.streamFlushTask?.cancel()
                        self.streamFlushTask = nil
                        self.pendingStreamSnapshot = nil
                        self.applyStreamSnapshot(pending, id: id, token: token, account: account)
                    }
                    failures = 0
                    if self.selected?.running != true { await self.reload(); return }
                } catch {
                    if Task.isCancelled || error.isBenignCancellation { return }
                    failures += 1; self.connection = "连接中断 · 正在重连"
                    if failures >= 3 { self.error = error.localizedDescription }
                }
                do { try await Task.sleep(for: .seconds(min(10, 1 + failures * 2))) } catch { return }
            }
        }
    }
    private func startHeartbeat(_ id: String) {
        heartbeatTask?.cancel()
        guard selected?.running == true, let api else { return }
        let account = epoch, selection = selectionEpoch
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.epoch == account, self.selectionEpoch == selection, self.selected?.id == id,
                      AGYActivityRefreshPolicy.shouldSynchronize(foreground: self.foreground, hasBackgroundTime: self.backgroundID != .invalid, running: self.selected?.running == true) else { return }
                do {
                    // When foreground SSE is actively delivering events, skip redundant HTTP polling.
                    let sseFresh = self.foreground && (self.lastStreamEventAt.map { $0.duration(to: .now) < .seconds(12) } ?? false)
                    if !sseFresh, let snapshot = try await api.sessionSnapshot(id, sinceRevision: self.selected?.revision) {
                        guard !Task.isCancelled, self.epoch == account, self.selectionEpoch == selection, self.selected?.id == id else { return }
                        if snapshot.revision > (self.selected?.revision ?? -1) {
                            self.selected = snapshot; self.reconcilePending(snapshot)
                            if snapshot.running {
                                self.cache.writeThrottled(snapshot, key: "session-" + id, delay: 2.0)
                            } else {
                                self.cache.write(snapshot, key: "session-" + id)
                            }
                        }
                        if !snapshot.running {
                            if !self.foreground {
                                try? await Task.sleep(for: .seconds(1))
                                self.endBackgroundTime()
                            }
                            return
                        }
                    }
                } catch {
                    if Task.isCancelled { return }
                    // Do not mark unverified cached state as freshly updated.
                    self.connection = "连接中断 · 正在重连"
                }
                let interval = self.foreground ? AGYActivityRefreshPolicy.foregroundInterval : AGYActivityRefreshPolicy.backgroundInterval
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
        }
    }
    private func beginBackgroundTime() {
        guard backgroundID == .invalid, selected?.running == true, liveActivity.enabled else { return }
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "AGY task status") { [weak self] in
            MainActor.assumeIsolated { self?.suspendBackgroundSync() }
        }
    }
    private func endBackgroundTime() {
        backgroundDeadline?.cancel(); backgroundDeadline = nil
        if backgroundID != .invalid {
            let identifier = backgroundID; backgroundID = .invalid
            UIApplication.shared.endBackgroundTask(identifier)
        }
    }
    private func suspendBackgroundSync() {
        guard !foreground else { endBackgroundTime(); return }
        heartbeatTask?.cancel(); cancelStreaming(); liveActivity.pause()
        connection = "后台保留最近状态"
        endBackgroundTime()
    }
    func scene(_ phase: ScenePhase) {
        if phase == .inactive { beginBackgroundTime() }
        if phase == .background {
            saveDraft()
            if let s = selected { cache.write(s, key: "session-" + s.id) }
            foreground = false
            if selected?.running == true, liveActivity.enabled {
                beginBackgroundTime()
                if backgroundID != .invalid, let id = selected?.id {
                    startHeartbeat(id)
                    backgroundDeadline = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(AGYActivityRefreshPolicy.backgroundBudget)) } catch { return }
                        self?.suspendBackgroundSync()
                    }
                } else { suspendBackgroundSync() }
            } else { suspendBackgroundSync() }
        }
        if phase == .active {
            foreground = true; endBackgroundTime()
            if let id = selected?.id { Task { await select(id, enterConversation: !self.chatPath.isEmpty) } }
            else if connected { Task { await reload() } }
        }
    }
    func saveDraft(debounced: Bool = false) {
        draftEpoch = UUID()
        draftSaveTask?.cancel()
        if !debounced { composer.flushActiveInput() }
        let currentDraft = draft
        let currentRefs = references
        let key = draftKey
        if debounced {
            draftSaveTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self else { return }
                self.cache.write(currentDraft, key: key)
                self.cache.write(currentRefs, key: "references-" + key)
            }
        } else {
            cache.write(currentDraft, key: key)
            cache.write(currentRefs, key: "references-" + key)
        }
    }
    func disconnect() {
        liveActivity.clear(); heartbeatTask?.cancel(); endBackgroundTime()
        initialHydrationTask?.cancel(); cacheHydrationTask?.cancel(); workspaceValidationTask?.cancel(); workspaceValidationTask = nil; networkSnapshotEpoch = nil; sessionsGeneration &+= 1
        epoch = UUID(); selectionEpoch = UUID(); cancelStreaming(); api?.invalidate(); api = nil
        SecureStore.delete("connection"); SecureStore.delete("pending-send"); storedURL = ""; pending = nil
        connected = false; busy = false; sessions = []; selected = nil; chatPath = []; draft = ""; saveDraft(); error = nil; connection = "尚未连接"
        attachmentContext = UUID(); attachments = []; references = []; importing = false; uploadProgress = ""; limits = nil; limitsLoading = false; modelsLoading = false
        cache.clear(); queueReady = false; steeringReady = false; configurationScope = ""; defaultModel = ""; fileBrowserReady = false; gatewayReady = false; families = []; accountProfile = ""; UserDefaults.standard.removeObject(forKey: "activeAccountProfile")
    }
}
