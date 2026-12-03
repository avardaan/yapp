import CryptoKit
import Foundation

/// Speech models are not bundled. Each model in Resources/models.json is pinned to exact Hugging Face commits;
/// to install one, yapp lists that commit's files through Hugging Face's API, downloads each from
/// its pinned URL, and checks it against the hash Hugging Face publishes (SHA-256 for large files,
/// the git blob hash for small ones). A commit can never change, so neither can the files.
/// Models live in ~/Library/Application Support/com.zeroslop.yapp/Models/<org>/<name>/, named by
/// their Hugging Face id, with a .yapp-model.json recording the id, version, and commits. Downloads
/// resume after interruptions and retry, and replace an older version only once complete. A model bundled in the app (YAPP_BUNDLE_MODELS) is used as is.
actor ModelStore {
    static let shared = ModelStore()

    /// The model catalog, Resources/models.json: every model yapp can install, keyed by its
    /// Hugging Face id, with the pinned Core ML source(s) to download and the engine that runs it.
    struct Catalog: Decodable {
        struct Defaults: Decodable { let dictation: String; let liveCaptions: String }
        let defaults: Defaults
        let models: [Entry]
    }

    struct Entry: Decodable {
        /// The original model's Hugging Face id, e.g. moondream/parakeet-ultra.
        let id: String
        /// Which runtime loads it: fluidaudio-parakeet, fluidaudio-nemotron-streaming.
        let engine: String
        /// Engine-specific flavor, e.g. ultra or v3 for Parakeet, 560ms for Nemotron.
        let variant: String?
        /// Approximate memory the model needs once loaded (its weights, mostly on the Neural
        /// Engine, which process memory doesn't show), in MB.
        let memoryMB: Int?
        /// Download size in MB, for checking storage before listing the files.
        let downloadMB: Int?
        /// Extra disk the first load uses for Core ML's compiled-model cache, in MB, when it's
        /// large enough to matter (LFM3-Audio's is about 5.5 GB).
        let cacheMB: Int?
        let sources: [Source]
    }

    /// One Hugging Face repository at one commit. `path` is the repo folder to take (its prefix is
    /// dropped); `include` keeps only these top-level names; `exclude` drops paths with these
    /// prefixes; `into` places the files in a subfolder.
    struct Source: Decodable {
        let repo: String, revision: String
        let path: String?, include: [String]?, exclude: [String]?, into: String?

        func localPath(for repoPath: String) -> String? {
            var local = repoPath
            if let path, !path.isEmpty {
                guard local.hasPrefix(path + "/") else { return nil }
                local = String(local.dropFirst(path.count + 1))
            }
            let top = local.split(separator: "/").first.map(String.init) ?? local
            if let include, !include.contains(top) { return nil }
            if let exclude, exclude.contains(where: { local.hasPrefix($0) }) { return nil }
            if let into { local = into + "/" + local }
            return local
        }
    }

    static let catalog: Catalog = {
        guard let url = Bundle.main.url(forResource: "models", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else {
            return Catalog(defaults: .init(dictation: "", liveCaptions: ""), models: [])
        }
        return catalog
    }()

    static func entry(_ id: String) -> Entry? { catalog.models.first { $0.id == id } }

    /// The version folder name: the pinned commits, shortened, e.g. 0f63a78-911407f.
    static func version(of entry: Entry) -> String {
        var seen: [String] = []
        for source in entry.sources where !seen.contains(String(source.revision.prefix(7))) { seen.append(String(source.revision.prefix(7))) }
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
        case unknownModel(String), listing(String), corrupt(String), http(Int)
        case notEnoughStorage(needed: Int64, available: Int64), notEnoughMemory(needed: Int64, available: Int64)
        var errorDescription: String? {
            func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            switch self {
            case .unknownModel(let id): return "Unknown model \(id)."
            case .listing(let repo): return "Couldn't list the files of \(repo)."
            case .notEnoughStorage(let needed, let available):
                return "Needs \(size(needed)) of free storage; \(size(available)) available."
            case .notEnoughMemory(let needed, let available):
                return "Needs \(size(needed)) of free memory; \(size(available)) free."
            case .corrupt(let path): return "A downloaded file failed verification (\(path))."
            case .http(let status): return "The model server returned \(status)."
            }
        }
    }

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.zeroslop.yapp/Models", isDirectory: true)
    }

    /// Why this model can't be downloaded now, or nil: it wouldn't fit in free memory once loaded,
    /// or the disk can't hold the download (`download` bytes, else the catalog's estimate) plus the
    /// first load's compile cache and some room to spare.
    static func shortfall(_ entry: Entry, download: Int64? = nil) -> StoreError? {
        if let mb = entry.memoryMB, let free = availableMemory(), free < Int64(mb) * 1_000_000 {
            return .notEnoughMemory(needed: Int64(mb) * 1_000_000, available: free)
        }
        let download = download ?? Int64(entry.downloadMB ?? 0) * 1_000_000
        let storage = download + Int64(entry.cacheMB ?? 0) * 1_000_000 + 500_000_000
        // Ask the nearest folder that exists: on a fresh install, yapp's own isn't there yet.
        var volume = root
        while !FileManager.default.fileExists(atPath: volume.path), volume.pathComponents.count > 1 { volume.deleteLastPathComponent() }
        if let free = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < storage {
            return .notEnoughStorage(needed: storage, available: free)
        }
        return nil
    }

    /// Memory the system can hand out without swapping: free pages plus inactive ones (cached
    /// files and apps' idle memory it reclaims first).
    static func availableMemory() -> Int64? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pages = Int64(stats.free_count) + Int64(stats.speculative_count) + Int64(stats.inactive_count)
        return pages * Int64(vm_kernel_page_size)
    }

    // MARK: Hugging Face

    private struct TreeEntry: Decodable {
        struct LFS: Decodable { let oid: String; let size: Int64 }
        let type: String, path: String, oid: String, size: Int64?
        let lfs: LFS?
    }

    /// Lists the model's files at its pinned commits, following Hugging Face's pagination.
    func resolve(_ id: String) async throws -> Model {
        guard let entry = Self.entry(id) else { throw StoreError.unknownModel(id) }
        var files: [File] = []
        for pin in entry.sources {
            let folder = (pin.path ?? "").isEmpty ? "" : "/\(pin.path!)"
            var next = URL(string: "https://huggingface.co/api/models/\(pin.repo)/tree/\(pin.revision)\(folder)?recursive=true")
            while let page = next {
                let (data, response) = try await URLSession.shared.data(for: URLRequest(url: page, timeoutInterval: 30))
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let entries = try? JSONDecoder().decode([TreeEntry].self, from: data) else { throw StoreError.listing(pin.repo) }
                for entry in entries where entry.type == "file" {
                    guard let path = pin.localPath(for: entry.path),
                          let url = URL(string: "https://huggingface.co/\(pin.repo)/resolve/\(pin.revision)/\(entry.path)") else { continue }
                    let digest: Digest = entry.lfs.map { .sha256($0.oid) } ?? .gitBlob(entry.oid)
                    files.append(File(path: path, url: url, size: entry.lfs?.size ?? entry.size ?? 0, digest: digest))
                }
                next = Self.nextPage(response)
            }
        }
        guard !files.isEmpty else { throw StoreError.listing(id) }
        return Model(id: id, version: Self.version(of: entry), files: files.sorted { $0.path < $1.path })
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

    /// A model's folder: its Hugging Face id as nested folders, e.g. Models/moondream/parakeet-ultra/.
    /// (Parakeet's loader also requires the last folder to be the repository's name, which it is.)
    static func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// Where an unfinished download is kept, next to the model's folder, until it is complete.
    private static func staging(_ id: String) -> URL {
        let target = folder(id)
        return target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).download", isDirectory: true)
    }

    /// Written into a model's folder once every file is verified: what it is and which commits.
    private struct Marker: Codable {
        struct Commit: Codable { let repo: String; let revision: String }
        let id: String, version: String, sources: [Commit]
    }
    private static let markerName = ".yapp-model.json"

    /// Where a ready copy of the model is, without touching the network: bundled first, then a
    /// completed download (any version, so an older one still works offline).
    nonisolated func location(of id: String) -> Location? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Models/\(id)"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return Location(url: bundled, version: "bundled", source: "bundle")
        }
        let folder = Self.folder(id)
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.markerName)),
              let marker = try? JSONDecoder().decode(Marker.self, from: data) else { return nil }
        return Location(url: folder, version: marker.version, source: "downloaded")
    }

    // MARK: Install

    /// Downloads whatever is missing, verifies every file, and returns the ready model. Files go to
    /// a staging folder first and replace the model's folder only once all of them check out.
    /// `progress` reports the fraction of bytes in place, 0...1.
    func install(_ id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> Location {
        guard let entry = Self.entry(id) else { throw StoreError.unknownModel(id) }
        let version = Self.version(of: entry)
        // Already complete at the pinned version: nothing to fetch, not even the listing.
        if let ready = location(of: id), ready.version == version { return ready }

        // Before anything is fetched (Sonoscope also checks, to show why a model can't be downloaded).
        if let shortfall = Self.shortfall(entry) { throw shortfall }

        let model = try await resolve(id)
        let dir = Self.staging(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Files already complete and verified count as done; partial files resume.
        var done: Int64 = 0
        var pending: [File] = []
        for file in model.files {
            let target = dir.appendingPathComponent(file.path)
            if Self.size(of: target) == file.size, (try? Self.digest(of: target, like: file.digest)) == file.digest { done += file.size }
            else { pending.append(file) }
        }
        let needed = pending.reduce(Int64(0)) { $0 + $1.size } - pending.reduce(Int64(0)) { $0 + Self.size(of: dir.appendingPathComponent($1.path + ".partial")) }
        // Again with the exact bytes left to download.
        if let shortfall = Self.shortfall(entry, download: needed) { throw shortfall }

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

        // Complete: label it, then swap it in for any older version.
        let marker = Marker(id: id, version: version, sources: entry.sources.map { .init(repo: $0.repo, revision: $0.revision) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(marker).write(to: dir.appendingPathComponent(Self.markerName))
        let folder = Self.folder(id)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: dir, to: folder)
        removeBeta1Folders()
        return Location(url: folder, version: version, source: "downloaded")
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

    /// 0.1.8 Beta 1 stored models as Models/<name>@<version>/ (its Whisper model, ~155 MB). Once a model is
    /// installed in the current layout, those folders are unused: remove them.
    private func removeBeta1Folders() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.root.path)) ?? []
        for name in names where name.contains("@") { try? FileManager.default.removeItem(at: Self.root.appendingPathComponent(name)) }
    }

    /// Deletes a downloaded model and any unfinished download of it.
    func discard(_ id: String) {
        try? FileManager.default.removeItem(at: Self.folder(id))
        try? FileManager.default.removeItem(at: Self.staging(id))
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
