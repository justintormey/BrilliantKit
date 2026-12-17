import CryptoKit
import Foundation

/// MCUmgr SMP, the protocol Halo's firmware updates use (brilliant_sdk `_smp.py`).
public enum SMP {
    public static let serviceUUID = "8D53DC1D-1DB7-4CD3-868B-8A527460AA84"
    public static let characteristicUUID = "DA2E7828-FBCE-4E01-AE9E-261174997C48"

    public enum Op: UInt8, Sendable { case read = 0, readResponse = 1, write = 2, writeResponse = 3 }
    public static let groupOS: UInt16 = 0
    public static let groupImage: UInt16 = 1
    public static let idImageState: UInt8 = 0
    public static let idImageUpload: UInt8 = 1
    public static let idOSReset: UInt8 = 5

    /// `[op][flags 0][length u16][group u16][sequence][id][CBOR]`
    public static func packet(op: Op, group: UInt16, id: UInt8, sequence: UInt8, body: Data) -> Data {
        var out = Data([op.rawValue, 0, UInt8(body.count >> 8 & 0xFF), UInt8(body.count & 0xFF)])
        out.append(contentsOf: [UInt8(group >> 8), UInt8(group & 0xFF), sequence, id])
        out.append(body)
        return out
    }
}

/// A firmware update that failed (`OtaError`).
public struct OTAError: Error, Equatable, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Sends SMP requests and matches responses by sequence number (`SmpClient`).
/// `write` sends one packet; pass every notification to `feed(_:)`.
@MainActor
public final class SMPClient {
    private let write: (Data) async throws -> Void
    private var sequence: UInt8 = 0
    private var buffer = Data()
    private var pending: [UInt8: (expected: SMP.Op, continuation: CheckedContinuation<CBOR, Error>)] = [:]

    public init(write: @escaping (Data) async throws -> Void) { self.write = write }

    /// Takes notification bytes, puts packets together and answers the request each one is for.
    public func feed(_ chunk: Data) {
        buffer.append(chunk)
        while buffer.count >= 8 {
            let bytes = [UInt8](buffer.prefix(8))
            let total = 8 + (Int(bytes[2]) << 8 | Int(bytes[3]))
            guard buffer.count >= total else { return }
            let packet = Data(buffer.prefix(total))
            buffer = Data(buffer.dropFirst(total))
            guard let waiter = pending.removeValue(forKey: bytes[6]) else { continue }   // stale or unasked
            let result: Result<CBOR, Error>
            do {
                let payload = try CBOR.decode(Data(packet.dropFirst(8)))
                if bytes[0] != waiter.expected.rawValue {
                    result = .failure(OTAError("Unexpected SMP op \(bytes[0])"))
                } else if let rc = payload["rc"]?.int, rc != 0 {
                    result = .failure(OTAError("SMP error rc=\(rc)"))
                } else {
                    result = .success(payload)
                }
            } catch {
                result = .failure(OTAError("Bad SMP response: \(error)"))
            }
            waiter.continuation.resume(with: result)
        }
    }

    /// Sends one request and returns the response's CBOR; `OTAError` on an SMP error or timeout.
    public func request(_ op: SMP.Op, group: UInt16, id: UInt8, _ payload: CBOR = [:],
                        timeout: Double = 8) async throws -> CBOR {
        let seq = sequence
        sequence &+= 1
        let packet = SMP.packet(op: op, group: group, id: id, sequence: seq, body: payload.encoded())
        let expected: SMP.Op = op == .read ? .readResponse : .writeResponse
        return try await withCheckedThrowingContinuation { continuation in
            pending[seq] = (expected, continuation)
            Task {
                do { try await write(packet) } catch { finish(seq, .failure(error)) }
                try? await Task.sleep(for: .seconds(timeout))
                finish(seq, .failure(OTAError("SMP response timed out for group \(group), id \(id)")))
            }
        }
    }

    private func finish(_ seq: UInt8, _ result: Result<CBOR, Error>) {
        pending.removeValue(forKey: seq)?.continuation.resume(with: result)
    }

    /// Fails every request still waiting.
    func cancelAll(_ error: Error) {
        let waiting = pending
        pending = [:]
        for waiter in waiting.values { waiter.continuation.resume(throwing: error) }
    }
}

