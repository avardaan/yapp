import AVFoundation
import FluidAudio

/// Live Dictation's streaming model: NVIDIA Nemotron Speech Streaming 0.6B (English, 560 ms
/// chunks) through FluidAudio. Unlike the bundled default model it is downloaded once, only
/// when the user turns Live Dictation on, and loaded from disk after that.
final class LiveTranscriber {
    static let modelName = "nemotron-speech-streaming-en-0.6b-560ms"
    private static let chunkSize = NemotronChunkSize.ms560
    /// Written after a complete download, so a partial download is never treated as ready.
    private static let readyMarker = ".yapp-ready"

    private let manager: StreamingNemotronAsrManager
    private init(manager: StreamingNemotronAsrManager) { self.manager = manager }

    /// ~/Library/Application Support/yapp/Models, kept when Live Dictation is turned off.
    static var cacheDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("yapp/Models", isDirectory: true)
    }

    private static var modelDirectory: URL { cacheDirectory.appendingPathComponent(chunkSize.repo.folderName) }

    static var isDownloaded: Bool {
        FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent(readyMarker).path)
    }

    /// Downloads (the only network access yapp's speech code makes, on explicit request) and loads.
    static func downloadAndLoad(progress: @escaping @Sendable (Double) -> Void) async throws -> LiveTranscriber {
        ModelHub.offlineMode = false
        defer { ModelHub.offlineMode = true }
        let manager = StreamingNemotronAsrManager(requestedChunkSize: chunkSize)
        try await manager.loadModels(to: cacheDirectory, progressHandler: { progress($0.fractionCompleted) })
        FileManager.default.createFile(atPath: modelDirectory.appendingPathComponent(readyMarker).path, contents: Data())
        return LiveTranscriber(manager: manager)
    }

    static func load() async throws -> LiveTranscriber {
        ModelHub.offlineMode = true
        guard isDownloaded else {
            throw NSError(domain: "yapp", code: 3, userInfo: [NSLocalizedDescriptionKey: "The Live Dictation model isn't downloaded."])
        }
        let manager = StreamingNemotronAsrManager(requestedChunkSize: chunkSize)
        try await manager.loadModels(from: modelDirectory)
        return LiveTranscriber(manager: manager)
    }

    /// Clears streaming state so a new dictation starts fresh.
    func begin() async { await manager.reset() }

    /// Feeds microphone audio in capture order; returns the transcript so far.
    func append(_ buffer: AVAudioPCMBuffer) async throws -> String {
        _ = try await manager.process(audioBuffer: buffer)
        return await manager.getPartialTranscript()
    }

    /// Flushes the audio still buffered and returns the final transcript.
    func finish() async throws -> String {
        try await manager.finish()
    }
}
