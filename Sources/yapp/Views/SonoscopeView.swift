import SwiftUI

/// Sonoscope (feature `sonoscope`): a live waveform of what yapp hears while dictating, the text it
/// produced, and a choice of speech model. Nothing here is saved.
struct SonoscopeView: View {
    static let windowID = "sonoscope"
    @ObservedObject private var session = DictationSession.shared
    @ObservedObject private var scope = AudioScope.shared
    @State private var showingModels = false
    private let gold = Color(red: 244 / 255, green: 178 / 255, blue: 65 / 255)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            // In a tall window the waveform and transcript take about 30% of the height each and sit
            // in the middle; in a small one they share what's there.
            GeometryReader { geometry in
                let section = max(110, geometry.size.height * 0.3)
                VStack(alignment: .leading, spacing: 20) {
                    waveform
                        .frame(height: section)
                        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                    transcriptArea
                        .frame(height: section)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    /// Activity on the left; the model (a picker when the selector feature is on) on the right.
    private var header: some View {
        HStack {
            Text(statusText).foregroundStyle(.secondary)
            Spacer()
            if Features.isOn(.sonoscope) {
                Button { showingModels.toggle() } label: {
                    HStack(spacing: 4) {
                        Text(session.dictationModelID).lineLimit(1).fixedSize()
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .popover(isPresented: $showingModels, arrowEdge: .bottom) { ModelList() }
            } else {
                Text(session.currentModel).foregroundStyle(.secondary)
            }
        }
    }

    /// Plain, selectable text (not a box): the last transcript, or Live Captions's preview while
    /// recording. Clear empties it.
    private var transcriptArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Transcript").fontWeight(.semibold)
                Spacer()
                Button("Clear") { session.scopeTranscript = "" }
                    .buttonStyle(.borderless)
                    .disabled(session.scopeTranscript.isEmpty)
            }
            let text = session.phase == .recording && !session.livePreview.isEmpty ? session.livePreview : session.scopeTranscript
            ScrollView {
                Text(text.isEmpty ? "Hold the shortcut and speak." : text)
                    .foregroundStyle(text.isEmpty ? .tertiary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    /// Recent peaks as centred bars on a decibel scale, newest on the right; idle shows a flat line.
    private var waveform: some View {
        Canvas { context, size in
            let peaks = scope.peaks
            let slots = AudioScope.capacity
            let width = size.width / CGFloat(slots)
            let mid = size.height / 2
            context.fill(Path(CGRect(x: 0, y: mid - 0.5, width: size.width, height: 1)), with: .color(.white.opacity(0.12)))
            for (index, peak) in peaks.enumerated() {
                let x = size.width - CGFloat(peaks.count - index) * width
                // Decibel scale, as audio tools draw it: -60 dBFS (and below) is the centre line,
                // 0 dBFS is full height, so steady background noise stays low and speech stands out.
                let db = 20 * log10(max(Double(peak), 1e-6))
                let level = CGFloat(min(1, max(0, (db + 60) / 60)))
                let height = max(1, level * (size.height - 8))
                context.fill(Path(CGRect(x: x, y: mid - height / 2, width: max(1, width - 1), height: height)),
                             with: .color(gold.opacity(session.phase == .recording ? 0.9 : 0.45)))
            }
        }
        .accessibilityLabel("Audio waveform")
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
    /// Bumped after a delete or download so rows re-check what's on disk.
    @State private var refresh = 0
    /// Download-only progress (the arrow button), by model id, 0...100.
    @State private var downloading: [String: Int] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ModelStore.catalog.models, id: \.id) { entry in row(entry) }
            if session.liveCaptions {
                Text("Applies when Live Captions is off.").font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.top, 6)
            }
        }
        .padding(8)
        // As wide as the longest model id needs, never narrower than 420.
        .frame(minWidth: 420)
        .fixedSize()
        .id(refresh)
    }

    private var busy: Bool {
        session.modelActivity != nil || !downloading.isEmpty || !(session.phase == .ready || session.phase == .failed)
    }

    /// Clicking a row uses that model (downloading it first if needed). The single slot on the right
    /// shows the row's state or action: ✓ active, spinner while preparing or downloading, trash to
    /// delete a downloaded model, arrow to download one without switching to it.
    @ViewBuilder private func row(_ entry: ModelStore.Entry) -> some View {
        let downloaded = ModelStore.shared.location(of: entry.id) != nil
        let selected = session.dictationModelID == entry.id
        let preparing = selected && session.modelActivity != nil
        let active = selected && session.currentModel == entry.id && !preparing
        // A model that isn't here yet and can't be downloaded now: why, shown on hover.
        let blocked = downloaded || preparing || downloading[entry.id] != nil ? nil : blocker(entry)
        let percent = downloading[entry.id] ?? (preparing ? session.modelActivity?.split(separator: " ").last.map(String.init) : nil).flatMap { Int($0.dropLast()) }
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.id).lineLimit(1).fixedSize()
                Text(percent.map { "Preparing \($0)% · \(size(entry))" } ?? size(entry))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 8)
            Group {
                if percent != nil || preparing {
                    ProgressView().controlSize(.small)
                } else if let blocked {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(blocked)
                } else if active {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                } else if downloaded {
                    Button { Task { await ModelStore.shared.discard(entry.id); refresh += 1 } } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("Delete the downloaded model").disabled(busy)
                } else {
                    Button { download(entry.id) } label: { Image(systemName: "arrow.down.circle") }
                        .buttonStyle(.borderless).help("Download without switching to it").disabled(busy)
                }
            }
            .frame(width: 22)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onTapGesture { if !selected && !busy && blocked == nil { session.setDictationModel(entry.id) } }
        .opacity((busy || blocked != nil) && !selected && downloading[entry.id] == nil ? 0.5 : 1)
    }

    private func blocker(_ entry: ModelStore.Entry) -> String? {
        if entry.engine == "fluidaudio-lfm3-audio", !LFM3Transcriber.isSupported { return "Needs macOS 15 or later." }
        return ModelStore.shortfall(entry)?.errorDescription
    }

    private func size(_ entry: ModelStore.Entry) -> String { entry.memoryMB.map { "\($0) MB" } ?? "size unknown" }

    private func download(_ id: String) {
        downloading[id] = 0
        Task {
            _ = try? await ModelStore.shared.install(id) { fraction in
                Task { @MainActor in if downloading[id] != nil { downloading[id] = min(99, Int(fraction * 100)) } }
            }
            downloading[id] = nil
            refresh += 1
        }
    }
}
