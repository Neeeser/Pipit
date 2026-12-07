import CryptoKit
import Foundation

/// One Hugging Face model repository at a pinned revision, fetched file by
/// file and checked against the `SHA256SUMS` list the repository carries.
///
/// For model builds FluidAudio's downloader does not know. A file already on
/// disk with the right digest is kept, so an interrupted download resumes
/// where it stopped, and a file that fails its check is never moved into
/// place.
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

    /// `SHA256SUMS` lines: a hex digest, two spaces, a relative path.
    static func parseChecksums(_ text: String) throws -> [Entry] {
        var entries: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { throw SnapshotError.badChecksums(String(line)) }
            let digest = parts[0].lowercased()
            let path = parts[1].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "*", with: "")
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
    func download(
        to directory: URL, session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let (listData, listResponse) = try await session.data(from: resolveURL("SHA256SUMS"))
        try Self.check(listResponse, path: "SHA256SUMS")
        let entries = try Self.parseChecksums(String(decoding: listData, as: UTF8.self))
        let sizes = (try? await fileSizes(session: session)) ?? [:]
        let total = max(1, entries.reduce(Int64(0)) { $0 + (sizes[$1.path] ?? 1) })
        var done: Int64 = 0
        progress(0)
        for entry in entries {
            try Task.checkCancellation()
            let target = directory.appendingPathComponent(entry.path)
            let size = sizes[entry.path] ?? 1
            if (try? Self.digest(of: target)) != entry.sha256 {
                let base = done
                let delegate = ProgressDelegate { written in
                    progress(Double(base + min(written, size)) / Double(total))
                }
                let (temporary, response) = try await session.download(
                    from: resolveURL(entry.path), delegate: delegate)
                defer { try? manager.removeItem(at: temporary) }
                try Self.check(response, path: entry.path)
                guard try Self.digest(of: temporary) == entry.sha256 else {
                    throw SnapshotError.checksumMismatch(entry.path)
                }
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
                try manager.moveItem(at: temporary, to: target)
            }
            done += size
            progress(Double(done) / Double(total))
        }
        try Data(listData).write(to: directory.appendingPathComponent("SHA256SUMS"), options: .atomic)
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
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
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

    private final class ProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
        let report: @Sendable (Int64) -> Void

        init(report: @escaping @Sendable (Int64) -> Void) {
            self.report = report
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
        ) {
            report(totalBytesWritten)
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
        ) {}
    }
}
