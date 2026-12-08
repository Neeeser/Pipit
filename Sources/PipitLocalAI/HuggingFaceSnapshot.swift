import CryptoKit
import Foundation

/// One Hugging Face model repository at a pinned revision, fetched file by
/// file and checked against the `SHA256SUMS` list the repository carries.
///
/// For model builds FluidAudio's downloader does not know. A file already on
/// disk with the right digest is kept, so an interrupted download fetches only
/// the files it had not finished, and a file that fails its check is never
/// moved into place; see `download` for how an update is swapped in.
struct HuggingFaceSnapshot: Sendable {
    let repository: String
    let revision: String
    var host = URL(string: "https://huggingface.co")!

    struct Entry: Equatable, Sendable {
        var path: String
        var sha256: String
    }

    func resolveURL(_ path: String) -> URL {
        host.appendingPathComponent(repository).appendingPathComponent("resolve")
            .appendingPathComponent(revision).appendingPathComponent(path)
    }

    /// `SHA256SUMS` lines: a hex digest, two spaces, a relative path, which
    /// `shasum` marks with a leading `*` when it read the file as binary.
    static func parseChecksums(_ text: String) throws -> [Entry] {
        var entries: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { throw SnapshotError.badChecksums(String(line)) }
            let digest = parts[0].lowercased()
            var path = parts[1].trimmingCharacters(in: .whitespaces)
            if path.hasPrefix("*") { path.removeFirst() }
            guard digest.count == 64, digest.allSatisfy(\.isHexDigit), !path.isEmpty, !path.contains(".."),
                !path.hasPrefix("/")
            else { throw SnapshotError.badChecksums(String(line)) }
            entries.append(Entry(path: path, sha256: digest))
        }
        guard !entries.isEmpty else { throw SnapshotError.badChecksums("empty") }
        return entries
    }

    /// Whether every file the list names is present in `directory` with its
    /// digest. Reads every file, so it is for checks after a download, not
    /// for a quick presence test.
    static func verified(_ entries: [Entry], in directory: URL) -> Bool {
        entries.allSatisfy { entry in
            (try? digest(of: directory.appendingPathComponent(entry.path))) == entry.sha256
        }
    }

    /// Downloads every file in the repository's `SHA256SUMS` into `directory`.
    /// `progress` gets the share of bytes done.
    ///
    /// A first download moves each file into place as it passes its check, so
    /// an interrupted one resumes from the files it finished. An update of a
    /// copy already there keeps every changed file aside until all of them
    /// have passed, then swaps them in, so an update that fails or is
    /// cancelled leaves the copy as it was. That costs disk for the changed
    /// files twice while it runs, and an update stopped part way starts over;
    /// a quit during the swap itself can leave a mix, which the next update
    /// mends file by file.
    func download(
        to directory: URL, session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Files a download staged before the app was quit; one install runs
        // at a time, so none of them belongs to a download in progress.
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix(Self.stagingPrefix) {
            try? manager.removeItem(at: directory.appendingPathComponent(name))
        }
        let checksums = directory.appendingPathComponent("SHA256SUMS")
        let updating = manager.fileExists(atPath: checksums.path)
        let (listData, listResponse) = try await session.data(from: resolveURL("SHA256SUMS"))
        try Self.check(listResponse, path: "SHA256SUMS")
        let entries = try Self.parseChecksums(String(decoding: listData, as: UTF8.self))
        let sizes = (try? await fileSizes(session: session)) ?? [:]
        let total = max(1, entries.reduce(Int64(0)) { $0 + (sizes[$1.path] ?? 1) })
        var done: Int64 = 0
        var waiting: [(staged: URL, target: URL)] = []
        defer { for file in waiting { try? manager.removeItem(at: file.staged) } }
        progress(0)
        for entry in entries {
            try Task.checkCancellation()
            let target = directory.appendingPathComponent(entry.path)
            let size = sizes[entry.path] ?? 1
            if (try? Self.digest(of: target)) != entry.sha256 {
                let base = done
                let staged = directory.appendingPathComponent(Self.stagingPrefix + UUID().uuidString)
                waiting.append((staged, target))
                try await fetch(resolveURL(entry.path), to: staged, session: session) { received in
                    progress(Double(base + min(received, size)) / Double(total))
                }
                guard try Self.digest(of: staged) == entry.sha256 else {
                    throw SnapshotError.checksumMismatch(entry.path)
                }
                if !updating {
                    try Self.replace(target, with: staged)
                    waiting.removeLast()
                }
            }
            done += size
            progress(Double(done) / Double(total))
        }
        for file in waiting { try Self.replace(file.target, with: file.staged) }
        waiting = []
        try Data(listData).write(to: checksums, options: .atomic)
    }

    private static let stagingPrefix = ".download-"

    /// Puts `staged` where `target` is, in one step when a file is there.
    private static func replace(_ target: URL, with staged: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: target.path) {
            _ = try manager.replaceItemAt(target, withItemAt: staged)
        } else {
            try manager.moveItem(at: staged, to: target)
        }
    }

    /// One file to `destination`, reporting the bytes received as they arrive.
    ///
    /// A download task with a completion handler, watched by a polling task:
    /// the delegate passed to the async `download(from:delegate:)` was never
    /// told about written bytes, so a 2 GB file showed no progress until it
    /// ended.
    private func fetch(
        _ url: URL, to destination: URL, session: URLSession, received: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let box = TaskBox()
        let watcher = Task {
            while !Task.isCancelled {
                if let bytes = box.task?.countOfBytesReceived { received(bytes) }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { watcher.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = session.downloadTask(with: url) { temporary, response, error in
                    // The temporary file is removed when this handler returns,
                    // so it is moved out here.
                    do {
                        if let error { throw error }
                        guard let temporary, let response else { throw URLError(.badServerResponse) }
                        try Self.check(response, path: url.lastPathComponent)
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                box.task = task
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    /// File sizes from the model hub's tree listing, for progress only.
    private func fileSizes(session: URLSession) async throws -> [String: Int64] {
        struct Item: Decodable {
            var type: String
            var path: String
            var size: Int64?
        }
        let url = host.appendingPathComponent("api/models").appendingPathComponent(repository)
            .appendingPathComponent("tree").appendingPathComponent(revision)
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "recursive", value: "true")]
        let (data, response) = try await session.data(from: components.url!)
        try Self.check(response, path: "tree listing")
        let items = try JSONDecoder().decode([Item].self, from: data)
        var sizes: [String: Int64] = [:]
        for item in items where item.type == "file" { sizes[item.path] = item.size ?? 1 }
        return sizes
    }

    private static func check(_ response: URLResponse, path: String) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SnapshotError.http(path, http.statusCode)
        }
    }

    static func digest(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Each block is released before the next is read; without the pool a
        // 2 GB file stayed in memory until the loop ended.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    enum SnapshotError: Error, CustomStringConvertible {
        case badChecksums(String)
        case checksumMismatch(String)
        case http(String, Int)

        var description: String {
            switch self {
            case .badChecksums(let line): "Unreadable SHA256SUMS line: \(line)"
            case .checksumMismatch(let path): "\(path) did not match its checksum"
            case .http(let path, let status): "Downloading \(path) failed with HTTP \(status)"
            }
        }
    }

    /// The running download task, shared with the progress watcher and the
    /// cancellation handler.
    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: URLSessionDownloadTask?

        var task: URLSessionDownloadTask? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
