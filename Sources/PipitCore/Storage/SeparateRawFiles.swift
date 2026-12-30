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

            let target = Self.unusedFolder(named: name, in: folder)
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

    /// Points `.pipit/tracks` at a folder and marks the folder as this
    /// meeting's.
    private func link(to target: URL) throws {
        try Data(ownerMark().utf8).write(to: Self.ownerFile(in: target))
        try FileManager.default.createSymbolicLink(
            atPath: rawFiles.path, withDestinationPath: target.standardizedFileURL.path)
    }

    private static func unusedFolder(named name: String, in folder: URL) -> URL {
        var target = folder.appendingPathComponent(name, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(name)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        return target
    }

    // MARK: whose they are

    private static func ownerFile(in target: URL) -> URL { target.appendingPathComponent(".owner") }

    /// The `.pipit` folder's own number on its volume. Renaming or moving the
    /// meeting keeps it, and a copy of the meeting gets another.
    private func ownerMark() throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: raw.path)
        return "\((attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)"
    }

    /// Whether the separate files were made for this folder. Copying a meeting
    /// copies its link, and the files behind it are still the original's.
    private func ownsSeparateRawFiles(_ target: URL) -> Bool {
        guard let mark = try? String(contentsOf: Self.ownerFile(in: target), encoding: .utf8),
            let own = try? ownerMark()
        else { return false }
        return mark == own
    }

    /// Gives a copied meeting files of its own, so that nothing done to it
    /// reaches the original. Every operation that changes or deletes raw files
    /// calls this first. On APFS the copy takes no space until it is changed.
    public func ownRawFiles() throws {
        guard let target = separateRawFiles, FileManager.default.fileExists(atPath: target.path),
            !ownsSeparateRawFiles(target)
        else { return }
        let manager = FileManager.default
        let own = Self.unusedFolder(named: target.lastPathComponent, in: target.deletingLastPathComponent())
        do {
            try manager.copyItem(at: target, to: own)
            try manager.removeItem(at: rawFiles)
            try link(to: own)
        } catch {
            try? manager.removeItem(at: own)
            if separateRawFiles == nil {
                try? manager.createSymbolicLink(atPath: rawFiles.path, withDestinationPath: target.path)
            }
            throw error
        }
    }

    // MARK: removing

    /// Deletes a hidden meeting's raw files and then the link to them. A copy of
    /// a meeting loses only its link.
    public func removeRawFiles() throws {
        guard appFolder == .hidden else { return }
        let manager = FileManager.default
        if let target = separateRawFiles {
            if manager.fileExists(atPath: target.path), ownsSeparateRawFiles(target) {
                try manager.removeItem(at: target)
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
        try manager.removeItem(at: rawFiles)
        do {
            try manager.moveItem(at: target, to: rawFiles)
        } catch {
            try? manager.createSymbolicLink(atPath: rawFiles.path, withDestinationPath: target.path)
            throw error
        }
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
