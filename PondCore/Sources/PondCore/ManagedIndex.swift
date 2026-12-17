import Foundation

/// REQ-MI-1...REQ-MI-11: the managed-files index.
///
/// One logical file has at most two copies: one local (iPhone) and one
/// remote (managed USB drive). Existing files are indexed in place; a
/// new copy is only ever created in the other side's managed folder
/// (`MyDataPond/`) when the user copies/moves it to the drive or
/// brings it back. This file is the pure
/// model + merge/filter/sort/paging logic; the app owns scanning,
/// hashing, copying, and persistence. Foundation-only (Linux-safe).


/// Dated subfolders inside each side's `MyDataPond/` managed
/// folder: new copies land in `MyDataPond/YYYY-MM-DD/` by the
/// date of the Archive/Migrate/Retrieve, and loose files are
/// migrated into the folder for their modified date, so no
/// single folder grows without bound. Both sides use the
/// same layout.
public enum PondDateFolder {
    /// "2026-12-17" for a date, in the given time zone
    /// (the device's by default).
    public static func name(
        for date: Date, timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    /// Index relative path of a file inside its date folder,
    /// e.g. "2026-12-17/song.mp3".
    public static func relativePath(
        fileName: String, date: Date,
        timeZone: TimeZone = .current
    ) -> String {
        name(for: date, timeZone: timeZone) + "/" + fileName
    }

    /// True for a "YYYY-MM-DD" folder name.
    public static func isDateFolderName(_ name: String) -> Bool {
        name.range(
            of: "^\\d{4}-\\d{2}-\\d{2}$",
            options: .regularExpression) != nil
    }
}

/// Path normalization. iOS enumerators return `/private/var/...`
/// while sandbox roots are `/var/...` (same folder via symlink);
/// a naive prefix strip then stores the absolute path as the
/// "relative" path and preview builds a nonexistent URL.
public enum PondPath {
    private static func variants(_ path: String) -> [String] {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if p.hasPrefix("/private/") {
            return [p, String(p.dropFirst("/private".count))]
        }
        if p.hasPrefix("/") {
            return [p, "/private" + p]
        }
        return [p]
    }

    /// True relative path of `path` inside `root`, tolerant of
    /// the /private symlink prefix. Nil when outside.
    public static func relative(path: String, inside root: String) -> String? {
        for p in variants(path) {
            for r in variants(root) {
                if p == r { return "" }
                if p.hasPrefix(r + "/") {
                    return String(p.dropFirst(r.count + 1))
                }
            }
        }
        return nil
    }

    public static func isInside(path: String, root: String) -> Bool {
        relative(path: path, inside: root) != nil
    }

    /// Repair a stored relativePath that is actually absolute:
    /// keep the part after the last `/<rootName>/`, else the
    /// file name. Already-relative paths pass through.
    public static func sanitizedRelative(
        _ relativePath: String, rootName: String
    ) -> String {
        guard relativePath.hasPrefix("/") else { return relativePath }
        let marker = "/" + rootName + "/"
        if let range = relativePath.range(
            of: marker, options: .backwards) {
            return String(relativePath[range.upperBound...])
        }
        return (relativePath as NSString).lastPathComponent
    }

    /// Absolute path for a stored relativePath under `root`.
    /// Absolute stored paths inside root are rebased onto root;
    /// other absolute paths are used as-is (they may exist).
    public static func resolved(root: String, relativePath: String) -> String {
        let root = variants(root)[0]
        if relativePath.hasPrefix("/") {
            if let rel = relative(path: relativePath, inside: root) {
                return rel.isEmpty ? root : root + "/" + rel
            }
            return relativePath
        }
        return relativePath.isEmpty ? root : root + "/" + relativePath
    }
}

public enum PondManagedSide: String, Codable, Equatable, Sendable {
    case local
    case remote
}

/// Where one copy of a file lives. `relativePath` is interpreted by
/// `kind`:
/// - managedFolder: path inside that side's `MyDataPond/` folder.
/// - pickedFolder: path inside the user-picked folder `sourceID`
///   (local picks are bookmarks; remote picks are relative to the
///   drive root, and `relativePath` is then drive-root-relative).
/// - pickedFile: the user-picked file itself; `relativePath` is its
///   name (local) or drive-root-relative path (remote).
/// - photos: a Photos library asset (local only, REQ-MI-10);
///   `sourceID` is the asset's local identifier and `relativePath`
///   its original filename. Additive in index version 1: older
///   indexes without it decode unchanged.
public struct PondManagedLocation: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case managedFolder
        case pickedFolder
        case pickedFile
        case photos
    }

    public var kind: Kind
    /// Identifies the picked source; nil for the built-in managed folder.
    public var sourceID: String?
    /// Display name of the root this path hangs from, e.g. "MyDataPond"
    /// or the picked folder's name.
    public var rootName: String
    public var relativePath: String
    /// False when the last scan of that side did not find the file.
    /// The entry is kept (status Missing / one-sided), never dropped
    /// silently (REQ-MI-6).
    public var present: Bool

    public init(
        kind: Kind,
        sourceID: String? = nil,
        rootName: String,
        relativePath: String,
        present: Bool = true
    ) {
        self.kind = kind
        self.sourceID = sourceID
        self.rootName = rootName
        self.relativePath = relativePath
        self.present = present
    }

    /// Human-readable location, e.g. "MyDataPond/Photos/cat.jpg".
    public var displayPath: String {
        let rel = PondPath.sanitizedRelative(
            relativePath, rootName: rootName)
        return rel.isEmpty ? rootName : "\(rootName)/\(rel)"
    }

    /// Identity of the slot this location occupies, for matching a
    /// scanned file back to its index entry.
    public var slotKey: String {
        "\(kind.rawValue)|\(sourceID ?? "")|\(PondPath.sanitizedRelative(relativePath, rootName: rootName).lowercased())"
    }
}

