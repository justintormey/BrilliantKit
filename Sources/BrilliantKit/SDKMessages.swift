import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A message for the glasses program: the bytes after the message code.
public protocol TxMessage: Sendable {
    /// The payload, exactly as the SDK's `pack()` makes it.
    func pack() -> Data
}

// MARK: - To the glasses

/// Plain text at a position (`TxPlainText`), for the SDK's `plain_text.lua`.
public struct TxPlainText: TxMessage, Equatable {
    /// The text, sent as UTF-8.
    public var text: String
    /// 1-based x, 1 to 640.
    public var x: Int
    /// 1-based y, 1 to 400.
    public var y: Int
    /// Palette colour 1 to 15.
    public var paletteOffset: Int
    /// Character spacing.
    public var spacing: Int

    public init(text: String, x: Int = 1, y: Int = 1, paletteOffset: Int = 1, spacing: Int = 4) {
        self.text = text
        self.x = x
        self.y = y
        self.paletteOffset = paletteOffset
        self.spacing = spacing
    }

    /// `[x hi][x lo][y hi][y lo][palette][spacing][text]`
    public func pack() -> Data {
        Data([UInt8(x >> 8 & 0xFF), UInt8(x & 0xFF), UInt8(y >> 8 & 0xFF), UInt8(y & 0xFF),
              UInt8(paletteOffset & 0x0F), UInt8(spacing & 0xFF)]) + Data(text.utf8)
    }
}

/// A one-byte signal for the glasses program (`TxCode`), for the SDK's `code.lua`.
public struct TxCode: TxMessage, Equatable {
    public var value: Int
    public init(value: Int = 0) { self.value = value }
    public func pack() -> Data { Data([UInt8(value & 0xFF)]) }
}

/// Photo settings (`TxCaptureSettings`), for the SDK's `camera.lua`.
public struct TxCaptureSettings: TxMessage, Equatable {
    /// Even, 256 to 720.
    public var resolution: Int
    /// Index into VERY_LOW, LOW, MEDIUM, HIGH, VERY_HIGH.
    public var qualityIndex: Int
    /// -140 to 140.
    public var pan: Int
    /// Without the JPEG header (see `RxPhoto` with `isRaw`).
    public var raw: Bool

    public init(resolution: Int = 512, qualityIndex: Int = 4, pan: Int = 0, raw: Bool = false) {
        self.resolution = resolution
        self.qualityIndex = qualityIndex
        self.pan = pan
        self.raw = raw
    }

    /// `[quality][resolution/2 hi][lo][pan+140 hi][lo][raw]`
    public func pack() -> Data {
        let half = resolution / 2, pan = self.pan + 140
        return Data([UInt8(qualityIndex & 0xFF), UInt8(half >> 8 & 0xFF), UInt8(half & 0xFF),
                     UInt8(pan >> 8 & 0xFF), UInt8(pan & 0xFF), raw ? 1 : 0])
    }
}

// MARK: - From the glasses

/// Halo's button presses (`ClickType`), as the second byte of a 0x0B message.
public enum ClickType: UInt8, Sendable {
    case single = 1
    case double = 2
    /// Shorter than 2 seconds: holding that long turns Halo off.
    case long = 3
}

/// Button presses from a program that sends `[0x0B][ClickType]` (`RxClick`).
@MainActor
public final class RxClick {
    public let clickFlag: UInt8
    private var continuation: AsyncStream<ClickType>.Continuation?

    public init(clickFlag: UInt8 = 0x0B) { self.clickFlag = clickFlag }

    /// Starts listening; every press arrives on the stream.
    public func attach(_ msg: BrilliantMsg) -> AsyncStream<ClickType> {
        let (stream, continuation) = AsyncStream.makeStream(of: ClickType.self)
        self.continuation = continuation
        msg.registerDataResponseHandler(self, codes: [clickFlag]) { [weak self] in self?.handleData($0) }
        return stream
    }

