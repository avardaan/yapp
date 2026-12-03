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
            if Features.isOn(.sonoscopeModelSelector) {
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

    /// Plain text, editable when clicked into (scratch space for comparing results); a live
    /// preview while recording with Live Dictation. Clear empties it.
    private var transcriptArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Transcript").fontWeight(.semibold)
                Spacer()
                Button("Clear") { session.scopeTranscript = "" }
                    .buttonStyle(.borderless)
                    .disabled(session.scopeTranscript.isEmpty)
            }
            if session.phase == .recording && !session.livePreview.isEmpty {
                ScrollView { Text(session.livePreview).frame(maxWidth: .infinity, alignment: .topLeading) }
            } else {
                TextEditor(text: $session.scopeTranscript)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .background(.clear)
                    .overlay(alignment: .topLeading) {
                        if session.scopeTranscript.isEmpty {
                            Text("Hold the shortcut and speak.").foregroundStyle(.tertiary)
                                .padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
            }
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
            if session.liveDictation {
                Text("Applies when Live Dictation is off.").font(.callout).foregroundStyle(.secondary)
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
        .onTapGesture { if !selected && !busy { session.setDictationModel(entry.id) } }
        .opacity(busy && !selected && downloading[entry.id] == nil ? 0.5 : 1)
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
