import Foundation

/// How long a processed meeting keeps the files it can be rebuilt from: its
/// separate tracks and the raw transcription.
public enum DiagnosticFileRetention: String, Codable, Sendable, CaseIterable {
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

/// Where a new meeting's diagnostic files go. Settled when it is created.
public enum DiagnosticFilePlacement: Sendable, Equatable {
    /// In the meeting's `raw/` folder with everything else, for good.
    case inMeeting
    /// In a folder of their own under this one, for as long as Settings says.
    case separately(under: URL)
}

/// The folder in Application Support that holds a meeting's diagnostic files.
///
/// The meeting reaches it through a link, `.pipit/tracks`, so every path into
/// the meeting works the same whichever side the files are on, and renaming or
/// filing the meeting moves nothing. The files are outside the meeting because
/// they are large and temporary: a synced Documents folder would upload every
/// segment of a call and then its deletion.
extension MeetingLayout {
    /// Where the link leads, whether or not anything is there. Nil when the
    /// files are in the meeting itself.
    public var separateDiagnosticFiles: URL? {
        guard appFolder == .hidden,
            let path = try? FileManager.default.destinationOfSymbolicLink(atPath: diagnosticFiles.path)
        else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Makes the folder and the link to it. When Application Support cannot be
    /// written the files go in the meeting's hidden folder instead, and are
    /// deleted from there on the same schedule: a recording starts either way.
    public func separateDiagnosticFiles(under folder: URL, named name: String) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            // Temporary, so not worth a place in every Time Machine backup.
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var folder = folder
            try? folder.setResourceValues(excluded)

            var target = folder.appendingPathComponent(name, isDirectory: true)
            var suffix = 2
            while manager.fileExists(atPath: target.path) {
                target = folder.appendingPathComponent("\(name)-\(suffix)", isDirectory: true)
                suffix += 1
            }
            try manager.createDirectory(at: target, withIntermediateDirectories: false)
            try manager.createDirectory(at: raw, withIntermediateDirectories: true)
            do {
                try manager.createSymbolicLink(
                    atPath: diagnosticFiles.path, withDestinationPath: target.standardizedFileURL.path)
            } catch {
                try? manager.removeItem(at: target)
                throw error
            }
        } catch {
            Log.storage.error(
                "diagnostic files kept in the meeting: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// Deletes a hidden meeting's diagnostic files, and the link to them last:
    /// while it is there a removal that stopped is known to be unfinished.
    public func removeDiagnosticFiles() throws {
        guard appFolder == .hidden else { return }
        let manager = FileManager.default
        if let target = separateDiagnosticFiles, manager.fileExists(atPath: target.path) {
            try manager.removeItem(at: target)
        }
        if hasDiagnosticFilesEntry { try manager.removeItem(at: diagnosticFiles) }
    }

    /// Whether `.pipit/tracks` is there, as a folder or as a link, even one
    /// that leads nowhere.
    public var hasDiagnosticFilesEntry: Bool {
        (try? FileManager.default.attributesOfItem(atPath: diagnosticFiles.path)) != nil
    }

    /// Moves separate files into the meeting's own folder, for a meeting going
    /// to the Trash: emptying it then deletes them, and putting the meeting
    /// back brings them back.
    public func bringDiagnosticFilesInside() throws {
        guard let target = separateDiagnosticFiles, FileManager.default.fileExists(atPath: target.path)
        else { return }
        let manager = FileManager.default
        try manager.removeItem(at: diagnosticFiles)
        do {
            try manager.moveItem(at: target, to: diagnosticFiles)
        } catch {
            try? manager.createSymbolicLink(
                atPath: diagnosticFiles.path, withDestinationPath: target.path)
            throw error
        }
    }
}

extension MeetingRepository {
    /// Deletes folders under `folder` that no meeting leads to, which is what
    /// deleting a meeting in Finder leaves. Only once they have been untouched
    /// for thirty days, as long as the Trash keeps the meeting, and only those
    /// whose audio was archived: segments still there were never mixed into a
    /// `recording.m4a`, so they may be the only copy of a call.
    ///
    /// Returns how many went.
    @discardableResult
    public func removeUnclaimedDiagnosticFiles(under folder: URL, now: Date) -> Int {
        let manager = FileManager.default
        guard
            let entries = try? manager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
            ), !entries.isEmpty
        else { return 0 }
        let claimed = Set(
            meetingDirectories().compactMap {
                MeetingLayout(root: $0).separateDiagnosticFiles?.resolvingSymlinksInPath().path
            })
        var removed = 0
        for entry in entries where !claimed.contains(entry.resolvingSymlinksInPath().path) {
            let audio = entry.appendingPathComponent("audio", isDirectory: true)
            let newest = [entry, audio].compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.max()
            guard let newest, now.timeIntervalSince(newest) > 30 * 86_400,
                manager.fileExists(atPath: audio.path),
                !manager.fileExists(atPath: entry.appendingPathComponent("segments").path)
            else { continue }
            if (try? manager.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
}
