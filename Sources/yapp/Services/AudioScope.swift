import AVFoundation

/// Sonoscope's live waveform. While the Sonoscope window is open, each dictation also taps the
/// microphone and keeps a rolling list of peak levels for drawing. It only listens while yapp is
/// already recording, so it never turns the microphone on by itself, and it keeps no audio.
@MainActor
final class AudioScope: ObservableObject {
    static let shared = AudioScope()

    /// Peak level per ~21 ms slice (1024 frames at 48 kHz), 0...1, newest last.
    @Published private(set) var peaks: [Float] = []
    static let capacity = 360

    /// True while the Sonoscope window is open.
    var isWatching = false
    private var engine: AVAudioEngine?

    func dictationStarted() {
        guard isWatching, engine == nil else { return }
        peaks = []
        let engine = AVAudioEngine()
        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
            guard let channel = buffer.floatChannelData?[0] else { return }
            var peak: Float = 0
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channel[i])) }
            Task { @MainActor [weak self] in self?.append(min(1, peak)) }
        }
        do {
            engine.prepare()
            try engine.start()
            self.engine = engine
        } catch {
            input.removeTap(onBus: 0)
        }
    }

    /// Stops listening; the last waveform stays on screen until the next dictation.
    func dictationEnded() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    private func append(_ peak: Float) {
        guard engine != nil else { return }
        peaks.append(peak)
        if peaks.count > Self.capacity { peaks.removeFirst(peaks.count - Self.capacity) }
    }
}
