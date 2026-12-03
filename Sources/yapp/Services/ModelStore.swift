import CryptoKit
import Foundation

/// Speech models are not bundled. Each model is pinned in code to exact Hugging Face commits;
/// to install one, yapp lists that commit's files through Hugging Face's API, downloads each from
/// its pinned URL, and checks it against the hash Hugging Face publishes (SHA-256 for large files,
/// the git blob hash for small ones). A commit can never change, so neither can the files.
/// Models live in ~/Library/Application Support/com.zeroslop.yapp/Models/<id>@<version>/<id>/.
/// Downloads resume after interruptions and retry, and older versions of a model are removed
/// once a new one is complete. A model bundled in the app (YAPP_BUNDLE_MODELS) is used as is.
actor ModelStore {
    static let shared = ModelStore()

    /// One Hugging Face repository at one commit, the folder of it to list, and how its paths map
    /// to paths inside the model folder (nil skips a file).
    struct Pin {
        let repo: String, revision: String, folder: String
        let map: @Sendable (String) -> String?
    }

    /// Every model yapp can install. To move to a new model version, change its revision here.
    static let catalog: [String: [Pin]] = [
        "whisper-base.en": [
            Pin(repo: "argmaxinc/whisperkit-coreml", revision: "0f63a7800b00dd0226abd051b906c246e1907482",
                folder: "openai_whisper-base.en") { strip($0, "openai_whisper-base.en/") },
            Pin(repo: "openai/whisper-base.en", revision: "911407f4214e0e1d82085af863093ec0b66f9cd6",
                folder: "") { ["tokenizer.json", "tokenizer_config.json"].contains($0) ? $0 : nil },
        ],
        "parakeet-tdt-0.6b-v3": [
            Pin(repo: "FluidInference/parakeet-tdt-0.6b-v3-coreml", revision: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
                folder: "") { path in
                    let top = path.split(separator: "/").first.map(String.init) ?? ""
                    return ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
                            "parakeet_v3_vocab.json", "parakeet_vocab.json", "config.json"].contains(top) ? path : nil
                },
        ],
        "nemotron-speech-streaming-en-560ms": [
            Pin(repo: "FluidInference/nemotron-speech-streaming-en-0.6b-coreml", revision: "0651794847e50f9687bcaa096c3f8ec696ac6fc4",
                folder: "nemotron_coreml_560ms") { $0.contains("/encoder/") ? nil : strip($0, "nemotron_coreml_560ms/") },
            Pin(repo: "FluidInference/nemotron-speech-streaming-en-0.6b-coreml", revision: "0651794847e50f9687bcaa096c3f8ec696ac6fc4",
                folder: "encoder-v2/560ms") { strip($0, "encoder-v2/560ms/").map { "encoder/" + $0 } },
        ],
    ]

    private static func strip(_ path: String, _ prefix: String) -> String? {
        path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    /// The version folder name: the pinned commits, shortened, e.g. 0f63a78-911407f.
    static func version(of pins: [Pin]) -> String {
        var seen: [String] = []
        for pin in pins where !seen.contains(String(pin.revision.prefix(7))) { seen.append(String(pin.revision.prefix(7))) }
        return seen.joined(separator: "-")
    }

    enum Digest: Equatable { case sha256(String), gitBlob(String) }
    struct File { let path: String; let url: URL; let size: Int64; let digest: Digest }
    struct Model {
        let id: String, version: String, files: [File]
        var bytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }
    struct Location { let url: URL; let version: String; let source: String }

    enum StoreError: LocalizedError {
        case unknownModel(String), listing(String), notEnoughSpace(needed: Int64), corrupt(String), http(Int)
        var errorDescription: String? {
            switch self {
            case .unknownModel(let id): return "Unknown model \(id)."
            case .listing(let repo): return "Couldn't list the files of \(repo)."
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

    // MARK: Hugging Face

    private struct TreeEntry: Decodable {
        struct LFS: Decodable { let oid: String; let size: Int64 }
        let type: String, path: String, oid: String, size: Int64?
        let lfs: LFS?
    }

    /// Lists the model's files at its pinned commits, following Hugging Face's pagination.
    func resolve(_ id: String) async throws -> Model {
        guard let pins = Self.catalog[id] else { throw StoreError.unknownModel(id) }
        var files: [File] = []
        for pin in pins {
            let folder = pin.folder.isEmpty ? "" : "/\(pin.folder)"
            var next = URL(string: "https://huggingface.co/api/models/\(pin.repo)/tree/\(pin.revision)\(folder)?recursive=true")
            while let page = next {
                let (data, response) = try await URLSession.shared.data(for: URLRequest(url: page, timeoutInterval: 30))
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let entries = try? JSONDecoder().decode([TreeEntry].self, from: data) else { throw StoreError.listing(pin.repo) }
                for entry in entries where entry.type == "file" {
                    guard let path = pin.map(entry.path),
                          let url = URL(string: "https://huggingface.co/\(pin.repo)/resolve/\(pin.revision)/\(entry.path)") else { continue }
                    let digest: Digest = entry.lfs.map { .sha256($0.oid) } ?? .gitBlob(entry.oid)
                    files.append(File(path: path, url: url, size: entry.lfs?.size ?? entry.size ?? 0, digest: digest))
                }
                next = Self.nextPage(response)
            }
        }
        guard !files.isEmpty else { throw StoreError.listing(id) }
        return Model(id: id, version: Self.version(of: pins), files: files.sorted { $0.path < $1.path })
    }

    /// Hugging Face pages long listings with a Link: <…>; rel="next" header.
    private static func nextPage(_ response: URLResponse) -> URL? {
        guard let link = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Link") else { return nil }
        for part in link.split(separator: ",") where part.contains("rel=\"next\"") {
            if let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">") {
                return URL(string: String(part[part.index(after: start)..<end]))
            }
        }
        return nil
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
        // Already complete at the pinned version: nothing to fetch, not even the listing.
        if let pins = Self.catalog[id],
           FileManager.default.fileExists(atPath: Self.folder(id, Self.version(of: pins)).appendingPathComponent(Self.completeMarker).path) {
            return Location(url: Self.folder(id, Self.version(of: pins)).appendingPathComponent(id), version: Self.version(of: pins), source: "downloaded")
        }
        let model = try await resolve(id)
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
            if Self.size(of: target) == file.size, (try? Self.digest(of: target, like: file.digest)) == file.digest { done += file.size }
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
                guard size(of: partial) == file.size, try digest(of: partial, like: file.digest) == file.digest else {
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

    /// Deletes every downloaded version of a model.
    func discard(_ id: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.root.path)) ?? []
        for name in names where name.hasPrefix("\(id)@") { try? FileManager.default.removeItem(at: Self.root.appendingPathComponent(name)) }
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

    /// The file's hash in the same form Hugging Face publishes for it.
    static func digest(of url: URL, like expected: Digest) throws -> Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }
        switch expected {
        case .sha256:
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
            return .sha256(hex(hasher.finalize()))
        case .gitBlob:
            // git hashes "blob <size>\0" followed by the content, with SHA-1.
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(size(of: url))\0".utf8))
            while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
            return .gitBlob(hex(hasher.finalize()))
        }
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
