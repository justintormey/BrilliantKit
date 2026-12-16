#if DEBUG
import Foundation
import Network

/// Debug-only link to a virtual Halo run by `Tools/halo-emulator/bridge.py`.
/// Each message on the wire is [4-byte length][kind][bytes].
@MainActor
public final class EmulatorTransport: GlassesTransport {
    public var onEvent: ((GlassesTransportEvent) -> Void)?

    private let ports: [UInt16]
    private var connection: NWConnection?
    private var inbox = Data()
    private var linked = false

    /// One virtual pair per port.
    public init(ports: [UInt16]) {
        self.ports = ports
    }

    public static func glasses(port: UInt16) -> DiscoveredGlasses {
        let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", port))!
        return DiscoveredGlasses(id: id, name: "Halo \(port)")
    }

    public func startDiscovery() {
        for port in ports { onEvent?(.discovered(Self.glasses(port: port))) }
    }

    public func stopDiscovery() {}

    public func connect(to id: UUID) {
        guard let port = ports.first(where: { Self.glasses(port: $0).id == id }) else {
            onEvent?(.unknownGlasses(id))
            return
        }
        let link = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
        connection = link
        inbox = Data()
        link.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.changed(state, link) }
        }
        link.start(queue: .main)
        receive(on: link)
    }

    private func changed(_ state: NWConnection.State, _ link: NWConnection) {
        guard link === connection else { return }
        switch state {
        case .ready:
            linked = true
            onEvent?(.linked(.halo))
        case .failed, .waiting:
            drop(link)
        default: break
        }
    }

    private func drop(_ link: NWConnection) {
        guard link === connection else { return }
        connection = nil
        linked = false
        link.cancel()
        onEvent?(.unlinked(nil))
    }

    private func receive(on link: NWConnection) {
        link.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, finished, error in
            MainActor.assumeIsolated {
                guard let self, link === self.connection else { return }
                if let data { self.take(data) }
                if finished || error != nil {
                    self.drop(link)
                } else {
                    self.receive(on: link)
                }
            }
        }
    }

    private func take(_ data: Data) {
        inbox.append(data)
        while inbox.count >= 5 {
            let length = inbox.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard inbox.count >= 4 + length else { return }
            let body = Data(inbox.dropFirst(5).prefix(length - 1))
            inbox = Data(inbox.dropFirst(4 + length))
            onEvent?(.received(body))
        }
    }

    public func disconnect() {
        connection?.cancel()
        connection = nil
        linked = false
    }

    /// What an iPhone usually negotiates at the low end.
    public var maxWriteLength: Int { linked ? 182 : 0 }

    public func write(_ data: Data, acknowledged: Bool) async throws {
        try await send(0, data)
    }

    public func writeSpeaker(_ data: Data) async throws {
        try await send(1, data)
    }

    public var canWriteSpeaker: Bool { linked }
    public var onSpeakerRoom: (() -> Void)?

    /// Hands the write to the connection straight away, so two writes can never swap.
    public func writeSpeakerNow(_ data: Data) {
        guard linked, let connection, data.count <= maxWriteLength else { return }
        connection.send(content: Self.frame(1, data), completion: .idempotent)
    }

    private static func frame(_ kind: UInt8, _ data: Data) -> Data {
        var packet = withUnsafeBytes(of: UInt32(data.count + 1).bigEndian) { Data($0) }
        packet.append(kind)
        packet.append(data)
        return packet
    }

    private func send(_ kind: UInt8, _ data: Data) async throws {
        guard linked, let connection else { throw BrilliantError.notConnected }
        guard data.count <= maxWriteLength else { throw BrilliantError.payloadTooLarge }
        let packet = Self.frame(kind, data)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }
}
#endif
