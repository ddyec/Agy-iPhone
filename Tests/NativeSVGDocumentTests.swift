import Foundation

private func isOnMainThread() -> Bool {
    Thread.isMainThread
}

@MainActor
private final class InlineSVGPreviewHarness {
    struct FakeImage: Equatable, Sendable {
        let id: String
    }

    var cache: [String: FakeImage] = [:]
    var image: FakeImage? { didSet { recordWebFallbackCheck() } }
    var resolvedSVG: String? { didSet { recordWebFallbackCheck() } }
    var loading = false
    var failed = false
    var webViewMountCount = 0

    private func recordWebFallbackCheck() {
        if image == nil && resolvedSVG != nil {
            webViewMountCount += 1
        }
    }

    func loadInlineSVG(
        key: String,
        markup: String,
        rasterize: @escaping @Sendable (Data) async -> FakeImage?
    ) async {
        if let cached = cache[key] {
            image = cached
            resolvedSVG = nil
            failed = false
            return
        }

        loading = true
        failed = false
        image = nil
        resolvedSVG = nil
        defer { loading = false }

        let raster = await Task.detached(priority: .userInitiated) { () -> FakeImage? in
            let bytes = Data(markup.utf8)
            guard NativeSVGDocument.isSafeMarkup(bytes) else { return nil }
            return await rasterize(bytes)
        }.value

        guard !Task.isCancelled else { return }
        let resolution = NativePreviewResolution.resolveInlineSVG(raster: raster, markup: markup)
        if let rendered = resolution.image {
            cache[key] = rendered
        }
        image = resolution.image
        resolvedSVG = resolution.resolvedSVG
        failed = resolution.failed
    }
}

