import Foundation
import FluidAudio

/// Liquid AI's LFM3-Audio 2B through FluidAudio (catalog engine "fluidaudio-lfm3-audio"),
/// recognition only: ModelStore downloads just the files transcription needs, not the
/// text-to-speech decoders. Needs macOS 15 or later.
final class LFM3Transcriber: FileTranscriber {
    let modelName: String
    private let manager: AnyObject

    private init(manager: AnyObject, modelName: String) { self.manager = manager; self.modelName = modelName }

    static var isSupported: Bool {
        if #available(macOS 15, *) { return true }
        return false
    }

    static func load(_ id: String, from model: URL) async throws -> LFM3Transcriber {
        guard #available(macOS 15, *) else { throw LFM3TranscriberError.unsupportedSystem }
        ModelHub.offlineMode = true
        let models = try LFM3AudioModels.load(from: model, includeSpeech: false)
        return LFM3Transcriber(manager: try await LFM3AudioManager(models: models), modelName: id)
    }

    /// A first load needs lots of free disk for Core ML's compile cache; failing for that isn't a
    /// bad download, so the model is kept.
    static func isLowDisk(_ error: Error) -> Bool {
        guard #available(macOS 15, *), case .lowDiskSpace = error as? LFM3AudioError else { return false }
        return true
    }

    func transcribe(_ url: URL) async throws -> String {
        guard #available(macOS 15, *), let manager = manager as? LFM3AudioManager else {
            throw LFM3TranscriberError.unsupportedSystem
        }
        return try await manager.transcribe(url).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum LFM3TranscriberError: LocalizedError {
    case unsupportedSystem
    var errorDescription: String? { "LFM3-Audio needs macOS 15 or later." }
}