/// REQ-MI-3: sync status shown in the main view. A file present on
/// both sides is "Synced" (never "Both").
public enum PondManagedStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case local
    case remote
    case synced
    case missing
    /// Local copy whose original must download from iCloud
    /// (filter/count pseudo-status; entry.status stays local).
    case iCloud
    case syncedICloud

    public var label: String {
        switch self {
        case .local: return "Local Offline"
        case .remote: return "Drive"
        case .synced: return "Archived Offline"
        case .missing: return "Missing"
        case .iCloud: return "Local iCloud"
        case .syncedICloud: return "Archived iCloud"
        }
    }

    /// Sort rank for the Status sort key.
    public var rank: Int {
        switch self {
        case .synced: return 0
        case .local: return 1
        case .remote: return 2
        case .iCloud: return 3
        case .syncedICloud: return 1
        case .missing: return 4
        }
    }
}

/// One managed file: identity plus all metadata we can gather
/// (REQ-MI-1/REQ-MI-2). `sha256` is filled in lazily — only when a
/// Move verifies its drive copy before deleting the iPhone copy
/// (REQ-MI-13) — because hashing every file on scan would be
/// slow on a large drive.
public struct PondManagedEntry: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var size: Int64
    public var created: Date?
    public var modified: Date
    /// Last accessed, when the filesystem reports it
    /// (Photos has no access date).
    public var accessed: Date?
    /// Lowercased file extension, or a UTI string when the app knows
    /// one. Empty when the file has no extension.
    public var type: String
    public var sha256: String?
    public var local: PondManagedLocation?
    public var remote: PondManagedLocation?
    /// Live Photo paired video on the drive, grouped into
    /// this entry instead of its own Remote entry.
    public var pairedRemote: PondManagedLocation?
    public var pairedSize: Int64?
    /// Original not on device; copying downloads from iCloud.
    public var needsDownload: Bool?
    public var indexedAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        size: Int64,
        created: Date? = nil,
        modified: Date,
        accessed: Date? = nil,
        type: String,
        sha256: String? = nil,
        local: PondManagedLocation? = nil,
        remote: PondManagedLocation? = nil,
        pairedRemote: PondManagedLocation? = nil,
        pairedSize: Int64? = nil,
        needsDownload: Bool? = nil,
        indexedAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.size = size
        self.created = created
        self.modified = modified
        self.accessed = accessed
        self.type = type
        self.sha256 = sha256
        self.local = local
        self.remote = remote
        self.pairedRemote = pairedRemote
        self.pairedSize = pairedSize
        self.needsDownload = needsDownload
        self.indexedAt = indexedAt
        self.updatedAt = updatedAt
    }

    public var localPresent: Bool { local?.present ?? false }
    public var remotePresent: Bool { remote?.present ?? false }

    /// REQ-MI-3: derived from which copies the last scan found.
    public var status: PondManagedStatus {
        switch (localPresent, remotePresent) {
        case (true, true):
            return needsDownload == true ? .syncedICloud : .synced
        case (true, false):
            return needsDownload == true ? .iCloud : .local
        case (false, true): return .remote
        case (false, false): return .missing
        }
    }

    /// REQ-MI-4: two-copy rule and the three actions.
    /// - Copy to Drive: Local only (local stays, becomes Synced).
    /// - Move to Drive: any file with a present local copy — Local
    ///   (copy to drive, then delete local) or Synced (delete local
    ///   only) — ending Remote. Remote/Missing cannot move.
    /// - Bring Back from Drive: Remote only (drive copy stays,
    ///   becomes Synced).
    /// Status for the counts row. With no drive connected the
    /// archived copy is unreachable, so Archived counts as the
    /// phone copy alone (Offline / iCloud) and Archived goes
    /// to zero until the drive returns.
    public func effectiveStatus(driveConnected: Bool) -> PondManagedStatus {
        guard !driveConnected else { return status }
        switch status {
        case .synced: return .local
        case .syncedICloud: return .iCloud
        default: return status
        }
    }

    public var canCopyToDrive: Bool { status == .local || status == .iCloud }
    public var canMoveToDrive: Bool { localPresent }
    public var canBringBack: Bool { status == .remote }

    /// Display type, e.g. "JPG"; "File" when there is no extension.
    /// Size including grouped paired video (capacity only;
    /// rows show the two sizes separately).
    public var displaySize: Int64 {
        size + max(pairedSize ?? 0, 0)
    }

    public var typeLabel: String {
        if type.isEmpty { return "File" }
        if type.contains(".") { return type } // UTI string
        return type.uppercased()
    }

    /// Location text for the row / Location sort: local first, then
    /// remote, joined when both exist.
    public var locationText: String {
        var parts: [String] = []
        if let local { parts.append("iPhone \(local.displayPath)") }
        if let remote { parts.append("Drive \(remote.displayPath)") }
        return parts.joined(separator: " · ")
    }

    /// REQ-MI-9: filterable location labels, one per copy, e.g.
    /// "iPhone MyDataPond" / "Drive Photos" (side + root name, not
    /// the full path, so the checklist stays short).
    public var locationLabels: [String] {
        var labels: [String] = []
        if let local { labels.append("iPhone \(local.rootName)") }
        if let remote { labels.append("Drive \(remote.rootName)") }
        return labels
    }

    /// Full copy paths for the hierarchical Location filter,
    /// one per copy, e.g. "Drive kingston/old-backups/106APPLE/IMG.jpg"
    /// / "iPhone Photos/IMG.jpg". Selecting a tree node (a path
    /// prefix) matches every copy under it.
    public var locationPaths: [String] {
        var paths: [String] = []
        if let local { paths.append("iPhone \(local.displayPath)") }
        if let remote { paths.append("Drive \(remote.displayPath)") }
        return paths
    }

    /// Folder prefixes of `locationPaths` (filename dropped),
    /// root first, e.g. ["Drive kingston",
    /// "Drive kingston/old-backups",
    /// "Drive kingston/old-backups/106APPLE"]. A copy directly
    /// in its root yields just the root prefix.
    public var locationPrefixes: [String] {
        var prefixes: [String] = []
        for path in locationPaths {
            let components = path.split(
                separator: "/", omittingEmptySubsequences: true)
            // Drop the filename; keep at least the root.
            let folders = components.count > 1
                ? Array(components.dropLast()) : components
            var prefix = ""
            for component in folders {
                prefix = prefix.isEmpty
                    ? String(component) : "\(prefix)/\(component)"
                prefixes.append(prefix)
            }
        }
        return prefixes
    }

    public func location(on side: PondManagedSide) -> PondManagedLocation? {
        side == .local ? local : remote
    }

    public mutating func setLocation(_ location: PondManagedLocation?, on side: PondManagedSide) {
        if side == .local { local = location } else { remote = location }
    }
}

