#!/usr/bin/env swift
// Regenerates App/Resources/Assets.xcassets/AppIcon.appiconset/*.png from design/AppIcon.svg
// (design/AppIcon-small.svg for the sizes up to 64 px).
// Run from anywhere: swift scripts/render-app-icon.swift
//
// WebKit rasterizes the SVG because NSImage's SVG renderer ignores filters (the drop shadows and
// glow). The page background is transparent, so the tile corners and margin keep alpha 0.
import AppKit
import WebKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let outDir = root.appendingPathComponent("App/Resources/Assets.xcassets/AppIcon.appiconset")

func svg(_ name: String) -> String {
    let text = try! String(contentsOf: root.appendingPathComponent("design/\(name).svg"), encoding: .utf8)
    return text.range(of: "<svg").map { String(text[$0.lowerBound...]) } ?? text
}

// (output file, pixel size, source SVG). Up to 64 px uses the simplified variant so the glass
// stays readable; the full design has fine strokes and logos that turn to mush that small.
let jobs: [(String, Int, String)] = [
    ("icon_16x16.png", 16, "AppIcon-small"), ("icon_16x16@2x.png", 32, "AppIcon-small"),
    ("icon_32x32.png", 32, "AppIcon-small"), ("icon_32x32@2x.png", 64, "AppIcon-small"),
    ("icon_128x128.png", 128, "AppIcon"), ("icon_128x128@2x.png", 256, "AppIcon"),
    ("icon_256x256.png", 256, "AppIcon"), ("icon_256x256@2x.png", 512, "AppIcon"),
    ("icon_512x512.png", 512, "AppIcon"), ("icon_512x512@2x.png", 1024, "AppIcon"),
]

final class Renderer: NSObject, WKNavigationDelegate {
    var queue = jobs
    var web: WKWebView!
    var current = "?"

    func next() {
        guard let (file, px, source) = queue.first else { exit(0) }
        current = file
        let side = CGFloat(px)
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = self
        web.loadHTMLString("""
        <html><body style="margin:0;background:transparent"><style>svg{display:block;width:\(px)px;height:\(px)px}</style>\(svg(source))</body></html>
        """, baseURL: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let (file, px, _) = queue.removeFirst()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let config = WKSnapshotConfiguration()
            config.rect = NSRect(x: 0, y: 0, width: px, height: px)
            config.snapshotWidth = NSNumber(value: px)
            webView.takeSnapshot(with: config) { image, error in
                guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    print("snapshot failed for \(file): \(String(describing: error))"); exit(1)
                }
                // The snapshot may carry a 2x backing scale; resample to the exact pixel size.
                let context = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.interpolationQuality = .high
                context.draw(cg, in: CGRect(x: 0, y: 0, width: px, height: px))
                let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
                try! png.write(to: outDir.appendingPathComponent(file))
                print("wrote \(file) (\(px) px)")
                self.next()
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail(nil) }

    private func fail(_ error: Error?) {
        print("render failed for \(current): \(String(describing: error))"); exit(1)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let renderer = Renderer()
renderer.next()
app.run()