// MARK: - Halo firmware update

extension BrilliantBle {
    private func otaStart() async throws -> SMPClient {
        guard isConnected else { throw OTAError("Device is not connected") }
        guard type == .halo else { throw OTAError("OTA firmware update is only supported on Halo devices") }
        let transport = self.transport
        let client = SMPClient { try await transport.writeSMP($0) }
        do {
            try await transport.openSMP { [weak client] data in client?.feed(data) }
        } catch BrilliantError.notSupported {
            throw OTAError("SMP service not found on device; its firmware may not support OTA updates")
        }
        return client
    }

    /// Flashes signed app firmware (`zephyr.signed.bin`) to Halo over MCUmgr SMP
    /// (`ota_flash_firmware`), and returns the MCUboot hash of the uploaded image.
    ///
    /// - Parameters:
    ///   - progress: called with bytes sent and total after each acknowledged chunk.
    ///   - confirm: true makes the image permanent before the reboot. False marks it
    ///     for one test boot: MCUboot goes back to the old firmware on the next
    ///     reboot unless `otaConfirm()` is called after reconnecting.
    ///   - reboot: reboots Halo to apply it; the link drops.
    ///   - chunkSize: upload bytes per SMP packet.
    ///
    /// First flashing and bootloader flashing still need Alif's wired tools.
    @discardableResult
    public func otaFlashFirmware(_ firmware: Data, progress: ((Int, Int) -> Void)? = nil, confirm: Bool = true,
                                 reboot: Bool = true, chunkSize: Int = 384) async throws -> Data {
        let smp = try await otaStart()
        defer { transport.closeSMP() }
        // A stack that does not answer fails here, before anything is erased.
        _ = try await smp.request(.read, group: SMP.groupImage, id: SMP.idImageState)
        let sha = Data(SHA256.hash(data: firmware))
        var offset = 0
        while offset < firmware.count {
            let chunk = firmware.subdata(in: offset ..< min(offset + chunkSize, firmware.count))
            let payload: CBOR = offset == 0
                ? ["image": 0, "len": CBOR(firmware.count), "sha": .bytes(sha), "off": 0, "data": .bytes(chunk)]
                : ["off": CBOR(offset), "data": .bytes(chunk)]
            let response: CBOR
            do {
                // The first chunk can take long while Halo erases flash.
                response = try await smp.request(.write, group: SMP.groupImage, id: SMP.idImageUpload, payload,
                                                 timeout: offset == 0 ? 90 : 30)
            } catch {
                throw OTAError("Upload failed at offset \(offset): \(error.localizedDescription)")
            }
            offset = response["off"]?.int ?? offset + chunk.count
            progress?(offset, firmware.count)
        }
        let state = try await smp.request(.read, group: SMP.groupImage, id: SMP.idImageState)
        let images = (state["images"]?.arrayValue ?? []).filter { $0["hash"]?.data != nil }
        guard let candidate = images.first(where: { $0["slot"]?.int == 1 }) ?? images.first(where: { $0["active"]?.boolValue == false }),
              let hash = candidate["hash"]?.data else {
            throw OTAError("No uploaded image found in slot 1")
        }
        _ = try await smp.request(.write, group: SMP.groupImage, id: SMP.idImageState, ["hash": .bytes(hash), "confirm": .bool(confirm)])
        if reboot {
            // A link that drops during the reboot is normal.
            _ = try? await smp.request(.write, group: SMP.groupOS, id: SMP.idOSReset, timeout: 3)
        }
        return hash
    }

    /// Makes the running firmware permanent (`ota_confirm`), after a test boot of an
    /// image flashed with `confirm: false`.
    public func otaConfirm() async throws {
        let smp = try await otaStart()
        defer { transport.closeSMP() }
        _ = try await smp.request(.write, group: SMP.groupImage, id: SMP.idImageState, ["confirm": true])
    }

    /// The firmware images Halo holds: slot, version, hash and flags (`images` of the image-state read).
    public func otaImageState() async throws -> CBOR {
        let smp = try await otaStart()
        defer { transport.closeSMP() }
        return try await smp.request(.read, group: SMP.groupImage, id: SMP.idImageState)
    }
}
