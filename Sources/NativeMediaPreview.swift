import SwiftUI
import UIKit
import ImageIO
import WebKit
import SwiftDraw

private struct NativeMediaRunningKey: EnvironmentKey { static let defaultValue = false }
private struct NativeMediaAPIKey: EnvironmentKey { static let defaultValue: AGYAPI? = nil }
extension EnvironmentValues {
    var nativeMediaRunning: Bool {
        get { self[NativeMediaRunningKey.self] }
        set { self[NativeMediaRunningKey.self] = newValue }
    }
    var nativeMediaAPI: AGYAPI? {
        get { self[NativeMediaAPIKey.self] }
        set { self[NativeMediaAPIKey.self] = newValue }
    }
}

private final class NativeMediaImageCache {
    static let shared = NativeMediaImageCache()
    let images: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 64
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    func get(_ key: String) -> UIImage? { images.object(forKey: key as NSString) }
    func set(_ image: UIImage, forKey key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        images.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }
}

private enum NativeFullScreenMedia: Identifiable {
    case image(UUID, UIImage)
    case svg(UUID, String)

    var id: UUID {
        switch self {
        case .image(let id, _), .svg(let id, _): return id
        }
    }
}

@MainActor struct NativeMediaPreview: View {
    var data: Data? = nil
    var base64Data: String? = nil
    var url: URL? = nil
    var svgMarkup: String? = nil

    @Environment(\.nativeMediaAPI) private var api
    @Environment(\.nativeWorkspace) private var cwd
    @Environment(\.nativeSessionID) private var sessionID
    @Environment(\.openURL) private var openURL

    @State private var image: UIImage?
    @State private var resolvedSVG: String?
    @State private var loading = false
    @State private var failed = false
    @State private var consentedKey: String? = nil
    @State private var presentedMedia: NativeFullScreenMedia?

    private var gatewayHost: String {
        api?.credentials.url.host ?? NativeDownloadLinks.host
    }

    private var gatewayDownloadPath: String? {
        guard let url else { return nil }
        return NativeFileRules.downloadPath(url, host: gatewayHost, cwd: cwd)
    }

    private var isGatewayURL: Bool {
        gatewayDownloadPath != nil
    }

    private var hasInlineContent: Bool {
        svgMarkup != nil || data != nil || base64Data != nil
    }

    private var requiresExternalConsent: Bool {
        NativeMediaPreviewLoadPolicy.requiresUserConsent(
            hasURL: url != nil,
            isGatewayURL: isGatewayURL,
            hasInlineContent: hasInlineContent
        )
    }

    private var hasExternalConsent: Bool {
        consentedKey == key
    }

    private var loadTaskID: String {
        "\(key)|\(hasExternalConsent)"
    }

    private var key: String {
        if let svgMarkup { return "svg:\(svgMarkup.utf8.count):\(svgMarkup.hashValue)" }
        if let url {
            if let path = gatewayDownloadPath {
                return NativeMediaPreviewCache.gatewayKey(sessionID: sessionID, path: path)
            }
            return NativeMediaPreviewCache.externalKey(url)
        }
        if let base64Data { return "b64:\(base64Data.utf8.count):\(base64Data.prefix(32))" }
        return "data:\(data?.count ?? 0):\(data?.hashValue ?? 0)"
    }