/// The versioned index file (REQ-MI-1). The same shape is stored in
/// Application Support on the iPhone and at
/// `.my-data-pond/index.json` on a managed drive.
public struct PondManagedIndexFile: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let fileName = "index.json"

    public var version: Int
    public var updatedAt: Date
    public var entries: [PondManagedEntry]

    public init(version: Int = PondManagedIndexFile.currentVersion, updatedAt: Date, entries: [PondManagedEntry]) {
        self.version = version
        self.updatedAt = updatedAt
        self.entries = entries
    }
}

/// One file found by scanning a managed location. The app builds
/// these; PondCore reconciles them against the index.
public struct PondScannedFile: Equatable, Sendable {
    public var side: PondManagedSide
    public var location: PondManagedLocation
    public var name: String
    public var size: Int64
    public var created: Date?
    public var modified: Date
    public var accessed: Date?
    public var type: String
    public var sha256: String?
    public var needsDownload: Bool?

    public init(
        side: PondManagedSide,
        location: PondManagedLocation,
        name: String,
        size: Int64,
        created: Date? = nil,
        modified: Date,
        accessed: Date? = nil,
        type: String,
        sha256: String? = nil,
        needsDownload: Bool? = nil
    ) {
        self.side = side
        self.location = location
        self.name = name
        self.size = size
        self.created = created
        self.modified = modified
        self.accessed = accessed
        self.type = type
        self.sha256 = sha256
        self.needsDownload = needsDownload
    }
}

public enum PondManagedSortField: String, CaseIterable, Codable, Sendable {
    case name
    case time
    case type
    case size
    case status
    case location

    public var label: String {
        switch self {
        case .name: return "Name"
        case .time: return "Time"
        case .type: return "Type"
        case .size: return "Size"
        case .status: return "Status"
        case .location: return "Location"
        }
    }
}


/// One node of the hierarchical Location filter tree: a folder
/// prefix (e.g. "Drive kingston/old-backups"), how many entries
/// have a copy at or under it, and its child folders.
public struct PondLocationNode: Equatable, Sendable, Identifiable {
    /// Full path prefix; also the filter value when selected.
    public var path: String
    /// Last path component, shown in the tree row.
    public var name: String
    public var count: Int
    public var children: [PondLocationNode]

    public var id: String { path }

    public init(
        path: String, name: String, count: Int,
        children: [PondLocationNode] = []
    ) {
        self.path = path
        self.name = name
        self.count = count
        self.children = children
    }
}

/// REQ-MI-9: long-press column filters on the sort bar. Every set
/// field must match (AND), on top of the keyword search. An empty
/// filter matches everything.
public struct PondManagedFilter: Equatable, Sendable {
    /// Case/diacritic-insensitive substring of the name.
    public var nameSubstring: String = ""
    /// Selected `typeLabel` values (e.g. "JPG", "PDF").
    public var types: Set<String> = []
    /// Inclusive created-date bounds. A single day is
    /// start-of-day...end-of-day; either bound may be open.
    /// Entries with no created date never match an active bound.
    public var createdFrom: Date?
    public var createdTo: Date?
    public var statuses: Set<PondManagedStatus> = []
    /// Selected location path prefixes (tree nodes); an entry
    /// matches when either copy's full path is at or under a
    /// selected prefix.
    public var locations: Set<String> = []
    /// Inclusive size bounds in bytes; nil is unbounded.
    public var minSize: Int64?
    public var maxSize: Int64?

    public init() {}

    public var isEmpty: Bool {
        nameSubstring.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && types.isEmpty
            && createdFrom == nil && createdTo == nil
            && statuses.isEmpty
            && locations.isEmpty
            && minSize == nil && maxSize == nil
    }

    /// Number of selected values for one sort-bar column (0 = the
    /// column has no active filter); drives the button indicator.
    public func activeCount(for field: PondManagedSortField) -> Int {
        switch field {
        case .name:
            return nameSubstring.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ? 0 : 1
        case .time:
            return (createdFrom == nil && createdTo == nil) ? 0 : 1
        case .type:
            return types.count
        case .size:
            return (minSize == nil && maxSize == nil) ? 0 : 1
        case .status:
            return statuses.count
        case .location:
            return locations.count
        }
    }

    public func matches(_ entry: PondManagedEntry) -> Bool {
        if !PondSearch.matches(name: entry.name, query: nameSubstring) {
            return false
        }
        if !types.isEmpty && !types.contains(entry.typeLabel) {
            return false
        }
        if createdFrom != nil || createdTo != nil {
            guard let created = entry.created else { return false }
            // Normalize a reversed range instead of matching nothing.
            let lower = min(createdFrom ?? createdTo!, createdTo ?? createdFrom!)
            let upper = max(createdFrom ?? createdTo!, createdTo ?? createdFrom!)
            if createdFrom != nil && created < lower { return false }
            if createdTo != nil && created > upper { return false }
        }
        if !statuses.isEmpty && !statuses.contains(entry.status) {
            return false
        }
        if !locations.isEmpty
            && !entry.locationPaths.contains(where: { path in
                locations.contains {
                    path == $0 || path.hasPrefix("\($0)/")
                }
            }) {
            return false
        }
        if let minSize, entry.size < minSize { return false }
        if let maxSize, entry.size > maxSize { return false }
        return true
    }
}

public enum PondManagedIndex {
    /// REQ-MI-3: the main view shows this many filtered files by
    /// default; Load More adds another page each tap.
    public static let pageSize = 100

    // MARK: - Encoding (REQ-MI-1)

    public static func encode(_ file: PondManagedIndexFile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(file)
    }

