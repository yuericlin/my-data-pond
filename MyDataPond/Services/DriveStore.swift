import Foundation
import UIKit
import PondCore

/// "iPhone" or "iPad" for user-facing text.
enum PondDevice {
    static var name: String {
        MainActor.assumeIsolated {
            UIDevice.current.userInterfaceIdiom == .pad
                ? "iPad" : "iPhone"
        }
    }
}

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
        /// REQ-DR-5: `.my-data-pond` folder present at the drive root.
        var isManaged: Bool
        /// REQ-DR-6: unmanaged and the user has not answered yet.
        var needsManagePrompt: Bool
        /// Stable per-drive key (volume UUID, else name + capacity).
        var identityKey: String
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
    private let declinedManageKey = "declinedManageDriveKeys"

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

    /// iPhone internal storage capacity (total, free).
    var localCapacity: (total: Int64, free: Int64) {
        let values = try? localRoot.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ])
        let total = Int64(values?.volumeTotalCapacity ?? 0)
        let free = PondFormat.freeCapacity(candidates: [
            values?.volumeAvailableCapacity.map(Int64.init),
            values?.volumeAvailableCapacityForImportantUsage,
        ])
        return (total, free)
    }

    // MARK: - Connect / forget

    /// Called with the folder URL the user picked. Throws a user-readable
    /// error if access or bookmarking fails.
    func connect(to pickedURL: URL) throws {
        guard pickedURL.startAccessingSecurityScopedResource() else {
            throw PondError.message("iOS did not grant access to that folder. Please try selecting the drive again.")
        }
        // REQ-DR-1: reject folders on this iPhone's internal
        // storage; external USB and cloud folders are fine.
        let isInternal = (try? pickedURL.resourceValues(
            forKeys: [.volumeIsInternalKey]))?.volumeIsInternal
        guard PondManagedDrive.isAcceptableDriveVolume(isInternal: isInternal) else {
            pickedURL.stopAccessingSecurityScopedResource()
            throw PondError.message("That folder is on this \(PondDevice.name). Connect your USB drive and select its root folder instead.")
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
            if Self.isReachable(root: info.root) {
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

    /// Probe the connected drive without rebuilding its info;
    /// flips to `.unavailable` when it was detached. Returns
    /// whether a drive is connected and reachable now.
    @discardableResult
    func probeConnected() -> Bool {
        guard case .connected(let info) = state else { return false }
        guard Self.isReachable(root: info.root) else {
            stopAccessing()
            state = .unavailable(name: info.name)
            return false
        }
        return true
    }

    /// Mark the connected drive unavailable (detached), e.g.
    /// after a background scan/write found it unreachable.
    func markUnavailable() {
        guard case .connected(let info) = state else { return }
        stopAccessing()
        state = .unavailable(name: info.name)
    }

    /// Reachability probe for a remembered drive root. Listing
    /// must succeed: a detached mount point can still pass
    /// `fileExists` while every real access fails.
    nonisolated static func isReachable(root: URL) -> Bool {
        let exists = FileManager.default.fileExists(atPath: root.path)
        let listing = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) != nil
        let total = (try? root.resourceValues(
            forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity
        return PondManagedDrive.isDriveReachable(
            rootExists: exists,
            listingSucceeded: listing,
            totalCapacity: total.map(Int64.init))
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
        guard Self.isReachable(root: url) else {
            url.stopAccessingSecurityScopedResource()
            state = .unavailable(name: savedName)
            return
        }
        // REQ-DR-1: a saved root on internal storage (picked
        // before this validation existed) is dropped, not
        // reconnected — the user reconnects the real drive.
        let isInternal = (try? url.resourceValues(
            forKeys: [.volumeIsInternalKey]))?.volumeIsInternal
        guard PondManagedDrive.isAcceptableDriveVolume(isInternal: isInternal) else {
            url.stopAccessingSecurityScopedResource()
            defaults.removeObject(forKey: bookmarkKey)
            defaults.removeObject(forKey: driveNameKey)
            state = .noDrive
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

    // MARK: - Managed drive (REQ-DR-5/6)

    /// Create `.my-data-pond/drive.json` on the connected drive.
    func manageDrive() throws {
        guard case .connected(let info) = state else { return }
        let folder = info.root.appendingPathComponent(
            PondManagedDrive.folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
            try writeMetadata(in: folder, displayName: info.name)
        } catch {
            throw PondError.message("Could not create the managed folder: \(error.localizedDescription)")
        }
        state = .connected(makeInfo(root: info.root, name: info.name))
    }

    /// Remember "Not Now" for this drive; never ask again (REQ-DR-6).
    func declineManage() {
        guard case .connected(let info) = state else { return }
        var declined = Set(defaults.stringArray(forKey: declinedManageKey) ?? [])
        declined.insert(info.identityKey)
        defaults.set(Array(declined), forKey: declinedManageKey)
        state = .connected(makeInfo(root: info.root, name: info.name))
    }

    private func writeMetadata(in folder: URL, displayName: String) throws {
        let metadata = PondManagedDrive.Metadata.new(displayName: displayName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(metadata)
        try data.write(
            to: folder.appendingPathComponent(PondManagedDrive.metadataFileName),
            options: .atomic)
    }

    private func makeInfo(root: URL, name: String) -> DriveInfo {
        let values = try? root.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeUUIDStringKey,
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
        let identityKey = PondManagedDrive.identityKey(
            volumeUUID: values?.volumeUUIDString,
            name: displayName,
            totalCapacity: total)
        // REQ-DR-5: folder presence at the root is the managed marker.
        let managedFolder = root.appendingPathComponent(
            PondManagedDrive.folderName, isDirectory: true)
        var isDirectory: ObjCBool = false
        let isManaged = FileManager.default.fileExists(
            atPath: managedFolder.path, isDirectory: &isDirectory) && isDirectory.boolValue
        if isManaged {
            // Folder without drive.json is still managed; fill in the
            // metadata best-effort, never surfacing an error.
            let metadataURL = managedFolder.appendingPathComponent(
                PondManagedDrive.metadataFileName)
            if !FileManager.default.fileExists(atPath: metadataURL.path) {
                try? writeMetadata(in: managedFolder, displayName: displayName)
            }
        }
        let declined = Set(defaults.stringArray(forKey: declinedManageKey) ?? [])
        return DriveInfo(
            root: root,
            name: displayName,
            totalCapacity: total,
            freeCapacity: free,
            isManaged: isManaged,
            needsManagePrompt: !isManaged && !declined.contains(identityKey),
            identityKey: identityKey)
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