@main struct NativeSVGDocumentTests {
    static func main() async throws {
        var checks = 0
        func check(_ value: Bool, _ label: String) {
            precondition(value, label)
            checks += 1
        }

        // 1. Valid SVG markup checks
        let validSimple = ##"<svg viewBox="0 0 100 100" xmlns="http://www.w3.org/2000/svg"><circle cx="50" cy="50" r="40" fill="#007aff"/></svg>"##
        check(NativeSVGDocument.isSafeMarkup(Data(validSimple.utf8)), "Accept simple valid SVG")

        let validFragmentHref = ##"<svg viewBox="0 0 100 100"><defs><circle id="dot" r="5"/></defs><use href="#dot"/><use xlink:href=" #dot "/></svg>"##
        check(NativeSVGDocument.isSafeMarkup(Data(validFragmentHref.utf8)), "Accept internal #fragment href and xlink:href")

        let validDataImageHref = #"<svg viewBox="0 0 10 10"><image XLINK:HREF="data:image/png;base64,iVBORw0KGgo=" width="10" height="10"/></svg>"#
        check(NativeSVGDocument.isSafeMarkup(Data(validDataImageHref.utf8)), "Accept data:image/ href case-insensitively")

        // 2. Rejected external href targets and unsafe SVG constructs
        let externalHTTPS = #"<svg viewBox="0 0 100 100"><image href="https://evil.example/track.png" width="10" height="10"/></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(externalHTTPS.utf8)), "Reject external https href target")

        let externalXLink = #"<svg viewBox="0 0 100 100"><image xlink:href="http://evil.example/a.png"/></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(externalXLink.utf8)), "Reject external http xlink:href target")

        let localFileHref = #"<svg viewBox="0 0 100 100"><image href="file:///etc/passwd"/></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(localFileHref.utf8)), "Reject local file:// href target")

        let protocolRelativeHref = #"<svg viewBox="0 0 100 100"><image href="//cdn.example/a.png"/></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(protocolRelativeHref.utf8)), "Reject protocol-relative href target")

        let dataHTMLHref = #"<svg viewBox="0 0 100 100"><use href="data:text/html,<script>alert(1)</script>"/></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(dataHTMLHref.utf8)), "Reject non-image data: href target")

        let doctypeSVG = #"<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://example.com/svg.dtd"><svg></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(doctypeSVG.utf8)), "Reject DOCTYPE declarations")

        let entitySVG = #"<!ENTITY xxe SYSTEM "file:///etc/passwd"><svg></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(entitySVG.utf8)), "Reject ENTITY declarations")

        let scriptSVG = #"<svg><script>alert(1)</script></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(scriptSVG.utf8)), "Reject <script> tags")

        let foreignObjSVG = #"<svg><foreignObject><div>hi</div></foreignObject></svg>"#
        check(!NativeSVGDocument.isSafeMarkup(Data(foreignObjSVG.utf8)), "Reject <foreignObject> tags")

        let invalidUTF8 = Data([0xFF, 0xFE, 0x00, 0x01])
        check(!NativeSVGDocument.isSafeMarkup(invalidUTF8), "Reject invalid UTF-8 data")

        let oversized = Data(repeating: UInt8(ascii: " "), count: 2 * 1024 * 1024 + 1)
        check(!NativeSVGDocument.isSafeMarkup(oversized), "Reject payloads exceeding 2 MiB")

        // 3. NativePreviewResolution contract checks
        let inlineSuccess = NativePreviewResolution.resolveInlineSVG(raster: "img", markup: validSimple)
        check(inlineSuccess.image == "img" && inlineSuccess.resolvedSVG == nil && !inlineSuccess.failed && !inlineSuccess.mountsWebFallback,
              "Successful inline SVG rasterization never mounts web fallback")

        let inlineFallback = NativePreviewResolution<String>.resolveInlineSVG(raster: nil, markup: validSimple)
        check(inlineFallback.image == nil && inlineFallback.resolvedSVG == validSimple && !inlineFallback.failed && inlineFallback.mountsWebFallback,
              "Failed inline SVG rasterization sets resolvedSVG for web fallback")

        let decodedImageAndSVG = NativePreviewResolution.resolveDecoded(image: "img", svg: validSimple)
        check(decodedImageAndSVG.image == "img" && decodedImageAndSVG.resolvedSVG == nil && !decodedImageAndSVG.failed && !decodedImageAndSVG.mountsWebFallback,
              "File-backed decoded preview drops resolvedSVG when native image succeeded")

        let decodedFallbackOnly = NativePreviewResolution<String>.resolveDecoded(image: nil, svg: validSimple)
        check(decodedFallbackOnly.image == nil && decodedFallbackOnly.resolvedSVG == validSimple && !decodedFallbackOnly.failed && decodedFallbackOnly.mountsWebFallback,
              "File-backed decoded preview keeps resolvedSVG when image is nil")

        let decodedFailure = NativePreviewResolution<String>.resolveDecoded(image: nil, svg: nil)
        check(decodedFailure.image == nil && decodedFailure.resolvedSVG == nil && decodedFailure.failed && !decodedFailure.mountsWebFallback,
              "File-backed decoded preview marks failure when both image and svg are nil")

        // 4. Async inline SVG load lifecycle: zero WKWebView fallback on success, fallback on nil, cancellation guard
        let harness = await MainActor.run { InlineSVGPreviewHarness() }

        // 4a. Native rasterization succeeds -> 0 WKWebView mounts
        await harness.loadInlineSVG(key: "svg-1", markup: validSimple) { _ in
            try? await Task.sleep(nanoseconds: 5_000_000)
            return InlineSVGPreviewHarness.FakeImage(id: "raster-1")
        }
        await MainActor.run {
            check(harness.webViewMountCount == 0, "Zero WKWebView mounts when native SVG rasterization succeeds")
            check(harness.image == InlineSVGPreviewHarness.FakeImage(id: "raster-1"), "Rasterized image assigned")
            check(harness.resolvedSVG == nil, "resolvedSVG remains nil after native rasterization succeeds")
            check(!harness.loading && !harness.failed, "Loading cleared and not failed")
        }

        // 4b. Cache hit -> still 0 WKWebView mounts
        await harness.loadInlineSVG(key: "svg-1", markup: validSimple) { _ in
            preconditionFailure("Cache hit must not re-rasterize")
        }
        await MainActor.run {
            check(harness.webViewMountCount == 0, "Cache hit produces zero WKWebView mounts")
            check(harness.image == InlineSVGPreviewHarness.FakeImage(id: "raster-1"), "Cached image reused")
        }

        // 4c. Native rasterization returns nil -> mounts WKWebView fallback exactly once
        await harness.loadInlineSVG(key: "svg-fallback", markup: validSimple) { _ in
            return nil
        }
        await MainActor.run {
            check(harness.webViewMountCount == 1, "Fallback mounts WKWebView once when native rasterization returns nil")
            check(harness.image == nil && harness.resolvedSVG == validSimple && !harness.failed, "Fallback assigns resolvedSVG")
        }

        // 4d. Cancellation mid-load does not overwrite active state with stale image or fallback
        let cancelHarness = await MainActor.run { InlineSVGPreviewHarness() }
        let cancelTask = Task { @MainActor in
            await cancelHarness.loadInlineSVG(key: "svg-cancel", markup: validSimple) { _ in
                try? await Task.sleep(nanoseconds: 80_000_000)
                return InlineSVGPreviewHarness.FakeImage(id: "stale")
            }
        }
        try await Task.sleep(nanoseconds: 10_000_000)
        cancelTask.cancel()
        await cancelTask.value
        await MainActor.run {
            check(cancelHarness.image == nil && cancelHarness.resolvedSVG == nil && cancelHarness.webViewMountCount == 0,
                  "Cancelled load does not commit stale image or fallback markup")
            check(!cancelHarness.loading, "Loading flag cleared via defer on cancellation")
        }

        // 4e. Detached decoding runs off the main thread
        let ranOffMainThread = await Task.detached(priority: .userInitiated) {
            !isOnMainThread() && NativeSVGDocument.isSafeMarkup(Data(validFragmentHref.utf8))
        }.value
        check(ranOffMainThread, "Detached SVG validation runs off the main thread")

        // 5. Benchmark: cached static hrefRegex vs per-call NSRegularExpression compilation
        let benchPayload = Data(validFragmentHref.utf8)
        let iterations = 4_000
        let pattern = #"(?:xlink:)?href\s*=\s*["']([^"']*)["']"#

        func uncachedCheck(_ data: Data) -> Bool {
            guard data.count <= 2 * 1024 * 1024, let xml = String(data: data, encoding: .utf8) else { return false }
            let lower = xml.lowercased()
            guard !lower.contains("<!doctype"), !lower.contains("<!entity"),
                  !lower.contains("<script"), !lower.contains("<foreignobject") else { return false }
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                for match in regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
                    guard let range = Range(match.range(at: 1), in: xml) else { continue }
                    let target = String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !target.hasPrefix("#") && !target.hasPrefix("data:image/") { return false }
                }
            }
            return true
        }

        // Warm up static regex once
        _ = NativeSVGDocument.isSafeMarkup(benchPayload)

        let t0 = Date().timeIntervalSinceReferenceDate
        var uncachedHits = 0
        for _ in 0..<iterations {
            if uncachedCheck(benchPayload) { uncachedHits += 1 }
        }
        let uncachedElapsed = Date().timeIntervalSinceReferenceDate - t0

        let t1 = Date().timeIntervalSinceReferenceDate
        var cachedHits = 0
        for _ in 0..<iterations {
            if NativeSVGDocument.isSafeMarkup(benchPayload) { cachedHits += 1 }
        }
        let cachedElapsed = Date().timeIntervalSinceReferenceDate - t1

        check(uncachedHits == iterations && cachedHits == iterations, "Benchmark iterations all succeeded")
        let speedup = uncachedElapsed / max(cachedElapsed, 1e-9)
        print(String(
            format: "NativeSVGDocument hrefRegex benchmark (%d calls): uncached=%.2f ms, cached=%.2f ms, speedup=%.1fx",
            iterations, uncachedElapsed * 1000.0, cachedElapsed * 1000.0, speedup
        ))
        check(cachedElapsed < uncachedElapsed, "Cached static hrefRegex is faster than per-call compilation")

        print("Passed \(checks) SVG document and preview resolution checks")
    }
}
