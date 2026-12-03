import SwiftUI

struct DiagnosticsSharingView: View {
    static let windowID = "diagnostics-sharing"
    @Environment(\.dismissWindow) private var dismissWindow
    @ObservedObject private var sharing = DiagnosticsSharing.shared
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Share Diagnostics")
                    .font(.title2.weight(.semibold))
                Text("Help improve yapp by sharing diagnostic logs.")
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 14) {
                Label("App version, model loading times, and dictation outcomes.", systemImage: "waveform.path")
                Label("No audio, transcripts, or clipboard contents are included.", systemImage: "lock.shield")
            }
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 5) {
                Text(sharing.isOn ? "Sharing is on" : "Sharing is off")
                    .fontWeight(.medium)
                Text(status)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if sharing.isOn, let id = sharing.installationID {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your installation ID")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(id.uuidString.lowercased())
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                        Button(copied ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(id.uuidString.lowercased(), forType: .string)
                            copied = true
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Close") { dismissWindow(id: Self.windowID) }
                    .keyboardShortcut(.cancelAction)
                if sharing.isOn {
                    Button("Stop Sharing") {
                        Diagnostics.shared.record("sharing.stopped", category: "Diagnostics")
                        sharing.stop()
                    }
                } else {
                    Button("Start Sharing") {
                        sharing.start()
                        Diagnostics.shared.record("sharing.started", category: "Diagnostics")
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!sharing.isAvailable)
                }
            }
            .controlSize(.regular)
        }
        .padding(24)
        .frame(width: 400, alignment: .leading)
        .onAppear {
            copied = false
            Diagnostics.shared.record("sharing.dialog_opened", category: "Diagnostics")
        }
        .onDisappear {
            Diagnostics.shared.record("sharing.dialog_closed", category: "Diagnostics")
        }
    }

    private var status: String {
        if !sharing.isAvailable { return "Sharing isn’t available in this build. Nothing is being sent." }
        if sharing.isOn {
            return "Logs are sent while yapp runs, including after restarts, until you stop sharing. Send the ID below to the developer so they can find your logs."
        }
        return "Nothing is being sent. Once started, sharing stays on until you stop it here."
    }
}
