import SwiftUI

// MARK: - Shared display derivations

/// Human-readable view of a `BrilliantManager`'s state, shared by the section
/// and the pill so labels never drift between them. MainActor-isolated because
/// it reads the manager's MainActor state; only used from SwiftUI view bodies.
@MainActor
public struct GlassesStatus {
    public let manager: BrilliantManager
    public init(_ manager: BrilliantManager) { self.manager = manager }

    public var isReady: Bool { manager.connectionState == .ready }

    public var isBusy: Bool {
        switch manager.connectionState {
        case .scanning, .connecting, .luaLoading, .reconnecting: return true
        case .disconnected, .choosing, .connected, .ready, .disconnecting: return false
        }
    }

    public var deviceName: String {
        if let chosen = manager.chosen { return chosen.name }
        switch manager.deviceType {
        case .halo: return "Halo"
        case .frame: return "Frame"
        case .unknown: return "Glasses"
        }
    }

    public var stateText: String {
        switch manager.connectionState {
        case .disconnected: return "Not connected"
        case .scanning: return "Looking…"
        case .choosing: return "Choose a pair below"
        case .connecting: return "Connecting…"
        case .luaLoading: return "Starting…"
        case .connected: return "Linked, but not working"
        case .reconnecting: return "Waiting for them…"
        case .ready: return "Connected"
        case .disconnecting: return "Disconnecting…"
        }
    }

    public func batteryIcon(_ level: Int) -> String {
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

// MARK: - Settings section (connect / verify / test)

/// A self-contained Settings section for connecting to and verifying Frame /
/// Halo glasses. Bind it to the app's shared `BrilliantManager` so connecting
/// here also powers the home pill and any voice session.
public struct GlassesStatusSection: View {
    @Bindable private var glasses: BrilliantManager
    @State private var lastEvent = ""

    public init(glasses: BrilliantManager) {
        self.glasses = glasses
    }

    public var body: some View {
        let status = GlassesStatus(glasses)
        Section {
            HStack(spacing: 12) {
                Image(systemName: "eyeglasses")
                    .font(.title2)
                    .foregroundStyle(status.isReady ? .green : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(status.deviceName)
                    Text(status.stateText)
                        .font(.caption)
                        .foregroundStyle(status.isReady ? .green : .secondary)
                }

                Spacer()

                if let battery = glasses.batteryLevel {
                    Label("\(battery)%", systemImage: status.batteryIcon(battery))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .labelStyle(.titleAndIcon)
                }
                if glasses.isCharging == true {
                    Image(systemName: "bolt.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .accessibilityLabel("Charging")
                }
                if status.isBusy { ProgressView() }
            }

            if let problem = glasses.problem {
                Text(problem)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            if let firmware = glasses.firmwareVersion, glasses.isHalo {
                Text("Firmware \(firmware)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let advice = glasses.firmwareAdvice {
                Text(advice)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            if glasses.connectionState == .choosing || (glasses.connectionState == .scanning && glasses.nearby.count > 1) {
                ForEach(glasses.nearby) { pair in
                    Button { glasses.choose(pair) } label: {
                        Label(pair.name, systemImage: "eyeglasses")
                    }
                }
                if glasses.nearby.isEmpty {
                    HStack { ProgressView(); Text("Looking for glasses…").foregroundStyle(.secondary) }
                }
            }

            if glasses.startupProgramSuspected {
                Button(role: .destructive) {
                    Task { await glasses.removeStartupProgram() }
                } label: {
                    Label("Remove the Other App's Startup Program", systemImage: "trash")
                }
            }

            if glasses.connectionState == .disconnected {
                Button {
                    Task { await glasses.connectAndPrepare() }
                } label: {
                    Label("Connect to Glasses", systemImage: "antenna.radiowaves.left.and.right")
                }
            } else {
                Button(role: .destructive) {
                    glasses.disconnect()
                } label: {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
                if glasses.connectionState == .connected {
                    Button("Try Again") { Task { await glasses.connectAndPrepare() } }
                }
                if status.isReady {
                    Button {
                        Task { try? await glasses.displayText("Connected") }
                    } label: {
                        Label("Send Test to Display", systemImage: "textformat")
                    }
                }
            }

            if glasses.chosen != nil {
                Button { glasses.chooseAnother() } label: {
                    Label("Use Different Glasses", systemImage: "arrow.triangle.2.circlepath")
                }
            }

            if !lastEvent.isEmpty {
                Text(lastEvent)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } header: {
            Text("Frame / Halo Glasses")
        } footer: {
            Text("The app connects only to the pair you choose. Close the Noa app first: glasses talk to one app at a time.")
        }
        .onAppear {
            glasses.onEvent = { event in Task { @MainActor in lastEvent = event } }
        }
    }
}

// MARK: - Home-screen pill (always-visible glance)

/// Compact, tappable status pill for a toolbar / home screen. Shows the shared
/// connection at a glance; tapping triggers `onTap` (e.g. open Settings, or
/// connect directly).
public struct GlassesStatusPill: View {
    private var glasses: BrilliantManager
    private var onTap: () -> Void

    public init(glasses: BrilliantManager, onTap: @escaping () -> Void) {
        self.glasses = glasses
        self.onTap = onTap
    }

    public var body: some View {
        let status = GlassesStatus(glasses)
        Button(action: onTap) {
            HStack(spacing: 4) {
                Image(systemName: "eyeglasses")
                if status.isReady {
                    Text(status.deviceName)
                    if let b = glasses.batteryLevel { Text("\(b)%") }
                    if glasses.isCharging == true {
                        Image(systemName: "bolt.fill").accessibilityLabel("Charging")
                    }
                } else if status.isBusy {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Text("Connect")
                }
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(status.isReady ? Color.green.opacity(0.18) : Color.gray.opacity(0.18))
            )
            .foregroundStyle(status.isReady ? .green : .secondary)
        }
        .buttonStyle(.plain)
    }
}
