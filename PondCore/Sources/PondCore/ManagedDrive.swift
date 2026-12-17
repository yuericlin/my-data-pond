import Foundation

/// REQ-DR-5: a drive with a `.my-data-pond` folder at its root is a
/// managed drive. The folder holds `drive.json` metadata and is never
/// shown in listings or search (REQ-DR-7).
public enum PondManagedDrive {
    public static let folderName = ".my-data-pond"
    public static let metadataFileName = "drive.json"

    /// Case-insensitive: FAT/exFAT volumes do not preserve case reliably.
    public static func isManagedFolderName(_ name: String) -> Bool {
        name.caseInsensitiveCompare(folderName) == .orderedSame
    }

    /// REQ-DR-6: stable per-drive key for remembering the ask-once
    /// answer. Volume UUID when iOS provides one, else name + capacity.
    public static func identityKey(volumeUUID: String?, name: String, totalCapacity: Int64) -> String {
        if let volumeUUID, !volumeUUID.isEmpty {
            return "uuid:\(volumeUUID.lowercased())"
        }
        return "name:\(name.lowercased())|\(totalCapacity)"
    }

    /// REQ-DR-1: a connectable drive root is any folder NOT on
    /// this device's internal storage — external USB volumes and
    /// cloud folders are both acceptable; a folder on the iPhone
    /// itself (volumeIsInternal) is rejected, since copying
    /// "to the drive" would just copy within the phone.
    /// Unknown (nil) is accepted: some providers omit the flag.
    public static func isAcceptableDriveVolume(isInternal: Bool?) -> Bool {
        isInternal != true
    }

    /// Detached-drive probe verdict. `fileExists` alone is not
    /// enough: iOS can keep reporting the mount point after the
    /// drive is unplugged, while listing it fails and its volume
    /// capacity reads 0. Reachable requires the root to exist,
    /// list successfully, and not report a zero-capacity volume
    /// (nil capacity is accepted: some providers omit it).
    public static func isDriveReachable(
        rootExists: Bool,
        listingSucceeded: Bool,
        totalCapacity: Int64?
    ) -> Bool {
        rootExists && listingSucceeded && totalCapacity != 0
    }

    /// Contents of `.my-data-pond/drive.json`.
    public struct Metadata: Codable, Equatable {
        public var driveID: String
        public var displayName: String
        /// ISO 8601 timestamp of when the drive became managed.
        public var managedAt: String

        public init(driveID: String, displayName: String, managedAt: String) {
            self.driveID = driveID
            self.displayName = displayName
            self.managedAt = managedAt
        }

        public static func new(displayName: String, now: Date = Date()) -> Metadata {
            Metadata(
                driveID: UUID().uuidString,
                displayName: displayName,
                managedAt: ISO8601DateFormatter().string(from: now)
            )
        }
    }
}