    public func handleData(_ data: Data) {
        guard data.count >= 2, let click = ClickType(rawValue: data[data.startIndex + 1]) else { return }
        continuation?.yield(click)
    }

    public func detach(_ msg: BrilliantMsg) {
        msg.unregisterDataResponseHandler(self)
        continuation?.finish()
        continuation = nil
    }
}

/// Taps (`RxTap`): Halo sends `[0x09][1, 2 or 3]` per gesture; Frame sends a bare
/// `[0x09]` per tap, which is counted over `threshold`.
@MainActor
public final class RxTap {
    public let tapFlag: UInt8
    public let threshold: Duration
    private var continuation: AsyncStream<Int>.Continuation?
    private var lastTap: ContinuousClock.Instant?
    private var count = 0
    private var timer: Task<Void, Never>?

    public init(tapFlag: UInt8 = 0x09, threshold: Duration = .milliseconds(300)) {
        self.tapFlag = tapFlag
        self.threshold = threshold
    }

    /// Starts listening; each gesture's tap count arrives on the stream.
    public func attach(_ msg: BrilliantMsg) -> AsyncStream<Int> {
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self)
        self.continuation = continuation
        lastTap = nil
        count = 0
        msg.registerDataResponseHandler(self, codes: [tapFlag]) { [weak self] in self?.handleData($0) }
        return stream
    }

    public func handleData(_ data: Data) {
        if data.count >= 2, (1...3).contains(data[data.startIndex + 1]) {
            continuation?.yield(Int(data[data.startIndex + 1]))
            return
        }
        let now = ContinuousClock.now
        if let lastTap, now - lastTap < .milliseconds(40) {   // a bounce
            self.lastTap = now
            return
        }
        lastTap = now
        count += 1
        timer?.cancel()
        let wait = threshold
        timer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, self.count > 0 else { return }
            self.continuation?.yield(self.count)
            self.count = 0
        }
    }

    public func detach(_ msg: BrilliantMsg) {
        msg.unregisterDataResponseHandler(self)
        timer?.cancel()
        continuation?.finish()
        continuation = nil
        count = 0
    }
}

/// Microphone sound (`RxAudio`) on 0x05 (more) and 0x06 (last). Streaming, every
/// chunk arrives as it comes; otherwise the whole clip at the end. Nil marks the end.
@MainActor
public final class RxAudio {
    public let nonFinalChunkFlag: UInt8
    public let finalChunkFlag: UInt8
    public let streaming: Bool
    private var continuation: AsyncStream<Data?>.Continuation?
    private var buffer = Data()

    public init(nonFinalChunkFlag: UInt8 = 0x05, finalChunkFlag: UInt8 = 0x06, streaming: Bool = false) {
        self.nonFinalChunkFlag = nonFinalChunkFlag
        self.finalChunkFlag = finalChunkFlag
        self.streaming = streaming
    }

    public func attach(_ msg: BrilliantMsg) -> AsyncStream<Data?> {
        let (stream, continuation) = AsyncStream.makeStream(of: Data?.self)
        self.continuation = continuation
        buffer = Data()
        msg.registerDataResponseHandler(self, codes: [nonFinalChunkFlag, finalChunkFlag]) { [weak self] in self?.handleData($0) }
        return stream
    }

    public func handleData(_ data: Data) {
        guard let flag = data.first else { return }
        let chunk = Data(data.dropFirst())
        if streaming {
            if !chunk.isEmpty { continuation?.yield(chunk) }
            if flag == finalChunkFlag { continuation?.yield(nil) }
        } else {
            buffer.append(chunk)
            if flag == finalChunkFlag {
                continuation?.yield(buffer)
                continuation?.yield(nil)
                buffer = Data()
            }
        }
    }

    public func detach(_ msg: BrilliantMsg) {
        msg.unregisterDataResponseHandler(self)
        continuation?.finish()
        continuation = nil
        buffer = Data()
    }

