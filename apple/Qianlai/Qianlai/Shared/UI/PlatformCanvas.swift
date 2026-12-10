//
//  PlatformCanvas.swift
//  Qianlai
//
//  Cross-platform raster helpers: SwiftUI-view → bitmap (ImageRenderer's
//  uiImage/nsImage fork, once) and CGContext → bitmap (UIGraphicsImage-
//  Renderer's twin for pure-CG drawing). Both return `PlatformImage`.
//

import SwiftUI

#if canImport(UIKit)
import UIKit
typealias PlatformColor = UIColor
#elseif canImport(AppKit)
import AppKit
typealias PlatformColor = NSColor
#endif

@MainActor
enum PlatformCanvas {
    /// Renders a SwiftUI view into a bitmap. `scale` nil uses the
    /// renderer's screen-scale default.
    static func renderImage(
        _ view: some View, scale: CGFloat? = nil
    ) -> PlatformImage {
        let renderer = ImageRenderer(content: view)
        if let scale { renderer.scale = scale }
        #if canImport(UIKit)
        return renderer.uiImage ?? PlatformImage()
        #elseif canImport(AppKit)
        return renderer.nsImage ?? PlatformImage()
        #endif
    }

    /// Pure-CoreGraphics drawing into an opaque bitmap of `size` points
    /// at `scale` pixels per point — UIGraphicsImageRenderer's
    /// cross-platform twin (the draw closure sees the CG context only).
    /// Closure coordinates are points with a top-left origin (y down);
    /// bitmap-creation failures return an empty placeholder image.
    nonisolated static func render(
        size: CGSize,
        scale: CGFloat? = nil,
        opaque: Bool = true,
        draw: (CGContext) -> Void
    ) -> PlatformImage {
        let effectiveScale = scale ?? 1
        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat()
        format.scale = effectiveScale
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            draw(context.cgContext)
        }
        #elseif canImport(AppKit)
        let pixelsWide = max(Int(size.width * effectiveScale), 1)
        let pixelsHigh = max(Int(size.height * effectiveScale), 1)
        let alphaInfo: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard
            let context = CGContext(
                data: nil,
                width: pixelsWide,
                height: pixelsHigh,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: alphaInfo.rawValue
            )
        else { return PlatformImage() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        // Closure coordinates are points with a top-left origin (y down),
        // matching UIGraphicsImageRenderer's contract on iOS.
        context.translateBy(x: 0, y: CGFloat(pixelsHigh))
        context.scaleBy(x: effectiveScale, y: -effectiveScale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        draw(context)
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return PlatformImage() }
        return NSImage(cgImage: cgImage, size: size)
        #endif
    }
}
