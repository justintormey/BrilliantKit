import XCTest
@testable import BrilliantKit

/// The motion and exposure messages against brilliant_sdk: its own test vectors
/// (test_heading.py, test_calibration.py) and bytes from `make_sensor_fixtures.py`.
@MainActor
final class SDKSensorTests: XCTestCase {
    struct Fixture: Decodable {
        struct Tx: Decodable { let name: String; let fields: [String: Double]; let pack: String }
        struct Rx: Decodable { let name: String; let data: String; let values: [Double] }
        struct Calibration: Decodable {
            let mag: [[Double]], accel: [[Double]], offset: [Double], matrix: [[Double]]
            let field_uT: Double, dip_std_before_deg: Double, dip_std_after_deg: Double
        }
        let tx: [Tx]
        let rx: [Rx]
        let calibration: Calibration?
    }

    static func fixture() throws -> Fixture {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/sdk_sensors.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testExposureSettingsPackLikeTheSDK() throws {
        let fixture = try Self.fixture()
        XCTAssertGreaterThanOrEqual(fixture.tx.count, 4)
        for tx in fixture.tx {
            let f = tx.fields
            let packed: Data
            if tx.name == "TxAutoExpSettings" {
                packed = TxAutoExpSettings(meteringIndex: Int(f["metering_index"]!), exposure: f["exposure"]!,
                                           exposureSpeed: f["exposure_speed"]!, shutterLimit: Int(f["shutter_limit"]!),
                                           analogGainLimit: Int(f["analog_gain_limit"]!),
                                           whiteBalanceSpeed: f["white_balance_speed"]!, rgbGainLimit: Int(f["rgb_gain_limit"]!)).pack()
            } else {
                packed = TxManualExpSettings(manualShutter: Int(f["manual_shutter"]!), manualAnalogGain: Int(f["manual_analog_gain"]!),
                                             manualRedGain: Int(f["manual_red_gain"]!), manualGreenGain: Int(f["manual_green_gain"]!),
                                             manualBlueGain: Int(f["manual_blue_gain"]!)).pack()
            }
            XCTAssertEqual(packed.hex, tx.pack, "\(tx.name) \(f)")
        }
    }

    func testReceivedMessagesParseLikeTheSDK() throws {
        for rx in try Self.fixture().rx {
            let data = Data(hex: rx.data)
            let got: [Double]
            switch rx.name {
            case "RxIMU":
                let reading = try XCTUnwrap(RxIMU().process(data))
                got = [reading.compass.x, reading.compass.y, reading.compass.z, reading.accel.x, reading.accel.y,
                       reading.accel.z, reading.pitch, reading.roll]
            case "RxAutoExpResult":
                let r = try XCTUnwrap(AutoExpResult.parse(data))
                got = [r.error, r.shutter, r.analogGain, r.redGain, r.greenGain, r.blueGain, r.centerWeightedAverage, r.scene,
                       r.matrix.r, r.matrix.g, r.matrix.b, r.matrix.average, r.spot.r, r.spot.g, r.spot.b, r.spot.average]
            default:
                let m = try XCTUnwrap(MeteringData.parse(data))
                got = [m.spotR, m.spotG, m.spotB, m.matrixR, m.matrixG, m.matrixB].map(Double.init)
            }
            XCTAssertEqual(got.count, rx.values.count, rx.name)
            for (a, b) in zip(got, rx.values) { XCTAssertEqual(a, b, accuracy: 1e-9, rx.name) }
        }
    }

    func testIMUSmoothingAveragesTheLastSamples() {
        let imu = RxIMU(smoothingSamples: 2)
        func packet(_ v: Float) -> Data {
            var d = Data([0x0A, 0])
            for _ in 0 ..< 6 { withUnsafeBytes(of: v.bitPattern.littleEndian) { d.append(contentsOf: $0) } }
            return d
        }
        XCTAssertEqual(imu.process(packet(2))?.accel.x, 2)
        XCTAssertEqual(imu.process(packet(4))?.accel.x, 3)
        let third = imu.process(packet(8))
        XCTAssertEqual(third?.accel.x, 6)
        XCTAssertEqual(third?.raw?.accel.x, 8)
        XCTAssertNil(imu.process(Data([0x0A, 0, 1])))
    }

    // test_heading.py

    func testBasicHeadingCardinals() {
        for (mx, my, expected) in [(0.0, 1.0, 0.0), (-1.0, 0.0, 90.0), (0.0, -1.0, 180.0), (1.0, 0.0, 270.0)] {
            XCTAssertEqual(Heading.basicHeading(magX: mx, magY: my), expected, accuracy: 1e-6)
        }
        let turning = [(0.0, 1.0), (-1.0, 1.0), (-1.0, 0.0), (-1.0, -1.0), (0.0, -1.0)].map { Heading.basicHeading(magX: $0.0, magY: $0.1) }
        for (got, want) in zip(turning, [0.0, 45, 90, 135, 180]) { XCTAssertEqual(got, want, accuracy: 1e-6) }
        for degrees in stride(from: 0, to: 360, by: 7) {
            let r = Double(degrees) * .pi / 180
            let h = Heading.basicHeading(magX: cos(r), magY: sin(r))
            XCTAssertTrue(h >= 0 && h < 360)
        }
    }

    func testTiltCompensatedHeading() {
        for (mx, my) in [(0.0, 1.0), (1.0, 0.0), (0.5, -0.5), (-0.3, 0.8)] {
            XCTAssertEqual(Heading.tiltCompensatedHeading(mag: Vector3(mx, my, 0.7), gravity: Vector3(0, 0, 1)),
                           Heading.basicHeading(magX: mx, magY: my), accuracy: 1e-6)
        }
        XCTAssertEqual(Heading.tiltCompensatedHeading(mag: Vector3(0.3, 0.9, 0.2), gravity: Vector3(0, 0, 1)),
                       Heading.tiltCompensatedHeading(mag: Vector3(0.3, 0.9, 0.2), gravity: Vector3(0, 0, -1)), accuracy: 1e-6)
        let p = 25.0 * .pi / 180, bh = 0.44, bv = 0.90
        let mag = Vector3(-bh, bv * sin(p), bv * cos(p))
        XCTAssertEqual(Heading.tiltCompensatedHeading(mag: mag, gravity: Vector3(0, sin(p), cos(p))), 90, accuracy: 1e-6)
        XCTAssertGreaterThan(abs(Heading.basicHeading(magX: mag.x, magY: mag.y) - 90), 5)
    }

    func testDeclinationAndCardinals() {
        XCTAssertEqual(Heading.applyDeclination(0, 12.7), 12.7, accuracy: 1e-9)
        XCTAssertEqual(Heading.applyDeclination(355, 12.7), 7.7, accuracy: 1e-9)
        XCTAssertEqual(Heading.applyDeclination(5, -12.7), 352.3, accuracy: 1e-9)
        for (degrees, label) in [(0.0, "N"), (90, "E"), (180, "S"), (270, "W"), (45, "NE"), (359, "N"), (22, "NNE"), (350, "N")] {
            XCTAssertEqual(Heading.degreesToCardinal(degrees), label)
        }
    }

    // test_calibration.py

    func testDefaultAlignmentIsHalosAndARotation() {
        let m = MagCalibration().matrix
        XCTAssertEqual(m, MagCalibration.haloDefaultAlignment)
        for i in 0 ..< 3 {
            for j in 0 ..< 3 {
                XCTAssertEqual(Vector3.dot(m[i], m[j]), i == j ? 1 : 0, accuracy: 1e-4)
            }
        }
        let det = m[0].x * (m[1].y * m[2].z - m[1].z * m[2].y) - m[0].y * (m[1].x * m[2].z - m[1].z * m[2].x)
            + m[0].z * (m[1].x * m[2].y - m[1].y * m[2].x)
        XCTAssertEqual(det, 1, accuracy: 1e-4)
    }

    func testApplyOffsetThenMatrix() throws {
        XCTAssertEqual(MagCalibration(offset: Vector3(1, 2, 3), matrix: MagCalibration.identity).apply(Vector3(10, 20, 30)),
                       Vector3(11, 22, 33))
        let quarter = [Vector3(0, -1, 0), Vector3(1, 0, 0), Vector3(0, 0, 1)]
        XCTAssertEqual(MagCalibration(matrix: quarter).apply(Vector3(1, 0, 5)), Vector3(0, 1, 5))
        XCTAssertEqual(MagCalibration(offset: Vector3(1, 0, 0), matrix: quarter).apply(Vector3(2, 0, 0)), Vector3(0, 3, 0))
        let saved = MagCalibration(offset: Vector3(1.5, -2.5, 0.25), matrix: quarter, fieldUT: 470)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cal-\(UUID()).json")
        try saved.save(to: url)
        XCTAssertEqual(try MagCalibration.load(from: url), saved)
        // A file written by the Python SDK loads too.
        let python = #"{"offset": [1.5, -2.5, 0.25], "matrix": [[0.0, -1.0, 0.0], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0]], "heading_offset_deg": 0.0, "field_uT": 470.0}"#
        XCTAssertEqual(try JSONDecoder().decode(MagCalibration.self, from: Data(python.utf8)), saved)
    }

    /// test_calibration.py's synthetic tumble, made by numpy in make_sensor_fixtures.py:
    /// hard iron and an 18°/-22° misalignment are recovered as the SDK recovers them.
    func testSolverRecoversHardIronAndAlignmentLikeTheSDK() throws {
        let sdk = try XCTUnwrap(Self.fixture().calibration)
        let mag = sdk.mag.map { Vector3($0[0], $0[1], $0[2]) }, accel = sdk.accel.map { Vector3($0[0], $0[1], $0[2]) }
        let (calibration, info) = MagCalibration.computeCalibration(compass: mag, accel: accel)
        XCTAssertEqual(calibration.offset.x, sdk.offset[0], accuracy: 0.01)
        XCTAssertEqual(calibration.offset.y, sdk.offset[1], accuracy: 0.01)
        XCTAssertEqual(calibration.offset.z, sdk.offset[2], accuracy: 0.01)
        XCTAssertEqual(calibration.fieldUT, sdk.field_uT, accuracy: 0.01)
        XCTAssertEqual(info.dipStdBeforeDeg, sdk.dip_std_before_deg, accuracy: 1e-6)
        XCTAssertGreaterThan(info.dipStdBeforeDeg, 8)
        XCTAssertLessThan(info.dipStdAfterDeg, 1)
        // Aligned the same way: the corrected field, rotated, agrees with the SDK's matrix to within a degree.
        let ours = calibration.apply(mag[0]), theirs = MagCalibration(offset: calibration.offset,
            matrix: sdk.matrix.map { Vector3($0[0], $0[1], $0[2]) }).apply(mag[0])
        XCTAssertLessThan(acos(min(1, Vector3.dot(ours, theirs) / (ours.length * theirs.length))) * 180 / .pi, 1)
    }

    func testAlignedInputStaysAligned() throws {
        let sdk = try XCTUnwrap(Self.fixture().calibration)
        // The same tumble with the misalignment and hard iron taken out again.
        let back = MagCalibration.rotation(Vector3(18 * .pi / 180, -22 * .pi / 180, 0))
        let mag = sdk.mag.map { Vector3.timesTransposed(back, Vector3($0[0], $0[1], $0[2]) + Vector3(-120, 80, -60)) }
        let accel = sdk.accel.map { Vector3($0[0], $0[1], $0[2]) }
        let info = MagCalibration.computeCalibration(compass: mag, accel: accel).1
        XCTAssertLessThan(info.dipStdBeforeDeg, 1e-6)
        XCTAssertLessThan(info.dipStdAfterDeg, 1)
    }
}

/// A receiver nobody keeps still delivers: the message registry holds it until
/// `detach`, as brilliant_sdk's handler dict holds the bound method.
@MainActor
final class ReceiverLifetimeTests: XCTestCase {
    func testAnUnheldReceiverStillDelivers() async throws {
        let msg = BrilliantMsg(ble: BrilliantBle(transport: FakeTransport()))
        let photos = try RxPhoto(upright: false).attach(msg)
        let audio = RxAudio().attach(msg)
        for observer in msg.ble.dataObservers {
            observer(Data([0x07, 1, 2])); observer(Data([0x08, 3]))
            observer(Data([0x05, 9, 8])); observer(Data([0x06]))
        }
        // A freed receiver never yields, so wait with a timeout rather than forever.
        let photo = expectation(description: "photo"), clip = expectation(description: "clip")
        Task {
            for await picture in photos { XCTAssertEqual(picture, Data([1, 2, 3])); photo.fulfill(); break }
        }
        Task {
            for await samples in audio { XCTAssertEqual(samples, Data([9, 8])); clip.fulfill(); break }
        }
        await fulfillment(of: [photo, clip], timeout: 2)
    }
}
