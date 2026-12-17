import Foundation

// The SDK's motion sensor and camera-exposure messages: RxIMU with heading and
// magnetometer calibration (heading.py, calibration.py), TxAutoExpSettings,
// TxManualExpSettings, RxAutoExpResult and RxMeteringData.

/// Three numbers: x, y, z. The SDK's host frame is +X right, +Y forward, +Z up.
public struct Vector3: Sendable, Equatable, Codable {
    public var x: Double, y: Double, z: Double
    public init(_ x: Double, _ y: Double, _ z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    public init(from decoder: Decoder) throws {
        var values = try decoder.unkeyedContainer()
        self.init(try values.decode(Double.self), try values.decode(Double.self), try values.decode(Double.self))
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.unkeyedContainer()
        try values.encode(x)
        try values.encode(y)
        try values.encode(z)
    }

    var length: Double { Vector3.dot(self, self).squareRoot() }
    static func + (a: Vector3, b: Vector3) -> Vector3 { Vector3(a.x + b.x, a.y + b.y, a.z + b.z) }
    static func dot(_ a: Vector3, _ b: Vector3) -> Double {
        let xy: Double = a.x * b.x + a.y * b.y
        return xy + a.z * b.z
    }
    func scaled(_ k: Double) -> Vector3 { Vector3(x * k, y * k, z * k) }
    /// `rows · v`
    static func times(_ rows: [Vector3], _ v: Vector3) -> Vector3 { Vector3(dot(rows[0], v), dot(rows[1], v), dot(rows[2], v)) }
    /// `rowsᵀ · v`
    static func timesTransposed(_ rows: [Vector3], _ v: Vector3) -> Vector3 {
        rows[0].scaled(v.x) + rows[1].scaled(v.y) + rows[2].scaled(v.z)
    }
}

/// A little-endian Float32 at `at`.
func floatLE(_ bytes: [UInt8], _ at: Int) -> Double {
    let bits = bytes[at ..< at + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    return Double(Float(bitPattern: bits))
}

/// One IMU reading as the glasses sent it (`IMURawData`).
public struct IMURawData: Sendable, Equatable {
    public var compass: Vector3
    public var accel: Vector3
}

/// One IMU reading (`IMUData`): smoothed values, the raw ones, and pitch and
/// roll from the accelerometer, in degrees.
public struct IMUData: Sendable, Equatable {
    public var compass: Vector3
    public var accel: Vector3
    public var raw: IMURawData?

    public init(compass: Vector3, accel: Vector3, raw: IMURawData? = nil) {
        self.compass = compass
        self.accel = accel
        self.raw = raw
    }

    public var pitch: Double { atan2(accel.y, accel.z) * 180 / .pi }
    public var roll: Double { atan2(accel.x, accel.z) * 180 / .pi }

    /// `[code][pad][6 × Float32 LE: compass x y z, accel x y z]`, as `imu.lua` sends it.
    static func parse(_ data: Data) -> IMURawData? {
        let bytes = [UInt8](data)
        guard bytes.count >= 26 else { return nil }
        let values = (0 ..< 6).map { floatLE(bytes, 2 + $0 * 4) }
        return IMURawData(compass: Vector3(values[0], values[1], values[2]), accel: Vector3(values[3], values[4], values[5]))
    }
}

/// A moving average over the last `maxSize` readings (`SensorBuffer`).
struct SensorBuffer {
    let maxSize: Int
    private var values: [Vector3] = []
    init(maxSize: Int) { self.maxSize = max(1, maxSize) }
    mutating func add(_ value: Vector3) {
        values.append(value)
        if values.count > maxSize { values.removeFirst() }
    }
    var average: Vector3 {
        guard !values.isEmpty else { return Vector3(0, 0, 0) }
        let n = Double(values.count)
        return Vector3(values.reduce(0) { $0 + $1.x } / n, values.reduce(0) { $0 + $1.y } / n, values.reduce(0) { $0 + $1.z } / n)
    }
}

/// IMU readings on code 0x0A (`RxIMU`), averaged over `smoothingSamples`.
@MainActor
public final class RxIMU {
    public let imuFlag: UInt8
    public let smoothingSamples: Int
    private var compass: SensorBuffer
    private var accel: SensorBuffer
    private var continuation: AsyncStream<IMUData>.Continuation?

    public init(imuFlag: UInt8 = 0x0A, smoothingSamples: Int = 1) {
        self.imuFlag = imuFlag
        self.smoothingSamples = smoothingSamples
        compass = SensorBuffer(maxSize: smoothingSamples)
        accel = SensorBuffer(maxSize: smoothingSamples)
    }

    public func attach(_ msg: BrilliantMsg) -> AsyncStream<IMUData> {
        let (stream, continuation) = AsyncStream<IMUData>.makeStream()
        self.continuation = continuation
        msg.registerDataResponseHandler(self, codes: [imuFlag]) { [weak self] in self?.handleData($0) }
        return stream
    }

    /// One whole message, code first.
    public func handleData(_ data: Data) {
        guard let reading = process(data) else { return }
        continuation?.yield(reading)
    }

    /// The smoothed reading for one message, without a stream.
    public func process(_ data: Data) -> IMUData? {
        guard let raw = IMUData.parse(data) else { return nil }
        compass.add(raw.compass)
        accel.add(raw.accel)
        return IMUData(compass: compass.average, accel: accel.average, raw: raw)
    }

    public func detach(_ msg: BrilliantMsg) {
        msg.unregisterDataResponseHandler(self)
        continuation?.finish()
        continuation = nil
    }
}

/// Compass headings (`heading.py`), in degrees: 0 north, 90 east, turning right increases.
public enum Heading {
    /// From the horizontal magnetometer axes, for a level device (`basic_heading`).
    public static func basicHeading(magX: Double, magY: Double) -> Double {
        wrap(atan2(magY, magX) * 180 / .pi - 90)
    }

    /// With tilt removed using gravity, whose sign does not matter (`tilt_compensated_heading`).
    public static func tiltCompensatedHeading(mag: Vector3, gravity: Vector3) -> Double {
        var g = gravity
        let size = g.length
        if size > 0 { g = Vector3(g.x / size, g.y / size, g.z / size) }
        let along = Vector3.dot(mag, g)
        return wrap(atan2(mag.y - along * g.y, mag.x - along * g.x) * 180 / .pi - 90)
    }

    /// A magnetic heading plus declination (east positive) is a true heading (`apply_declination`).
    public static func applyDeclination(_ heading: Double, _ declination: Double) -> Double {
        wrap(heading + declination)
    }

    /// One of 16 compass points (`degrees_to_cardinal`).
    public static func degreesToCardinal(_ degrees: Double) -> String {
        let names = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
        return names[Int(((wrap(degrees) + 11.25) / 22.5).rounded(.down)) % 16]
    }

    static func wrap(_ degrees: Double) -> Double {
        let value = degrees.truncatingRemainder(dividingBy: 360)
        return value < 0 ? value + 360 : value
    }
}

/// Magnetometer calibration (`MagCalibration`): hard-iron offset, the rotation
/// from the magnetometer's axes to the accelerometer's, and a heading offset.
/// Saved as the SDK's JSON, so a file from Python's `imu_calibrate.py` loads here.
public struct MagCalibration: Sendable, Equatable, Codable {
    public static let haloDefaultAlignment: [Vector3] = [
        Vector3(-0.005078, -0.998944, -0.045656),
        Vector3(0.999975, -0.005296, 0.004647),
        Vector3(-0.004884, -0.045631, 0.998946),
    ]
    public static let identity: [Vector3] = [Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, 1)]

    public var offset: Vector3
    /// Three rows.
    public var matrix: [Vector3]
    public var headingOffsetDeg: Double
    /// The mean field strength, in raw units.
    public var fieldUT: Double

    enum CodingKeys: String, CodingKey {
        case offset, matrix
        case headingOffsetDeg = "heading_offset_deg"
        case fieldUT = "field_uT"
    }

    public init(offset: Vector3 = Vector3(0, 0, 0), matrix: [Vector3] = MagCalibration.haloDefaultAlignment,
                headingOffsetDeg: Double = 0, fieldUT: Double = 0) {
        self.offset = offset
        self.matrix = matrix
        self.headingOffsetDeg = headingOffsetDeg
        self.fieldUT = fieldUT
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        offset = try c.decode(Vector3.self, forKey: .offset)
        matrix = try c.decode([Vector3].self, forKey: .matrix)
        headingOffsetDeg = try c.decodeIfPresent(Double.self, forKey: .headingOffsetDeg) ?? 0
        fieldUT = try c.decodeIfPresent(Double.self, forKey: .fieldUT) ?? 0
    }

    /// `matrix × (mag + offset)`.
    public func apply(_ mag: Vector3) -> Vector3 {
        Vector3.times(matrix, mag + offset)
    }

    /// The tilt-compensated true heading of one raw reading.
    public func heading(mag: Vector3, accel: Vector3, declination: Double = 0) -> Double {
        Heading.wrap(Heading.tiltCompensatedHeading(mag: apply(mag), gravity: accel) + headingOffsetDeg + declination)
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url)
    }

