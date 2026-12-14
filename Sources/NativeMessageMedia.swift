import SwiftUI

struct NativeMessageMedia: View {
    let message: ChatMessage
    var includeTextLinks = false
    @Environment(\.nativeWorkspace) private var cwd
    var body: some View {
        let writtenSVGs = NativeMediaReferences.writtenSVG(message)
        let imagePaths = NativeMediaReferences.paths(message).filter { $0.pathExtension.lowercased() != "svg" || writtenSVGs.isEmpty }
        ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in
            if block["type"].string == "image" {
                let rawB64 = block["data"].string
                if !rawB64.isEmpty {
                    NativeMediaPreview(base64Data: rawB64)
                } else if let url = URL(string: block["url"].string.isEmpty ? block["source"]["url"].string : block["url"].string), !url.absoluteString.isEmpty {
                    NativeMediaPreview(url: url)
                }
            }
        }
        ForEach(writtenSVGs, id: \.self) { svg in
            NativeMediaPreview(svgMarkup: svg)
        }
        ForEach(imagePaths, id: \.absoluteString) { url in
            NativeMediaPreview(url: url)
        }
        if includeTextLinks {
            ForEach(NativeDownloadLinks.files(in: message.text, cwd: cwd).filter(NativeMediaReferences.isImage), id: \.absoluteString) { url in
                NativeMediaPreview(url: url)
            }
        }
        if includeTextLinks || message.role == "toolResult", let svg = NativeMediaReferences.svg(message.text), !writtenSVGs.contains(svg) {
            NativeMediaPreview(svgMarkup: svg)
        }
    }
}
