import Foundation
import FluidAudio

/// A model that transcribes a finished recording file.
protocol FileTranscriber: AnyObject {
    var modelName: String { get }
    func transcribe(_ url: URL) async throws -> String
}

/// Parakeet TDT 0.6B models through FluidAudio (catalog engine "fluidaudio-parakeet"): v3, or
/// Moondream's post-trained Ultra.
final class ParakeetTranscriber: FileTranscriber {
    let modelName: String
    private let manager: AsrManager

    private init(manager: AsrManager, modelName: String) { self.manager = manager; self.modelName = modelName }

    /// Loads the model from a folder ModelStore provides. FluidAudio's offline mode stops it from
    /// ever downloading on its own.
    static func load(_ id: String, variant: String?, from model: URL) async throws -> ParakeetTranscriber {
        ModelHub.offlineMode = true
        let manager = AsrManager()
        try await manager.loadModels(try await AsrModels.load(from: model, version: variant == "ultra" ? .ultra : .v3))
        return ParakeetTranscriber(manager: manager, modelName: id)
    }

    func transcribe(_ url: URL) async throws -> String {
        var state = TdtDecoderState.make()
        return try await manager.transcribe(url, decoderState: &state, language: .english).text
    }
}
