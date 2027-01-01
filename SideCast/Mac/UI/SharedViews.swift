//
//  SharedViews.swift
//  SideCast
//
//  Pieces used by both the menu bar and the settings window.
//

#if os(macOS)
import AppKit
import SwiftUI

/// One nearby receiver: status, audio mode, connect / disconnect.
struct ReceiverRow: View {
    enum Layout {
        /// Full labeled controls for wide containers (Settings window).
        case regular
        /// Compact single-row icon controls for narrower surfaces (menu bar, onboarding).
        case compact
    }

    @Environment(SenderController.self) private var sender
    let device: DeviceInfo
    /// Nil when the receiver is connected but not currently discovered.
    let peer: DiscoveredPeer?
    var layout: Layout = .regular
    var showsStatus = true

    var body: some View {
        let status = sender.status(for: device.id)
        HStack(spacing: 8) {
            deviceIcon(status: status)
            deviceIdentity(status: status)
            Spacer(minLength: 6)
            switch layout {
            case .regular:
                if status == .connected {
                    audioModePicker
                    MirrorMenu(receiverID: device.id)
                }
                regularConnectionButton(status: status)
            case .compact:
                HStack(spacing: 6) {
                    if status == .connected {
                        AudioModeMenu(receiverID: device.id)
                        MirrorMenu(receiverID: device.id)
                    }
                    compactConnectionButton(status: status)
                }
            }
        }
    }

    private func deviceIcon(status: LinkStatus) -> some View {
        Image(systemName: device.platform.symbolName)
            .frame(width: 20)
            .foregroundStyle(status == .connected ? Color.accentColor : .secondary)
    }

