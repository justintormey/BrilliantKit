import SwiftUI

// MARK: - Shared display derivations

/// Human-readable view of a `BrilliantManager`'s state, shared by the section
/// and the pill so labels never drift between them. MainActor-isolated because
/// it reads the manager's MainActor state; only used from SwiftUI view bodies.
@MainActor
public struct GlassesStatus {
    /// The manager this describes.
    public let manager: BrilliantManager
    /// Describes `manager`.
    public init(_ manager: BrilliantManager) { self.manager = manager }

    /// The glasses program is running (`.ready`).
    public var isReady: Bool { manager.connectionState == .ready }

    /// Something is under way (looking, connecting, starting or reconnecting):
    /// show a spinner.
    public var isBusy: Bool {
        switch manager.connectionState {
        case .scanning, .connecting, .luaLoading, .reconnecting: return true
        case .disconnected, .choosing, .connected, .ready, .disconnecting: return false
        }
    }

    /// The chosen pair's name, or "Halo", "Frame" or "Glasses".
    public var deviceName: String {
        if let chosen = manager.chosen { return chosen.name }
        switch manager.deviceType {
        case .halo: return "Halo"
        case .frame: return "Frame"
        case .unknown: return "Glasses"
        }
    }

    /// The connection state in a few words, for a label.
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

    /// The SF Symbol name for a battery percentage, in steps of 25.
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
///
/// Use it inside a `Form` or `List`. It shows the state, battery, firmware
/// advice and problems, and buttons to connect, choose a pair, disconnect,
/// test the display and remove another app's startup program.
///
/// When it appears it sets `glasses.onEvent` to show the latest log line,
/// replacing any handler your app set. It does not put the old one back when
/// it goes away, so set yours again afterwards if you need it.
public struct GlassesStatusSection: View {
    @Bindable private var glasses: BrilliantManager
    @State private var lastEvent = ""

    /// Shows and controls `glasses`, the app's shared manager.
    public init(glasses: BrilliantManager) {
        self.glasses = glasses
    }

    /// The section's content.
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
///
/// It only reads the manager; it sets no callbacks.
public struct GlassesStatusPill: View {
    private var glasses: BrilliantManager
    private var onTap: () -> Void

    /// Shows `glasses` and calls `onTap` when tapped.
    public init(glasses: BrilliantManager, onTap: @escaping () -> Void) {
        self.glasses = glasses
        self.onTap = onTap
    }

    /// The pill's content.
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