    /// Returns nil for unreadable data or an index version this build
    /// does not understand; callers then rebuild from a scan.
    public static func decode(_ data: Data) -> PondManagedIndexFile? {
        let decoder = JSONDecoder()
        // Accept ISO-8601 with or without fractional seconds:
        // encoders differ across platforms/Foundation versions, and
        // the plain .iso8601 strategy rejects fractional seconds.
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let plain = ISO8601DateFormatter()
            if let date = plain.date(from: text) { return date }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return date }
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Not an ISO-8601 date: \(text)"))
        }
        guard let file = try? decoder.decode(PondManagedIndexFile.self, from: data),
              file.version == PondManagedIndexFile.currentVersion
        else { return nil }
        return file
    }

    // MARK: - Matching

    /// Same logical file? Identity first, then content hash, then
    /// name + size + modified time. FAT/exFAT timestamps have
    /// 2-second granularity and JSON dates are second-precision, so
    /// modified times match within 2 seconds.
    public static func isSameFile(
        id aID: String, name aName: String, size aSize: Int64,
        modified aModified: Date, sha256 aHash: String?,
        otherID bID: String?, name bName: String, size bSize: Int64,
        modified bModified: Date, sha256 bHash: String?
    ) -> Bool {
        if let bID, aID == bID { return true }
        if let aHash, let bHash, !aHash.isEmpty, aHash == bHash, aSize == bSize {
            return true
        }
        return aName.lowercased() == bName.lowercased()
            && aSize == bSize
            && abs(aModified.timeIntervalSince(bModified)) <= 2
    }

    private static func isSameFile(_ a: PondManagedEntry, _ b: PondManagedEntry) -> Bool {
        isSameFile(
            id: a.id, name: a.name, size: a.size, modified: a.modified, sha256: a.sha256,
            otherID: b.id, name: b.name, size: b.size, modified: b.modified, sha256: b.sha256)
    }

    /// REQ-MI-6 invariant: one entry per slot. Two entries
    /// sharing the same local slot or the same remote slot are
    /// the same physical copy recorded twice (e.g. a Photos
    /// entry whose drive copy was merged back from the drive
    /// index under a different modified time, creating a
    /// Remote-only duplicate of a Synced file). Collapse them,
    /// keeping both sides' locations. Applied in merge and
    /// reconcile so duplicates can never accumulate — the
    /// guarantee against orphan duplicate entries.
    public static func dedupeSameSlot(
        _ entries: [PondManagedEntry]
    ) -> [PondManagedEntry] {
        // Dictionary by slot key: O(n) instead of O(n^2),
        // which matters at 10k+ entries.
        var result: [PondManagedEntry] = []
        var indexBySlot: [String: Int] = [:]
        for candidate in entries {
            let keys = [
                candidate.local.map { "local|\($0.slotKey)" },
                candidate.remote.map { "remote|\($0.slotKey)" },
            ].compactMap { $0 }
            if let index = keys.compactMap({ indexBySlot[$0] }).first {
                result[index] = combined(result[index], candidate)
                for key in [
                    result[index].local.map { "local|\($0.slotKey)" },
                    result[index].remote.map { "remote|\($0.slotKey)" },
                ].compactMap({ $0 }) {
                    indexBySlot[key] = index
                }
            } else {
                let index = result.count
                result.append(candidate)
                for key in keys { indexBySlot[key] = index }
            }
        }
        return result
    }

    private static func sharesSlot(
        _ a: PondManagedEntry, _ b: PondManagedEntry
    ) -> Bool {
        if let x = a.local, let y = b.local, x.slotKey == y.slotKey {
            return true
        }
        if let x = a.remote, let y = b.remote, x.slotKey == y.slotKey {
            return true
        }
        return false
    }

    // MARK: - Split indexes (REQ-MI-1)

    /// Local index projection: only entries with a local copy,
    /// carrying only the local location. The iPhone index
    /// stores no drive information.
    public static func localOnly(
        _ entries: [PondManagedEntry]
    ) -> [PondManagedEntry] {
        entries.compactMap { entry in
            guard entry.local != nil else { return nil }
            var copy = entry
            copy.remote = nil
            copy.pairedRemote = nil
            copy.pairedSize = nil
            return copy
        }
    }

    /// Drive index projection: only entries with a copy on
    /// that drive, carrying only the remote location. The
    /// drive index stores no iPhone information. "Synced" is
    /// derived at runtime by merging the two indexes — the
    /// same entry identity present in both.
    public static func remoteOnly(
        _ entries: [PondManagedEntry]
    ) -> [PondManagedEntry] {
        entries.compactMap { entry in
            guard entry.remote != nil else { return nil }
            var copy = entry
            copy.local = nil
            copy.needsDownload = nil
            return copy
        }
    }

    // MARK: - Merge (REQ-MI-6)

    /// Merge the local and remote index entry lists into one set.
    /// Matching entries combine their locations (a present copy beats
    /// a missing one) and metadata (newer `updatedAt` wins, hash is
    /// filled from either side).
    public static func merge(
        local: [PondManagedEntry],
        remote: [PondManagedEntry]
    ) -> [PondManagedEntry] {
        var result = dedupeSameSlot(local)
        var indexBySlot: [String: Int] = [:]
        var indexByNameSize: [String: Int] = [:]
        var indexByID: [String: Int] = [:]
        var indexByHash: [String: Int] = [:]
        for (index, entry) in result.enumerated() {
            if let local = entry.local {
                indexBySlot["local|\(local.slotKey)"] = index
            }
            if let remote = entry.remote {
                indexBySlot["remote|\(remote.slotKey)"] = index
            }
            indexByNameSize[
                "\(entry.name.lowercased())|\(entry.size)"] = index
            indexByID[entry.id] = index
            if let hash = entry.sha256 {
                indexByHash[hash] = index
            }
        }
        for candidate in dedupeSameSlot(remote) {
            let slotKeys = [
                candidate.local.map { "local|\($0.slotKey)" },
                candidate.remote.map { "remote|\($0.slotKey)" },
            ].compactMap { $0 }
            let slotIndex = slotKeys
                .compactMap { indexBySlot[$0] }.first
            let nameIndex = indexByNameSize[
                "\(candidate.name.lowercased())|\(candidate.size)"]
            let index = indexByID[candidate.id]
                ?? candidate.sha256.flatMap { indexByHash[$0] }
                ?? slotIndex
                ?? nameIndex.flatMap {
                    isSameFile(result[$0], candidate) ? $0 : nil
                }
            if let index {
                result[index] = combined(result[index], candidate)
            } else {
                result.append(candidate)
            }
        }
        return dedupeSameSlot(result)
    }

    private static func combined(_ a: PondManagedEntry, _ b: PondManagedEntry) -> PondManagedEntry {
        var winner = a.updatedAt >= b.updatedAt ? a : b
        let loser = a.updatedAt >= b.updatedAt ? b : a
        winner.local = preferredLocation(a.local, b.local)
        winner.remote = preferredLocation(a.remote, b.remote)
        if winner.sha256 == nil { winner.sha256 = loser.sha256 }
        if winner.created == nil { winner.created = loser.created }
        winner.indexedAt = min(a.indexedAt, b.indexedAt)
        winner.updatedAt = max(a.updatedAt, b.updatedAt)
        return winner
    }

    private static func preferredLocation(
        _ a: PondManagedLocation?,
        _ b: PondManagedLocation?
    ) -> PondManagedLocation? {
        switch (a, b) {
        case (nil, let other), (let other, nil):
            return other
        case (let x?, let y?):
            if x.present != y.present { return x.present ? x : y }
            if x.kind == .photos { return x }
            if y.kind == .photos { return y }
            return x
        }
    }

    // MARK: - Reconcile with a scan (REQ-MI-6)

    /// Fold a fresh scan into the index.
    ///
    /// - `scannedLocal` / `scannedRemote`: files found on each side.
    ///   Pass `remoteScanned: false` when no managed drive is
    ///   connected, so remote copies keep their last known state
    ///   instead of being marked Missing.
    /// - `activeSourceIDs`: picked sources still configured. Locations
    ///   belonging to a removed source are dropped (stop managing);
    ///   entries left with no location at all are dropped. Managed
    ///   folder locations are always active.
    /// - `disabledSourceIDs`: picked sources whose Settings toggle
    ///   is off (REQ-MI-11). Their locations are dropped exactly
    ///   like a removed source's — only-that-side entries disappear,
    ///   Synced entries become one-sided, nothing is marked Missing
    ///   and no file is deleted — but the source itself stays
    ///   configured, so turning it back on rescans and re-attaches.
    /// - `photosManaged`: the Settings "Manage Photos" toggle
    ///   (REQ-MI-10). False drops every Photos location (Photos-only
    ///   entries disappear, Synced entries become Remote; no photo
    ///   is deleted). `photosScanned` is false when the toggle is
    ///   on but Photos access is not granted, so last known Photos
    ///   state is kept instead of being marked Missing.
    ///
    /// A scanned file first matches the entry occupying its exact
    /// slot, then an entry with no copy on that side that is the same
    /// file (identity/hash/name+size+time) — that is how a copy made
    /// outside the app becomes Synced — otherwise it is a new entry.
    /// Indexed copies on a scanned side that were not found are
    /// marked not present, never silently dropped.
    public static func reconcile(
        entries: [PondManagedEntry],
        scannedLocal: [PondScannedFile],
        scannedRemote: [PondScannedFile],
        remoteScanned: Bool,
        activeSourceIDs: Set<String>,
        disabledSourceIDs: Set<String> = [],
        photosManaged: Bool = true,
        photosScanned: Bool = true,
        now: Date,
        onProgress: ((Int, Int) -> Void)? = nil
    ) -> [PondManagedEntry] {
        var result = entries.compactMap { entry -> PondManagedEntry? in
            var entry = entry
            if let local = entry.local,
               !isActive(local, activeSourceIDs: activeSourceIDs,
                         disabledSourceIDs: disabledSourceIDs,
                         photosManaged: photosManaged) {
                entry.local = nil
            }
            if let remote = entry.remote,
               !isActive(remote, activeSourceIDs: activeSourceIDs,
                         disabledSourceIDs: disabledSourceIDs,
                         photosManaged: photosManaged) {
                entry.remote = nil
            }
            return (entry.local == nil && entry.remote == nil) ? nil : entry
        }

        result = dedupeSameSlot(result)
        var foundSlots: [PondManagedSide: Set<String>] = [.local: [], .remote: []]
        // Slot and name+size dictionaries keep matching O(n)
        // at 10k+ entries instead of scanning the list per file.
        var indexBySlot: [String: Int] = [:]
        var indexByNameSize: [String: [Int]] = [:]
        for (index, entry) in result.enumerated() {
            if let local = entry.local {
                indexBySlot["local|\(local.slotKey)"] = index
            }
            if let remote = entry.remote {
                indexBySlot["remote|\(remote.slotKey)"] = index
            }
            indexByNameSize[
                "\(entry.name.lowercased())|\(entry.size)",
                default: []].append(index)
        }
        let allScanned = scannedLocal + scannedRemote
        for (offset, scanned) in allScanned.enumerated() {
            if offset % 500 == 0 {
                onProgress?(offset, allScanned.count)
            }
            foundSlots[scanned.side, default: []].insert(scanned.location.slotKey)
            apply(
                scanned, to: &result, now: now,
                indexBySlot: &indexBySlot,
                indexByNameSize: &indexByNameSize)
        }
        onProgress?(allScanned.count, allScanned.count)

        // Mark indexed copies that the scan did not find.
        for index in result.indices {
            for side in [PondManagedSide.local, .remote] {
                if side == .remote && !remoteScanned { continue }
                // Photos not scanned (access not granted): keep
                // last known state, do not mark Missing.
                if !photosScanned,
                   result[index].location(on: side)?.kind == .photos { continue }
                guard var location = result[index].location(on: side),
                      location.present,
                      !(foundSlots[side]?.contains(location.slotKey) ?? false)
                else { continue }
                location.present = false
                result[index].setLocation(location, on: side)
                result[index].updatedAt = now
            }
        }
        let deduped = dedupeSameSlot(result)
        // Orphan cleanup: with both sides scanned (drive
        // connected), an entry found on neither side is
        // removed from the indexes instead of shown as
        // Missing. Without a drive scan nothing is cleaned —
        // the copy may still be on the drive. Photos entries
        // are kept while Photos was not scanned.
        guard remoteScanned else { return deduped }
        return deduped.filter { entry in
            if entry.status != .missing { return true }
            if !photosScanned, entry.local?.kind == .photos {
                return true
            }
            return false
        }
    }

    private static func isActive(
        _ location: PondManagedLocation,
        activeSourceIDs: Set<String>,
        disabledSourceIDs: Set<String>,
        photosManaged: Bool
    ) -> Bool {
        // REQ-MI-10: a Photos location's sourceID is the asset's
        // local identifier, not a picked source; the toggle alone
        // decides whether it stays managed.
        if location.kind == .photos { return photosManaged }
        guard let sourceID = location.sourceID else { return true }
        // REQ-MI-11: a toggled-off source drops its locations even
        // though it is still configured (still in activeSourceIDs).
        if disabledSourceIDs.contains(sourceID) { return false }
        return activeSourceIDs.contains(sourceID)
    }

    /// REQ-MI-11: how many index entries a picked source accounts
    /// for (either copy's `sourceID` matches), for the Settings
    /// row. A disabled source's locations are dropped on refresh,
    /// so its count reads 0 while off.
    public static func sourceFileCount(
        _ entries: [PondManagedEntry],
        sourceID: String
    ) -> Int {
        entries.filter {
            $0.local?.sourceID == sourceID || $0.remote?.sourceID == sourceID
        }.count
    }

    /// REQ-DR-8: bytes the index accounts for on the connected
    /// drive — each entry with a present remote copy counted
    /// once at its recorded size (a Synced entry's local copy
    /// adds nothing; a Missing remote copy is not on the drive).
    /// Callers pass 0 managed for an unmanaged drive, whose
    /// remote entries may belong to a previously connected one.
    /// Bytes of managed files present on this iPhone.
    public static func managedLocalBytes(
        _ entries: [PondManagedEntry]
    ) -> Int64 {
        entries.reduce(0) { sum, entry in
            entry.localPresent ? sum + max(entry.size, 0) : sum
        }
    }

    public static func managedRemoteBytes(
        _ entries: [PondManagedEntry]
    ) -> Int64 {
        entries.reduce(0) { sum, entry in
            entry.remotePresent ? sum + max(entry.size, 0) + max(entry.pairedSize ?? 0, 0) : sum
        }
    }

    private static func apply(
        _ scanned: PondScannedFile,
        to result: inout [PondManagedEntry],
        now: Date,
        indexBySlot: inout [String: Int],
        indexByNameSize: inout [String: [Int]]
    ) {
        // 1. Exact slot match: same side, same location.
        var matchIndex = indexBySlot[
            "\(scanned.side)|\(scanned.location.slotKey)"]
        // 2. Same file with no copy on this side yet.
        if matchIndex == nil {
            let candidates = indexByNameSize[
                "\(scanned.name.lowercased())|\(scanned.size)"] ?? []
            matchIndex = candidates.first { index in
                let entry = result[index]
                guard entry.location(on: scanned.side) == nil
                else { return false }
                return isSameFile(
                    id: entry.id, name: entry.name, size: entry.size,
                    modified: entry.modified, sha256: entry.sha256,
                    otherID: nil, name: scanned.name, size: scanned.size,
                    modified: scanned.modified, sha256: scanned.sha256)
            }
        }
        if let matchIndex {
            var entry = result[matchIndex]
            var location = scanned.location
            location.present = true
            entry.setLocation(location, on: scanned.side)
            entry.size = scanned.size
            entry.modified = scanned.modified
            if let accessed = scanned.accessed {
                entry.accessed = accessed
            }
            entry.type = scanned.type
            if let needs = scanned.needsDownload {
                entry.needsDownload = needs
            }
            if entry.created == nil { entry.created = scanned.created }
            if let hash = scanned.sha256 { entry.sha256 = hash }
            entry.updatedAt = now
            result[matchIndex] = entry
            indexBySlot[
                "\(scanned.side)|\(scanned.location.slotKey)"]
                = matchIndex
        } else {
            var entry = PondManagedEntry(
                name: scanned.name,
                size: scanned.size,
                created: scanned.created,
                modified: scanned.modified,
                accessed: scanned.accessed,
                type: scanned.type,
                sha256: scanned.sha256,
                needsDownload: scanned.needsDownload,
                indexedAt: now,
                updatedAt: now)
            var location = scanned.location
            location.present = true
            entry.setLocation(location, on: scanned.side)
            indexBySlot[
                "\(scanned.side)|\(scanned.location.slotKey)"]
                = result.count
            indexByNameSize[
                "\(entry.name.lowercased())|\(entry.size)",
                default: []].append(result.count)
            result.append(entry)
        }
    }

    /// Merge duplicate drive copies: entries with the same
    /// name+size where one has the iPhone copy and another is
    /// Remote-only are the same file copied twice (the second
    /// copy unique-named "name 2.ext"). The keeper adopts the
    /// original-name drive location; extra drive files are
    /// returned as orphan paths for the caller to delete.
    public static func mergeDuplicateRemoteCopies(
        _ entries: [PondManagedEntry]
    ) -> (entries: [PondManagedEntry], orphanRemotePaths: [String]) {
        var result = entries
        var orphans: [String] = []
        var removedIDs: Set<String> = []
        let groups = Dictionary(grouping: entries) {
            "\($0.name.lowercased())|\($0.size)"
        }
        for (_, group) in groups where group.count > 1 {
            guard let keeper = group.first(where: { $0.localPresent })
            else { continue }
            let remotes = group.filter {
                $0.id != keeper.id && $0.remotePresent
                    && !$0.localPresent
            }
            guard !remotes.isEmpty else { continue }
            guard let keeperIndex = result.firstIndex(
                where: { $0.id == keeper.id }) else { continue }
            // Prefer the original-name drive file.
            let original = remotes.first {
                $0.remote?.relativePath.lowercased()
                    == keeper.name.lowercased()
            }
            var adopted = result[keeperIndex].remote
            if let original {
                if let old = adopted,
                   old.relativePath.lowercased()
                       != original.remote!.relativePath.lowercased() {
                    orphans.append(old.relativePath)
                }
                adopted = original.remote
            } else if adopted == nil {
                adopted = remotes.first?.remote
            }
            result[keeperIndex].remote = adopted
            for remote in remotes {
                removedIDs.insert(remote.id)
                if let path = remote.remote?.relativePath,
                   path.lowercased()
                       != adopted?.relativePath.lowercased() {
                    orphans.append(path)
                }
            }
        }
        result.removeAll { removedIDs.contains($0.id) }
        // Group Live Photo paired videos: Remote .MOV whose
        // base name matches a Synced photo entry joins that
        // entry, so Remote only counts truly missing files.
        var pairedRemoved: Set<String> = []
        for video in result where video.status == .remote
            && video.name.lowercased().hasSuffix(".mov") {
            let base = (video.name as NSString)
                .deletingPathExtension.lowercased()
            guard let index = result.firstIndex(where: { entry in
                entry.id != video.id && entry.localPresent
                    && (entry.name as NSString)
                        .deletingPathExtension.lowercased() == base
                    && !entry.name.lowercased().hasSuffix(".mov")
            }) else { continue }
            result[index].pairedRemote = video.remote
            result[index].pairedSize = video.size
            pairedRemoved.insert(video.id)
        }
        result.removeAll { pairedRemoved.contains($0.id) }
        return (result, orphans)
    }

    /// Unique-named extra copies left on the drive by the
    /// date-folder migration collision ("IMG_4402 2.MOV" beside
    /// "IMG_4402.MOV", same size, same folder). Entry-level
    /// merging cannot see these: the name differs, and a paired
    /// Live Photo MOV is not its own entry. Returns the extra
    /// relative paths for the caller to delete. A "name N.ext"
    /// file with no same-size original beside it is kept.
    public static func uniqueNamedExtraPaths(
        files: [(path: String, size: Int64)]
    ) -> [String] {
        var byKey: [String: Int64] = [:]
        for file in files {
            byKey[file.path.lowercased()] = file.size
        }
        var extras: [String] = []
        for file in files where file.size > 0 {
            let dir = (file.path as NSString).deletingLastPathComponent
            let name = (file.path as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            guard let space = base.lastIndex(of: " ") else { continue }
            let suffix = base[base.index(after: space)...]
            guard let number = Int(suffix), number >= 2,
                  String(number) == suffix else { continue }
            let originalBase = String(base[..<space])
            let originalName = ext.isEmpty
                ? originalBase : "\(originalBase).\(ext)"
            let originalPath = dir.isEmpty
                ? originalName : "\(dir)/\(originalName)"
            if byKey[originalPath.lowercased()] == file.size {
                extras.append(file.path)
            }
        }
        return extras
    }

    // MARK: - Filter, sort, paging (REQ-MI-3)

    /// Keyword filter over name and location, case/diacritic
    /// insensitive. Empty query matches everything.
    public static func filter(_ entries: [PondManagedEntry], query: String) -> [PondManagedEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return entries }
        return entries.filter {
            PondSearch.matches(name: $0.name, query: trimmed)
                || PondSearch.matches(name: $0.locationText, query: trimmed)
        }
    }

    /// REQ-MI-9: apply the long-press column filters (AND).
    public static func apply(
        _ filter: PondManagedFilter,
        to entries: [PondManagedEntry]
    ) -> [PondManagedEntry] {
        if filter.isEmpty { return entries }
        return entries.filter { filter.matches($0) }
    }

    /// REQ-MI-9: distinct type labels present, with counts, for the
    /// Type filter checklist. Sorted by label.
    public static func distinctTypes(
        _ entries: [PondManagedEntry]
    ) -> [(label: String, count: Int)] {
        distinctCounts(entries.map(\.typeLabel))
    }

    /// REQ-MI-9: distinct location labels present, with counts (an
    /// entry with two copies counts once under each label), for the
    /// Location filter checklist. Sorted by label.
    public static func distinctLocations(
        _ entries: [PondManagedEntry]
    ) -> [(label: String, count: Int)] {
        distinctCounts(entries.flatMap(\.locationLabels))
    }

    /// REQ-MI-9: hierarchical Location filter tree built from
    /// full copy paths. Every folder prefix is a node; an entry
    /// counts once per node even if both copies sit under it.
    /// Roots and children sorted by name.
    public static func locationTree(
        _ entries: [PondManagedEntry]
    ) -> [PondLocationNode] {
        var counts: [String: Int] = [:]
        for entry in entries {
            for prefix in Set(entry.locationPrefixes) {
                counts[prefix, default: 0] += 1
            }
        }
        func node(_ path: String) -> PondLocationNode {
            let name = path.split(separator: "/").last
                .map(String.init) ?? path
            let children = counts.keys
                .filter {
                    $0.hasPrefix("\(path)/")
                        && !$0.dropFirst(path.count + 1)
                            .contains("/")
                }
                .sorted {
                    PondSort.compareNames($0, $1) == .orderedAscending
                }
                .map(node)
            return PondLocationNode(
                path: path, name: name,
                count: counts[path] ?? 0, children: children)
        }
        return counts.keys
            .filter { !$0.contains("/") }
            .sorted {
                PondSort.compareNames($0, $1) == .orderedAscending
            }
            .map(node)
    }

    private static func distinctCounts(
        _ labels: [String]
    ) -> [(label: String, count: Int)] {
        var counts: [String: Int] = [:]
        for label in labels { counts[label, default: 0] += 1 }
        return counts
            .map { (label: $0.key, count: $0.value) }
            .sorted {
                PondSort.compareNames($0.label, $1.label) == .orderedAscending
            }
    }

    public static func sorted(
        _ entries: [PondManagedEntry],
        by field: PondManagedSortField,
        ascending: Bool
    ) -> [PondManagedEntry] {
        entries.sorted { a, b in
            let primary: ComparisonResult
            switch field {
            case .name:
                primary = PondSort.compareNames(a.name, b.name)
            case .time:
                primary = PondSort.compare(a.created ?? a.modified, b.created ?? b.modified)
            case .type:
                primary = PondSort.compareNames(a.typeLabel, b.typeLabel)
            case .size:
                primary = PondSort.compare(a.size, b.size)
            case .status:
                primary = PondSort.compare(a.status.rank, b.status.rank)
            case .location:
                primary = PondSort.compareNames(a.locationText, b.locationText)
            }
            if primary != .orderedSame {
                return ascending ? primary == .orderedAscending : primary == .orderedDescending
            }
            return PondSort.compareNames(a.name, b.name) == .orderedAscending
        }
    }

    /// One page of the filtered+sorted list. `limit` starts at
    /// `pageSize` and grows by `pageSize` per Load More tap.
    public struct Page: Equatable {
        public var visible: [PondManagedEntry]
        public var total: Int
        public var hasMore: Bool { visible.count < total }
    }

    public static func page(_ entries: [PondManagedEntry], limit: Int) -> Page {
        Page(visible: Array(entries.prefix(max(0, limit))), total: entries.count)
    }

    public static func nextLimit(current: Int, total: Int) -> Int {
        min(current + pageSize, max(total, pageSize))
    }

    // MARK: - Multi-selection (REQ-MI-8)

    /// REQ-MI-13: reorder eligible entries to follow the Managed
    /// Files list order the user saw when starting the action
    /// (`orderedIDs` = the full filtered+sorted list, not just the
    /// visible page). Eligible entries missing from that sequence
    /// (selected, then filtered out by a search change) keep
    /// index order after the sequenced ones. Duplicate IDs in
    /// the sequence keep their first position.
    public static func inListOrder(
        _ eligible: [PondManagedEntry],
        orderedIDs: [String]
    ) -> [PondManagedEntry] {
        guard !orderedIDs.isEmpty else { return eligible }
        var rank: [String: Int] = [:]
        for (index, id) in orderedIDs.enumerated() where rank[id] == nil {
            rank[id] = index
        }
        return eligible.enumerated()
            .sorted { a, b in
                let rankA = rank[a.element.id] ?? Int.max
                let rankB = rank[b.element.id] ?? Int.max
                if rankA != rankB { return rankA < rankB }
                return a.offset < b.offset
            }
            .map(\.element)
    }

    /// Entries in the selection a batch Copy to Drive may act on:
    /// only Local files. Synced/Remote/Missing are skipped (and
    /// reported by the caller). `orderedIDs` (REQ-MI-13) puts
    /// them in Managed Files list order for processing.
    public static func copyToDriveEligible(
        _ entries: [PondManagedEntry],
        selectedIDs: Set<String>,
        orderedIDs: [String] = []
    ) -> [PondManagedEntry] {
        inListOrder(
            entries.filter { selectedIDs.contains($0.id) && $0.canCopyToDrive },
            orderedIDs: orderedIDs)
    }

    /// Batch Move to Drive: Local and Synced files (present local
    /// copy). Remote/Missing selections are skipped.
    public static func moveToDriveEligible(
        _ entries: [PondManagedEntry],
        selectedIDs: Set<String>,
        orderedIDs: [String] = []
    ) -> [PondManagedEntry] {
        inListOrder(
            entries.filter { selectedIDs.contains($0.id) && $0.canMoveToDrive },
            orderedIDs: orderedIDs)
    }

    /// Batch Bring Back from Drive: only Remote files.
    public static func bringBackEligible(
        _ entries: [PondManagedEntry],
        selectedIDs: Set<String>,
        orderedIDs: [String] = []
    ) -> [PondManagedEntry] {
        inListOrder(
            entries.filter { selectedIDs.contains($0.id) && $0.canBringBack },
            orderedIDs: orderedIDs)
    }
}