    public static func load(from url: URL) throws -> MagCalibration {
        try JSONDecoder().decode(MagCalibration.self, from: Data(contentsOf: url))
    }

    // MARK: Solving (calibration tools, not the runtime path)

    /// A least-squares sphere through the readings (`fit_hard_iron`): the offset
    /// that centres them, and the radius.
    public static func fitHardIron(_ mag: [Vector3]) -> (offset: Vector3, radius: Double) {
        // Normal equations of [2x 2y 2z 1] · [cx cy cz d] = x² + y² + z².
        var ata = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
        var atb = [Double](repeating: 0, count: 4)
        for m in mag {
            let row = [2 * m.x, 2 * m.y, 2 * m.z, 1]
            let b = m.x * m.x + m.y * m.y + m.z * m.z
            for i in 0 ..< 4 {
                atb[i] += row[i] * b
                for j in 0 ..< 4 { ata[i][j] += row[i] * row[j] }
            }
        }
        let s = solve4(ata, atb)
        let center = Vector3(s[0], s[1], s[2])
        let radius = max(0, s[3] + Vector3.dot(center, center)).squareRoot()
        return (Vector3(-center.x, -center.y, -center.z), radius)
    }

    /// The heading offset that makes `calibration` read `knownHeading` for a level reference reading.
    public static func solveHeadingOffset(_ calibration: MagCalibration, referenceMag: Vector3, referenceAccel: Vector3,
                                          knownHeading: Double) -> Double {
        let raw = MagCalibration(offset: calibration.offset, matrix: calibration.matrix)
        return Heading.wrap(knownHeading - raw.heading(mag: referenceMag, accel: referenceAccel))
    }

