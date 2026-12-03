import SwiftUI

/// Sonoscope (feature `sonoscope`): a live waveform of what yapp hears while dictating, the text it
/// produced, and (feature `sonoscope.modelSelector`) a choice of speech model. Nothing here is saved.
struct SonoscopeView: View {
    static let windowID = "sonoscope"
    @ObservedObject private var session = DictationSession.shared
    @ObservedObject private var scope = AudioScope.shared
    private let gold = Color(red: 244 / 255, green: 178 / 255, blue: 65 / 255)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Sonoscope").font(.title2.weight(.semibold))
                Spacer()
                Text(statusText).foregroundStyle(.secondary)
            }

            waveform
                .frame(height: 120)
                .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 6) {
                Text("Transcript").fontWeight(.semibold)
                ScrollView {
                    Text(shownText.isEmpty ? "Hold the shortcut and speak." : shownText)
                        .foregroundStyle(shownText.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(10)
                }
                .frame(minHeight: 90)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            if Features.isOn(.sonoscopeModelSelector) {
                HStack {
                    Text("Model").fontWeight(.semibold)
                    Picker("Model", selection: Binding(get: { session.dictationModelID },
                                                       set: { session.setDictationModel($0) })) {
                        ForEach(selectableModels, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .disabled(session.modelActivity != nil || !(session.phase == .ready || session.phase == .failed))
                    if session.liveDictation {
                        Text("Applies when Live Dictation is off.").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 380)
        .onAppear {
            scope.isWatching = true
            Diagnostics.shared.record("sonoscope.opened", category: "Diagnostics")
        }
        .onDisappear {
            scope.isWatching = false
            session.scopeTranscript = ""
        }
    }

    /// Recent peaks as centred bars, newest on the right; idle shows a flat line.
    private var waveform: some View {
        Canvas { context, size in
            let peaks = scope.peaks
            let slots = AudioScope.capacity
            let width = size.width / CGFloat(slots)
            let mid = size.height / 2
            context.fill(Path(CGRect(x: 0, y: mid - 0.5, width: size.width, height: 1)), with: .color(.white.opacity(0.12)))
            for (index, peak) in peaks.enumerated() {
                let x = size.width - CGFloat(peaks.count - index) * width
                // Square-root scaling so quiet speech is still visible.
                let height = max(1, CGFloat(sqrt(peak)) * (size.height - 8))
                context.fill(Path(CGRect(x: x, y: mid - height / 2, width: max(1, width - 1), height: height)),
                             with: .color(gold.opacity(session.phase == .recording ? 0.9 : 0.45)))
            }
        }
        .accessibilityLabel("Audio waveform")
    }

    private var shownText: String {
        session.phase == .recording && !session.livePreview.isEmpty ? session.livePreview : session.scopeTranscript
    }

    private var statusText: String {
        if let activity = session.modelActivity { return activity }
        switch session.phase {
        case .recording: return "Listening · \(session.currentModel)"
        case .transcribing: return "Transcribing · \(session.currentModel)"
        case .loading: return "Loading model…"
        case .failed: return "Model error"
        default: return session.currentModel
        }
    }

    private var selectableModels: [String] {
        ModelStore.catalog.models.filter { $0.engine == "fluidaudio-parakeet" }.map(\.id)
    }
}