/// Main-view modes, one canvas: Archive / Duplicates /
/// Retrieve / Settings. File modes remember their own
/// filter + sort; Settings has none.
public enum PondMode: String, CaseIterable, Codable, Sendable {
    case archive
    case duplicates
    case retrieve
    case settings

    /// One word per mode; also the page title.
    public var label: String {
        switch self {
        case .archive: return "Archive"
        case .duplicates: return "Duplicates"
        case .retrieve: return "Retrieve"
        case .settings: return "Settings"
        }
    }

    /// Settings shows settings content instead of the file
    /// list, so it carries no filter/sort state.
    public var showsFiles: Bool { self != .settings }

    /// Default state before the user chooses anything in this
    /// mode. Location pre-selections are the actual visible
    /// root nodes (e.g. "iPhone Photos", "Drive kingston"),
    /// never a bare side prefix ("iPhone" / "Drive") that
    /// would match invisibly in the Location tree.
    public func defaultState(roots: [String]) -> PondModeState {
        switch self {
        case .archive:
            return PondModeState(
                sortField: .size, ascending: false,
                locations: Set(roots.filter {
                    $0.hasPrefix("iPhone ") }))
        case .duplicates:
            return PondModeState(
                sortField: .name, ascending: true, locations: [])
        case .retrieve:
            return PondModeState(
                sortField: .time, ascending: false,
                locations: Set(roots.filter {
                    $0.hasPrefix("Drive ") }))
        case .settings:
            return PondModeState(
                sortField: .name, ascending: true, locations: [])
        }
    }
}