    /// What `computeCalibration` found.
    public struct Info: Sendable {
        public var hardIronRadius: Double
        /// Spread of the angle between the field and gravity, before and after alignment.
        public var dipStdBeforeDeg: Double
        public var dipStdAfterDeg: Double
    }

    /// A whole calibration from a tumble covering many orientations (`compute_calibration`):
    /// hard iron, then the alignment rotation by a seeded random search, then,
    /// given a level reading facing a known bearing, the heading offset. The
    /// search is the SDK's; its random numbers are not numpy's, so results agree
    /// closely but not to the last digit.
    public static func computeCalibration(compass: [Vector3], accel: [Vector3], seed: UInt64 = 0,
                                          referenceMag: Vector3? = nil, referenceAccel: Vector3? = nil,
                                          referenceHeading: Double = 0) -> (MagCalibration, Info) {
        let (offset, radius) = fitHardIron(compass)
        let centred = compass.map { $0 + offset }
        let (matrix, before, after) = solveAlignment(centred, accel, seed: seed)
        var calibration = MagCalibration(offset: offset, matrix: matrix, fieldUT: radius)
        if let referenceMag, let referenceAccel {
            calibration.headingOffsetDeg = solveHeadingOffset(calibration, referenceMag: referenceMag,
                                                              referenceAccel: referenceAccel, knownHeading: referenceHeading)
        }
        return (calibration, Info(hardIronRadius: radius, dipStdBeforeDeg: before, dipStdAfterDeg: after))
    }