    /// A WAV file around PCM straight from the glasses. 8-bit samples come signed
    /// and are made unsigned, as WAV wants.
    nonisolated public static func toWavBytes(_ pcm: Data, sampleRate: Int = 8000, bitsPerSample: Int = 8, channels: Int = 1) -> Data {
        func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)] }
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        var header = Array("RIFF".utf8) + le32(36 + pcm.count) + Array("WAVEfmt ".utf8) + le32(16) + le16(1) + le16(channels)
        header += le32(sampleRate) + le32(sampleRate * channels * bitsPerSample / 8)
        header += le16(channels * bitsPerSample / 8) + le16(bitsPerSample) + Array("data".utf8) + le32(pcm.count)
        let samples = bitsPerSample == 8 ? Data(pcm.map { $0 &+ 128 }) : pcm
        return Data(header) + samples
    }
}

/// Photos (`RxPhoto`) on 0x07 (more) and 0x08 (last), as JPEG. Raw photos come
/// without the 623-byte JPEG header, which is kept from an earlier full photo of
/// the same quality and resolution.
@MainActor
public final class RxPhoto {
    private static var jpegHeaders: [String: Data] = [:]
    public let nonFinalChunkFlag: UInt8
    public let finalChunkFlag: UInt8
    /// Turns the picture 90° counter-clockwise, to undo the sensor's orientation.
    public let upright: Bool
    public let isRaw: Bool
    public let quality: String?
    public let resolution: Int?
    private var continuation: AsyncStream<Data>.Continuation?
    private var image = Data()

    public init(nonFinalChunkFlag: UInt8 = 0x07, finalChunkFlag: UInt8 = 0x08, upright: Bool = true,
                isRaw: Bool = false, quality: String? = nil, resolution: Int? = nil) {
        self.nonFinalChunkFlag = nonFinalChunkFlag
        self.finalChunkFlag = finalChunkFlag
        self.upright = upright
        self.isRaw = isRaw
        self.quality = quality
        self.resolution = resolution
    }

    /// A header is kept for this quality and resolution.
    public static func hasJpegHeader(quality: String, resolution: Int) -> Bool {
        jpegHeaders["\(quality)_\(resolution)"] != nil
    }

    /// Throws `invalidData` for a raw receiver without quality and resolution.
    public func attach(_ msg: BrilliantMsg) throws -> AsyncStream<Data> {
        if isRaw, quality == nil || resolution == nil { throw BrilliantError.invalidData }
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.continuation = continuation
        image = Data()
        msg.registerDataResponseHandler(self, codes: [nonFinalChunkFlag, finalChunkFlag]) { [weak self] in self?.handleData($0) }
        return stream
    }

    public func handleData(_ data: Data) {
        guard let flag = data.first else { return }
        image.append(data.dropFirst())
        guard flag == finalChunkFlag else { return }
        defer { image = Data() }
        var jpeg = image
        let key = "\(quality ?? "")_\(resolution ?? 0)"
        if isRaw {
            guard let header = Self.jpegHeaders[key] else { return }
            jpeg = header + image
        } else if quality != nil, resolution != nil, Self.jpegHeaders[key] == nil {
            Self.jpegHeaders[key] = Data(image.prefix(623))
        }
        if upright, let turned = Self.rotatedCounterClockwise(jpeg) { jpeg = turned }
        continuation?.yield(jpeg)
    }

    public func detach(_ msg: BrilliantMsg) {
        msg.unregisterDataResponseHandler(self)
        continuation?.finish()
        continuation = nil
        image = Data()
    }

    nonisolated static func rotatedCounterClockwise(_ jpeg: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let picture = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = picture.width, height = picture.height
        guard let context = CGContext(data: nil, width: height, height: width, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // Counter-clockwise by 90°: the old top edge becomes the left edge.
        context.translateBy(x: CGFloat(height), y: 0)
        context.rotate(by: .pi / 2)
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let turned = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, turned, nil)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}
