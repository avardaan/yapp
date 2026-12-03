import SwiftUI

/// Sonoscope (feature `sonoscope`): a live waveform of what yapp hears while dictating, the text it
/// produced, and (feature `sonoscope.modelSelector`) a choice of speech model. Nothing here is saved.
struct SonoscopeView: View {
    static let windowID = "sonoscope"
    @ObservedObject private var session = DictationSession.shared
    @ObservedObject private var scope = AudioScope.shared
    @State private var showingModels = false
    private let gold = Color(red: 244 / 255, green: 178 / 255, blue: 65 / 255)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Activity on the left; the model (a picker when the selector feature is on) on the right.
            HStack {
                Text(statusText).foregroundStyle(.secondary)
                Spacer()
                if Features.isOn(.sonoscopeModelSelector) {
                    Button { showingModels.toggle() } label: {
                        HStack(spacing: 4) {
                            Text(session.dictationModelID)
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .popover(isPresented: $showingModels, arrowEdge: .bottom) { ModelList() }
                } else {
                    Text(session.currentModel).foregroundStyle(.secondary)
                }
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
        case .recording: return "Listening"
        case .transcribing: return "Transcribing"
        case .loading: return "Loading model…"
        case .failed: return "Model error"
        default: return "Ready"
        }
    }
}

/// Sonoscope's model menu: every catalog model with whether it's downloaded, about how much
/// memory it needs, and actions. Choosing a row prepares that model (downloading it if needed) and
/// makes it the dictation model.
private struct ModelList: View {
    @ObservedObject private var session = DictationSession.shared
    /// Bumped after a delete so rows re-check what's on disk.
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ModelStore.catalog.models, id: \.id) { entry in row(entry) }
            if session.liveDictation {
                Text("Applies when Live Dictation is off.").font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.top, 6)
            }
        }
        .padding(8)
        .frame(width: 400)
        .id(refresh)
    }

    private var busy: Bool { session.modelActivity != nil || !(session.phase == .ready || session.phase == .failed) }

    @ViewBuilder private func row(_ entry: ModelStore.Entry) -> some View {
        let downloaded = ModelStore.shared.location(of: entry.id) != nil
        let selected = session.dictationModelID == entry.id
        let active = selected && session.currentModel == entry.id && session.modelActivity == nil
        let preparing = selected && session.modelActivity != nil
        HStack(spacing: 10) {
            Group {
                if preparing { ProgressView().controlSize(.small) }
                else if downloaded { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                else { Image(systemName: "arrow.down.circle").foregroundStyle(.secondary) }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.id).fontWeight(active ? .semibold : .regular)
                    if active { Text("(active)").foregroundStyle(.secondary) }
                }
                Text(detail(entry, downloaded: downloaded, preparing: preparing))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 8)
            if downloaded && !selected {
                Button {
                    Task { await ModelStore.shared.discard(entry.id); refresh += 1 }
                } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Delete the downloaded model")
                .disabled(busy)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onTapGesture { if !selected && !busy { session.setDictationModel(entry.id) } }
        .opacity(busy && !selected ? 0.5 : 1)
    }

    private func detail(_ entry: ModelStore.Entry, downloaded: Bool, preparing: Bool) -> String {
        let memory = entry.memoryMB.map { "≈ \($0) MB memory" } ?? "memory unknown"
        if preparing, let activity = session.modelActivity, let percent = activity.split(separator: " ").last {
            return "Preparing \(percent) · \(memory)"
        }
        return downloaded ? memory : "Download · \(memory)"
    }
}