    static func rotation(_ e: Vector3) -> [Vector3] {
        let (cx, cy, cz) = (cos(e.x), cos(e.y), cos(e.z))
        let (sx, sy, sz) = (sin(e.x), sin(e.y), sin(e.z))
        // Rx · Ry · Rz
        let sxsy: Double = sx * sy, cxsy: Double = cx * sy
        let row1 = Vector3(sxsy * cz + cx * sz, cx * cz - sxsy * sz, -sx * cy)
        let row2 = Vector3(sx * sz - cxsy * cz, cxsy * sz + sx * cz, cx * cy)
        return [Vector3(cy * cz, -cy * sz, sy), row1, row2]
    }

    static func solveAlignment(_ mag: [Vector3], _ accel: [Vector3], seed: UInt64) -> ([Vector3], Double, Double) {
        func unit(_ v: Vector3) -> Vector3 {
            let n = v.length
            return n > 0 ? Vector3(v.x / n, v.y / n, v.z / n) : v
        }
        let n = mag.map(unit)
        let a = accel.map(unit)
        var levelMask = a.map { $0.z > 0.85 }
        if levelMask.filter({ $0 }).count < 10 { levelMask = a.map { $0.z > 0.7 } }
        let level: [Vector3]? = levelMask.filter({ $0 }).count >= 10 ? zip(mag, levelMask).filter(\.1).map(\.0) : nil
        func rotate(_ r: [Vector3], _ v: Vector3) -> Vector3 { Vector3.times(r, v) }
        func dipStd(_ r: [Vector3]) -> Double {
            let angles = zip(n, a).map { acos(max(-1, min(1, Vector3.dot(rotate(r, $0), $1)))) * 180 / .pi }
            return standardDeviation(angles)
        }
        func levelCircle(_ r: [Vector3]) -> Double {
            guard let level else { return 0 }
            let h = level.map { m -> Double in
                let v = rotate(r, m)
                return (v.x * v.x + v.y * v.y).squareRoot()
            }
            return standardDeviation(h) / max(h.reduce(0, +) / Double(h.count), 1e-9)
        }
        func cost(_ e: Vector3) -> Double {
            let r = rotation(e)
            return dipStd(r) + 60 * levelCircle(r)
        }
        let before = dipStd(identity)
        let grid = stride(from: -180.0, to: 180, by: 30).map { $0 * .pi / 180 }
        var seeds: [(Double, Vector3)] = []
        for ex in grid { for ey in grid { for ez in grid {
            let e = Vector3(ex, ey, ez)
            seeds.append((cost(e), e))
        } } }
        seeds.sort { $0.0 < $1.0 }
        var random = SplitMix64(seed: seed)
        var best: (Double, Vector3)?
        for (_, start) in seeds.prefix(8) {
            var e = start
            var value = cost(e)
            var step = 30.0 * .pi / 180
            for iteration in 0 ..< 8000 {
                let candidate = Vector3(e.x + random.uniform(-step, step), e.y + random.uniform(-step, step),
                                        e.z + random.uniform(-step, step))
                let v = cost(candidate)
                if v < value { (e, value) = (candidate, v) }
                if iteration % 1000 == 999 { step *= 0.6 }
            }
            if best == nil || value < best!.0 { best = (value, e) }
        }
        let r = rotation(best!.1)
        return (r, before, dipStd(r))
    }

    static func standardDeviation(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
    }

    static func solve4(_ m: [[Double]], _ b: [Double]) -> [Double] {
        var a = m.enumerated().map { $0.element + [b[$0.offset]] }
        for col in 0 ..< 4 {
            let pivot = (col ..< 4).max { abs(a[$0][col]) < abs(a[$1][col]) }!
            a.swapAt(col, pivot)
            guard abs(a[col][col]) > 1e-12 else { continue }
            for row in 0 ..< 4 where row != col {
                let f = a[row][col] / a[col][col]
                for k in col ... 4 { a[row][k] -= f * a[col][k] }
            }
        }
        return (0 ..< 4).map { abs(a[$0][$0]) > 1e-12 ? a[$0][4] / a[$0][$0] : 0 }
    }
}

/// A small seeded generator, so a calibration run is repeatable.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform(_ low: Double, _ high: Double) -> Double {
        low + (high - low) * Double(next() >> 11) / Double(1 << 53)
    }
}

// MARK: - Camera exposure (Frame firmware)