    private func externalPlaceholderSubtitle(for url: URL) -> String {
        let host = url.host ?? ""
        let filename = url.lastPathComponent
        if !host.isEmpty && !filename.isEmpty && filename != "/" {
            return "\(host) · \(filename)"
        }
        if !host.isEmpty { return host }
        if !filename.isEmpty && filename != "/" { return filename }
        return url.absoluteString
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Button { presentedMedia = .image(UUID(), image) } label: {
                    ZStack(alignment: .bottomTrailing) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 280, maxHeight: 280, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(NativeTheme.border, lineWidth: 0.5)
                            )

                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(7)
                            .background(.black.opacity(0.45), in: Circle())
                            .padding(8)
                    }
                }
                .buttonStyle(AGYCardPressStyle(scale: 0.985))
                .accessibilityLabel("点击全屏查看图片")
            } else if let resolvedSVG {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 7) {
                        Image(systemName: "paintbrush.pointed.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NativeTheme.thinking)
                        Text("SVG 矢量预览")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button { presentedMedia = .svg(UUID(), resolvedSVG) } label: {
                            Label("全屏缩放", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(NativeTheme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(NativeTheme.codeHeader)

                    Divider().opacity(0.45)

                    NativeSandboxedWebPreview(markup: resolvedSVG, isSVG: true, interactive: false)
                        .frame(maxWidth: .infinity)
                        .frame(height: 230)
                        .background(Color.white)
                        .contentShape(Rectangle())
                        .onTapGesture { presentedMedia = .svg(UUID(), resolvedSVG) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(NativeTheme.border, lineWidth: 0.5)
                )
            } else if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在载入预览…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if failed {
                Label("预览暂不可用，可下载原文件查看", systemImage: "photo.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else if requiresExternalConsent && !hasExternalConsent, let url {
                Button {
                    consentedKey = key
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "photo.badge.arrow.down")
                            .font(.title3)
                            .foregroundStyle(NativeTheme.accent)
                            .frame(width: 32, height: 32)
                            .background(NativeTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("加载外部图片")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(externalPlaceholderSubtitle(for: url))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 6)
                        Image(systemName: "arrow.down.circle")
                            .font(.subheadline.weight(.semibold))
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
                .accessibilityLabel("加载外部图片 " + externalPlaceholderSubtitle(for: url))
            }

            if let url {
                Button { openURL(url) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("保存或分享 " + url.lastPathComponent)
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(NativeTheme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .task(id: loadTaskID) { await load() }
        .fullScreenCover(item: $presentedMedia) { media in
            switch media {
            case .image(_, let img):
                NativeFullScreenImageViewer(image: img) { presentedMedia = nil }
            case .svg(_, let svg):
                NativeFullScreenWebViewer(title: "SVG 矢量预览", markup: svg, isSVG: true) { presentedMedia = nil }
            }
        }
    }

    private func load() async {
        guard NativeMediaPreviewLoadPolicy.shouldAutoLoad(
            hasURL: url != nil,
            isGatewayURL: isGatewayURL,
            hasInlineContent: hasInlineContent,
            userConsented: hasExternalConsent
        ) else {
            image = nil
            resolvedSVG = nil
            failed = false
            return
        }

        let cacheKey = key
        if let cached = NativeMediaImageCache.shared.get(cacheKey) {
            image = cached
            resolvedSVG = nil
            failed = false
            return
        }

        if let svgMarkup {
            loading = true
            failed = false
            image = nil
            resolvedSVG = nil
            defer { loading = false }
            let raster = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                let bytes = Data(svgMarkup.utf8)
                guard let svg = NativeSVGDocument.parse(bytes) else { return nil }
                let img = svg.rasterize(scale: 2)
                return (img.size.width > 0 && img.size.height > 0) ? img : nil
            }.value
            guard !Task.isCancelled else { return }
            let resolution = NativePreviewResolution.resolveInlineSVG(raster: raster, markup: svgMarkup)
            if let rendered = resolution.image {
                NativeMediaImageCache.shared.set(rendered, forKey: cacheKey)
            }
            image = resolution.image
            resolvedSVG = resolution.resolvedSVG
            failed = resolution.failed
            return
        }

        loading = true; failed = false
        image = nil; resolvedSVG = nil
        defer { loading = false }
        do {
            var bytes = data
            if bytes == nil, let b64 = base64Data {
                bytes = await Task.detached(priority: .userInitiated) { Data(base64Encoded: b64) }.value
            }
            var diskCacheKey: String? = nil
            var diskFetcher: (@Sendable () async throws -> Data)? = nil
            var loadedFromDiskCache = false
            if let url, let api {
                let canonicalKey: String
                let fetcher: @Sendable () async throws -> Data
                if let path = NativeFileRules.downloadPath(url, host: api.credentials.url.host ?? "", cwd: cwd) {
                    let currentSessionID = sessionID
                    canonicalKey = NativeMediaPreviewCache.gatewayKey(sessionID: currentSessionID, path: path)
                    fetcher = { try await api.downloadPreviewData(path, sessionID: currentSessionID) }
                } else {
                    canonicalKey = NativeMediaPreviewCache.externalKey(url)
                    fetcher = { try await api.downloadExternalPreviewData(url) }
                }
                diskCacheKey = canonicalKey
                diskFetcher = fetcher
                let cachedResult = try await NativeMediaPreviewCache.shared.load(forKey: canonicalKey, fetch: fetcher)
                bytes = cachedResult.data
                loadedFromDiskCache = cachedResult.fromDiskCache
            }
            guard let bytes, bytes.count <= 25 * 1024 * 1024 else { throw AttachmentImportError.unreadable }

            var decoded = await decodePreview(bytes)
            if decoded.image == nil, decoded.svg == nil, loadedFromDiskCache, let diskCacheKey {
                await NativeMediaPreviewCache.shared.remove(forKey: diskCacheKey)
                if NativeMediaPreviewLoadPolicy.shouldRetryDecodeFailure(
                    isGatewayURL: isGatewayURL,
                    loadedFromDiskCache: loadedFromDiskCache
                ), let diskFetcher {
                    let refreshed = try await NativeMediaPreviewCache.shared.load(forKey: diskCacheKey, fetch: diskFetcher)
                    guard refreshed.data.count <= 25 * 1024 * 1024 else { throw AttachmentImportError.unreadable }
                    decoded = await decodePreview(refreshed.data)
                }
            }

            try Task.checkCancellation()
            let resolution = NativePreviewResolution.resolveDecoded(image: decoded.image, svg: decoded.svg)
            if let rendered = resolution.image {
                NativeMediaImageCache.shared.set(rendered, forKey: cacheKey)
            }
            image = resolution.image
            resolvedSVG = resolution.resolvedSVG
            failed = resolution.failed
        } catch is CancellationError {
        } catch {
            failed = true
        }
    }

    private func decodePreview(_ bytes: Data) async -> (image: UIImage?, svg: String?) {
        await Task.detached(priority: .userInitiated) { () -> (image: UIImage?, svg: String?) in
            if let rawText = String(data: bytes, encoding: .utf8),
               let extractedSVG = NativeMediaReferences.svg(rawText) {
                let raster: UIImage?
                if let svg = NativeSVGDocument.parse(Data(extractedSVG.utf8)) {
                    let img = svg.rasterize(scale: 2)
                    raster = (img.size.width > 0 && img.size.height > 0) ? img : nil
                } else {
                    raster = nil
                }
                return (raster, extractedSVG)
            }

            if let svg = NativeSVGDocument.parse(bytes) {
                let img = svg.rasterize(scale: 2)
                if img.size.width > 0 && img.size.height > 0 {
                    return (img, nil)
                }
            }

            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 2048
                  ] as CFDictionary) else { return (nil, nil) }
            return (UIImage(cgImage: cg), nil)
        }.value
    }
}

private struct NativeImageShareItem: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct NativeImageShareSheet: UIViewControllerRepresentable {
    let image: UIImage
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            DispatchQueue.main.async {
                onDismiss()
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Native iOS 26 full-screen photo viewer using NavigationStack Liquid Glass toolbar
/// controls (so UIKit UIScrollView gestures can never intercept Close or Share taps),
/// fit-to-screen initial layout, pinch-to-zoom (1x–5x), and double-tap zoom.
struct NativeFullScreenImageViewer: View {
    let image: UIImage
    let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showChrome = true
    @State private var shareItem: NativeImageShareItem?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                NativeZoomableImageView(image: image, onSingleTap: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showChrome.toggle()
                    }
                })
                .ignoresSafeArea()
            }
            .safeAreaInset(edge: .bottom) {
                if showChrome {
                    Text("双指缩放 · 双击放大")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .glassEffect(.regular, in: Capsule())
                        .padding(.bottom, 12)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar(showChrome ? .visible : .hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onClose()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .fontWeight(.semibold)
                    }
                    .tint(.white)
                    .accessibilityLabel("关闭图片预览")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        shareItem = NativeImageShareItem(image: image)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .fontWeight(.semibold)
                    }
                    .tint(.white)
                    .accessibilityLabel("分享或保存图片")
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .statusBarHidden(!showChrome)
        .sheet(item: $shareItem) { item in
            NativeImageShareSheet(image: item.image) {
                shareItem = nil
            }
            .ignoresSafeArea()
        }
    }
}

private struct NativeZoomableImageView: UIViewRepresentable {
    let image: UIImage
    var onSingleTap: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onSingleTap: onSingleTap) }

    func makeUIView(context: Context) -> ZoomScrollView {
        let scroll = ZoomScrollView(image: image)
        scroll.delegate = context.coordinator
        context.coordinator.imageView = scroll.imageView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)

        return scroll
    }

    func updateUIView(_ uiView: ZoomScrollView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        if uiView.imageView.image !== image {
            uiView.updateImage(image)
        }
    }

    final class ZoomScrollView: UIScrollView {
        let imageView = UIImageView()
        private var lastBoundsSize: CGSize = .zero

        init(image: UIImage) {
            super.init(frame: .zero)
            backgroundColor = .clear
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            minimumZoomScale = 1.0
            maximumZoomScale = 5.0
            bouncesZoom = true
            contentInsetAdjustmentBehavior = .never

            imageView.image = image
            imageView.contentMode = .scaleAspectFit
            addSubview(imageView)
        }

        required init?(coder: NSCoder) { fatalError() }

        func updateImage(_ newImage: UIImage) {
            zoomScale = 1.0
            imageView.image = newImage
            lastBoundsSize = .zero
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0, let img = imageView.image, img.size.width > 0, img.size.height > 0 else { return }
            if bounds.size != lastBoundsSize {
                lastBoundsSize = bounds.size
                zoomScale = 1.0
                let widthRatio = bounds.width / img.size.width
                let heightRatio = bounds.height / img.size.height
                let fitScale = min(widthRatio, heightRatio)
                let fittedWidth = img.size.width * fitScale
                let fittedHeight = img.size.height * fitScale
                imageView.frame = CGRect(x: 0, y: 0, width: fittedWidth, height: fittedHeight)
                contentSize = CGSize(width: fittedWidth, height: fittedHeight)
            }
            centerContent()
        }

        func centerContent() {
            let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
            let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
            contentInset = UIEdgeInsets(top: offsetY, left: offsetX, bottom: offsetY, right: offsetX)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        var onSingleTap: (() -> Void)?

        init(onSingleTap: (() -> Void)?) { self.onSingleTap = onSingleTap }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ZoomScrollView)?.centerContent()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scroll = recognizer.view as? ZoomScrollView else { return }
            if scroll.zoomScale > 1.05 {
                scroll.setZoomScale(1.0, animated: true)
            } else {
                let point = recognizer.location(in: scroll.imageView)
                let targetScale: CGFloat = 2.6
                let width = scroll.bounds.width / targetScale
                let height = scroll.bounds.height / targetScale
                let rect = CGRect(x: point.x - width * 0.5, y: point.y - height * 0.5, width: width, height: height)
                scroll.zoom(to: rect, animated: true)
            }
        }

        @objc func handleSingleTap() {
            onSingleTap?()
        }
    }
}

