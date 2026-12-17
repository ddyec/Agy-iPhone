import SwiftUI
import UIKit

private enum AGYRelativeTime {
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()

    static func format(_ timestamp: Double) -> String {
        let delta = max(0, Date().timeIntervalSince1970 - timestamp)
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(Int(delta / 60)) 分钟前" }
        if delta < 86_400 { return "\(Int(delta / 3600)) 小时前" }
        if delta < 604_800 { return "\(Int(delta / 86_400)) 天前" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: timestamp))
    }
}

@MainActor final class AGYDownloadCoordinator: ObservableObject {
    @Published var file: PreviewDocument?
    @Published var downloading = false
    private weak var store: AGYStore?
    private(set) lazy var openURLAction: OpenURLAction = OpenURLAction { [weak self] url in
        MainActor.assumeIsolated {
            guard let self, let store = self.store, let api = store.api else { return .systemAction }
            let path = NativeFileRules.downloadPath(url, host: api.credentials.url.host ?? "", cwd: store.cwd)
            guard path != nil || NativeDownloadLinks.isExternalFile(url) else { return .systemAction }
            guard !self.downloading else { return .handled }
            let sid = store.selected?.id ?? ""
            self.downloading = true
            Task { @MainActor [weak self] in
                defer { self?.downloading = false }
                do {
                    let target: URL
                    if let path {
                        let resolvedSessionID: String
                        if !sid.isEmpty {
                            resolvedSessionID = sid
                        } else {
                            resolvedSessionID = try await store.prepareFileSession()
                        }
                        target = try await api.download(path, sessionID: resolvedSessionID)
                    } else {
                        target = try await api.downloadExternal(url)
                    }
                    self?.file = PreviewDocument(url: target)
                } catch {
                    if !error.isBenignCancellation {
                        self?.store?.error = error.localizedDescription
                    }
                }
            }
            return .handled
        }
    }

    func bind(_ store: AGYStore) {
        self.store = store
    }
}

@main struct AGYApp: App {
    @StateObject private var store = AGYStore()
    @StateObject private var downloader = AGYDownloadCoordinator()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let snapshot = AGYSnapshotLaunch.active {
                AGYSnapshotHost(launch: snapshot)
                    .tint(NativeTheme.accent)
            } else {
                productionRoot
            }
            #else
            productionRoot
            #endif
        }
    }

    private var productionRoot: some View {
        AGYRoot(downloader: downloader)
            .environmentObject(store)
            .environment(\.openURL, downloader.openURLAction)
            .tint(NativeTheme.accent)
            .onAppear { downloader.bind(store) }
            .task {
                downloader.bind(store)
                await store.restore()
            }
            .onOpenURL { url in Task { await store.openActivity(url) } }
            .onChange(of: phase) { _, value in store.scene(value) }
    }
}

struct AGYRoot: View {
    @ObservedObject var downloader: AGYDownloadCoordinator

    var body: some View {
        AGYRootContent()
            .sheet(item: $downloader.file) { NativeDownloadedFile(url: $0.url) }
            .overlay {
                if downloader.downloading {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("正在下载文件…")
                            .font(.subheadline.weight(.medium))
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
            }
    }
}

private struct AGYRootContent: View {
    @EnvironmentObject private var store: AGYStore

    var body: some View {
        Group {
            if store.connected {
                TabView(selection: $store.tab) {
                    Tab("对话", systemImage: "bubble.left.and.bubble.right.fill", value: 0) {
                        AGYChat()
                    }
                    Tab("文件", systemImage: "folder.fill", value: 3) {
                        AGYFiles()
                    }
                    Tab("历史", systemImage: "clock.fill", value: 1) {
                        AGYHistory()
                    }
                    Tab("设置", systemImage: "gearshape.fill", value: 2) {
                        AGYSettings()
                    }
                }
                .tabBarMinimizeBehavior(.onScrollDown)
            } else {
                AGYConnection()
            }
        }
        .environment(\.nativeMediaAPI, store.api)
        .environment(\.nativeWorkspace, store.cwd)
        .environment(\.nativeSessionID, store.selected?.id ?? "")
    }
}

struct AGYConnection: View {
    @EnvironmentObject private var store: AGYStore
    @State private var address = "https://agy.yectech.uk"
    @State private var key = ""
    @State private var visible = false
    @FocusState private var activeField: Field?

    private enum Field { case address, key }

    private var trimmedKey: String {
        key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !store.busy && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !trimmedKey.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 14) {
                        NativeAGYLogo(size: 52)
                            .shadow(color: NativeTheme.accent.opacity(0.22), radius: 14, y: 4)
                            .padding(.top, 24)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("AGY，随身同行。")
                                .font(.largeTitle.bold())
                                .tracking(-0.4)
                            Text("连接你的个人 Antigravity 网关，在 iPhone 上随时延续桌面工程会话。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 7) {
                            Label("服务器地址", systemImage: "globe")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("https://你的服务器", text: $address)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textContentType(.URL)
                                .submitLabel(.next)
                                .focused($activeField, equals: .address)
                                .onSubmit { activeField = .key }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 13)
                                .background(NativeTheme.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(activeField == .address ? NativeTheme.accent.opacity(0.6) : NativeTheme.border, lineWidth: activeField == .address ? 1.2 : 0.5)
                                )
                        }

                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Label("连接密钥", systemImage: "key.fill")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if !trimmedKey.isEmpty && trimmedKey.count < 32 {
                                    Text("至少 32 位（当前 \(trimmedKey.count) 位）")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(NativeTheme.warning)
                                }
                            }
                            HStack(spacing: 10) {
                                Group {
                                    if visible { TextField("服务器提供的连接密钥", text: $key) }
                                    else { SecureField("服务器提供的连接密钥", text: $key) }
                                }
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.go)
                                .focused($activeField, equals: .key)
                                .onSubmit { connectNow() }

                                if key.isEmpty {
                                    Button {
                                        if let pasted = UIPasteboard.general.string {
                                            key = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                        }
                                    } label: {
                                        Text("粘贴")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(NativeTheme.accent)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 5)
                                            .background(NativeTheme.accent.opacity(0.12), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("从剪贴板粘贴连接密钥")
                                }

                                Button { visible.toggle() } label: {
                                    Image(systemName: visible ? "eye.slash.fill" : "eye.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("显示或隐藏连接密钥")
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .background(NativeTheme.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(activeField == .key ? NativeTheme.accent.opacity(0.6) : NativeTheme.border, lineWidth: activeField == .key ? 1.2 : 0.5)
                            )
                        }

                        Button(action: connectNow) {
                            HStack(spacing: 8) {
                                Spacer()
                                if store.busy {
                                    ProgressView().tint(NativeTheme.onAccent)
                                } else {
                                    Image(systemName: "arrow.right.circle.fill")
                                }
                                Text(store.busy ? "正在连接…" : "连接 AGY")
                                    .font(.headline)
                                Spacer()
                            }
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .disabled(!canSubmit)
                    }
                    .padding(20)
                    .agyCard(cornerRadius: 24)

                    if let error = store.error {
                        AGYStatusBanner(text: error, icon: "exclamationmark.triangle.fill", tint: NativeTheme.danger, uiColor: .systemRed) {
                            store.error = nil
                        }
                    }

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "lock.shield.fill")
                            .font(.subheadline)
                            .foregroundStyle(NativeTheme.accent)
                            .padding(.top, 1)
                        Text("连接凭证仅加密保存在本机钥匙串，Google 账号认证与模型会话由服务器独立隔离管理。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .agyCard(cornerRadius: 16)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .background(
                ZStack(alignment: .top) {
                    NativeTheme.canvas.ignoresSafeArea()
                    AGYAmbientBackdrop(height: 300, intensity: 1.0)
                }
            )
            .navigationTitle("AGY")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if !store.storedURL.isEmpty { address = store.storedURL }
            }
        }
    }

    private func connectNow() {
        guard canSubmit else { return }
        activeField = nil
        do {
            let c = try AGYCredentials.validated(address, token: trimmedKey)
            Task { await store.connect(c) }
        } catch {
            store.error = error.localizedDescription
        }
    }
}