/// Persisted per-mode filter + sort (Codable for UserDefaults).
public struct PondModeState: Codable, Equatable, Sendable {
    public var sortField: PondManagedSortField
    public var ascending: Bool
    public var nameSubstring: String = ""
    public var types: Set<String> = []
    public var createdFrom: Date?
    public var createdTo: Date?
    public var statuses: Set<PondManagedStatus> = []
    public var locations: Set<String> = []
    public var minSize: Int64?
    public var maxSize: Int64?

    public init(
        sortField: PondManagedSortField, ascending: Bool,
        locations: Set<String>
    ) {
        self.sortField = sortField
        self.ascending = ascending
        self.locations = locations
    }

    public init(
        sortField: PondManagedSortField, ascending: Bool,
        filter: PondManagedFilter
    ) {
        self.sortField = sortField
        self.ascending = ascending
        nameSubstring = filter.nameSubstring
        types = filter.types
        createdFrom = filter.createdFrom
        createdTo = filter.createdTo
        statuses = filter.statuses
        locations = filter.locations
        minSize = filter.minSize
        maxSize = filter.maxSize
    }

    /// Expand legacy hidden bare-side selections ("iPhone" /
    /// "Drive", stored by earlier builds) into the visible
    /// root nodes they matched, so every pre-selected choice
    /// shows checked in the Location tree. Other selections
    /// are kept as the user chose them.
    public func sanitized(roots: [String]) -> PondModeState {
        var state = self
        var locations: Set<String> = []
        for location in self.locations {
            if location == "iPhone" || location == "Drive" {
                locations.formUnion(roots.filter {
                    $0.hasPrefix("\(location) ") })
            } else {
                locations.insert(location)
            }
        }
        state.locations = locations
        return state
    }

    public var filter: PondManagedFilter {
        var filter = PondManagedFilter()
        filter.nameSubstring = nameSubstring
        filter.types = types
        filter.createdFrom = createdFrom
        filter.createdTo = createdTo
        filter.statuses = statuses
        filter.locations = locations
        filter.minSize = minSize
        filter.maxSize = maxSize
        return filter
    }
}
