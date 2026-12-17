//
//  StatusOverlay.swift
//  VrrDemo
//
//  Renders the full-screen status text into a BGRA bitmap that the Renderer draws into the
//  frame itself. Keeping the status inside the Metal drawable avoids putting an updating
//  overlay layer above the direct-to-display CAMetalLayer, which hangs the display driver
//  on Adaptive-Sync displays (see "Known issue" in README.md).
//

import AppKit

enum StatusOverlay {
    struct Line {
        var text: String
        var color: NSColor = .white
        var bold = false
    }

    /// Returns premultiplied BGRA pixels, `Renderer.overlayWidth` x `Renderer.overlayHeight`, top row first.
    static func render(_ lines: [Line]) -> [UInt8] {
        let width = Renderer.overlayWidth
        let height = Renderer.overlayHeight
        var pixels = [UInt8](repeating: 0, count: width * height * 4)

        pixels.withUnsafeMutableBytes { buffer in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress,
                                          width: width,
                                          height: height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: width * 4,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                            | CGBitmapInfo.byteOrder32Little.rawValue) else { return }

            // Translucent rounded panel behind the text.
            let panel = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: 1, dy: 1)
            context.addPath(CGPath(roundedRect: panel, cornerWidth: 18, cornerHeight: 18, transform: nil))
            context.setFillColor(CGColor(gray: 0, alpha: 0.62))
            context.fillPath()

            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            defer { NSGraphicsContext.current = previous }

            // CoreGraphics' origin is bottom-left; draw lines from the top down.
            let lineHeight: CGFloat = 30
            var y = CGFloat(height) - 18 - lineHeight
            for line in lines {
                let font = NSFont.monospacedSystemFont(ofSize: 22, weight: line.bold ? .semibold : .regular)
                (line.text as NSString).draw(at: CGPoint(x: 20, y: y),
                                             withAttributes: [.font: font, .foregroundColor: line.color])
                y -= lineHeight
            }
        }
        return pixels
    }
}