struct AGYChat: View {
    @EnvironmentObject private var store: AGYStore
    @State private var showConfiguration = false
    @AppStorage("nativeOutputMode") private var outputMode = NativeOutputMode.steps.rawValue
    @State private var showFiles = false
    @State private var attachmentPicker: AGYAttachmentPicker?
    @State private var pickerContext = UUID()
    @State private var homeComposerFocused = false

    private var homeStatusColor: Color {
        if store.connection.contains("中断") || store.connection.contains("失败") { return NativeTheme.danger }
        return NativeTheme.success
    }

    private var homeModelSummary: String {
        store.modelSummary(for: store.selected == nil ? store.model : store.homeConfig.model)
    }

    private var homeCwd: String {
        store.selected == nil ? store.cwd : store.homeConfig.workspace
    }

    private var homeMode: String {
        store.selected == nil ? store.mode : store.homeConfig.mode
    }

    private var homeApprovalMode: String {
        store.selected == nil ? store.approvalMode : store.homeConfig.approvalMode
    }

    var body: some View {
        NavigationStack(path: $store.chatPath) {
            homeScreen
                .navigationDestination(for: String.self) { sessionID in
                    AGYConversationScreen(
                        sessionID: sessionID,
                        outputMode: $outputMode,
                        onOpenConfiguration: { showConfiguration = true },
                        onOpenFiles: openFilesPicker,
                        onPickPhotos: { startAttachmentPicker(.photos) },
                        onPickDocuments: { startAttachmentPicker(.files) }
                    )
                }
        }
        .onChange(of: store.chatPath) { oldValue, newValue in
            if !oldValue.isEmpty && newValue.isEmpty {
                store.handlePoppedToHome()
            }
        }
        .sheet(isPresented: $showFiles) {
            AGYFiles(picking: true)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showConfiguration) {
            AGYConfiguration()
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $attachmentPicker) { picker in
            if picker == .photos {
                NativePhotoPicker(limit: max(1, 8 - store.attachments.count)) { results in
                    let context = pickerContext; attachmentPicker = nil
                    Task { await store.importPhotos(results, context: context) }
                }
            } else {
                NativeDocumentPicker { urls in
                    let context = pickerContext; attachmentPicker = nil
                    Task { await store.importFiles(urls, context: context) }
                }
            }
        }
    }

    private var homeScreen: some View {
        ScrollView {
            AGYHomeContent(
                recentSessions: Array(store.sessions.prefix(3)),
                totalSessionCount: store.sessions.count,
                cwd: homeCwd,
                modelSummary: homeModelSummary,
                mode: homeMode,
                approvalMode: homeApprovalMode,
                error: store.selected == nil ? store.error : nil,
                pendingSessionID: store.pending?.sessionID,
                busy: store.busy,
                onSelectPrompt: { prompt in
                    store.draft = prompt
                    store.saveDraft(debounced: true)
                    homeComposerFocused = true
                },
                onOpenConfiguration: { showConfiguration = true },
                onOpenFiles: openFilesPicker,
                onPickPhotos: {
                    if !store.busy && !store.importing && store.pending == nil && store.attachments.count < 8 {
                        startAttachmentPicker(.photos)
                    }
                },
                onSelectSession: { id in Task { await store.select(id) } },
                onOpenHistory: { store.tab = 1 },
                onRetryPending: { Task { await store.retryPending() } },
                onDismissError: { store.error = nil }
            )
            .equatable()
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            AGYComposerDock(
                focused: $homeComposerFocused,
                outputMode: $outputMode,
                activeInbox: [],
                running: false,
                showQuickBar: false,
                onOpenFiles: openFilesPicker,
                onOpenConfiguration: { showConfiguration = true },
                onPickPhotos: { startAttachmentPicker(.photos) },
                onPickDocuments: { startAttachmentPicker(.files) },
                onJumpToLatest: nil
            )
        }
        .background(
            ZStack(alignment: .top) {
                NativeTheme.canvas.ignoresSafeArea()
                AGYAmbientBackdrop(height: 300, intensity: 1.0)
            }
        )
        .navigationTitle("AGY")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showConfiguration = true } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("模型和工作目录")
            }
            ToolbarItem(placement: .principal) {
                Button { showConfiguration = true } label: {
                    HStack(spacing: 6) {
                        AGYStatusDot(color: homeStatusColor, pulsing: homeStatusColor == NativeTheme.success, size: 6)
                        Text("AGY")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("·")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.tertiary)
                        Text(store.connection)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                }
                .buttonStyle(.plain)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { store.newConversation() } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("新建对话")
                .disabled(store.busy || store.pending != nil)
            }
        }
    }

    private func openFilesPicker() {
        if !store.busy && store.pending == nil {
            showFiles = true
        }
    }

    private func startAttachmentPicker(_ picker: AGYAttachmentPicker) {
        pickerContext = store.attachmentContext
        attachmentPicker = picker
    }
}

private struct AGYScrollMetrics: Equatable {
    let contentHeight: Int
    let containerHeight: Int
    let isNearBottom: Bool
    let isScrollable: Bool
}

struct AGYConversationScreen: View {
    @EnvironmentObject private var store: AGYStore
    let sessionID: String
    @Binding var outputMode: String
    let onOpenConfiguration: () -> Void
    let onOpenFiles: () -> Void
    let onPickPhotos: () -> Void
    let onPickDocuments: () -> Void

    @State private var following = true
    @State private var userInteracting = false
    @State private var nearBottom = true
    @State private var jumpToLatest = 0
    @State private var composerFocused = false
    @State private var lastAutoScrollAt: ContinuousClock.Instant?
    @State private var visibleLimit = 20
    @State private var initialAnchoredSession = ""
    @State private var anchorTask: Task<Void, Never>?

    private var displayedSession: AGYSession? {
        store.selected?.id == sessionID ? store.selected : nil
    }

    private var scrollTrigger: String {
        "\(sessionID)-\(displayedSession?.revision ?? 0)-\(displayedSession?.messages?.count ?? 0)-\(displayedSession?.approvals?.count ?? 0)-\(displayedSession?.inbox?.count ?? 0)-\(outputMode)"
    }

