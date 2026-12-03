import Foundation
import FluidAudio

/// The default model: NVIDIA Parakeet TDT 0.6B v3 through FluidAudio, downloaded by ModelStore.
/// If it can't be prepared, yapp falls back to Whisper (Transcriber).
final class ParakeetTranscriber: FileTranscriber {
    static let modelName = "parakeet-tdt-0.6b-v3"
    var modelName: String { Self.modelName }
    static let modelID = "parakeet-tdt-0.6b-v3"
    private let manager: AsrManager

    private init(manager: AsrManager) { self.manager = manager }

    /// Loads the model from a folder ModelStore provides. FluidAudio's offline mode stops it from
    /// ever downloading on its own.
    static func load(from model: URL) async throws -> ParakeetTranscriber {
        ModelHub.offlineMode = true
        let manager = AsrManager()
        try await manager.loadModels(try await AsrModels.load(from: model, version: .v3))
        return ParakeetTranscriber(manager: manager)
    }

    func transcribe(_ url: URL) async throws -> String {
        var state = TdtDecoderState.make()
        return try await manager.transcribe(url, decoderState: &state, language: .english).text
    }
}
