import SwiftUI
import PhotosUI

struct AGYFiles: View {
    @Environment(AGYStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var picking = false

    @State private var scope = "workspace"
    @State private var path = ""
    @State private var listing: AGYFileListing?
    @State private var visibleEntries: [AGYFileEntry] = []
    @State private var search = ""
    @State private var showHidden = false
    @State private var newest = false
    @State private var loading = false
    @State private var working = false
    @State private var status = ""
    @State private var issue: String?
    @State private var preview: PreviewDocument?
    @State private var picker: AGYAttachmentPicker?
    @State private var requestID = UUID()
    @State private var mentionFeedback = 0

    private var context: String {
        store.accountProfile + ":" + (store.selectedSessionID ?? "new") + ":" + store.cwd
    }

    private var pathSegments: [String] {
        path.split(separator: "/").map(String.init)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    scopeControls

                    if !picking {
                        NavigationLink {
                            AGYLocalDownloads()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(NativeTheme.accent)
                                    .frame(width: 36, height: 36)
                                    .background(NativeTheme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("本机已下载")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("查看保存到此 iPhone 的离线产物")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .agyCard(cornerRadius: 18)
                        }
                        .buttonStyle(AGYCardPressStyle())
                    }

                    breadcrumbAndActions

                    if working {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(status.isEmpty ? "正在处理…" : status)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .agyCard(cornerRadius: 16)
                    }

                    if let issue {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(NativeTheme.danger)
                                Text(issue)
                                    .font(.footnote)
                                    .foregroundStyle(NativeTheme.danger)
                            }
                            Button("重新加载") { Task { await load() } }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .agyCard(cornerRadius: 16, fill: NativeTheme.danger.opacity(0.08), border: NativeTheme.danger.opacity(0.28))
                    }

                    if loading {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在读取文件目录…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                        .agyCard(cornerRadius: 20)
                    } else if visibleEntries.isEmpty, issue == nil {
                        emptyStateView
                    } else if !visibleEntries.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            AGYSectionHeader(
                                title: path.isEmpty ? scopeTitle : pathSegments.last ?? scopeTitle,
                                badge: "\(visibleEntries.count) 项"
                            )

                            LazyVStack(spacing: 0) {
                                ForEach(Array(visibleEntries.enumerated()), id: \.element.id) { index, entry in
                                    fileRow(entry)
                                    if index + 1 < visibleEntries.count {
                                        Divider()
                                            .padding(.leading, 62)
                                            .opacity(0.45)
                                    }
                                }
                            }
                            .agyCard(cornerRadius: 20)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .background(NativeTheme.canvas.ignoresSafeArea())
            .disabled(working)
            .searchable(text: $search, prompt: "搜索当前文件夹")
            .navigationTitle(picking ? "@ 引用文件或文件夹" : "文件")
            .navigationBarTitleDisplayMode(picking ? .inline : .large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Toggle("显示隐藏文件", isOn: $showHidden)
                        Toggle("最近修改优先", isOn: $newest)
                    } label: {
                        Image(systemName: (showHidden || newest) ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("排序与筛选")

                    Menu {
                        Button("从文件上传", systemImage: "doc.badge.arrow.up") { picker = .files }
                        Button("从相册上传", systemImage: "photo") { picker = .photos }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(working || store.busy || store.pending != nil)
                    .accessibilityLabel("上传文件或照片")
                }

                if picking {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: mentionFeedback)
            .refreshable { await load() }
            .task(id: context) { path = ""; updateListing(nil); await load() }
            .onChange(of: scope) { _, _ in path = ""; updateListing(nil); Task { await load() } }
            .onChange(of: search) { _, _ in refreshVisibleEntries() }
            .onChange(of: showHidden) { _, _ in refreshVisibleEntries() }
            .onChange(of: newest) { _, _ in refreshVisibleEntries() }
            .sheet(item: $preview) { NativeDownloadedFile(url: $0.url) }
            .sheet(item: $picker) { selection in
                if selection == .files {
                    NativeDocumentPicker { urls in picker = nil; Task { await uploadFiles(urls) } }
                } else {
                    NativePhotoPicker(limit: 8) { photos in picker = nil; Task { await uploadPhotos(photos) } }
                }
            }
        }
    }
    private func updateListing(_ newListing: AGYFileListing?) {
        listing = newListing
        refreshVisibleEntries()
    }

    private func refreshVisibleEntries() {
        guard let entries = listing?.entries else {
            visibleEntries = []
            return
        }
        visibleEntries = AGYFilePresentation.visibleEntries(
            entries,
            showHidden: showHidden,
            search: search,
            newest: newest
        )
    }

    private var scopeTitle: String {
        switch scope {
        case "uploads": return "已上传文件"
        case "artifacts": return "AGY 会话产物"
        default: return "工作区目录"
        }
    }

    private var scopeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("文件来源", selection: $scope) {
                Text("工作区").tag("workspace")
                Text("已上传").tag("uploads")
                Text("AGY 产物").tag("artifacts")
            }
            .pickerStyle(.segmented)

            if scope == "artifacts" {
                Label("这里显示当前会话的 AGY 产物；项目目录中的文件请切换到“工作区”查看。", systemImage: "sparkles")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            } else if scope == "uploads" {
                Label("上传的文件会保留在当前会话上传区，点击 @ 即可直接引用，不会自动触发发送。", systemImage: "tray.and.arrow.up")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
    }

    private var breadcrumbAndActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button {
                        if !path.isEmpty {
                            path = ""
                            Task { await load() }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "house.fill")
                                .font(.caption2)
                            Text(rootDisplayName)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(path.isEmpty ? NativeTheme.accent : .primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(path.isEmpty ? NativeTheme.accent.opacity(0.13) : NativeTheme.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(path.isEmpty ? NativeTheme.accent.opacity(0.3) : NativeTheme.border, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)

                    ForEach(Array(pathSegments.enumerated()), id: \.offset) { idx, segment in
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)

                        let isLast = idx == pathSegments.count - 1
                        Button {
                            guard !isLast else { return }
                            path = pathSegments.prefix(idx + 1).joined(separator: "/")
                            Task { await load() }
                        } label: {
                            Text(segment)
                                .font(.caption.weight(isLast ? .semibold : .medium))
                                .foregroundStyle(isLast ? NativeTheme.accent : .primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(isLast ? NativeTheme.accent.opacity(0.13) : NativeTheme.surface, in: Capsule())
                                .overlay(Capsule().strokeBorder(isLast ? NativeTheme.accent.opacity(0.3) : NativeTheme.border, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 1)
            }

            if scope == "workspace" {
                HStack(spacing: 8) {
                    if !path.isEmpty {
                        Button {
                            path = pathSegments.dropLast().joined(separator: "/")
                            Task { await load() }
                        } label: {
                            Label("上一级", systemImage: "arrow.up")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }

                    Button {
                        mentionFeedback += 1
                        referenceCurrentFolder()
                    } label: {
                        Label("引用当前文件夹", systemImage: "at")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .tint(NativeTheme.accent)
                    .controlSize(.small)
                    .disabled(listing == nil || working || store.busy || store.pending != nil)

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var rootDisplayName: String {
        if scope == "uploads" { return "已上传" }
        if scope == "artifacts" { return "产物" }
        let leaf = URL(fileURLWithPath: store.cwd).lastPathComponent
        return leaf.isEmpty || leaf == "/" ? "工作区" : leaf
    }

    @ViewBuilder private var emptyStateView: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search)
                .padding(.top, 24)
        } else if store.selectedSessionID == nil && scope != "workspace" {
            ContentUnavailableView(
                scope == "uploads" ? "尚未创建会话上传区" : "尚无会话产物",
                systemImage: scope == "uploads" ? "tray.and.arrow.up" : "sparkles",
                description: Text(scope == "uploads"
                    ? "点击右上角 + 可上传文件并自动关联会话，或先打开已有对话。"
                    : "选择已有对话后，AGY 生成的产物文件会显示在这里。")
            )
            .padding(.top, 24)
        } else {
            ContentUnavailableView(
                "当前文件夹为空",
                systemImage: "folder",
                description: Text("点击右上角 + 上传文件，或切换到其他目录。")
            )
            .padding(.top, 24)
        }
    }

    private func fileRow(_ entry: AGYFileEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                if entry.directory { enter(entry) } else { Task { await download(entry) } }
            } label: {
                HStack(spacing: 12) {
                    AGYFileIconBadge(name: entry.name, isDirectory: entry.directory, size: 36)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(AGYFilePresentation.metadataLine(directory: entry.directory, size: entry.size, modified: entry.modified))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    if entry.directory {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                mentionFeedback += 1
                choose(entry)
            } label: {
                Text("@")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(NativeTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(NativeTheme.accent.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.directory ? "引用整个文件夹 " + entry.name : "引用文件 " + entry.name)
            .disabled(store.busy || store.pending != nil || working)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contextMenu {
            Button(entry.directory ? "@ 引用整个文件夹" : "@ 引用此文件", systemImage: "at") {
                mentionFeedback += 1
                choose(entry)
            }
            if !entry.directory {
                Button("下载并预览", systemImage: "arrow.down.doc") {
                    Task { await download(entry) }
                }
            }
        }
    }

    private func enter(_ entry: AGYFileEntry) {
        path = [path, entry.name].filter { !$0.isEmpty }.joined(separator: "/")
        search = ""
        Task { await load() }
    }

    private func choose(_ entry: AGYFileEntry) {
        let label = AGYFilePresentation.label(scope: scope, folder: path, name: entry.name, directory: entry.directory)
        store.reference(AGYFileEntry(name: label, path: entry.path, directory: entry.directory, size: entry.size, modified: entry.modified))
        if picking { dismiss() }
    }

    private func referenceCurrentFolder() {
        guard let listing, !listing.root.isEmpty else { return }
        let url = URL(fileURLWithPath: listing.root).appendingPathComponent(path)
        let entry = AGYFileEntry(name: path.isEmpty ? "工作区/" : path + "/", path: url.path, directory: true, size: 0, modified: 0)
        store.reference(entry)
        if picking { dismiss() }
    }

    @MainActor private func load() async {
        #if DEBUG
        if store.snapshotMode, let mock = store.snapshotMockListing {
            updateListing(mock)
            loading = false
            issue = nil
            return
        }
        #endif
        guard let api = store.api else { return }
        guard store.fileBrowserReady else {
            issue = "请配套部署本包 1.3.0 网关后，再使用文件管理和目录引用。"
            return
        }
        let token = UUID(), original = context, source = scope, folder = path
        requestID = token; loading = true; issue = nil
        defer { if requestID == token { loading = false } }
        do {
            let result: AGYFileListing
            if let sid = store.selectedSessionID {
                result = try await api.json("sessions/\(sid)/entries", query: ["scope": source, "path": folder])
            } else if source == "workspace" {
                result = try await api.json("workspace", query: ["cwd": store.cwd, "path": folder])
            } else {
                updateListing(nil); return
            }
            guard requestID == token, context == original, scope == source, path == folder else { return }
            updateListing(result)
        } catch {
            if requestID == token, context == original, !error.isBenignCancellation {
                updateListing(nil)
                issue = error.localizedDescription
            }
        }
    }

    @MainActor private func download(_ entry: AGYFileEntry) async {
        guard !working, let api = store.api else { return }
        working = true; status = "正在下载 " + entry.name; issue = nil
        let original = store.accountProfile
        defer { working = false }
        do {
            let sid = try await store.prepareFileSession()
            let result = try await api.download(entry.path, sessionID: sid, name: entry.name)
            guard original == store.accountProfile, store.selectedSessionID == sid else { return }
            preview = PreviewDocument(url: result)
        } catch {
            if !error.isBenignCancellation {
                issue = error.localizedDescription
            }
        }
    }

    @MainActor private func uploadFiles(_ urls: [URL]) async {
        await uploadBatch(count: urls.count) { index in
            try await Task.detached { try NativeAttachmentReader.read(urls[index]) }.value
        }
    }

    @MainActor private func uploadPhotos(_ photos: [PHPickerResult]) async {
        await uploadBatch(count: photos.count) { index in
            try await NativePhotoImport.load(photos[index])
        }
    }

    @MainActor private func uploadBatch(count: Int, read: (Int) async throws -> ImportedAttachment) async {
        guard count > 0, !working, let api = store.api else { return }
        guard count <= 8 else { issue = AttachmentImportError.limit.localizedDescription; return }
        working = true; issue = nil
        let original = store.accountProfile
        defer { working = false; status = "" }
        var completed = 0
        do {
            let sid = try await store.prepareFileSession()
            for index in 0..<count {
                guard original == store.accountProfile, store.selectedSessionID == sid else { throw CancellationError() }
                status = "正在上传 \(index + 1)/\(count)"
                let attachment = try await read(index)
                guard original == store.accountProfile, store.selectedSessionID == sid else { throw CancellationError() }
                let _ = try await api.upload(attachment, sessionID: sid)
                completed += 1
            }
            guard original == store.accountProfile, store.selectedSessionID == sid else { return }
            scope = "uploads"; path = ""; await load()
        } catch {
            if original == store.accountProfile {
                scope = "uploads"; path = ""; await load()
                issue = "已上传 \(completed)/\(count) 个文件。" + error.localizedDescription
            }
        }
    }
}

struct AGYWorkspacePicker: View {
    @Environment(AGYStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var root = ""
    @State private var path = ""
    @State private var listing: AGYFileListing?
    @State private var issue: String?
    @State private var token = UUID()
    @State private var initialized = false

    private var pathSegments: [String] {
        path.split(separator: "/").map(String.init)
    }

    private var selectedFullPath: String {
        guard let listing else { return root.isEmpty ? store.cwd : root }
        return URL(fileURLWithPath: listing.root).appendingPathComponent(listing.path).path
    }

    private var directories: [AGYFileEntry] {
        (listing?.entries ?? [])
            .filter(\.directory)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.roots.count > 1 {
                    VStack(alignment: .leading, spacing: 6) {
                        AGYSectionHeader(title: "根目录")
                        Picker("工作区", selection: $root) {
                            ForEach(store.roots, id: \.self) { value in
                                Text(URL(fileURLWithPath: value).lastPathComponent).tag(value)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button {
                            if !path.isEmpty { path = ""; Task { await load() } }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "externaldrive.fill")
                                    .font(.caption2)
                                Text(URL(fileURLWithPath: root).lastPathComponent.isEmpty ? "工作区" : URL(fileURLWithPath: root).lastPathComponent)
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(path.isEmpty ? NativeTheme.accent : .primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(path.isEmpty ? NativeTheme.accent.opacity(0.13) : NativeTheme.surface, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        ForEach(Array(pathSegments.enumerated()), id: \.offset) { idx, segment in
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                            let isLast = idx == pathSegments.count - 1
                            Button {
                                guard !isLast else { return }
                                path = pathSegments.prefix(idx + 1).joined(separator: "/")
                                Task { await load() }
                            } label: {
                                Text(segment)
                                    .font(.caption.weight(isLast ? .semibold : .medium))
                                    .foregroundStyle(isLast ? NativeTheme.accent : .primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(isLast ? NativeTheme.accent.opacity(0.13) : NativeTheme.surface, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let issue {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(issue)
                            .font(.footnote)
                            .foregroundStyle(NativeTheme.danger)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .agyCard(cornerRadius: 16, fill: NativeTheme.danger.opacity(0.08), border: NativeTheme.danger.opacity(0.28))
                }

                if directories.isEmpty && issue == nil {
                    ContentUnavailableView(
                        "此目录下没有子文件夹",
                        systemImage: "folder",
                        description: Text("可以直接点击下方按钮使用当前目录作为工作空间。")
                    )
                    .padding(.top, 28)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        AGYSectionHeader(title: "子文件夹", badge: "\(directories.count)")
                        VStack(spacing: 0) {
                            ForEach(Array(directories.enumerated()), id: \.element.id) { index, entry in
                                Button {
                                    path = [path, entry.name].filter { !$0.isEmpty }.joined(separator: "/")
                                    Task { await load() }
                                } label: {
                                    HStack(spacing: 12) {
                                        AGYFileIconBadge(name: entry.name, isDirectory: true, size: 36)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                            Text(AGYFilePresentation.metadataLine(directory: true, size: entry.size, modified: entry.modified))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 4)
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if index + 1 < directories.count {
                                    Divider().padding(.leading, 62).opacity(0.45)
                                }
                            }
                        }
                        .agyCard(cornerRadius: 20)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .background(NativeTheme.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .font(.caption)
                        .foregroundStyle(NativeTheme.accent)
                    Text(selectedFullPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                Button {
                    guard let listing, store.selectedSessionID == nil else { return }
                    store.chooseWorkspace(URL(fileURLWithPath: listing.root).appendingPathComponent(listing.path).path)
                    dismiss()
                } label: {
                    Label("使用此文件夹", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(listing == nil || store.selectedSessionID != nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
        .navigationTitle("选择项目文件夹")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !initialized {
                initialized = true
                resolveInitialRootAndPath()
            }
            await load()
        }
        .onChange(of: root) { oldValue, _ in
            if initialized && !oldValue.isEmpty {
                path = ""
                Task { await load() }
            }
        }
    }

    private func resolveInitialRootAndPath() {
        let current = store.cwd
        if let matchedRoot = store.roots.first(where: { current == $0 || current.hasPrefix($0 + "/") }) {
            root = matchedRoot
            if current.count > matchedRoot.count + 1 {
                path = String(current.dropFirst(matchedRoot.count + 1))
            } else {
                path = ""
            }
        } else {
            root = store.roots.first ?? ""
            path = ""
        }
    }

    @MainActor private func load() async {
        #if DEBUG
        if store.snapshotMode, let mock = store.snapshotMockListing {
            listing = mock
            issue = nil
            return
        }
        #endif
        guard let api = store.api, !root.isEmpty else { return }
        let current = UUID(); token = current; listing = nil; issue = nil
        do {
            let result: AGYFileListing = try await api.json("workspace", query: ["cwd": root, "path": path])
            if token == current { listing = result }
        } catch {
            if token == current && !error.isBenignCancellation { issue = error.localizedDescription }
        }
    }
}