    private func anchorToBottom(_ proxy: ScrollViewProxy) {
        initialAnchoredSession = sessionID
        following = true
        nearBottom = true
        proxy.scrollTo("bottom", anchor: .bottom)
        anchorTask?.cancel()
        anchorTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, following, !userInteracting else { return }
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    private var activeInbox: [AGYInboxItem] {
        (displayedSession?.inbox ?? []).filter(\.visibleInComposer)
    }

    private var statusColor: Color {
        if displayedSession?.approvals?.isEmpty == false { return NativeTheme.warning }
        if displayedSession?.running == true { return NativeTheme.accent }
        if store.connection.contains("中断") || store.connection.contains("失败") { return NativeTheme.danger }
        return NativeTheme.success
    }

    private var headerSubtitle: String {
        if displayedSession?.running == true {
            return store.connection + " · " + (store.currentFamily?.name ?? "运行中")
        }
        return store.modelSummary(for: displayedSession?.model ?? store.model)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                AGYConversationTranscript(
                    sessionID: sessionID,
                    hasSelected: displayedSession != nil,
                    revision: displayedSession?.revision ?? -1,
                    running: displayedSession?.running == true,
                    lastRawMessageID: displayedSession?.messages?.last?.id,
                    presentedMessages: displayedSession != nil ? store.cachedPresentedMessages : [],
                    presentedTurns: displayedSession != nil ? store.cachedTurns : [],
                    visibleLimit: visibleLimit,
                    approvals: displayedSession?.approvals ?? [],
                    outputMode: outputMode,
                    error: store.error,
                    sessionError: displayedSession?.error ?? "",
                    pendingSessionID: store.pending?.sessionID,
                    busy: store.busy,
                    onShowMore: {
                        following = false
                        visibleLimit += 20
                    },
                    onShowAll: {
                        following = false
                        visibleLimit = 10_000
                    },
                    onSelectSession: { id in Task { await store.select(id) } },
                    onRetryPending: { Task { await store.retryPending() } },
                    onDismissError: { store.error = nil }
                )
                .equatable()
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 26)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .onScrollPhaseChange { _, newPhase in
                switch newPhase {
                case .interacting:
                    userInteracting = true
                    following = false
                case .idle:
                    userInteracting = false
                    if nearBottom { following = true }
                default:
                    break
                }
            }
            .onScrollGeometryChange(for: AGYScrollMetrics.self) { geo in
                let visibleHeight = max(0, geo.containerSize.height - geo.contentInsets.top - geo.contentInsets.bottom)
                let contentHeight = Int(geo.contentSize.height.rounded())
                let containerHeight = Int(visibleHeight.rounded())
                let isScrollable = geo.contentSize.height > visibleHeight + 4
                let maxOffset = max(-geo.contentInsets.top, geo.contentSize.height - geo.containerSize.height + geo.contentInsets.bottom)
                let distance = maxOffset - geo.contentOffset.y
                let isNearBottom = !isScrollable || (distance.isFinite && distance <= 48)
                return AGYScrollMetrics(
                    contentHeight: contentHeight,
                    containerHeight: containerHeight,
                    isNearBottom: isNearBottom,
                    isScrollable: isScrollable
                )
            } action: { oldMetrics, newMetrics in
                nearBottom = newMetrics.isNearBottom
                guard following, !userInteracting, displayedSession != nil, newMetrics.isScrollable else { return }
                let sizeChanged = newMetrics.contentHeight != oldMetrics.contentHeight || newMetrics.containerHeight != oldMetrics.containerHeight
                guard sizeChanged else { return }
                let settled = displayedSession?.running != true
                let elapsed = lastAutoScrollAt.map { $0.duration(to: .now) } ?? .seconds(1)
                guard settled || newMetrics.contentHeight > oldMetrics.contentHeight || newMetrics.containerHeight < oldMetrics.containerHeight || elapsed >= .milliseconds(120) else { return }
                lastAutoScrollAt = .now
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear {
                if displayedSession != nil && initialAnchoredSession != sessionID {
                    anchorToBottom(proxy)
                }
            }
            .onDisappear {
                anchorTask?.cancel()
                anchorTask = nil
            }
            .onChange(of: sessionID) { _, _ in
                following = true
                nearBottom = true
                visibleLimit = 20
                initialAnchoredSession = ""
                if displayedSession != nil {
                    anchorToBottom(proxy)
                }
            }
            .onChange(of: displayedSession?.id) { _, newID in
                if newID == sessionID && initialAnchoredSession != sessionID {
                    anchorToBottom(proxy)
                }
            }
            .onChange(of: scrollTrigger) { _, _ in
                if displayedSession != nil && initialAnchoredSession != sessionID {
                    anchorToBottom(proxy)
                    return
                }
                guard following && !userInteracting else { return }
                let settled = displayedSession?.running != true
                let elapsed = lastAutoScrollAt.map { $0.duration(to: .now) } ?? .seconds(1)
                guard settled || elapsed >= .milliseconds(220) else { return }
                lastAutoScrollAt = .now
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: jumpToLatest) { _, _ in
                following = true
                nearBottom = true
                withAnimation(.snappy(duration: 0.24)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !following {
                Button { jumpToLatest += 1 } label: {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                        .frame(width: 42, height: 42)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .accessibilityLabel("回到最新消息")
                .padding(.trailing, 16)
                .padding(.bottom, 10)
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
        }
        .animation(NativeTheme.quickSpring, value: following)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            AGYComposerDock(
                focused: $composerFocused,
                outputMode: $outputMode,
                activeInbox: activeInbox,
                running: displayedSession?.running == true,
                onOpenFiles: onOpenFiles,
                onOpenConfiguration: onOpenConfiguration,
                onPickPhotos: onPickPhotos,
                onPickDocuments: onPickDocuments,
                onJumpToLatest: { jumpToLatest += 1 }
            )
        }
        .toolbar(.hidden, for: .tabBar)
        .background(NativeTheme.canvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button(action: onOpenConfiguration) {
                    VStack(spacing: 1) {
                        Text(displayedSession?.name ?? "对话")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 6))
                                .foregroundStyle(statusColor)
                                .symbolEffect(.pulse, isActive: displayedSession?.running == true)
                            Text(headerSubtitle)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(action: onOpenConfiguration) {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("模型和工作目录")

                Button { store.newConversation() } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("新建对话")
                .disabled(store.busy || store.pending != nil)
            }
        }
    }
}

private struct AGYActiveInboxRow: View {
    let item: AGYInboxItem
    let onResume: () -> Void
    let onRecall: () -> Void
    let onCancel: () -> Void

    private var isSteer: Bool { item.delivery == "steer" }
    private var isAttention: Bool { item.status == "held" || item.status == "unknown" }

    private var tint: Color {
        if isAttention { return NativeTheme.warning }
        return isSteer ? NativeTheme.thinking : NativeTheme.accent
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: isSteer ? "arrow.turn.up.right" : "clock.arrow.circlepath")
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(tint.opacity(0.14), in: Circle())

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(isSteer ? "引导" : "排队")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(tint.opacity(0.14), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                    Text(item.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isAttention ? NativeTheme.warning : Color.secondary)
                        .lineLimit(1)
                }
                Text(item.text.isEmpty ? "文件与工作区引用" : item.text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !item.error.isEmpty {
                    Text(item.error)
                        .font(.caption2)
                        .foregroundStyle(NativeTheme.warning)
                }
            }

            Spacer(minLength: 4)

            if item.status == "held" {
                Button("继续", action: onResume)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glass)
                    .controlSize(.mini)
            }
            if ["pending", "held"].contains(item.status) {
                Button(action: onRecall) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.body)
                        .foregroundStyle(tint)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("撤回并放回输入框编辑")

                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消这条消息")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct AGYComposerDock: View {
    @EnvironmentObject private var store: AGYStore
    @Binding var focused: Bool
    @Binding var outputMode: String
    let activeInbox: [AGYInboxItem]
    let running: Bool
    var showQuickBar: Bool = true
    let onOpenFiles: () -> Void
    let onOpenConfiguration: () -> Void
    let onPickPhotos: () -> Void
    let onPickDocuments: () -> Void
    let onJumpToLatest: (() -> Void)?

    private var effectiveApprovalMode: String {
        store.selected?.approvalMode ?? store.approvalMode
    }

    private var canSteerNow: Bool {
        store.steeringReady && effectiveApprovalMode != "legacy"
    }

    private var activeInboxRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(activeInbox) { item in
                AGYActiveInboxRow(
                    item: item,
                    onResume: { Task { await store.changeInbox(item, resume: true) } },
                    onRecall: {
                        Task {
                            await store.recallInbox(item)
                            focused = true
                        }
                    },
                    onCancel: { Task { await store.changeInbox(item, resume: false) } }
                )
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !activeInbox.isEmpty {
                Group {
                    if activeInbox.count <= 2 {
                        activeInboxRows
                    } else {
                        ScrollView {
                            activeInboxRows
                        }
                        .frame(maxHeight: 140)
                    }
                }
                .disabled(store.busy)
            }

            if !store.references.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.references) { entry in
                            HStack(spacing: 6) {
                                Image(systemName: entry.directory ? "folder.fill" : "doc.text.fill")
                                    .font(.caption2)
                                    .foregroundStyle(NativeTheme.accent)
                                Text(entry.name)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Button {
                                    store.references.removeAll { $0.id == entry.id }
                                    store.saveDraft()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .accessibilityLabel("移除引用 " + entry.name)
                                .disabled(store.busy || store.pending != nil)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                        }
                    }
                }
            }

            if !store.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.attachments) { item in
                            HStack(spacing: 8) {
                                if let image = item.thumbnail {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 40, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                } else {
                                    AGYFileIconBadge(name: item.imported.name, isDirectory: false, size: 36)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.imported.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.imported.data.count), countStyle: .file))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: 104, alignment: .leading)
                                Button { store.attachments.removeAll { $0.id == item.id } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 28, height: 36)
                                }
                                .disabled(store.busy)
                                .accessibilityLabel("移除 \(item.imported.name)")
                            }
                            .padding(8)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                }
                .frame(height: 60)
            }

            if store.importing || !store.uploadProgress.isEmpty {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(store.importing ? "正在读取附件…" : store.uploadProgress)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: Capsule())
            }

            if showQuickBar {
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 7) {
                            Button(action: onOpenFiles) {
                                HStack(spacing: 4) {
                                    Image(systemName: "at")
                                        .font(.caption2.weight(.bold))
                                    Text("引用文件")
                                        .lineLimit(1)
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(NativeTheme.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .fixedSize(horizontal: true, vertical: false)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: Capsule())
                            .disabled(store.busy || store.pending != nil)

                            Button(action: onOpenConfiguration) {
                                HStack(spacing: 4) {
                                    Image(systemName: effectiveApprovalMode == "turbo" ? "bolt.fill" : "checkmark.shield.fill")
                                        .font(.caption2)
                                        .foregroundStyle(effectiveApprovalMode == "turbo" ? NativeTheme.warning : NativeTheme.success)
                                    Text(effectiveApprovalMode == "turbo" ? "Turbo" : effectiveApprovalMode == "review" ? "逐项审批" : "旧版策略")
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .fixedSize(horizontal: true, vertical: false)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: Capsule())

                            if running && canSteerNow {
                                AGYBtwPillButton(
                                    composer: store.composer,
                                    disabled: store.busy || store.pending != nil
                                ) {
                                    focused = false
                                    store.composer.dismissKeyboard()
                                    Task { await store.btw() }
                                }
                            }

                            Menu {
                                Picker("输出展示", selection: $outputMode) {
                                    ForEach(NativeOutputMode.allCases) { Text($0.title).tag($0.rawValue) }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "list.bullet.indent")
                                        .font(.caption2)
                                    Text(NativeOutputMode(rawValue: outputMode)?.title ?? "思考与执行")
                                        .lineLimit(1)
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            .glassEffect(.regular.interactive(), in: Capsule())
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            AGYComposerInputRow(
                composer: store.composer,
                focused: $focused,
                canSendReady: store.canSendReady,
                hasAttachmentsOrRefs: !store.attachments.isEmpty || !store.references.isEmpty,
                attachmentDisabled: store.busy || store.importing || store.pending != nil || store.attachments.count >= 8,
                busy: store.busy,
                running: running,
                canSteer: canSteerNow,
                onOpenFiles: onOpenFiles,
                onPickPhotos: onPickPhotos,
                onPickDocuments: onPickDocuments,
                onTextChanged: { store.saveDraft(debounced: true) },
                onStop: { Task { await store.stop() } },
                onSend: {
                    focused = false
                    store.composer.dismissKeyboard()
                    onJumpToLatest?()
                    Task { await store.send() }
                },
                onDeliver: { delivery in
                    focused = false
                    store.composer.dismissKeyboard()
                    Task { await store.send(delivery: delivery) }
                }
            )
        }
        .padding(.horizontal, 12)
        .padding(.top, showQuickBar ? 14 : 10)
        .padding(.bottom, 8)
        .background(
            LinearGradient(
                stops: [
                    .init(color: NativeTheme.canvas.opacity(0.0), location: 0.0),
                    .init(color: NativeTheme.canvas.opacity(0.92), location: 0.24),
                    .init(color: NativeTheme.canvas, location: 0.56),
                    .init(color: NativeTheme.canvas, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        )
    }
}

private struct AGYBtwPillButton: View {
    @ObservedObject var composer: AGYComposerState
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "bubble.left.and.exclamationmark.bubble.right.fill")
                    .font(.caption2)
                Text(composer.hasContent ? "BTW 顺便问" : "BTW 问进度")
                    .lineLimit(1)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(NativeTheme.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(NativeTheme.accent.opacity(0.14)).interactive(), in: Capsule())
        .disabled(disabled)
        .accessibilityLabel("不中断当前任务，顺便询问进度或插话提问")
    }
}

private struct AGYComposerInputRow: View {
    @ObservedObject var composer: AGYComposerState
    @Binding var focused: Bool
    let canSendReady: Bool
    let hasAttachmentsOrRefs: Bool
    let attachmentDisabled: Bool
    let busy: Bool
    let running: Bool
    let canSteer: Bool
    let onOpenFiles: () -> Void
    let onPickPhotos: () -> Void
    let onPickDocuments: () -> Void
    let onTextChanged: () -> Void
    let onStop: () -> Void
    let onSend: () -> Void
    let onDeliver: (String) -> Void

    @State private var sendTrigger = 0

    private var canSend: Bool {
        canSendReady && (composer.hasContent || hasAttachmentsOrRefs)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Button("引用工作文件", systemImage: "at", action: onOpenFiles)
                Divider()
                Button("照片图库", systemImage: "photo.on.rectangle", action: onPickPhotos)
                Button("选择文件", systemImage: "doc", action: onPickDocuments)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(NativeTheme.accent)
                    .frame(width: 36, height: 36)
                    .background(NativeTheme.accent.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(attachmentDisabled)
            .accessibilityLabel("添加照片、文件或引用")

            NativeComposerInput(
                state: composer,
                focused: $focused,
                placeholder: running ? "补充引导或排队下一条…" : "给 AGY 发送消息…",
                maxLines: 6,
                onMentionTyped: onOpenFiles,
                onTextChanged: onTextChanged
            )

            if running {
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(NativeTheme.danger)
                        .frame(width: 36, height: 36)
                        .background(NativeTheme.danger.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止任务并暂停排队消息")

                Menu {
                    Button {
                        sendTrigger += 1
                        onDeliver("steer")
                    } label: {
                        Label("立即引导", systemImage: "arrow.turn.up.right")
                        Text(canSteer ? "下一次思考生效，不中断当前任务" : "当前策略或网关暂不支持引导")
                    }
                    .disabled(!canSteer)

                    Button {
                        sendTrigger += 1
                        onDeliver("queue")
                    } label: {
                        Label("排队跟进", systemImage: "text.badge.plus")
                        Text("本轮执行结束后自动发送")
                    }
                } label: {
                    runningSendButtonIcon
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("选择立即引导或排队发送")
            } else {
                Button {
                    sendTrigger += 1
                    onSend()
                } label: {
                    sendButtonIcon
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("发送消息")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .sensoryFeedback(.impact(weight: .light), trigger: sendTrigger)
    }

    private var runningSendButtonIcon: some View {
        let activeTint = canSteer ? NativeTheme.thinking : NativeTheme.accent
        return Group {
            if busy {
                ProgressView().controlSize(.small).tint(NativeTheme.onAccent)
            } else {
                Image(systemName: canSteer ? "arrow.turn.up.right" : "text.badge.plus")
                    .font(.system(size: 15, weight: .bold))
            }
        }
        .frame(width: 36, height: 36)
        .background(canSend ? activeTint : NativeTheme.inactiveControl, in: Circle())
        .foregroundStyle(canSend ? NativeTheme.onAccent : NativeTheme.inactiveSymbol)
        .animation(NativeTheme.quickSpring, value: canSend)
    }

    private var sendButtonIcon: some View {
        Group {
            if busy {
                ProgressView().controlSize(.small).tint(NativeTheme.onAccent)
            } else {
                Image(systemName: "arrow.up")
                    .font(.system(size: 16, weight: .bold))
            }
        }
        .frame(width: 36, height: 36)
        .background(canSend ? NativeTheme.accent : NativeTheme.inactiveControl, in: Circle())
        .foregroundStyle(canSend ? NativeTheme.onAccent : NativeTheme.inactiveSymbol)
        .animation(NativeTheme.quickSpring, value: canSend)
    }
}

private enum AGYQuickActionKind {
    case prompt(String)
    case files
    case photos
}

private struct AGYQuickActionItem: Identifiable {
    let id: String
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String
    let kind: AGYQuickActionKind
}

private struct AGYHomeHeroEmblem: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            NativeTheme.heroGlowBlue.opacity(colorScheme == .dark ? 0.36 : 0.20),
                            NativeTheme.heroGlowViolet.opacity(colorScheme == .dark ? 0.18 : 0.08),
                            .clear
                        ],
                        center: .center,
                        startRadius: 4,
                        endRadius: 56
                    )
                )
                .frame(width: 112, height: 112)
                .allowsHitTesting(false)

            NativeAGYLogo(size: 46)
                .shadow(color: NativeTheme.accent.opacity(colorScheme == .dark ? 0.32 : 0.16), radius: 14, y: 4)
        }
        .frame(height: 62)
    }
}

private struct AGYHomeContent: View, Equatable {
    let recentSessions: [AGYSession]
    let totalSessionCount: Int
    let cwd: String
    let modelSummary: String
    let mode: String
    let approvalMode: String
    let error: String?
    let pendingSessionID: String?
    let busy: Bool
    let onSelectPrompt: (String) -> Void
    let onOpenConfiguration: () -> Void
    let onOpenFiles: () -> Void
    let onPickPhotos: () -> Void
    let onSelectSession: (String) -> Void
    let onOpenHistory: () -> Void
    let onRetryPending: () -> Void
    let onDismissError: () -> Void

    static func == (lhs: AGYHomeContent, rhs: AGYHomeContent) -> Bool {
        lhs.recentSessions == rhs.recentSessions
            && lhs.totalSessionCount == rhs.totalSessionCount
            && lhs.cwd == rhs.cwd
            && lhs.modelSummary == rhs.modelSummary
            && lhs.mode == rhs.mode
            && lhs.approvalMode == rhs.approvalMode
            && lhs.error == rhs.error
            && lhs.pendingSessionID == rhs.pendingSessionID
            && lhs.busy == rhs.busy
    }

    private static let quickActions: [AGYQuickActionItem] = [
        AGYQuickActionItem(
            id: "explore",
            icon: "folder.badge.gearshape",
            tint: .blue,
            title: "梳理项目架构",
            subtitle: "目录结构与核心职责",
            kind: .prompt("查看当前目录，梳理项目结构与关键模块职责")
        ),
        AGYQuickActionItem(
            id: "debug",
            icon: "ladybug.fill",
            tint: .orange,
            title: "排查与修复问题",
            subtitle: "定位根因并给出方案",
            kind: .prompt("帮我排查一个问题，先定位根因再给出修改方案")
        ),
        AGYQuickActionItem(
            id: "design",
            icon: "paintbrush.pointed.fill",
            tint: .purple,
            title: "绘制 SVG 与界面",
            subtitle: "矢量图示或界面原型",
            kind: .prompt("根据当前项目绘制一张清晰的架构 SVG 示意图，让我直接在对话中预览")
        ),
        AGYQuickActionItem(
            id: "verify",
            icon: "checkmark.seal.fill",
            tint: .green,
            title: "检查改动与验证",
            subtitle: "查看状态并运行测试",
            kind: .prompt("检查当前的 git 状态与最近改动，并运行必要的验证")
        ),
        AGYQuickActionItem(
            id: "files",
            icon: "at",
            tint: NativeTheme.accent,
            title: "引用工作区文件",
            subtitle: "选取源码作为上下文",
            kind: .files
        ),
        AGYQuickActionItem(
            id: "photos",
            icon: "photo.on.rectangle.angled",
            tint: .indigo,
            title: "附上截图提问",
            subtitle: "导入界面截图定位问题",
            kind: .photos
        )
    ]

    private var workspaceTitle: String {
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty || name == "/" ? (cwd.isEmpty ? "默认工作区" : cwd) : name
    }

    private var modeLabel: String {
        mode == "accept-edits" ? "直接实施" : "先做计划"
    }

    private var approvalLabel: String {
        approvalMode == "turbo" ? "Turbo 自动" : approvalMode == "review" ? "逐项审批" : "旧版策略"
    }

    private func trigger(_ item: AGYQuickActionItem) {
        switch item.kind {
        case .prompt(let text): onSelectPrompt(text)
        case .files: onOpenFiles()
        case .photos: onPickPhotos()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            // Centered spatial Hero with luminous glass emblem & unified workspace/model switcher
            VStack(spacing: 12) {
                AGYHomeHeroEmblem()

                Text("今天想做些什么？")
                    .font(.system(size: 27, weight: .bold))
                    .tracking(-0.5)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                VStack(spacing: 8) {
                    Button(action: onOpenConfiguration) {
                        HStack(spacing: 8) {
                            HStack(spacing: 5) {
                                Image(systemName: "folder.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(NativeTheme.accent)
                                Text(workspaceTitle)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }

                            Circle()
                                .fill(Color(uiColor: .tertiaryLabel))
                                .frame(width: 3, height: 3)

                            HStack(spacing: 4) {
                                Image(systemName: "sparkles")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(NativeTheme.thinking)
                                Text(modelSummary)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Capsule())

                    Button(action: onOpenConfiguration) {
                        HStack(spacing: 10) {
                            HStack(spacing: 4) {
                                Image(systemName: mode == "accept-edits" ? "hammer.fill" : "list.clipboard.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(NativeTheme.thinking)
                                Text(modeLabel)
                                    .foregroundStyle(.secondary)
                            }
                            Text("·")
                                .foregroundStyle(.tertiary)
                            HStack(spacing: 4) {
                                Image(systemName: approvalMode == "turbo" ? "bolt.fill" : "checkmark.shield.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(approvalMode == "turbo" ? NativeTheme.warning : NativeTheme.success)
                                Text(approvalLabel)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 4)

            // Edge-to-edge snap-scrolling editorial inspiration deck
            VStack(alignment: .leading, spacing: 10) {
                AGYSectionHeader(title: "快速开始")
                    .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Self.quickActions) { item in
                            Button { trigger(item) } label: {
                                VStack(alignment: .leading, spacing: 0) {
                                    HStack(alignment: .top) {
                                        Image(systemName: item.icon)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(item.tint)
                                            .frame(width: 34, height: 34)
                                            .background(item.tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                    .strokeBorder(item.tint.opacity(0.20), lineWidth: 0.5)
                                            )
                                        Spacer(minLength: 0)
                                        Image(systemName: "arrow.up.right")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }

                                    Spacer(minLength: 10)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(item.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(13)
                                .frame(width: 162, height: 106, alignment: .leading)
                                .agyCard(cornerRadius: 20)
                            }
                            .buttonStyle(AGYCardPressStyle())
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollClipDisabled()
            }

            if !recentSessions.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    AGYSectionHeader(
                        title: "最近对话",
                        actionTitle: totalSessionCount > recentSessions.count ? "全部 \(totalSessionCount) 条" : nil,
                        action: totalSessionCount > recentSessions.count ? onOpenHistory : nil
                    )

                    VStack(spacing: 0) {
                        ForEach(Array(recentSessions.enumerated()), id: \.element.id) { index, session in
                            Button { onSelectSession(session.id) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: session.running ? "bolt.horizontal.circle.fill" : "bubble.left.and.text.bubble.right.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(session.running ? NativeTheme.accent : .secondary)
                                        .symbolEffect(.pulse, isActive: session.running)
                                        .frame(width: 36, height: 36)
                                        .background((session.running ? NativeTheme.accent : Color.secondary).opacity(0.11), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                                    VStack(alignment: .leading, spacing: 3.5) {
                                        HStack(spacing: 6) {
                                            Text(session.name.isEmpty ? "未命名对话" : session.name)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if session.running {
                                                HStack(spacing: 4) {
                                                    Circle()
                                                        .fill(NativeTheme.accent)
                                                        .frame(width: 5, height: 5)
                                                    Text("运行中")
                                                        .lineLimit(1)
                                                }
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(NativeTheme.accent)
                                                .padding(.horizontal, 6.5)
                                                .padding(.vertical, 2)
                                                .background(NativeTheme.accent.opacity(0.13), in: Capsule())
                                                .fixedSize(horizontal: true, vertical: false)
                                            }
                                        }
                                        HStack(spacing: 5) {
                                            Image(systemName: "folder")
                                                .font(.system(size: 10))
                                            Text(URL(fileURLWithPath: session.cwd).lastPathComponent)
                                            Text("·")
                                            Text(AGYRelativeTime.format(session.modified))
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    }

                                    Spacer(minLength: 6)

                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if index + 1 < recentSessions.count {
                                Divider().padding(.leading, 62).opacity(0.42)
                            }
                        }
                    }
                    .agyCard(cornerRadius: 22)
                }
                .padding(.horizontal, 16)
            }

            if let issue = error {
                AGYStatusBanner(text: issue, icon: "wifi.exclamationmark", tint: NativeTheme.danger, uiColor: .systemRed, onDismiss: onDismissError)
                    .padding(.horizontal, 16)
            }

            if let pendingSessionID {
                AGYPendingBanner(
                    pendingSessionID: pendingSessionID,
                    busy: busy,
                    onSelectSession: onSelectSession,
                    onRetryPending: onRetryPending
                )
                .padding(.horizontal, 16)
            }
        }
    }
}

private struct AGYConversationTranscript: View, Equatable {
    let sessionID: String
    let hasSelected: Bool
    let revision: Int
    let running: Bool
    let lastRawMessageID: String?
    let presentedMessages: [ChatMessage]
    let presentedTurns: [NativeConversationTurn]
    let visibleLimit: Int
    let approvals: [AGYApproval]
    let outputMode: String
    let error: String?
    let sessionError: String
    let pendingSessionID: String?
    let busy: Bool
    let onShowMore: () -> Void
    let onShowAll: () -> Void
    let onSelectSession: (String) -> Void
    let onRetryPending: () -> Void
    let onDismissError: () -> Void

    static func == (lhs: AGYConversationTranscript, rhs: AGYConversationTranscript) -> Bool {
        lhs.sessionID == rhs.sessionID
            && lhs.hasSelected == rhs.hasSelected
            && lhs.revision == rhs.revision
            && lhs.running == rhs.running
            && lhs.visibleLimit == rhs.visibleLimit
            && lhs.approvals.count == rhs.approvals.count
            && lhs.approvals.first?.id == rhs.approvals.first?.id
            && lhs.presentedMessages.count == rhs.presentedMessages.count
            && lhs.presentedTurns.count == rhs.presentedTurns.count
            && lhs.presentedTurns.last?.fingerprint == rhs.presentedTurns.last?.fingerprint
            && lhs.outputMode == rhs.outputMode
            && lhs.error == rhs.error
            && lhs.sessionError == rhs.sessionError
            && lhs.pendingSessionID == rhs.pendingSessionID
            && lhs.busy == rhs.busy
    }

    var body: some View {
        let isOriginal = outputMode == NativeOutputMode.original.rawValue
        // Keep a single top-anchored windowed VStack for rock-solid scroll stability on iOS 26.
        VStack(alignment: .leading, spacing: 14) {
            transcriptRows(isOriginal: isOriginal)
        }
    }

    @ViewBuilder private func transcriptRows(isOriginal: Bool) -> some View {
        if !presentedMessages.isEmpty {
            if isOriginal {
                let msgLimit = visibleLimit * 2
                let hiddenCount = max(0, presentedMessages.count - msgLimit)
                let shownMessages = hiddenCount > 0 ? Array(presentedMessages.suffix(msgLimit)) : presentedMessages
                if hiddenCount > 0 {
                    olderHistoryBar(label: "还有 \(hiddenCount) 条更早消息")
                }
                ForEach(shownMessages) { message in
                    NativeMessageRow(
                        message: message,
                        streaming: message.id == lastRawMessageID && running
                    )
                    .equatable()
                }
            } else {
                let hiddenTurns = max(0, presentedTurns.count - visibleLimit)
                let shownTurns = hiddenTurns > 0 ? Array(presentedTurns.suffix(visibleLimit)) : presentedTurns
                if hiddenTurns > 0 {
                    olderHistoryBar(label: "还有 \(hiddenTurns) 轮更早对话")
                }
                NativeConversationTurns(
                    turns: shownTurns,
                    mode: NativeOutputMode(rawValue: outputMode) ?? .steps
                )
            }
        } else if approvals.isEmpty {
            if busy || (!hasSelected && error == nil) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(hasSelected ? "正在发送消息…" : "正在加载对话…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .agyCard(cornerRadius: 18)
            } else if hasSelected {
                VStack(alignment: .leading, spacing: 6) {
                    Text("还没有消息")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("在下方输入框发送第一条指令，或向右滑动返回首页。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .agyCard(cornerRadius: 18)
            }
        }

        ForEach(approvals) { request in
            AGYApprovalCard(request: request)
        }

        if running && isOriginal {
            HStack(spacing: 9) {
                ProgressView().controlSize(.small)
                Text("AGY 正在工作…")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassEffect(.regular.tint(NativeTheme.accent.opacity(0.08)), in: Capsule())
        }

        if let issue = error {
            AGYStatusBanner(text: issue, icon: "wifi.exclamationmark", tint: NativeTheme.danger, uiColor: .systemRed, onDismiss: onDismissError)
        }
        if !sessionError.isEmpty {
            AGYStatusBanner(text: sessionError, icon: "exclamationmark.circle.fill", tint: NativeTheme.warning, uiColor: .systemOrange)
        }

        if let pendingSessionID {
            AGYPendingBanner(
                pendingSessionID: pendingSessionID,
                busy: busy,
                onSelectSession: onSelectSession,
                onRetryPending: onRetryPending
            )
        }

        Color.clear.frame(height: 1).id("bottom")
    }

    private func olderHistoryBar(label: String) -> some View {
        HStack(spacing: 10) {
            Button(action: onShowMore) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption.weight(.semibold))
                    Text("\(label) · 加载更多")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(NativeTheme.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Capsule())

            Button("全部显示", action: onShowAll)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 2)
    }
}

private struct AGYStatusBanner: View {
    let text: String
    let icon: String
    let tint: Color
    let uiColor: UIColor
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.top, 2)
            NativeSelectableText(text: text, style: .callout, markdown: false, textColor: uiColor)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(tint.opacity(0.65))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 16, fill: tint.opacity(0.09), border: tint.opacity(0.28), lineWidth: 0.75)
    }
}

private struct AGYPendingBanner: View {
    let pendingSessionID: String
    let busy: Bool
    let onSelectSession: (String) -> Void
    let onRetryPending: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "clock.badge.questionmark")
                    .foregroundStyle(NativeTheme.warning)
                Text("上一条消息的发送结果待确认")
                    .font(.subheadline.weight(.semibold))
            }
            HStack(spacing: 10) {
                Button("核对会话") { onSelectSession(pendingSessionID) }
                    .buttonStyle(.glass)
                Button("按原编号重试", action: onRetryPending)
                    .buttonStyle(.glassProminent)
            }
            .controlSize(.small)
            .disabled(busy)
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 18, border: NativeTheme.warning.opacity(0.35), lineWidth: 0.75)
    }
}

enum AGYAttachmentPicker: String, Identifiable { case photos, files; var id: String { rawValue } }

struct AGYConfiguration: View {
    @EnvironmentObject private var store: AGYStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectionFeedback = 0

    private var locked: Bool {
        store.busy || store.selected?.running == true || !store.gatewayReady
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !store.gatewayReady {
                        AGYStatusBanner(
                            text: "此服务器尚未启用新版账号与审批后端，请按部署文档更新服务端后再修改高级配置。",
                            icon: "exclamationmark.triangle.fill",
                            tint: NativeTheme.warning,
                            uiColor: .systemOrange
                        )
                    }

                    // 1. Model Selection
                    VStack(alignment: .leading, spacing: 10) {
                        AGYSectionHeader(title: "1 · 选择模型", badge: store.families.isEmpty ? nil : "\(store.families.count) 组")
                        VStack(spacing: 0) {
                            HStack {
                                Label("当前模型", systemImage: "cpu")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Picker("模型", selection: Binding(
                                    get: { store.baseModel },
                                    set: { value in
                                        selectionFeedback += 1
                                        Task { await store.setModel(value) }
                                    }
                                )) {
                                    ForEach(store.families) { family in
                                        Text(family.name).tag(family.id)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)

                            Divider().padding(.leading, 16).opacity(0.45)

                            Button { Task { await store.refreshModels() } } label: {
                                HStack {
                                    Label("刷新可用模型列表", systemImage: "arrow.clockwise")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(NativeTheme.accent)
                                    Spacer()
                                    if store.modelsLoading { ProgressView().controlSize(.small) }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.modelsLoading)
                        }
                        .agyCard(cornerRadius: 20)
                    }
                    .disabled(locked)
                    .opacity(locked ? 0.65 : 1)

                    // 2. Thinking Effort
                    VStack(alignment: .leading, spacing: 10) {
                        AGYSectionHeader(title: "2 · 思考强度")
                        VStack(alignment: .leading, spacing: 10) {
                            if let family = store.currentFamily, family.efforts != [""] {
                                Picker("思考强度", selection: Binding(
                                    get: { store.effort },
                                    set: { value in
                                        selectionFeedback += 1
                                        Task { await store.setThinking(value) }
                                    }
                                )) {
                                    ForEach(family.efforts, id: \.self) { Text(AGYThinking.title($0)).tag($0) }
                                }
                                .pickerStyle(.segmented)

                                Text("更高强度会投入更多推理步骤，适合复杂架构设计与疑难排查。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("当前模型未提供独立的思考强度选项。")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .agyCard(cornerRadius: 20)
                    }
                    .disabled(locked)
                    .opacity(locked ? 0.65 : 1)

                    // 3. Approval Policy
                    VStack(alignment: .leading, spacing: 10) {
                        AGYSectionHeader(title: "3 · 工具审批策略")
                        VStack(spacing: 10) {
                            if store.approvalMode == "legacy" {
                                Label("旧会话使用旧版策略，请在下方选择新的审批模式。", systemImage: "info.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(NativeTheme.warning)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4)
                            }
                            ForEach(AGYApprovalMode.allCases) { option in
                                let isSelected = store.approvalMode == option.rawValue
                                let tint: Color = option == .turbo ? NativeTheme.warning : NativeTheme.success
                                Button {
                                    selectionFeedback += 1
                                    Task { await store.configure(permission: option.rawValue) }
                                } label: {
                                    HStack(alignment: .top, spacing: 12) {
                                        Image(systemName: option == .turbo ? "bolt.fill" : "checkmark.shield.fill")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(tint)
                                            .frame(width: 34, height: 34)
                                            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(option.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text(option.detail)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }

                                        Spacer(minLength: 6)

                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(isSelected ? NativeTheme.accent : Color(uiColor: .tertiaryLabel))
                                    }
                                    .padding(14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .agyCard(
                                        cornerRadius: 18,
                                        border: isSelected ? NativeTheme.accent.opacity(0.65) : NativeTheme.border,
                                        lineWidth: isSelected ? 1.4 : 0.5
                                    )
                                }
                                .buttonStyle(AGYCardPressStyle())
                            }
                        }
                    }
                    .disabled(locked)
                    .opacity(locked ? 0.65 : 1)

                    // 4. Execution Mode
                    VStack(alignment: .leading, spacing: 10) {
                        AGYSectionHeader(title: "4 · 执行方式")
                        HStack(spacing: 10) {
                            executionModeCard(
                                id: "plan",
                                icon: "list.clipboard.fill",
                                title: "先做计划",
                                subtitle: "先梳理方案再修改",
                                tint: NativeTheme.thinking
                            )
                            executionModeCard(
                                id: "accept-edits",
                                icon: "hammer.fill",
                                title: "直接实施",
                                subtitle: "直接读写并执行",
                                tint: NativeTheme.accent
                            )
                        }
                    }
                    .disabled(locked)
                    .opacity(locked ? 0.65 : 1)

                    // 5. Workspace
                    VStack(alignment: .leading, spacing: 10) {
                        AGYSectionHeader(title: "5 · 工作空间")
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 12) {
                                AGYFileIconBadge(name: URL(fileURLWithPath: store.cwd).lastPathComponent, isDirectory: true, size: 36)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(URL(fileURLWithPath: store.cwd).lastPathComponent.isEmpty ? "默认工作区" : URL(fileURLWithPath: store.cwd).lastPathComponent)
                                        .font(.subheadline.weight(.semibold))
                                    Text(store.cwd)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(14)

                            Divider().padding(.leading, 62).opacity(0.45)

                            NavigationLink {
                                AGYWorkspacePicker()
                            } label: {
                                HStack {
                                    Text("浏览并选择项目目录")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(store.selected == nil ? NativeTheme.accent : .secondary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .disabled(store.selected != nil || store.busy)
                        }
                        .agyCard(cornerRadius: 20)

                        Text(store.selected != nil
                             ? "当前处于已有会话中，工作目录仅在新建对话时可更改。"
                             : "主动修改的配置会自动按服务器与账号独立记忆，供新对话沿用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .background(NativeTheme.canvas.ignoresSafeArea())
            .navigationTitle("模型与任务配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sensoryFeedback(.selection, trigger: selectionFeedback)
            .task { await store.refreshModels() }
        }
    }

    private func executionModeCard(id: String, icon: String, title: String, subtitle: String, tint: Color) -> some View {
        let isSelected = store.mode == id
        return Button {
            selectionFeedback += 1
            Task { await store.configure(agentMode: id) }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: icon)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tint)
                        .frame(width: 32, height: 32)
                        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(isSelected ? NativeTheme.accent : Color(uiColor: .tertiaryLabel))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .agyCard(
                cornerRadius: 18,
                border: isSelected ? NativeTheme.accent.opacity(0.65) : NativeTheme.border,
                lineWidth: isSelected ? 1.4 : 0.5
            )
        }
        .buttonStyle(AGYCardPressStyle())
    }
}

struct AGYApprovalCard: View {
    let request: AGYApproval
    @EnvironmentObject private var store: AGYStore
    @State private var decisionFeedback = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = Int(ceil(request.expiresAt - context.date.timeIntervalSince1970))
            let expired = remaining <= 0

            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NativeTheme.warning)
                        .frame(width: 34, height: 34)
                        .background(NativeTheme.warning.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("等待审批")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NativeTheme.warning)
                        Text(request.tool)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                    }

                    Spacer(minLength: 6)

                    Text(expired ? "已到期" : "剩余 \(remaining)s")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(expired ? NativeTheme.danger : NativeTheme.warning)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background((expired ? NativeTheme.danger : NativeTheme.warning).opacity(0.14), in: Capsule())
                        .contentTransition(.numericText())
                }

                if !request.parameters["CommandLine"].string.isEmpty {
                    NativeSelectableText(text: request.parameters["CommandLine"].string, style: .monospacedCallout, markdown: false)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(NativeTheme.codeSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(NativeTheme.border, lineWidth: 0.5))
                } else if let path = ["AbsolutePath", "TargetFile", "path", "Url"].map({ request.parameters[$0].string }).first(where: { !$0.isEmpty }) {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.text")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        NativeSelectableText(text: path, style: .monospacedCaption, markdown: false)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(NativeTheme.codeSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                Text("仅本次工具执行会获得授权，不会记住为始终允许。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                DisclosureGroup("查看完整操作参数") {
                    NativeSelectableText(text: request.parameters.pretty, style: .monospacedCaption, markdown: false)
                        .padding(.top, 6)
                }
                .font(.caption.weight(.medium))

                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button(role: .destructive) {
                            decisionFeedback += 1
                            Task { await store.answer(request, allow: false) }
                        } label: {
                            Label("拒绝", systemImage: "xmark")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.glass)
                        .tint(NativeTheme.danger)

                        Button {
                            decisionFeedback += 1
                            Task { await store.answer(request, allow: true) }
                        } label: {
                            Label("仅允许本次", systemImage: "checkmark")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.glassProminent)
                    }
                    .controlSize(.regular)
                    .disabled(store.approvalBusy || expired)
                }
            }
            .padding(16)
            .agyCard(cornerRadius: 22, border: NativeTheme.warning.opacity(0.55), lineWidth: 1.1)
            .sensoryFeedback(.impact(weight: .medium), trigger: decisionFeedback)
        }
    }
}

struct AGYHistory: View {
    @EnvironmentObject private var store: AGYStore
    @State private var search = ""
    @State private var renaming: AGYSession?
    @State private var newName = ""
    @State private var deleting: AGYSession?

    private static let isoFormatter = ISO8601DateFormatter()

    private var filtered: [AGYSession] {
        store.sessions.filter {
            search.isEmpty || $0.name.localizedStandardContains(search) || $0.cwd.localizedStandardContains(search)
        }
    }

    private var groups: [NativeSessionHistory.Group] {
        let rows = filtered.map {
            PiSession(
                id: $0.id,
                cwd: $0.cwd,
                name: $0.name,
                firstMessage: nil,
                modified: Self.isoFormatter.string(from: Date(timeIntervalSince1970: $0.modified)),
                relation: nil
            )
        }
        return NativeSessionHistory.groups(rows)
    }

    var body: some View {
        let list = filtered
        let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        NavigationStack {
            List {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.sessions) { entry in
                            if let s = byID[entry.id] {
                                Button {
                                    store.tab = 0
                                    Task { await store.select(s.id) }
                                } label: {
                                    HStack(spacing: 12) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .fill((s.running || store.selected?.id == s.id ? NativeTheme.accent : Color.secondary).opacity(0.11))
                                                .frame(width: 36, height: 36)
                                            Image(systemName: s.running ? "bolt.horizontal.circle.fill" : "bubble.left.and.text.bubble.right.fill")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(s.running || store.selected?.id == s.id ? NativeTheme.accent : .secondary)
                                                .symbolEffect(.pulse, isActive: s.running)
                                        }

                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                Text(s.name.isEmpty ? "未命名对话" : s.name)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(NativeTheme.text)
                                                    .lineLimit(2)
                                                if s.running {
                                                    Text("运行中")
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(NativeTheme.accent)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 1.5)
                                                        .background(NativeTheme.accent.opacity(0.13), in: Capsule())
                                                } else if store.selected?.id == s.id {
                                                    Text("当前")
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(NativeTheme.success)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 1.5)
                                                        .background(NativeTheme.success.opacity(0.13), in: Capsule())
                                                }
                                            }
                                            HStack(spacing: 5) {
                                                Image(systemName: "folder")
                                                    .font(.system(size: 10))
                                                Text(URL(fileURLWithPath: s.cwd).lastPathComponent)
                                                Text("·")
                                                Text(AGYRelativeTime.format(s.modified))
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        }

                                        Spacer(minLength: 4)

                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .tint(.primary)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("删除", role: .destructive) { deleting = s }
                                        .disabled(s.running)
                                    Button("重命名") { renaming = s; newName = s.name }
                                        .tint(NativeTheme.accent)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text(group.title)
                            Spacer()
                            Text("\(group.sessions.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("历史对话")
            .searchable(text: $search, prompt: "搜索名称或目录")
            .refreshable { await store.reload() }
            .overlay {
                if filtered.isEmpty {
                    if !search.isEmpty {
                        ContentUnavailableView.search(text: search)
                    } else {
                        ContentUnavailableView(
                            "还没有对话",
                            systemImage: "bubble.left.and.bubble.right",
                            description: Text("在对话页发送第一条消息即可自动保存历史。")
                        )
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await store.reload() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新历史")
                }
            }
            .alert("重命名对话", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("对话名称", text: $newName)
                Button("保存") {
                    if let s = renaming { Task { await store.rename(s, name: newName) } }
                    renaming = nil
                }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("取消", role: .cancel) { renaming = nil }
            }
            .confirmationDialog("删除此对话？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let s = deleting { Task { await store.delete(s) } }
                    deleting = nil
                }
            } message: {
                Text("删除 App 网关中的历史记录；不会删除 AGY 自己保存的原始会话。")
            }
        }
    }
}

struct AGYSettings: View {
    @EnvironmentObject private var store: AGYStore
    @State private var disconnect = false
    @AppStorage("nativeOutputMode") private var settingsOutputMode = NativeOutputMode.steps.rawValue

    private var connectionTint: Color {
        if store.connection.contains("中断") || store.connection.contains("失败") { return NativeTheme.danger }
        if store.connection.contains("等待") { return NativeTheme.warning }
        return NativeTheme.success
    }

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        NativeAGYLogo(size: 36)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("AGY 服务器")
                                    .font(.headline)
                                AGYBadgePill(icon: "circle.fill", text: store.connection, tint: connectionTint, prominent: true)
                            }
                            Text(store.storedURL.isEmpty ? "未配置地址" : store.storedURL)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4)

                    if !store.roots.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("已授权工作目录")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(store.roots, id: \.self) { root in
                                HStack(spacing: 6) {
                                    Image(systemName: "folder.fill")
                                        .font(.caption2)
                                        .foregroundStyle(NativeTheme.accent)
                                    Text(root)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("连接状态")
                }

                Section {
                    NavigationLink {
                        AGYLimitsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "chart.bar.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(NativeTheme.accent.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("账户额度")
                                    .font(.body)
                                Text("查看模型剩余配额与重置倒计时")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                AGYLiveActivitySettings(activity: store.liveActivity)

                Section {
                    Picker("展示方式", selection: $settingsOutputMode) {
                        ForEach(NativeOutputMode.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Text("“思考与执行”会将推理过程与工具步骤分区折叠，完成后自动收起，仅保留最终结论展开。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("输出展示")
                }

                Section {
                    Text("Google 账号在服务器独立配置中登录；更换账号后会重新读取模型和额度，并自动隔离历史记录与本地草稿。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("账号隔离")
                }

                Section {
                    LabeledContent("版本", value: appVersion)
                    Text("原生 iOS 26 SwiftUI 客户端，针对 Liquid Glass 交互与长文工程任务优化。切到后台后服务器任务继续执行，返回前台自动同步。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("关于 AGY")
                }

                Section {
                    Button(role: .destructive) {
                        disconnect = true
                    } label: {
                        HStack {
                            Spacer()
                            Label("断开并清除本机连接", systemImage: "rectangle.portrait.and.arrow.right")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .confirmationDialog("断开连接？", isPresented: $disconnect, titleVisibility: .visible) {
                Button("断开连接", role: .destructive) { store.disconnect() }
            } message: {
                Text("服务器上的会话与正在执行的任务会保留，仅清除本机钥匙串与本地缓存。")
            }
        }
    }
}

struct AGYLiveActivitySettings: View {
    @ObservedObject var activity: AGYLiveActivity
    @EnvironmentObject private var store: AGYStore

    var body: some View {
        Section {
            Toggle(isOn: $activity.enabled) {
                HStack(spacing: 12) {
                    Image(systemName: "platter.filled.top.iphone")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(NativeTheme.thinking.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("任务实时活动")
                }
            }
            Toggle(isOn: $activity.previews) {
                HStack(spacing: 12) {
                    Image(systemName: "eye.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(NativeTheme.success.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("显示任务标题和进展")
                }
            }
            .disabled(!activity.enabled)

            if !activity.available {
                Label("请在 iPhone 系统设置中允许 AGY 的实时活动权限。", systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(NativeTheme.warning)
            }

            Text("进展到达即更新，运行时每 8 秒核对状态；切到后台后在系统允许的短时间内继续刷新。默认隐藏具体任务正文以保护隐私。")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let issue = activity.issue {
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(NativeTheme.warning)
            }
        } header: {
            Text("锁屏与灵动岛")
        }
        .onChange(of: activity.enabled) { _, _ in store.updateLiveActivity() }
        .onChange(of: activity.previews) { _, _ in store.updateLiveActivity() }
    }
}
