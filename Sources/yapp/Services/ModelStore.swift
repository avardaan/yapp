import CryptoKit
import Foundation

/// Speech models are not bundled: yapp downloads the ones it needs from the URLs in a signed
/// manifest (models.json, published on yapp.now and bundled as a fallback), checks every file's
/// size and SHA-256, and keeps them in ~/Library/Application Support/com.zeroslop.yapp/Models/
/// as <id>@<version>/<id>/. Downloads resume after interruptions and retry, and older versions
/// of a model are removed once a new one is complete. A model bundled in the app (development
/// builds, YAPP_EXTRA_MODELS) is used as is.
actor ModelStore {
    static let shared = ModelStore()
    static let manifestURL = URL(string: "https://yapp.now/models.json")!

    struct Manifest: Decodable { let schema: Int; let models: [Model] }
    struct Model: Decodable {
        let id: String, version: String, files: [File]
        var bytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }
    struct File: Decodable { let path: String; let url: URL; let size: Int64; let sha256: String }
    struct Location { let url: URL; let version: String; let source: String }

    enum StoreError: LocalizedError {
        case noManifest, unknownModel(String), notEnoughSpace(needed: Int64), corrupt(String), http(Int)
        var errorDescription: String? {
            switch self {
            case .noManifest: return "Couldn't read the list of models."
            case .unknownModel(let id): return "Unknown model \(id)."
            case .notEnoughSpace(let needed): return "Not enough disk space: \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) needed."
            case .corrupt(let path): return "A downloaded file failed verification (\(path))."
            case .http(let status): return "The model server returned \(status)."
            }
        }
    }

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.zeroslop.yapp/Models", isDirectory: true)
    }
    private static let completeMarker = ".complete"
    private var cached: Manifest?

    // MARK: Manifest

    /// The published manifest when it is reachable and correctly signed, else the bundled copy.
    func manifest() async -> Manifest? {
        if let cached { return cached }
        var request = URLRequest(url: Self.manifestURL, timeoutInterval: 10)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let sigRequest = URLRequest(url: Self.manifestURL.appendingPathExtension("sig"), timeoutInterval: 10)
        if let (data, _) = try? await URLSession.shared.data(for: request),
           let (sig, _) = try? await URLSession.shared.data(for: sigRequest),
           let manifest = Self.verified(data, signature: sig) {
            cached = manifest
            return manifest
        }
        if let url = Bundle.main.url(forResource: "models", withExtension: "json"),
           let sigURL = Bundle.main.url(forResource: "models.json", withExtension: "sig"),
           let data = try? Data(contentsOf: url), let sig = try? Data(contentsOf: sigURL),
           let manifest = Self.verified(data, signature: sig) {
            cached = manifest
            return manifest
        }
        return nil
    }

    /// Ed25519 check with the same public key Sparkle uses for app updates.
    static func verified(_ data: Data, signature: Data) -> Manifest? {
        guard let keyText = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              let key = Data(base64Encoded: keyText),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              let sigText = String(data: signature, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let sig = Data(base64Encoded: sigText),
              publicKey.isValidSignature(sig, for: data) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    // MARK: Lookup

    /// Where a ready copy of the model is, without touching the network: bundled first, then
    /// the newest complete download.
    nonisolated func location(of id: String) -> Location? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Models/\(id)"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return Location(url: bundled, version: "bundled", source: "bundle")
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.root.path)) ?? []
        let complete = names.filter { $0.hasPrefix("\(id)@") }.map { Self.root.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(Self.completeMarker).path) }
            .sorted { Self.modified($0) > Self.modified($1) }
        guard let folder = complete.first else { return nil }
        return Location(url: folder.appendingPathComponent(id), version: String(folder.lastPathComponent.dropFirst(id.count + 1)), source: "downloaded")
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private static func folder(_ id: String, _ version: String) -> URL { root.appendingPathComponent("\(id)@\(version)") }

    // MARK: Install

    /// Downloads whatever is missing, verifies every file, and returns the ready model.
    /// `progress` reports the fraction of bytes in place, 0...1.
    func install(_ id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> Location {
        guard let manifest = await manifest() else { throw StoreError.noManifest }
        guard let model = manifest.models.first(where: { $0.id == id }) else { throw StoreError.unknownModel(id) }
        let base = Self.folder(id, model.version)
        let dir = base.appendingPathComponent(id)
        if FileManager.default.fileExists(atPath: base.appendingPathComponent(Self.completeMarker).path) {
            return Location(url: dir, version: model.version, source: "downloaded")
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        adoptLegacyCopy(of: id, into: dir)

        // Files already complete and verified count as done; partial files resume.
        var done: Int64 = 0
        var pending: [File] = []
        for file in model.files {
            let target = dir.appendingPathComponent(file.path)
            if Self.size(of: target) == file.size, (try? Self.sha256(of: target)) == file.sha256 { done += file.size }
            else { pending.append(file) }
        }
        let needed = pending.reduce(Int64(0)) { $0 + $1.size } - pending.reduce(Int64(0)) { $0 + Self.size(of: dir.appendingPathComponent($1.path + ".partial")) }
        if let free = try? Self.root.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < needed + 200_000_000 {
            throw StoreError.notEnoughSpace(needed: needed)
        }

        let total = model.bytes
        progress(Double(done) / Double(total))
        for file in pending {
            let target = dir.appendingPathComponent(file.path)
            let before = done
            try await Self.download(file, to: target) { received in
                progress(Double(before + received) / Double(total))
            }
            done += file.size
        }
        FileManager.default.createFile(atPath: base.appendingPathComponent(Self.completeMarker).path, contents: Data())
        removeOtherVersions(of: id, keeping: model.version)
        return Location(url: dir, version: model.version, source: "downloaded")
    }

    /// Downloads one file with up to three attempts, resuming from what is already on disk.
    private static func download(_ file: File, to target: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let partial = target.appendingPathExtension("partial")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        var lastError: Error = StoreError.corrupt(file.path)
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(for: .seconds(attempt == 1 ? 1 : 4)) }
            do {
                try await RangedDownload.fetch(file.url, into: partial, expectedSize: file.size, progress: progress)
                guard size(of: partial) == file.size, try sha256(of: partial) == file.sha256 else {
                    try? FileManager.default.removeItem(at: partial)
                    throw StoreError.corrupt(file.path)
                }
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: partial, to: target)
                return
            } catch {
                lastError = error
                if (error as? URLError)?.code == .notConnectedToInternet || error is CancellationError { throw error }
            }
        }
        throw lastError
    }

    private func removeOtherVersions(of id: String, keeping version: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.root.path)) ?? []
        for name in names where name.hasPrefix("\(id)@") && name != "\(id)@\(version)" {
            try? FileManager.default.removeItem(at: Self.root.appendingPathComponent(name))
        }
    }

    /// Experimental builds kept Live Dictation's model in ~/Library/Application Support/yapp.
    /// Move matching files over (they are verified like any other), then remove the old folder.
    private func adoptLegacyCopy(of id: String, into dir: URL) {
        let legacyRoot = Self.root.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("yapp")
        let legacy = ["nemotron-speech-streaming-en-560ms": "Models/nemotron-streaming/560ms"][id].map { legacyRoot.appendingPathComponent($0) }
        if let legacy, let files = FileManager.default.enumerator(at: legacy, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let file as URL in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                let relative = file.path.replacingOccurrences(of: legacy.path + "/", with: "")
                let target = dir.appendingPathComponent(relative)
                guard !FileManager.default.fileExists(atPath: target.path), !relative.hasPrefix(".") else { continue }
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.moveItem(at: file, to: target)
            }
        }
        if FileManager.default.fileExists(atPath: legacyRoot.path) { try? FileManager.default.removeItem(at: legacyRoot) }
    }

    // MARK: Helpers

    static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Streams one HTTP response to disk, asking for only the missing bytes when a partial file exists.
