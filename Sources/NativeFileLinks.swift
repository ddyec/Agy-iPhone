import SwiftUI

struct NativeFileLinks: View {
    let text: String
    @Environment(\.openURL) private var openURL
    @Environment(\.nativeWorkspace) private var cwd

    var body: some View {
        let links = NativeDownloadLinks.files(in: text, cwd: cwd)
        if !links.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(links, id: \.absoluteString) { url in
                    if NativeMediaReferences.isImage(url) {
                        NativeMediaPreview(url: url)
                    } else {
                        let name = url.lastPathComponent.isEmpty ? "下载文件" : url.lastPathComponent
                        Button { openURL(url) } label: {
                            HStack(spacing: 11) {
                                AGYFileIconBadge(name: name, isDirectory: false, size: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name)
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text("点击下载并预览")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(NativeTheme.accent)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(NativeTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(NativeTheme.border, lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(AGYCardPressStyle())
                        .accessibilityLabel("下载 " + name)
                    }
                }
            }
        }
    }
}

private struct NativeWorkspaceKey: EnvironmentKey { static let defaultValue = "" }
extension EnvironmentValues {
    var nativeWorkspace: String {
        get { self[NativeWorkspaceKey.self] }
        set { self[NativeWorkspaceKey.self] = newValue }
    }
}

private struct NativeSessionKey: EnvironmentKey { static let defaultValue = "" }
extension EnvironmentValues {
    var nativeSessionID: String {
        get { self[NativeSessionKey.self] }
        set { self[NativeSessionKey.self] = newValue }
    }
}
