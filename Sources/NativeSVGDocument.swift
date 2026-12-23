import Foundation
#if canImport(SwiftDraw)
import SwiftDraw
#endif

struct NativePreviewResolution<Image> {
    let image: Image?
    let resolvedSVG: String?
    let failed: Bool

    var mountsWebFallback: Bool {
        image == nil && resolvedSVG != nil
    }

    static func resolveInlineSVG(raster: Image?, markup: String) -> NativePreviewResolution<Image> {
        if let raster {
            return NativePreviewResolution(image: raster, resolvedSVG: nil, failed: false)
        }
        return NativePreviewResolution(image: nil, resolvedSVG: markup, failed: false)
    }

    static func resolveDecoded(image: Image?, svg: String?) -> NativePreviewResolution<Image> {
        if let image {
            return NativePreviewResolution(image: image, resolvedSVG: nil, failed: false)
        }
        return NativePreviewResolution(image: nil, resolvedSVG: svg, failed: svg == nil)
    }
}

enum NativeSVGDocument {
    private static let hrefRegex = try! NSRegularExpression(
        pattern: #"(?:xlink:)?href\s*=\s*["']([^"']*)["']"#,
        options: .caseInsensitive
    )

    static func isSafeMarkup(_ data: Data) -> Bool {
        guard data.count <= 2 * 1024 * 1024, let xml = String(data: data, encoding: .utf8) else { return false }
        let lower = xml.lowercased()
        guard !lower.contains("<!doctype"), !lower.contains("<!entity"),
              !lower.contains("<script"), !lower.contains("<foreignobject") else { return false }
        // The preview is self-contained. Do not let image/use nodes resolve
        // external or local-file resources from model-supplied markup.
        for match in hrefRegex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
            guard let range = Range(match.range(at: 1), in: xml) else { continue }
            let target = String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.hasPrefix("#") && !target.hasPrefix("data:image/") { return false }
        }
        return true
    }

    #if canImport(SwiftDraw)
    static func parse(_ data: Data) -> SVG? {
        guard isSafeMarkup(data) else { return nil }
        guard let svg = SVG(data: data), svg.size.width.isFinite, svg.size.height.isFinite,
              svg.size.width > 0, svg.size.height > 0 else { return nil }
        return svg.scaled(min(1, 1600 / max(svg.size.width, svg.size.height)))
    }
    #endif
}