private final class RangedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var failure: Error?
    private let target: URL
    private let progress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?

    private init(target: URL, progress: @escaping @Sendable (Int64) -> Void) {
        self.target = target
        self.progress = progress
    }

    static func fetch(_ url: URL, into target: URL, expectedSize: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws {
        var offset = ModelStore.size(of: target)
        if offset > expectedSize { try? FileManager.default.removeItem(at: target); offset = 0 }
        if offset == expectedSize { progress(offset); return }
        let download = RangedDownload(target: target, progress: progress)
        download.received = offset
        var request = URLRequest(url: url, timeoutInterval: 60)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let session = URLSession(configuration: .ephemeral, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                download.continuation = continuation
                session.dataTask(with: request).resume()
            }
        } onCancel: { session.invalidateAndCancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else {
            failure = ModelStore.StoreError.http(status)
            return completionHandler(.cancel)
        }
        // 200 means the server sent the whole file: start over instead of appending.
        if status == 200 { try? FileManager.default.removeItem(at: target); received = 0 }
        if !FileManager.default.fileExists(atPath: target.path) { FileManager.default.createFile(atPath: target.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: target)
        _ = try? handle?.seekToEnd()
        completionHandler(handle == nil ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try handle?.write(contentsOf: data) } catch { failure = error; dataTask.cancel(); return }
        received += Int64(data.count)
        progress(received)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        if let problem = failure ?? error { continuation?.resume(throwing: problem) } else { continuation?.resume() }
        continuation = nil
    }
}
