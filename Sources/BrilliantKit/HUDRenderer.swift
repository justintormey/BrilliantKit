import CoreGraphics
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Mic indicator state for the glasses HUD.
///
/// Part of `HUDRenderer`.
public enum HUDMicState {
    /// Drawn as `mic.fill`.
    case listening
    /// Drawn as `mic.slash.fill`.
    case muted
    /// Not drawn.
    case hidden
}

/// Camera indicator state for the glasses HUD.
///
/// Part of `HUDRenderer`.
public enum HUDCameraState {
    /// Drawn as `camera` (outline).
    case idle
    /// Drawn as `camera.fill`, for the moment a photo is taken.
    case capturing
    /// Drawn as `camera` with a slash.
    case off
    /// Not drawn.
    case hidden
}

/// A 1-bit-per-pixel bitmap destined for the Frame display.
/// `packed` is row-major, MSB-first, 1 = lit (white), 0 = void/transparent.
///
/// Shown with `BrilliantManager.displayBitmap`.
public struct FrameBitmap: Sendable {
    /// Width in pixels.
    public let width: Int
    /// Height in pixels.
    public let height: Int
    /// The pixels, `(width + 7) / 8` bytes per row, top row first.
    public let packed: Data
}

/// Renders the glasses HUD (mic + camera status icons) ON THE PHONE using
/// SF Symbols + CoreGraphics, then thresholds to a 1-bit white-on-black bitmap
/// to blit on the Frame. Rendering here (rather than drawing glyphs on-device)
/// gives full icon access + trivial slashes, and is verifiable before it ever
/// reaches the lens. White = lit pixels; black = see-through.
///
/// Show the result with `BrilliantManager.displayBitmap`.
public enum HUDRenderer {

    /// Draws the mic icon on the left and the camera icon on the right, and
    /// returns them as a 1-bit bitmap of `width` x `height` pixels.
    public static func render(
        mic: HUDMicState,
        camera: HUDCameraState,
        width: Int = 240,
        height: Int = 96
    ) -> FrameBitmap {
        var gray = [UInt8](repeating: 0, count: width * height)
        gray.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress,
                  let cg = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return }
            // Top-left origin, as UIKit and a flipped AppKit context draw: buffer row 0 is the top.
            cg.translateBy(x: 0, y: CGFloat(height))
            cg.scaleBy(x: 1, y: -1)
            draw(mic: mic, camera: camera, width: width, height: height, in: cg)
        }

        let rowBytes = (width + 7) / 8
        var packed = [UInt8](repeating: 0, count: rowBytes * height)
        for y in 0..<height {
            for x in 0..<width where gray[y * width + x] > 127 {
                packed[y * rowBytes + (x >> 3)] |= UInt8(0x80 >> (x & 7))
            }
        }
        return FrameBitmap(width: width, height: height, packed: Data(packed))
    }

    private static func draw(mic: HUDMicState, camera: HUDCameraState, width: Int, height: Int, in cg: CGContext) {
        #if canImport(UIKit)
        UIGraphicsPushContext(cg)
        defer { UIGraphicsPopContext() }
        #endif

        let iconPt = CGFloat(height) * 0.60
        let leftX = CGFloat(width) * 0.30
        let rightX = CGFloat(width) * 0.70

        func symbol(_ name: String, centerX: CGFloat) {
            #if canImport(UIKit)
            let cfg = UIImage.SymbolConfiguration(pointSize: iconPt, weight: .semibold)
            guard let img = UIImage(systemName: name, withConfiguration: cfg)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) else { return }
            let size = img.size
            img.draw(in: CGRect(x: centerX - size.width / 2, y: (CGFloat(height) - size.height) / 2,
                                width: size.width, height: size.height))
            #elseif canImport(AppKit)
            guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: iconPt, weight: .semibold)) else { return }
            let size = img.size
            var proposed = CGRect(origin: .zero, size: size)
            guard let shape = img.cgImage(forProposedRect: &proposed, context: nil, hints: nil),
                  let white = whiteImage(from: shape) else { return }
            let rect = CGRect(x: centerX - size.width / 2, y: (CGFloat(height) - size.height) / 2,
                              width: size.width, height: size.height)
            cg.saveGState()
            cg.setBlendMode(.lighten)
            // CGImages draw bottom-up: flip back within the icon's rectangle.
            cg.translateBy(x: 0, y: rect.maxY + rect.minY)
            cg.scaleBy(x: 1, y: -1)
            cg.draw(white, in: rect)
            cg.restoreGState()
            #endif
        }

        switch mic {
        case .listening: symbol("mic.fill", centerX: leftX)
        case .muted:     symbol("mic.slash.fill", centerX: leftX)
        case .hidden:    break
        }

        switch camera {
        case .idle:      symbol("camera", centerX: rightX)
        case .capturing: symbol("camera.fill", centerX: rightX)
        case .off:
            symbol("camera", centerX: rightX)
            cg.setStrokeColor(gray: 1, alpha: 1)
            cg.setLineWidth(CGFloat(height) * 0.075)
            cg.setLineCap(.round)
            let s = CGFloat(height) * 0.30
            cg.move(to: CGPoint(x: rightX - s, y: CGFloat(height) / 2 + s))
            cg.addLine(to: CGPoint(x: rightX + s, y: CGFloat(height) / 2 - s))
            cg.strokePath()
        case .hidden:    break
        }
    }

    #if !canImport(UIKit) && canImport(AppKit)
    /// The symbol's coverage as a gray image: white where the symbol is.
    private static func whiteImage(from shape: CGImage) -> CGImage? {
        let width = shape.width, height = shape.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(shape, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        let coverage = stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] }
        guard drawn, let provider = CGDataProvider(data: Data(coverage) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
    #endif
}
