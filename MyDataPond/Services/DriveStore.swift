import Foundation
import PondCore

/// Owns the connection to the user's USB drive.
///
/// iOS mounts the drive itself; the app cannot mount, format, or eject it.
/// The user grants access once by selecting the drive's root folder in the
/// document picker (REQ-DR-1). We persist a minimal security-scoped bookmark
/// so later launches reconnect without asking again (REQ-DR-2), and hold
/// `startAccessingSecurityScopedResource()` for as long as we are connected.
@MainActor
final class DriveStore: ObservableObject {
    struct DriveInfo: Equatable {
        var root: URL
        var name: String
        var totalCapacity: Int64
        var freeCapacity: Int64
    }

    enum State: Equatable {
        case noDrive
        case connected(DriveInfo)
        /// A drive was connected before but is not reachable now
        /// (unplugged, or the bookmark went stale).
        case unavailable(name: String)
    }

    @Published private(set) var state: State = .noDrive

    private let defaults = UserDefaults.standard
    private let bookmarkKey = "driveBookmarkData"
    private let driveNameKey = "driveName"

    /// URL we currently hold security-scoped access on, if any.
    private var accessingURL: URL?

    init() {
        reconnectFromBookmark()
    }

    var connectedRoot: URL? {
        if case .connected(let info) = state { return info.root }
        return nil
    }

    /// The app's own folder, visible in Files under "On My iPhone" > MyDataPond.
    var localRoot: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = documents.appendingPathComponent("MyDataPond", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: - Connect / forget

    /// Called with the folder URL the user picked. Throws a user-readable
    /// error if access or bookmarking fails.
    func connect(to pickedURL: URL) throws {
        guard pickedURL.startAccessingSecurityScopedResource() else {
            throw PondError.message("iOS did not grant access to that folder. Please try selecting the drive again.")
        }
        do {
            let bookmark = try pickedURL.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let name = pickedURL.lastPathComponent.isEmpty ? "USB Drive" : pickedURL.lastPathComponent
            defaults.set(bookmark, forKey: bookmarkKey)
            defaults.set(name, forKey: driveNameKey)
            stopAccessing()
            accessingURL = pickedURL
            state = .connected(makeInfo(root: pickedURL, name: name))
        } catch {
            pickedURL.stopAccessingSecurityScopedResource()
            throw PondError.message("Could not remember that drive: \(error.localizedDescription)")
        }
    }

    /// Forget the drive entirely (clears the saved bookmark).
    func forgetDrive() {
        stopAccessing()
        defaults.removeObject(forKey: bookmarkKey)
        defaults.removeObject(forKey: driveNameKey)
        state = .noDrive
    }

    /// Re-check reachability, e.g. when the app becomes active. A drive that
    /// was unplugged flips to `.unavailable`; plugging it back in and
    /// returning to the app reconnects from the bookmark.
    func recheck() {
        switch state {
        case .connected(let info):
            if FileManager.default.fileExists(atPath: info.root.path) {
                state = .connected(makeInfo(root: info.root, name: info.name))
            } else {
                stopAccessing()
                state = .unavailable(name: info.name)
            }
        case .unavailable:
            reconnectFromBookmark()
        case .noDrive:
            break
        }
    }

    // MARK: - Bookmark

    private func reconnectFromBookmark() {
        guard let bookmark = defaults.data(forKey: bookmarkKey) else {
            state = .noDrive
            return
        }
        let savedName = defaults.string(forKey: driveNameKey) ?? "USB Drive"
        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmark,
                options: .withoutUI,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            state = .unavailable(name: savedName)
            return
        }
        guard url.startAccessingSecurityScopedResource() else {
            state = .unavailable(name: savedName)
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            url.stopAccessingSecurityScopedResource()
            state = .unavailable(name: savedName)
            return
        }
        if isStale, let refreshed = try? url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            defaults.set(refreshed, forKey: bookmarkKey)
        }
        stopAccessing()
        accessingURL = url
        let name = url.lastPathComponent.isEmpty ? savedName : url.lastPathComponent
        defaults.set(name, forKey: driveNameKey)
        state = .connected(makeInfo(root: url, name: name))
    }

    private func stopAccessing() {
        accessingURL?.stopAccessingSecurityScopedResource()
        accessingURL = nil
    }

    private func makeInfo(root: URL, name: String) -> DriveInfo {
        let values = try? root.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityForOpportunisticUsageKey,
        ])
        let total = Int64(values?.volumeTotalCapacity ?? 0)
        // Important/opportunistic-usage readings are 0 on external
        // FAT/exFAT volumes; plain available capacity is the reliable one.
        let fsFree = (try? FileManager.default
            .attributesOfFileSystem(forPath: root.path))?[.systemFreeSize] as? NSNumber
        let free = PondFormat.freeCapacity(candidates: [
            values?.volumeAvailableCapacity.map(Int64.init),
            values?.volumeAvailableCapacityForImportantUsage,
            values?.volumeAvailableCapacityForOpportunisticUsage,
            fsFree?.int64Value,
        ])
        let displayName = values?.volumeName ?? name
        return DriveInfo(root: root, name: displayName, totalCapacity: total, freeCapacity: free)
    }
}

/// Plain-language errors surfaced in alerts.
enum PondError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}