    private func deviceIdentity(status: LinkStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(device.name)
                    .lineLimit(1)
                if status == .connected && sender.isPremium(receiver: device.id) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .font(.caption)
                        .help(Text("Premium"))
                }
                if !showsStatus, status == .connected,
                   let link = sender.links[device.id], link != .unknown {
                    LinkLabel(link: link)
                        .labelStyle(.iconOnly)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(link.title ?? Text(""))
                }
            }
            if showsStatus {
                HStack(spacing: 5) {
                    StatusText(status: status)
                    if status == .connected, let link = sender.links[device.id], link != .unknown {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        LinkLabel(link: link)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .labelStyle(.titleAndIcon)
                            .labelIconToTitleSpacing(3)
                            .lineLimit(1)
                    }
                }
            } else if case .failed(let message) = status {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var audioModePicker: some View {
        Picker(selection: Binding(
            get: { sender.audioMode(for: device.id) },
            set: { sender.setAudioMode($0, for: device.id) }
        )) {
            Text("Low latency").tag(AudioMode.lowLatency)
            Text("High quality").tag(AudioMode.highQuality)
        } label: {
            EmptyView()
        }
        .labelsHidden()
        .fixedSize()
        .controlSize(.small)
        .accessibilityLabel(Text("Audio mode"))
    }

    @ViewBuilder
    private func regularConnectionButton(status: LinkStatus) -> some View {
        switch status {
        case .connected, .connecting, .pairing:
            Button("Disconnect") { sender.disconnect(device.id) }
                .controlSize(.small)
        case .available, .failed:
            if let peer {
                Button("Connect") { sender.connect(peer) }
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func compactConnectionButton(status: LinkStatus) -> some View {
        switch status {
        case .connected:
            Button {
                sender.disconnect(device.id)
            } label: {
                Image(systemName: "eject")
                    .frame(width: 14)
            }
            .controlSize(.small)
            .help(Text("Disconnect"))
            .accessibilityLabel(Text("Disconnect"))
        case .connecting, .pairing:
            Button {
                sender.disconnect(device.id)
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 14)
            }
            .controlSize(.small)
            .help(Text("Disconnect"))
            .accessibilityLabel(Text("Disconnect"))
        case .available, .failed:
            if let peer {
                Button("Connect") { sender.connect(peer) }
                    .controlSize(.small)
            }
        }
    }
}

/// Compact icon menu for choosing a connected receiver's audio mode.
struct AudioModeMenu: View {
    @Environment(SenderController.self) private var sender
    let receiverID: UUID

    var body: some View {
        let mode = sender.audioMode(for: receiverID)
        Menu {
            Section("Audio mode") {
                Picker(selection: Binding(
                    get: { sender.audioMode(for: receiverID) },
                    set: { sender.setAudioMode($0, for: receiverID) }
                )) {
                    Label("Low latency", systemImage: "bolt.fill").tag(AudioMode.lowLatency)
                    Label("High quality", systemImage: "waveform").tag(AudioMode.highQuality)
                } label: {
                    EmptyView()
                }
                .pickerStyle(.inline)
            }
        } label: {
            Image(systemName: mode == .highQuality ? "waveform" : "bolt.fill")
                .frame(width: 14)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .controlSize(.small)
        .help(mode == .highQuality ? Text("Audio mode: High quality") : Text("Audio mode: Low latency"))
        .accessibilityLabel(Text("Audio mode"))
        .accessibilityValue(mode == .highQuality ? Text("High quality") : Text("Low latency"))
    }
}

/// Screen mirroring for one connected receiver (FR-SCREEN-01): pick a display, or stop.
struct MirrorMenu: View {
    @Environment(SenderController.self) private var sender
    let receiverID: UUID

    var body: some View {
        let current = sender.mirroredDisplay(for: receiverID)
        let extending = sender.isExtending(receiverID)
        let isActive = extending || current != nil
        let symbol = extending
            ? "display.2"
            : current == nil ? "rectangle.on.rectangle" : "rectangle.inset.filled.on.rectangle"
        let statusDescription: Text = extending
            ? Text("Extended display")
            : current.map { Text("Mirroring \(MirrorDisplays.name(of: $0))") } ?? Text("Mirror screen")

        Menu {
            ForEach(MirrorDisplays.available) { display in
                Toggle(isOn: Binding(
                    get: { current == display.id },
                    set: { on in
                        if on {
                            sender.startMirroring(receiverID, display: display.id)
                        } else {
                            sender.stopMirroring(receiverID)
                        }
                    }
                )) {
                    Text("Mirror \(display.name)")
                }
            }
            Divider()
            if VirtualDisplay.isSupported {
                Toggle(isOn: Binding(
                    get: { extending },
                    set: { on in
                        if on {
                            sender.startExtending(receiverID)
                        } else {
                            sender.stopMirroring(receiverID)
                        }
                    }
                )) {
                    Text("Use as Extended Display")
                }
            } else {
                // Mac App Store version: shown but unavailable (PRD 3.2, 8.9).
                Button("Use as Extended Display (Not Available in This Version)") {}
                    .disabled(true)
            }
            if current != nil || extending {
                Divider()
                Button { sender.stopMirroring(receiverID) } label: {
                    extending ? Text("Stop Extended Display") : Text("Stop Mirroring")
                }
            }
        } label: {
            Image(systemName: symbol)
                .frame(width: 14)
                .foregroundStyle(isActive ? Color.accentColor : .primary)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .controlSize(.small)
        .help(statusDescription)
        .accessibilityLabel(isActive ? statusDescription : Text("Screen mirroring"))
    }
}

struct StatusText: View {
    let status: LinkStatus

    var body: some View {
        Group {
            switch status {
            case .available: Text("Not connected")
            case .connecting: Text("Connecting…")
            case .pairing: Text("Waiting for pairing code…")
            case .connected: Text("Connected").foregroundStyle(.green)
            case .failed(let message): Text(message).foregroundStyle(.red)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .fixedSize(horizontal: status == .connected, vertical: true)
    }
}

/// Receivers to list: discovered ones plus connected ones that are not discovered.
extension SenderController {
    var receiverRows: [(device: DeviceInfo, peer: DiscoveredPeer?)] {
        var rows = receivers.map { (device: $0.device, peer: Optional($0)) }
        for device in connectedReceivers where !rows.contains(where: { $0.device.id == device.id }) {
            rows.append((device: device, peer: nil))
        }
        return rows
    }
}

extension SenderController {
    var hasWarnings: Bool {
        node.localNetworkDenied || audioError != nil || capturedSilenceSuspected || screenError != nil || inputPermissionNeeded
    }
}

/// Bottom of the menu bar popover (both modes): Settings and Quit as icon buttons; the names
/// show as tooltips and are read by VoiceOver.
struct MenuFooter: View {
    @Environment(\.dismiss) private var dismiss
    let openSettings: () -> Void

    var body: some View {
        HStack {
            Button {
                dismiss()
                openSettings()
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
            .help(Text("Settings…"))
            Spacer()
            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit SideCast", systemImage: "power")
            }
            .help(Text("Quit SideCast"))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .imageScale(.large)
        .foregroundStyle(.secondary)
    }
}

/// Problems the user can fix: missing permissions, capture errors (FR-PERM-02).
struct WarningsView: View {
    @Environment(SenderController.self) private var sender

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if sender.node.localNetworkDenied {
                Warning(
                    text: Text("SideCast can't find your devices because local network access is off."),
                    action: Text("Open Settings"),
                    url: SystemSettingsLink.localNetwork
                )
            }
            if let error = sender.screenError {
                Warning(text: Text(error), action: Text("Open Settings"), url: SystemSettingsLink.screenCapture)
            }
            if sender.inputPermissionNeeded {
                Warning(
                    text: Text("To use touch control from your devices, allow SideCast in Accessibility settings."),
                    action: Text("Open Settings"),
                    url: SystemSettingsLink.accessibility
                )
            }
            if let error = sender.audioError {
                Warning(text: Text(error), action: Text("Open Settings"), url: SystemSettingsLink.audioCapture)
            } else if sender.capturedSilenceSuspected {
                Warning(
                    text: Text("No sound is coming from the apps SideCast controls. If they are playing, allow SideCast to record system audio."),
                    action: Text("Open Settings"),
                    url: SystemSettingsLink.audioCapture
                )
            }
        }
    }

    private struct Warning: View {
        let text: Text
        let action: Text
        let url: URL

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                Label { text } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button { SystemSettingsLink.open(url) } label: { action }
                    .controlSize(.small)
            }
        }
    }
}
#endif
