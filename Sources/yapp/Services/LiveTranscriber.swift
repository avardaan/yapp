import AVFoundation
import FluidAudio

/// Live Dictation's streaming model: NVIDIA Nemotron Speech Streaming 0.6B (English, 560 ms
/// chunks) through FluidAudio, downloaded by ModelStore the first time Live Dictation is turned on.
final class LiveTranscriber {
    static let modelName = "nemotron-speech-streaming-en-0.6b-560ms"
    static let modelID = "nemotron-speech-streaming-en-560ms"

    private let manager: StreamingNemotronAsrManager
    private init(manager: StreamingNemotronAsrManager) { self.manager = manager }

    /// Loads the model from a folder ModelStore provides; never downloads on its own.
    static func load(from model: URL) async throws -> LiveTranscriber {
        ModelHub.offlineMode = true
        let manager = StreamingNemotronAsrManager(requestedChunkSize: .ms560)
        try await manager.loadModels(from: model)
        return LiveTranscriber(manager: manager)
    }

    /// Clears streaming state so a new dictation starts fresh.
    func begin() async { await manager.reset() }

    /// Feeds microphone audio in capture order; returns the transcript so far.
    func append(_ buffer: AVAudioPCMBuffer) async throws -> String {
        _ = try await manager.process(audioBuffer: buffer)
        return await manager.getPartialTranscript()
    }

    /// For the --smoke-audio check: streams a file through the model as the microphone would.
    func transcribe(file url: URL) async throws -> String {
        await begin()
        let file = try AVAudioFile(forReading: url)
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { break }
            try file.read(into: buffer, frameCount: 4096)
            _ = try await append(buffer)
        }
        return try await finish()
    }

    /// Flushes the audio still buffered and returns the final transcript.
    func finish() async throws -> String {
        try await manager.finish()
    }
}
