import SwiftUI
import QuickLook
import UniformTypeIdentifiers

struct PreviewDocument: Identifiable { let id = UUID(); let url: URL }

private struct InlineTextPreview: Equatable, Sendable {
    let content: String
    let isMarkdown: Bool
    let isMonospaced: Bool
}

private enum NativeDownloadedTextLoader {
    static let extensions: Set<String> = [
        "txt", "md", "markdown", "json", "swift", "py", "js", "ts", "tsx", "jsx",
        "yaml", "yml", "toml", "xml", "css", "sh", "bash", "zsh", "log", "csv", "plist", "ini", "conf"
    ]

    static func supports(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    static func load(for url: URL) -> InlineTextPreview? {
        let ext = url.pathExtension.lowercased()
        guard extensions.contains(ext) else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= 512 * 1024,
              let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else { return nil }
        let isMarkdown = ext == "md" || ext == "markdown"
        let isCode = !isMarkdown && ext != "txt"
        return InlineTextPreview(content: content, isMarkdown: isMarkdown, isMonospaced: isCode)
    }
}

struct NativeDownloadedFile: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var saved: String?
    @State private var issue: String?
    @State private var exportSuccessCount = 0
    @State private var textPreview: InlineTextPreview?
    @State private var previewChecked = false

    private var fileSizeText: String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let preview = textPreview {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 10) {
                                AGYFileIconBadge(name: url.lastPathComponent, isDirectory: false, size: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(fileSizeText)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(12)
                            .agyCard(cornerRadius: 16)

                            NativeSelectableText(
                                text: preview.content,
                                style: preview.isMonospaced ? .monospacedCallout : .callout,
                                markdown: preview.isMarkdown,
                                richProse: preview.isMarkdown
                            )
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .agyCard(cornerRadius: 18)
                        }
                        .padding(16)
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .scrollEdgeEffectStyle(.soft, for: .bottom)
                    .background(NativeTheme.canvas.ignoresSafeArea())
                } else if !previewChecked && NativeDownloadedTextLoader.supports(url) {
                    ProgressView("正在载入预览…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(NativeTheme.canvas.ignoresSafeArea())
                } else if QLPreviewController.canPreview(url as NSURL) {
                    NativeQuickLook(url: url)
                } else {
                    VStack(spacing: 16) {
                        AGYFileIconBadge(name: url.lastPathComponent, isDirectory: false, size: 68)
                        VStack(spacing: 6) {
                            Text(url.lastPathComponent)
                                .font(.headline)
                                .multilineTextAlignment(.center)
                            Text("已下载到本地（\(fileSizeText)）")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text("此文件格式暂不支持系统 Quick Look 预览，可直接存储到任意文件夹或分享给其他 App。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(NativeTheme.canvas)
                }
            }
            .navigationTitle(url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("分享文件")
                }
            }
            .task(id: url) {
                previewChecked = false
                let target = url
                let loaded = await Task.detached(priority: .userInitiated) {
                    NativeDownloadedTextLoader.load(for: target)
                }.value
                textPreview = loaded
                previewChecked = true
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    if let saved {
                        Label(saved, systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(NativeTheme.success)
                            .textSelection(.enabled)
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(NativeTheme.danger)
                            .textSelection(.enabled)
                    }

                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            Button {
                                saved = nil
                                issue = nil
                                guard FileManager.default.fileExists(atPath: url.path) else {
                                    issue = NativeLocalFileError.missingSource.localizedDescription
                                    return
                                }
                                exporting = true
                            } label: {
                                Label("存储到文件", systemImage: "folder.badge.plus")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)

                            ShareLink(item: url) {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.large)
                        }
                    }

                    Text("本机备份：文件 App → 我的 iPhone → AGY → 下载")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            .sensoryFeedback(.success, trigger: exportSuccessCount)
            .sheet(isPresented: $exporting) {
                NativeExportPicker(sourceURL: url) { exportedURL in
                    exporting = false
                    guard let exportedURL else { return }
                    saved = "已保存到文件：" + exportedURL.lastPathComponent
                    issue = nil
                    exportSuccessCount += 1
                }
            }
        }
    }
}

private struct NativeExportPicker: UIViewControllerRepresentable {
    let sourceURL: URL
    let onComplete: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onComplete: onComplete) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Use native export-as-copy so users can save directly into any Files location
        // (including top-level On My iPhone, iCloud Drive, USB, SMB, and third-party providers)
        // with optional renaming while preserving the local backup in AGY/下载.
        let picker = UIDocumentPickerViewController(forExporting: [sourceURL], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onComplete: (URL?) -> Void
        init(onComplete: @escaping (URL?) -> Void) { self.onComplete = onComplete }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onComplete(urls.first) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onComplete(nil) }
    }
}

struct AGYLocalDownloads: View {
    @Environment(AGYStore.self) private var store
    @State private var files: [NativeLocalFileEntry] = []
    @State private var loading = false
    @State private var requestID = UUID()
    @State private var preview: PreviewDocument?
    @State private var issue: String?

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "iphone.and.arrow.forward.inward")
                        .font(.title3)
                        .foregroundStyle(NativeTheme.accent)
                        .frame(width: 34, height: 34)
                        .background(NativeTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("文件 App → 我的 iPhone → AGY → 下载")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(files.isEmpty ? "下载的产物会自动保存在这里" : "共 \(files.count) 个本地文件，向左滑动可删除")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(NativeTheme.danger)
                }
            }

            if !files.isEmpty {
                Section("已下载文件") {
                    ForEach(files) { file in
                        Button { preview = PreviewDocument(url: file.url) } label: {
                            HStack(spacing: 12) {
                                AGYFileIconBadge(name: file.name, isDirectory: false, size: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(NativeTheme.text)
                                        .lineLimit(2)
                                    Text(AGYFilePresentation.metadataLine(
                                        directory: false,
                                        size: file.size,
                                        modified: file.modifiedTimestamp
                                    ))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .tint(.primary)
                        .swipeActions(edge: .trailing) {
                            Button("删除", role: .destructive) {
                                deleteFile(file)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if loading && files.isEmpty && issue == nil {
                ProgressView("正在读取本机下载…")
            } else if files.isEmpty && issue == nil {
                ContentUnavailableView(
                    "尚无本机下载",
                    systemImage: "arrow.down.doc",
                    description: Text("在对话或文件页点击任意产物即可下载到这里离线查看。")
                )
            }
        }
        .navigationTitle("本机已下载")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $preview) { NativeDownloadedFile(url: $0.url) }
    }

    @MainActor private func load() async {
        #if DEBUG
        if store.snapshotMode && !store.snapshotMockDownloads.isEmpty {
            files = NativeLocalFileStore.entries(for: store.snapshotMockDownloads)
            issue = nil
            loading = false
            return
        }
        #endif
        let token = UUID()
        requestID = token
        loading = true
        defer { if requestID == token { loading = false } }
        do {
            let loaded = try await NativeLocalFileStore.listEntriesAsync()
            guard !Task.isCancelled, requestID == token else { return }
            files = loaded
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, requestID == token else { return }
            issue = error.localizedDescription
        }
    }

    private func deleteFile(_ file: NativeLocalFileEntry) {
        Task {
            do {
                try await NativeLocalFileStore.deleteAsync(at: file.url)
                files.removeAll { $0.id == file.id }
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

private struct NativeQuickLook: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
