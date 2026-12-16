import UIKit

/// Mic indicator state for the glasses HUD.
///
/// Part of `HUDRenderer`, which is not ready on Halo. May become internal before 1.0.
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
/// Part of `HUDRenderer`, which is not ready on Halo. May become internal before 1.0.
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
/// Low-level and not ready: bitmaps do not draw on Halo yet (see
/// `BrilliantManager.displayBitmap`). May become internal before 1.0.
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
/// Not ready on Halo: bitmaps do not draw there yet, and neither glasses
/// program shows one. May become internal before 1.0.
public enum HUDRenderer {

    /// Draws the mic icon on the left and the camera icon on the right, and
    /// returns them as a 1-bit bitmap of `width` x `height` pixels.
    public static func render(
        mic: HUDMicState,
        camera: HUDCameraState,
        width: Int = 240,
        height: Int = 96
    ) -> FrameBitmap {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            let iconPt = CGFloat(height) * 0.60
            let leftX = CGFloat(width) * 0.30
            let rightX = CGFloat(width) * 0.70

            func draw(_ symbol: String, centerX: CGFloat) {
                let cfg = UIImage.SymbolConfiguration(pointSize: iconPt, weight: .semibold)
                guard let img = UIImage(systemName: symbol, withConfiguration: cfg)?
                    .withTintColor(.white, renderingMode: .alwaysOriginal) else { return }
                let r = CGRect(
                    x: centerX - img.size.width / 2,
                    y: (CGFloat(height) - img.size.height) / 2,
                    width: img.size.width,
                    height: img.size.height
                )
                img.draw(in: r)
            }

            switch mic {
            case .listening: draw("mic.fill", centerX: leftX)
            case .muted:     draw("mic.slash.fill", centerX: leftX)
            case .hidden:    break
            }

            switch camera {
            case .idle:      draw("camera", centerX: rightX)
            case .capturing: draw("camera.fill", centerX: rightX)
            case .off:
                draw("camera", centerX: rightX)
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(CGFloat(height) * 0.075)
                cg.setLineCap(.round)
                let s = CGFloat(height) * 0.30
                cg.move(to: CGPoint(x: rightX - s, y: CGFloat(height) / 2 + s))
                cg.addLine(to: CGPoint(x: rightX + s, y: CGFloat(height) / 2 - s))
                cg.strokePath()
            case .hidden:    break
            }
        }
        return pack(image, width: width, height: height)
    }

    /// Threshold to 1-bit and pack row-major (top row first), MSB-first, 1 = lit.
    private static func pack(_ image: UIImage, width: Int, height: Int) -> FrameBitmap {
        guard let cg = image.cgImage else {
            return FrameBitmap(width: width, height: height, packed: Data())
        }
        var gray = [UInt8](repeating: 0, count: width * height)
        gray.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                    data: base, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            // CoreGraphics origin is bottom-left; flip so buffer row 0 = top.
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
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
}
