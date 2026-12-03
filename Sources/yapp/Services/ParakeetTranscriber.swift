import Foundation
import FluidAudio

/// Experimental default model (Features.experimentalModels): NVIDIA Parakeet TDT 0.6B v3 through
/// FluidAudio. It is not bundled yet; it loads only when its files are present in the app bundle
/// or in ~/Library/Application Support/yapp/Models, and never downloads.
final class ParakeetTranscriber: FileTranscriber {
    static let modelName = "parakeet-tdt-0.6b-v3"
    var modelName: String { Self.modelName }
    private static let folder = "parakeet-tdt-0.6b-v3"
    private static let assets = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc",
                                 "JointDecisionv3.mlmodelc", "parakeet_v3_vocab.json"]
    private let manager: AsrManager

    private init(manager: AsrManager) { self.manager = manager }

    /// Where the model's files are, if they are anywhere.
    static var location: URL? {
        [Bundle.main.resourceURL?.appendingPathComponent("Models/\(folder)"),
         LiveTranscriber.cacheDirectory.appendingPathComponent(folder)]
            .compactMap { $0 }
            .first { dir in assets.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) } }
    }

    /// FluidAudio's offline mode stops it from ever downloading.
    static func load() async throws -> ParakeetTranscriber {
        ModelHub.offlineMode = true
        guard let model = location else {
            throw NSError(domain: "yapp", code: 1, userInfo: [NSLocalizedDescriptionKey: "The Parakeet model isn't installed."])
        }
        let manager = AsrManager()
        try await manager.loadModels(try await AsrModels.load(from: model, version: .v3))
        return ParakeetTranscriber(manager: manager)
    }

    func transcribe(_ url: URL) async throws -> String {
        var state = TdtDecoderState.make()
        return try await manager.transcribe(url, decoderState: &state, language: .english).text
    }
}
