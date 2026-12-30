import Foundation

/// How long a processed meeting keeps the files it can be rebuilt from: its
/// separate tracks and the raw transcription.
public enum RawFileRetention: String, Codable, Sendable, CaseIterable {
    case none
    case sevenDays
    case thirtyDays
    /// In a visible `raw` folder in the meeting.
    case always

    /// Nil when they are never deleted.
    public var seconds: TimeInterval? {
        switch self {
        case .none: 0
        case .sevenDays: 7 * 86_400
        case .thirtyDays: 30 * 86_400
        case .always: nil
        }
    }
}

/// Where a new meeting's raw files go. Settled when it is created.
public enum RawFilePlacement: Sendable, Equatable {
    /// In the meeting's `raw/` folder with everything else, for good.
    case inMeeting
    /// In a folder of their own under this one, for as long as Settings says.
    case separately(under: URL)
}

/// The folder in Application Support that holds a meeting's raw files.
///
/// The meeting reaches it through a link, `.pipit/tracks`, so every path into
/// the meeting works the same whichever side the files are on, and renaming or
/// filing the meeting moves nothing. The files are outside the meeting because
/// they are large and temporary: a synced Documents folder would upload every
/// segment of a call and then its deletion.
extension MeetingLayout {
    /// Where the link leads, whether or not anything is there. Nil when the
    /// files are in the meeting itself.
    public var separateRawFiles: URL? {
        guard appFolder == .hidden,
            let path = try? FileManager.default.destinationOfSymbolicLink(atPath: rawFiles.path)
        else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Whether there is anything at the end of the link, or in the folder.
    public var rawFilesExist: Bool { FileManager.default.fileExists(atPath: rawFiles.path) }

    /// Makes the folder and the link to it. When Application Support cannot be
    /// written the files go in the meeting's hidden folder instead, and are
    /// deleted from there on the same schedule: a recording starts either way.
    public func separateRawFiles(under folder: URL, named name: String) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: raw, withIntermediateDirectories: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            // Temporary, so not worth a place in every Time Machine backup.
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var folder = folder
            try? folder.setResourceValues(excluded)

            let target = Self.newFolder(for: name, in: folder)
            try manager.createDirectory(at: target, withIntermediateDirectories: false)
            do {
                try link(to: target)
            } catch {
                try? manager.removeItem(at: target)
                throw error
            }
        } catch {
            Log.storage.error("raw files kept in the meeting: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// Points `.pipit/tracks` at a folder, once the folder is marked as this
    /// meeting's. A link already there is replaced in one step, so a stop never
    /// leaves files that nothing leads to.
    private func link(to target: URL) throws {
        try mark(target)
        let partial = raw.appendingPathComponent("tracks.link")
        try? FileManager.default.removeItem(at: partial)
        try FileManager.default.createSymbolicLink(
            atPath: partial.path, withDestinationPath: target.standardizedFileURL.path)
        guard rename(partial.path, rawFiles.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: partial)
            throw StorageError.fileWriteFailed(path: rawFiles.path, underlying: "rename errno \(code)")
        }
    }

    /// Never a name another Mac could have made for the same call: with a synced
    /// meetings folder, its link would lead to this Mac's files.
    private static func newFolder(for meeting: String, in folder: URL) -> URL {
        let suffix = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
        return folder.appendingPathComponent("\(meeting)-\(suffix)", isDirectory: true)
    }

    // MARK: whose they are

    /// The `.pipit` folder that separate files were made for: its number on its
    /// volume, which renaming or filing the meeting keeps and a copy does not
    /// share, and the volume, because two drives can give out the same number.
    struct Owner: Codable, Equatable {
        var folder: UInt64
        var volume: String
    }

    private enum Ownership {
        case ours
        /// The folder they were made for is gone, so this meeting is it, moved
        /// to another drive or put back from a copy.
        case leftToUs
        /// The folder they were made for is there, or cannot be looked for.
        case anothers
    }

    private static func ownerFile(in target: URL) -> URL { target.appendingPathComponent(".owner") }

    func owner() throws -> Owner {
        let attributes = try FileManager.default.attributesOfItem(atPath: raw.path)
        guard let number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else {
            throw StorageError.fileReadFailed(path: raw.path, underlying: "no file number")
        }
        let volume = try raw.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return Owner(folder: number, volume: volume ?? "")
    }

    private func mark(_ target: URL) throws {
        try JSONEncoder().encode(owner()).write(to: Self.ownerFile(in: target), options: .atomic)
    }

    private func ownership(of target: URL) -> Ownership {
        guard let data = try? Data(contentsOf: Self.ownerFile(in: target)),
            let marked = try? JSONDecoder().decode(Owner.self, from: data), let own = try? owner()
        else { return .anothers }
        if marked == own { return .ours }
        return Self.isGone(marked) ? .leftToUs : .anothers
    }

    /// Whether the marked folder no longer exists anywhere on its volume,
    /// whatever it is called now. False whenever that cannot be told: the volume
    /// is not connected, it is of a kind that cannot be asked by number, or two
    /// volumes share its identifier, as a drive and a clone of it do.
    static func isGone(_ owner: Owner, volumes: [URL]? = nil) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeSupportsPersistentIDsKey]
        let mounted =
            volumes ?? FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys)) ?? []
        let matching = mounted.filter {
            !owner.volume.isEmpty && (try? $0.resourceValues(forKeys: keys))?.volumeUUIDString == owner.volume
        }
        guard matching.count == 1, let volume = matching.first,
            (try? volume.resourceValues(forKeys: keys))?.volumeSupportsPersistentIDs == true
        else { return false }
        var info = stat()
        guard stat(volume.path, &info) == 0 else { return false }
        // The system's own path to a file by number. The volume's root is asked
        // for first, so that a volume which does not answer this way is not
        // taken for one where the folder is gone.
        let byNumber = "/.vol/\(info.st_dev)/"
        var found = stat()
        guard stat(byNumber + "\(info.st_ino)", &found) == 0 else { return false }
        return stat(byNumber + "\(owner.folder)", &found) != 0 && errno == ENOENT
    }

    /// Makes sure the separate files are this meeting's own, so that nothing
    /// done to a copy of a meeting reaches the original. Every operation that
    /// changes or deletes raw files calls this first.
    ///
    /// A meeting that was moved to another drive takes its files over. A copy is
    /// given files of its own, which on APFS take no space until changed.
    public func ownRawFiles() throws {
        guard let target = separateRawFiles, FileManager.default.fileExists(atPath: target.path) else { return }
        switch ownership(of: target) {
        case .ours: return
        case .leftToUs: try mark(target)
        case .anothers:
            let own = Self.newFolder(for: target.lastPathComponent, in: target.deletingLastPathComponent())
            do {
                try FileManager.default.copyItem(at: target, to: own)
                try link(to: own)
            } catch {
                try? FileManager.default.removeItem(at: own)
                throw error
            }
            Log.storage.notice("a copied meeting was given raw files of its own")
        }
    }

    // MARK: removing

    /// Where separate files are on their way into the meeting. A stop part way
    /// can leave them here, whole.
    public var arrivingRawFiles: URL { raw.appendingPathComponent("tracks.arriving", isDirectory: true) }

    /// Deletes a hidden meeting's raw files and then the link to them. A copy of
    /// a meeting loses only its link.
    public func removeRawFiles() throws {
        guard appFolder == .hidden else { return }
        let manager = FileManager.default
        if let target = separateRawFiles {
            if manager.fileExists(atPath: target.path) {
                if ownership(of: target) == .anothers {
                    Log.storage.notice("raw files left for the meeting they were made for")
                } else {
                    try manager.removeItem(at: target)
                }
            }
            try manager.removeItem(at: rawFiles)
        } else if rawFilesExist {
            try manager.removeItem(at: rawFiles)
        }
    }

    /// Moves separate files into the meeting's own folder, for a meeting going
    /// to the Trash: emptying it then deletes them, and putting the meeting
    /// back brings them back.
    public func bringRawFilesInside() throws {
        try ownRawFiles()
        guard let target = separateRawFiles, FileManager.default.fileExists(atPath: target.path)
        else { return }
        let manager = FileManager.default
        // Into the meeting first, so a stop part way leaves them in it.
        let arriving = arrivingRawFiles
        try? manager.removeItem(at: arriving)
        try manager.moveItem(at: target, to: arriving)
        try manager.removeItem(at: rawFiles)
        try manager.moveItem(at: arriving, to: rawFiles)
    }
}

extension MeetingStore {
    /// Whether the tracks and raw transcription can be read. Not when they were
    /// deleted, and not when the link leads nowhere, which is a meeting restored
    /// from a backup or synced from a Mac that still has them. The second is not
    /// recorded anywhere, because it is true of this Mac and not of the meeting.
    public func hasRawFiles(_ metadata: MeetingMetadata) -> Bool {
        metadata.rawFilesRemovedAt == nil && (layout.appFolder == .raw || layout.rawFilesExist)
    }
}