/// Auto exposure and white balance settings (`TxAutoExpSettings`), for the SDK's
/// `camera.lua` (`parse_auto_exp_settings`). Frame firmware: Halo has no `frame.camera.auto`.
public struct TxAutoExpSettings: TxMessage, Equatable {
    /// 0 spot, 1 centre-weighted, 2 average.
    public var meteringIndex: Int
    public var exposure: Double
    public var exposureSpeed: Double
    public var shutterLimit: Int
    public var analogGainLimit: Int
    public var whiteBalanceSpeed: Double
    public var rgbGainLimit: Int

    public init(meteringIndex: Int = 1, exposure: Double = 0.1, exposureSpeed: Double = 0.45, shutterLimit: Int = 16383,
                analogGainLimit: Int = 16, whiteBalanceSpeed: Double = 0.5, rgbGainLimit: Int = 287) {
        self.meteringIndex = meteringIndex
        self.exposure = exposure
        self.exposureSpeed = exposureSpeed
        self.shutterLimit = shutterLimit
        self.analogGainLimit = analogGainLimit
        self.whiteBalanceSpeed = whiteBalanceSpeed
        self.rgbGainLimit = rgbGainLimit
    }

    /// `[metering][exposure×255][speed×255][shutter u16][gain][wb speed×255][rgb limit u16]`
    public func pack() -> Data {
        let shutter = shutterLimit & 0x3FFF, rgb = rgbGainLimit & 0x3FF
        return Data([UInt8(meteringIndex & 0xFF), Self.byte(exposure), Self.byte(exposureSpeed),
                     UInt8(shutter >> 8), UInt8(shutter & 0xFF), UInt8(analogGainLimit & 0xFF), Self.byte(whiteBalanceSpeed),
                     UInt8(rgb >> 8), UInt8(rgb & 0xFF)])
    }

    /// Python's `int(value * 255) & 0xFF`.
    static func byte(_ value: Double) -> UInt8 { UInt8(truncatingIfNeeded: Int((value * 255).rounded(.towardZero))) }
}

/// Manual exposure and white balance (`TxManualExpSettings`), for `camera.lua`'s
/// `parse_manual_exp_settings`. Frame firmware.
public struct TxManualExpSettings: TxMessage, Equatable {
    public var manualShutter: Int
    public var manualAnalogGain: Int
    public var manualRedGain: Int
    public var manualGreenGain: Int
    public var manualBlueGain: Int

    public init(manualShutter: Int = 3072, manualAnalogGain: Int = 16, manualRedGain: Int = 121,
                manualGreenGain: Int = 64, manualBlueGain: Int = 140) {
        self.manualShutter = manualShutter
        self.manualAnalogGain = manualAnalogGain
        self.manualRedGain = manualRedGain
        self.manualGreenGain = manualGreenGain
        self.manualBlueGain = manualBlueGain
    }

    /// `[shutter u16][gain][red u16][green u16][blue u16]`
    public func pack() -> Data {
        let s = manualShutter & 0x3FFF, r = manualRedGain & 0x3FF, g = manualGreenGain & 0x3FF, b = manualBlueGain & 0x3FF
        return Data([UInt8(s >> 8), UInt8(s & 0xFF), UInt8(manualAnalogGain & 0xFF), UInt8(r >> 8), UInt8(r & 0xFF),
                     UInt8(g >> 8), UInt8(g & 0xFF), UInt8(b >> 8), UInt8(b & 0xFF)])
    }
}

/// What one auto exposure step did (`RxAutoExpResult`, code 0x11).
public struct AutoExpResult: Sendable, Equatable {
    public struct RGB: Sendable, Equatable { public var r, g, b, average: Double }
    public var error: Double
    public var shutter: Double
    public var analogGain: Double
    public var redGain: Double
    public var greenGain: Double
    public var blueGain: Double
    public var centerWeightedAverage: Double
    public var scene: Double
    public var matrix: RGB
    public var spot: RGB

    /// `[code][16 × Float32 LE]`, as `camera.send_autoexp_result` sends it.
    public static func parse(_ data: Data) -> AutoExpResult? {
        let bytes = [UInt8](data)
        guard bytes.count >= 65 else { return nil }
        let v = (0 ..< 16).map { floatLE(bytes, 1 + $0 * 4) }
        return AutoExpResult(error: v[0], shutter: v[1], analogGain: v[2], redGain: v[3], greenGain: v[4], blueGain: v[5],
                             centerWeightedAverage: v[6], scene: v[7], matrix: RGB(r: v[8], g: v[9], b: v[10], average: v[11]),
                             spot: RGB(r: v[12], g: v[13], b: v[14], average: v[15]))
    }
}

