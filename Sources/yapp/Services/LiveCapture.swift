import AVFoundation

/// Microphone capture for Live Dictation. Each buffer from the input tap goes, in order, to
/// the streaming model, and the same audio is written to a temporary file for the silence
/// check. Normal dictation keeps using AVAudioRecorder.
final class LiveCapture {
    private let engine = AVAudioEngine()
    private var continuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var consumer: Task<Void, Never>?
    /// Diagnostics only: how many buffers reached the model, and the first failure.
    private(set) var stats = (format: "", buffers: 0, failures: 0, firstError: "")

    func start(writingTo url: URL, into transcriber: LiveTranscriber,
               level: @escaping @Sendable (Double) -> Void,
               partial: @escaping @Sendable (String) -> Void) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        stats.format = "\(Int(format.sampleRate))hz_\(format.channelCount)ch_\(format.commonFormat.rawValue)_\(format.isInterleaved ? "i" : "n")"
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        self.continuation = continuation
        // The tap runs on an audio thread: copy each buffer and hand it to one ordered consumer.
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            try? file.write(from: buffer)
            level(Self.level(of: buffer))
            if let copy = Self.copy(buffer) { continuation.yield(copy) }
        }
        consumer = Task {
            for await buffer in stream {
                do {
                    partial(try await transcriber.append(buffer))
                    self.stats.buffers += 1
                } catch {
                    self.stats.failures += 1
                    if self.stats.firstError.isEmpty {
                        let error = error as NSError
                        self.stats.firstError = "\(error.domain):\(error.code)"
                    }
                }
            }
        }
        engine.prepare()
        do { try engine.start() } catch { input.removeTap(onBus: 0); continuation.finish(); throw error }
    }

    /// Stops the microphone, then waits until every captured buffer has reached the model.
    func stop() async {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
        await consumer?.value
        consumer = nil
    }

    /// Same scale as the AVAudioRecorder meter: -55 dB → 0, -5 dB → 1.
    private static func level(of buffer: AVAudioPCMBuffer) -> Double {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += channel[i] * channel[i] }
        let rms = sqrt(sum / Float(buffer.frameLength))
        let db = 20 * log10(max(rms, 1e-7))
        return min(1, max(0, (Double(db) + 55) / 50))
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let source = buffer.floatChannelData, let target = copy.floatChannelData else { return nil }
        copy.frameLength = buffer.frameLength
        for channel in 0..<Int(buffer.format.channelCount) {
            target[channel].update(from: source[channel], count: Int(buffer.frameLength))
        }
        return copy
    }
}
