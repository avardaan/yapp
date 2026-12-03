import Foundation
import WhisperKit

/// A model that transcribes a finished recording file.
protocol FileTranscriber: AnyObject {
    var modelName: String { get }
    func transcribe(_ url: URL) async throws -> String
}

/// The default model: Whisper base.en, bundled with the app.
final class Transcriber: FileTranscriber {
    static let modelName = "whisper-base.en"
    var modelName: String { Self.modelName }
    private let engine: WhisperKit

    private init(engine: WhisperKit) { self.engine = engine }

    /// Loads the bundled model; never downloads. Records per-stage load timings.
    static func load() async throws -> Transcriber {
        let model = try bundledModel(["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc", "TextDecoder.mlmodelc",
                                      "tokenizer.json", "tokenizer_config.json"])
        let engine = try await WhisperKit(WhisperKitConfig(modelFolder: model.path, tokenizerFolder: model, verbose: false, download: false))
        let timings = engine.currentTimings
        await Diagnostics.shared.record("model.stages", category: "Model", fields: [
            "encoder_ms": String((timings.encoderLoadTime * 1000).rounded()),
            "decoder_ms": String((timings.decoderLoadTime * 1000).rounded()),
            "tokenizer_ms": String((timings.tokenizerLoadTime * 1000).rounded())
        ])
        return Transcriber(engine: engine)
    }

    func transcribe(_ url: URL) async throws -> String {
        let options = DecodingOptions(language: "en", skipSpecialTokens: true, withoutTimestamps: true)
        return try await engine.transcribe(audioPath: url.path, decodeOptions: options).map(\.text).joined(separator: " ")
    }

    private static func bundledModel(_ assets: [String], in folder: String = "Models/whisper-base.en") throws -> URL {
        let model = Bundle.main.resourceURL!.appendingPathComponent(folder)
        for name in assets where !FileManager.default.fileExists(atPath: model.appendingPathComponent(name).path) {
            throw NSError(domain: "yapp", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing bundled model asset: \(name). Run the build script again."])
        }
        return model
    }
}
