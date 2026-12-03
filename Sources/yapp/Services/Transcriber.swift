import Foundation
import WhisperKit

/// A model that transcribes a finished recording file.
protocol FileTranscriber: AnyObject {
    var modelName: String { get }
    func transcribe(_ url: URL) async throws -> String
}

/// The fallback model: Whisper base.en, downloaded by ModelStore if Parakeet can't be prepared.
final class Transcriber: FileTranscriber {
    static let modelName = "whisper-base.en"
    static let modelID = "whisper-base.en"
    var modelName: String { Self.modelName }
    private let engine: WhisperKit

    private init(engine: WhisperKit) { self.engine = engine }

    /// Loads the model from a folder ModelStore provides; never downloads. Records per-stage load timings.
    static func load(from model: URL) async throws -> Transcriber {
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
}