/// The camera's spot and matrix colour averages (`RxMeteringData`, code 0x12).
public struct MeteringData: Sendable, Equatable {
    public var spotR, spotG, spotB, matrixR, matrixG, matrixB: Int

    /// `[code][spot r g b][matrix r g b]`
    public static func parse(_ data: Data) -> MeteringData? {
        let b = [UInt8](data)
        guard b.count >= 7 else { return nil }
        return MeteringData(spotR: Int(b[1]), spotG: Int(b[2]), spotB: Int(b[3]),
                            matrixR: Int(b[4]), matrixG: Int(b[5]), matrixB: Int(b[6]))
    }
}

/// Auto exposure results on code 0x11 (`RxAutoExpResult`).
@MainActor
public final class RxAutoExpResult {
    public let msgCode: UInt8
    private var continuation: AsyncStream<AutoExpResult>.Continuation?
    public init(msgCode: UInt8 = 0x11) { self.msgCode = msgCode }

    public func attach(_ msg: BrilliantMsg) -> AsyncStream<AutoExpResult> {
        let (stream, continuation) = AsyncStream<AutoExpResult>.makeStream()
        self.continuation = continuation
        msg.registerDataResponseHandler(self, codes: [msgCode]) { [weak self] in self?.handleData($0) }
        return stream
    }

    public func handleData(_ data: Data) {
        if let result = AutoExpResult.parse(data) { continuation?.yield(result) }
    }

    public func detach(_ msg: BrilliantMsg) {
        msg.unregisterDataResponseHandler(self)
        continuation?.finish()
        continuation = nil
    }
}

/// Metering data on code 0x12 (`RxMeteringData`).
@MainActor
public final class RxMeteringData {
    public let msgCode: UInt8
    private var continuation: AsyncStream<MeteringData>.Continuation?
    public init(msgCode: UInt8 = 0x12) { self.msgCode = msgCode }

    public func attach(_ msg: BrilliantMsg) -> AsyncStream<MeteringData> {
        let (stream, continuation) = AsyncStream<MeteringData>.makeStream()
        self.continuation = continuation
        msg.registerDataResponseHandler(self, codes: [msgCode]) { [weak self] in self?.handleData($0) }
        return stream
    }

    public func handleData(_ data: Data) {
        if let result = MeteringData.parse(data) { continuation?.yield(result) }
    }

    public func detach(_ msg: BrilliantMsg) {
        msg.unregisterDataResponseHandler(self)
        continuation?.finish()
        continuation = nil
    }
}

// MARK: - Halo picture controls

/// Halo's picture controls (`frame.camera.mpix.cid`), for `BrilliantManager.setCameraControl`.
public enum CameraControl: UInt8, Sendable, CaseIterable {
    case blackLevel = 0
    case gamma = 1
    /// Red gain, Q10 (1024 is 1.0).
    case redBalance = 2
    /// Blue gain, Q10 (1024 is 1.0).
    case blueBalance = 3
    case jpegQuality = 4
}

/// Colour statistics of the last camera frame (`frame.camera.mpix.get_stats`).
public struct CameraStats: Sendable, Equatable {
    public struct RGB: Sendable, Equatable { public var r, g, b: Int }
    public var average: RGB
    public var minimum: RGB
    public var maximum: RGB

    /// `[code][9 × Int32 BE]`
    static func parse(_ data: Data) -> CameraStats? {
        let b = [UInt8](data)
        guard b.count >= 37 else { return nil }
        let v = (0 ..< 9).map { i -> Int in
            let bits = b[(1 + i * 4) ..< (5 + i * 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return Int(Int32(bitPattern: bits))
        }
        return CameraStats(average: RGB(r: v[0], g: v[1], b: v[2]), minimum: RGB(r: v[3], g: v[4], b: v[5]),
                           maximum: RGB(r: v[6], g: v[7], b: v[8]))
    }
}
