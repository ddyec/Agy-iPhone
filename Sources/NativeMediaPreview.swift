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
    @State private var fullScreen = false

    private var key: String {
        if let svgMarkup { return "svg:\(svgMarkup.utf8.count):\(svgMarkup.hashValue)" }
        if let url {
            if let api, let path = NativeFileRules.downloadPath(url, host: api.credentials.url.host ?? "", cwd: cwd) {
                return NativeMediaPreviewCache.gatewayKey(sessionID: sessionID, path: path)
            }
            return NativeMediaPreviewCache.externalKey(url)
        }
        if let base64Data { return "b64:\(base64Data.utf8.count):\(base64Data.prefix(32))" }
        return "data:\(data?.count ?? 0):\(data?.hashValue ?? 0)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Button { fullScreen = true } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 260, maxHeight: 280, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(NativeTheme.border, lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("点击全屏查看图片")
            } else if let resolvedSVG {
                VStack(alignment: .leading, spacing: 6) {
                    NativeSandboxedWebPreview(markup: resolvedSVG, isSVG: true, interactive: false)
                        .frame(maxWidth: .infinity)
                        .frame(height: 240)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(NativeTheme.border, lineWidth: 0.5)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { fullScreen = true }

                    Button { fullScreen = true } label: {
                        Label("全屏缩放查看 SVG", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(NativeTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            } else if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在载入预览…").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else if failed {
                Label("预览暂不可用，可下载原文件查看", systemImage: "photo.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let url {
                Button { openURL(url) } label: {
                    Label("保存或分享 " + url.lastPathComponent, systemImage: "arrow.down.circle")
                        .font(.caption)
                        .foregroundStyle(NativeTheme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .task(id: key) { await load() }
        .fullScreenCover(isPresented: $fullScreen) {
            if let image {
                NativeFullScreenImageViewer(image: image) { fullScreen = false }
            } else if let resolvedSVG {
                NativeFullScreenWebViewer(title: "SVG 矢量预览", markup: resolvedSVG, isSVG: true) { fullScreen = false }
            }
        }
    }

    private func load() async {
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
            if decoded.image == nil, decoded.svg == nil, loadedFromDiskCache, let diskCacheKey, let diskFetcher {
                await NativeMediaPreviewCache.shared.remove(forKey: diskCacheKey)
                let refreshed = try await NativeMediaPreviewCache.shared.load(forKey: diskCacheKey, fetch: diskFetcher)
                guard refreshed.data.count <= 25 * 1024 * 1024 else { throw AttachmentImportError.unreadable }
                decoded = await decodePreview(refreshed.data)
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

/// Native iOS full-screen photo viewer with fit-to-screen initial layout,
/// pinch-to-zoom (1x–5x), double-tap zoom toggle, and share/save controls.
struct NativeFullScreenImageViewer: View {
    let image: UIImage
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            NativeZoomableImageView(image: image, onSingleTap: onClose)
                .ignoresSafeArea()

            HStack {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("关闭图片预览")

                Spacer()

                ShareLink(item: Image(uiImage: image), preview: SharePreview("图片", image: Image(uiImage: image))) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("分享或保存图片")
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
        }
        .statusBarHidden(false)
        .preferredColorScheme(.dark)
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
        let key = "\(isSVG):\(interactive):\(markup.hashValue)"
        guard context.coordinator.loadedKey != key else { return }
        context.coordinator.loadedKey = key
        webView.loadHTMLString(wrappedHTML(), baseURL: URL(string: "about:blank"))
    }

    private func wrappedHTML() -> String {
        let csp = isSVG
            ? "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:;"
            : "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src data:;"

        if isSVG {
            return """
            <!doctype html>
            <html>
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=5, user-scalable=yes">
            <meta http-equiv="Content-Security-Policy" content="\(csp)">
            <style>
            html, body { margin: 0; padding: 12px; width: 100%; height: 100%; box-sizing: border-box; display: flex; align-items: center; justify-content: center; background: #ffffff; overflow: \(interactive ? "auto" : "hidden"); }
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

    var body: some View {
        NavigationStack {
            NativeSandboxedWebPreview(markup: markup, isSVG: isSVG, interactive: true)
                .background(Color.white)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成", action: onClose)
                    }
                }
        }
    }
}