/// Offline CSP-locked WKWebView for rendering SVG and self-contained HTML
/// snippets directly inside chat cards or in full-screen zoom mode.
struct NativeSandboxedWebPreview: UIViewRepresentable {
    let markup: String
    var isSVG: Bool = false
    var interactive: Bool = true
    var darkCanvas: Bool = false

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.dataDetectorTypes = []
        config.defaultWebpagePreferences.allowsContentJavaScript = !isSVG && interactive

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = interactive
        webView.scrollView.bounces = interactive
        webView.isUserInteractionEnabled = interactive
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let key = "\(isSVG):\(interactive):\(darkCanvas):\(markup.hashValue)"
        guard context.coordinator.loadedKey != key else { return }
        context.coordinator.loadedKey = key
        webView.loadHTMLString(wrappedHTML(), baseURL: URL(string: "about:blank"))
    }

    private func wrappedHTML() -> String {
        let csp = isSVG
            ? "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:;"
            : "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src data:;"

        if isSVG {
            let bg = darkCanvas ? "#14161B" : "#ffffff"
            return """
            <!doctype html>
            <html>
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=5, user-scalable=yes">
            <meta http-equiv="Content-Security-Policy" content="\(csp)">
            <style>
            html, body { margin: 0; padding: 12px; width: 100%; height: 100%; box-sizing: border-box; display: flex; align-items: center; justify-content: center; background: \(bg); overflow: \(interactive ? "auto" : "hidden"); }
            svg { max-width: 100%; max-height: 100%; width: auto; height: auto; display: block; }
            </style>
            </head>
            <body>\(markup)</body>
            </html>
            """
        }

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style>
        html, body { margin: 0; padding: 12px; font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #ffffff; color: #1c1c1e; }
        </style>
        </head>
        <body>\(markup)</body>
        </html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedKey: String?

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.request.url?.scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}

struct NativeFullScreenWebViewer: View {
    let title: String
    let markup: String
    var isSVG: Bool = false
    let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var darkCanvas = false

    var body: some View {
        NavigationStack {
            NativeSandboxedWebPreview(markup: markup, isSVG: isSVG, interactive: true, darkCanvas: darkCanvas)
                .background(darkCanvas && isSVG ? Color(red: 0.08, green: 0.086, blue: 0.106) : Color.white)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if isSVG {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                darkCanvas.toggle()
                            } label: {
                                Image(systemName: darkCanvas ? "sun.max.fill" : "moon.fill")
                            }
                            .accessibilityLabel(darkCanvas ? "切换为浅色画布" : "切换为深色画布")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            onClose()
                            dismiss()
                        }
                    }
                }
        }
    }
}
