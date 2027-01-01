//
//  MenuBarView.swift
//  SideCast
//
//  The menu bar popover: devices and apps for quick changes (PRD 6.8).
//

#if os(macOS)
import SwiftUI

struct MenuBarView: View {
    @Environment(SenderController.self) private var sender
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("SideCast")
                    .font(.headline)
                Spacer()
                if !sender.connectedReceivers.isEmpty {
                    Text("\(sender.connectedReceivers.count) connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if sender.hasWarnings {
                WarningsView()
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: Text("Devices"))
                if sender.receiverRows.isEmpty {
                    Text("Open SideCast on your iPad, iPhone or Vision Pro, or turn on receive mode on another Mac, to see it here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sender.receiverRows, id: \.device.id) { row in
                            ReceiverRow(device: row.device, peer: row.peer, layout: .compact, showsStatus: false)
                        }
                    }
                }
            }

            Divider()

            AllAudioRow()

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: Text("Apps"))
                if sender.visibleApps.isEmpty {
                    Text("Apps that play sound appear here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(sender.visibleApps) { app in
                                AppRowView(app: app)
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()
            MenuFooter(openSettings: openSettings)
        }
        .padding(16)
        .frame(width: 400)
    }
}

private struct SectionHeader: View {
    let title: Text

    var body: some View {
        title
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}
#endif
