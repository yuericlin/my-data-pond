import Foundation
import CryptoKit
import Photos
import PondCore

/// A user-picked file/folder remembered as part of the managed set
/// (REQ-MI-2/REQ-MI-5). Local picks keep a security-scoped bookmark;
/// remote picks keep their path relative to the drive root plus the
/// drive identity, so they only apply to that drive.
struct PickedSource: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var side: PondManagedSide
    var isDirectory: Bool
    var displayName: String
    /// Local picks only.
    var bookmark: Data?
    /// Remote picks only: path relative to the drive root.
    var relativePath: String?
    /// Remote picks only: which drive this belongs to.
    var driveIdentityKey: String?
    /// REQ-MI-11: Settings toggle, default ON. Off = not scanned,
    /// its entries drop from the managed set (files untouched);
    /// the pick itself is remembered for turning back on.
    var enabled: Bool

    init(
        id: String,
        side: PondManagedSide,
        isDirectory: Bool,
        displayName: String,
        bookmark: Data?,
        relativePath: String?,
        driveIdentityKey: String?,
        enabled: Bool = true
    ) {
        self.id = id
        self.side = side
        self.isDirectory = isDirectory
        self.displayName = displayName
        self.bookmark = bookmark
        self.relativePath = relativePath
        self.driveIdentityKey = driveIdentityKey
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, side, isDirectory, displayName
        case bookmark, relativePath, driveIdentityKey, enabled
    }

    /// Backward compatible: sources saved before REQ-MI-11 have no
    /// `enabled` field and decode as enabled.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        side = try container.decode(PondManagedSide.self, forKey: .side)
        isDirectory = try container.decode(Bool.self, forKey: .isDirectory)
        displayName = try container.decode(String.self, forKey: .displayName)
        bookmark = try container.decodeIfPresent(Data.self, forKey: .bookmark)
        relativePath = try container.decodeIfPresent(
            String.self, forKey: .relativePath)
        driveIdentityKey = try container.decodeIfPresent(
            String.self, forKey: .driveIdentityKey)
        enabled = try container.decodeIfPresent(
            Bool.self, forKey: .enabled) ?? true
    }
}

/// Owns the managed-files index (REQ-MI-1...REQ-MI-11): scanning the
/// managed set, reconciling the local + drive indexes, Copy/Move
/// to Drive and Bring Back, and the picked-source configuration. Pure logic lives in
/// PondCore (`PondManagedIndex`); this class is file-system glue.
/// Blocking work runs in detached tasks; published state is main-actor.
@MainActor
final class ManagedIndexStore: ObservableObject {
    @Published private(set) var entries: [PondManagedEntry] = []
    @Published private(set) var sources: [PickedSource] = []
    /// REQ-MI-10: Photos is a built-in local source the user can
    /// turn off in Settings. Default ON; persisted in UserDefaults.
    @Published private(set) var managePhotos: Bool
    /// Last known Photos read/write authorization, for the banner
    /// and Settings row. Refreshed on every index refresh.
    @Published private(set) var photosAuthorization: PHAuthorizationStatus
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published var summaryMessage: String?

    private let driveStore: DriveStore
    private var hasLoaded = false
    private var refreshPending = false

    init(driveStore: DriveStore) {
        self.driveStore = driveStore
        sources = Self.loadSources(from: Self.sourcesURL)
        // Default ON: only an explicit stored false turns it off.
        managePhotos = UserDefaults.standard.object(
            forKey: Self.managePhotosKey) as? Bool ?? true
        photosAuthorization = PhotosService.readWriteStatus()
    }

    private static let managePhotosKey = "managePhotos"

    /// Settings toggle (REQ-MI-10). Turning Photos off drops its
    /// entries from the managed set on the next refresh (Synced
    /// entries become Remote); it never deletes a photo. Turning
    /// it back on rescans and re-attaches.
    func setManagePhotos(_ on: Bool) {
        guard on != managePhotos else { return }
        managePhotos = on
        UserDefaults.standard.set(on, forKey: Self.managePhotosKey)
        Task { await refresh() }
    }

    func refreshPhotosAuthorization() {
        photosAuthorization = PhotosService.readWriteStatus()
    }

    /// Banner action when the toggle is on but access was never
    /// decided: ask once (iOS remembers), then rescan.
    func requestPhotosAccess() async {
        photosAuthorization = await PhotosService.requestReadWrite()
        await refresh()
    }

    // MARK: - Drive state helpers

    var connectedInfo: DriveStore.DriveInfo? {
        if case .connected(let info) = driveStore.state { return info }
        return nil
    }

    var isDriveConnected: Bool { connectedInfo != nil }
    var isDriveManaged: Bool { connectedInfo?.isManaged ?? false }

    /// REQ-MI-5: settings shows local picks always, remote picks only
    /// for the currently connected drive — never disconnected drives.
    func visibleSources(side: PondManagedSide) -> [PickedSource] {
        switch side {
        case .local:
            return sources.filter { $0.side == .local }
        case .remote:
            guard let info = connectedInfo else { return [] }
            return sources.filter {
                $0.side == .remote && $0.driveIdentityKey == info.identityKey
            }
        }
    }

    // MARK: - Refresh / reconcile (REQ-MI-6)

    func refreshIfNeeded() {
        if !hasLoaded {
            hasLoaded = true
            Task { await refresh() }
        }
    }

    func refresh() async {
        guard !isBusy else {
            refreshPending = true
            return
        }
        isBusy = true
        refreshPhotosAuthorization()
        // REQ-MI-10: scan Photos metadata (no thumbnails/data) only
        // when the toggle is on and access is granted. When access
        // is not granted the scan is skipped and last known Photos
        // state is kept (photosScanned: false), never prompted for
        // silently from a refresh.
        var photosFiles: [PondScannedFile] = []
        var photosScanned = false
        if managePhotos,
           photosAuthorization == .authorized || photosAuthorization == .limited {
            let metadata = await Task.detached(priority: .userInitiated) {
                PhotosService.managedPhotoMetadata()
            }.value
            photosFiles = metadata.map { photo in
                PondScannedFile(
                    side: .local,
                    location: PondManagedLocation(
                        kind: .photos,
                        sourceID: photo.localIdentifier,
                        rootName: "Photos",
                        relativePath: photo.name),
                    name: photo.name,
                    size: photo.size,
                    created: photo.created,
                    modified: photo.modified,
                    type: photo.type)
            }
            photosScanned = true
        }
        let input = makeScanInput(
            photosFiles: photosFiles, photosScanned: photosScanned)
        let result = await Task.detached(priority: .userInitiated) {
            Self.scanAndReconcile(input)
        }.value
        entries = result.entries
        if let error = result.errorMessage {
            errorMessage = error
        }
        isBusy = false
        if refreshPending {
            refreshPending = false
            await refresh()
        }
    }

    private func makeScanInput(
        photosFiles: [PondScannedFile],
        photosScanned: Bool
    ) -> ScanInput {
        let info = connectedInfo
        let remoteSources = (info?.isManaged ?? false)
            ? visibleSources(side: .remote)
            : []
        return ScanInput(
            localRoot: driveStore.localRoot,
            driveRoot: (info?.isManaged ?? false) ? info?.root : nil,
            driveName: info?.name ?? "Drive",
            // REQ-MI-11: only enabled picks are scanned; disabled
            // ones are passed separately so reconcile drops their
            // locations (not Missing) while they stay configured.
            localSources: visibleSources(side: .local).filter(\.enabled),
            remoteSources: remoteSources.filter(\.enabled),
            activeSourceIDs: Set(sources.map(\.id)),
            disabledSourceIDs: Set(sources.filter { !$0.enabled }.map(\.id)),
            photosFiles: photosFiles,
            photosManaged: managePhotos,
            photosScanned: photosScanned,
            localIndexURL: Self.localIndexURL,
            driveIndexURL: (info?.isManaged ?? false)
                ? info?.root
                    .appendingPathComponent(PondManagedDrive.folderName, isDirectory: true)
                    .appendingPathComponent(PondManagedIndexFile.fileName)
                : nil,
            now: Date())
    }

    // MARK: - Copy / Move to Drive, Bring Back (REQ-MI-4, REQ-MI-8)

    /// Copy to Drive: only Local selections; each copy lands in the
    /// drive's `MyDataPond/` folder, the local original stays, and
    /// the file becomes Synced. Ineligible selections are skipped
    /// and counted in the summary.
    func copyToDrive(selectedIDs: Set<String>) async {
        await transfer(selectedIDs: selectedIDs, action: .copyToDrive)
    }

    /// Move to Drive: Local selections are copied to the drive's
    /// `MyDataPond/` folder and the local original is deleted only
    /// after the copy is verified; Synced selections just have
    /// their local copy deleted. Either way the file ends Remote.
    /// Callers confirm with the user first (files leave the iPhone).
    func moveToDrive(selectedIDs: Set<String>) async {
        await transfer(selectedIDs: selectedIDs, action: .moveToDrive)
    }

    /// Bring Back from Drive: only Remote selections; copies land
    /// in the iPhone `MyDataPond/` folder, the drive copy stays,
    /// and the file becomes Synced.
    func bringBack(selectedIDs: Set<String>) async {
        await transfer(selectedIDs: selectedIDs, action: .bringBack)
    }

    private func transfer(selectedIDs: Set<String>, action: ManagedTransferAction) async {
        guard !isBusy else { return }
        let eligible: [PondManagedEntry]
        switch action {
        case .copyToDrive:
            eligible = PondManagedIndex.copyToDriveEligible(entries, selectedIDs: selectedIDs)
        case .moveToDrive:
            eligible = PondManagedIndex.moveToDriveEligible(entries, selectedIDs: selectedIDs)
        case .bringBack:
            eligible = PondManagedIndex.bringBackEligible(entries, selectedIDs: selectedIDs)
        }
        let skipped = selectedIDs.count - eligible.count
        guard !eligible.isEmpty else {
            switch action {
            case .copyToDrive:
                summaryMessage = "Nothing to copy: only Local files can be copied to the drive."
            case .moveToDrive:
                summaryMessage = "Nothing to move: only Local or Synced files can be moved to the drive."
            case .bringBack:
                summaryMessage = "Nothing to bring back: only Remote files can be brought back."
            }
            return
        }
        if action != .bringBack && !isDriveManaged {
            errorMessage = "Connect a managed drive first."
            return
        }
        if action == .bringBack && !isDriveConnected {
            errorMessage = "Connect the drive to bring files back from it."
            return
        }
        isBusy = true
        // REQ-MI-10: entries whose local copy is a Photos asset are
        // exported through PhotoKit (async, main-actor); everything
        // else is plain file copying in a detached task. Bring Back
        // never reads from Photos, so it stays all-files.
        let photosEntries = action == .bringBack ? [] : eligible.filter {
            $0.local?.kind == .photos
        }
        let fileEntries = eligible.filter {
            action == .bringBack || $0.local?.kind != .photos
        }
        let input = TransferInput(
            entries: fileEntries,
            action: action,
            localRoot: driveStore.localRoot,
            driveRoot: connectedInfo?.root,
            localSources: visibleSources(side: .local))
        var outcome = await Task.detached(priority: .userInitiated) {
            Self.performTransfer(input)
        }.value
        if !photosEntries.isEmpty {
            let photosOutcome = await performPhotosTransfer(
                entries: photosEntries, action: action)
            outcome.successes += photosOutcome.successes
            outcome.failures += photosOutcome.failures
        }

        // Fold results back into the index and persist both copies.
        // A completed Move clears the local location entirely (nil,
        // not not-present): the entry is Remote, and a rescan that
        // no longer finds the local file must not mark it Missing
        // or resurrect it (REQ-MI-4).
        var updated = entries
        for success in outcome.successes {
            guard let index = updated.firstIndex(where: { $0.id == success.entryID }) else { continue }
            if let location = success.location {
                updated[index].setLocation(
                    location,
                    on: action == .bringBack ? .local : .remote)
            }
            if success.clearLocal {
                updated[index].local = nil
            }
            if let hash = success.sha256 {
                updated[index].sha256 = hash
            }
            updated[index].updatedAt = Date()
        }
        entries = updated
        persistIndexes()

        let verb: String
        switch action {
        case .copyToDrive: verb = "Copied to drive"
        case .moveToDrive: verb = "Moved to drive"
        case .bringBack: verb = "Brought back"
        }
        let completed = outcome.successes.filter { $0.partialNote == nil }.count
        var parts = ["\(verb) \(completed) of \(eligible.count) file(s)."]
        let partials = outcome.successes.compactMap { success in
            success.partialNote.map { "\(success.name): \($0)" }
        }
        if !partials.isEmpty {
            parts.append(
                "\(partials.count) copied to the drive but the iPhone copy could not be removed (now Synced, nothing lost):\n"
                    + partials.joined(separator: "\n"))
        }
        if skipped > 0 {
            let eligibleKind: String
            switch action {
            case .copyToDrive: eligibleKind = "Local"
            case .moveToDrive: eligibleKind = "Local or Synced"
            case .bringBack: eligibleKind = "Remote"
            }
            parts.append("Skipped \(skipped) selected file(s) that were not \(eligibleKind).")
        }
        if !outcome.failures.isEmpty {
            let details = outcome.failures
                .map { "\($0.name): \($0.message)" }
                .joined(separator: "\n")
            parts.append("\(outcome.failures.count) failed:\n\(details)")
        }
        summaryMessage = parts.joined(separator: " ")
        isBusy = false
    }

    private func persistIndexes() {
        let file = PondManagedIndexFile(updatedAt: Date(), entries: entries)
        guard let data = try? PondManagedIndex.encode(file) else { return }
        try? FileManager.default.createDirectory(
            at: Self.appSupportFolder, withIntermediateDirectories: true)
        try? data.write(to: Self.localIndexURL, options: .atomic)
        if let info = connectedInfo, info.isManaged {
            let url = info.root
                .appendingPathComponent(PondManagedDrive.folderName, isDirectory: true)
                .appendingPathComponent(PondManagedIndexFile.fileName)
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Photos transfer (REQ-MI-10)

    /// Copy/Move to Drive for entries whose local copy is a Photos
    /// asset. Copy exports the original (plus Live Photo paired
    /// video) into the drive's `MyDataPond/`, hashes the primary
    /// file, and the entry becomes Synced. Move additionally
    /// verifies the drive copy, then deletes all moved assets in
    /// ONE PhotoKit request (one system confirmation); cancelling
    /// it leaves those entries Synced, nothing lost. A Synced
    /// Photos Move verifies the existing drive copy first.
    private func performPhotosTransfer(
        entries: [PondManagedEntry],
        action: ManagedTransferAction
    ) async -> TransferOutcome {
        var successes: [TransferSuccess] = []
        var failures: [TransferFailure] = []
        guard let driveRoot = connectedInfo?.root else {
            return TransferOutcome(
                successes: [],
                failures: entries.map {
                    TransferFailure(name: $0.name, message: "Connect a managed drive first.")
                })
        }
        let destinationFolder = driveRoot
            .appendingPathComponent("MyDataPond", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: destinationFolder, withIntermediateDirectories: true)
        var existing = Set(
            (try? FileManager.default.contentsOfDirectory(
                atPath: destinationFolder.path)) ?? [])
        // Assets whose drive copy verified; deleted in one batch.
        var pendingDelete: [(entry: PondManagedEntry, assetID: String, successIndex: Int)] = []

        for entry in entries {
            guard let assetID = entry.local?.sourceID else {
                failures.append(TransferFailure(
                    name: entry.name, message: "That item is no longer in Photos."))
                continue
            }
            do {
                if action == .moveToDrive && entry.status == .synced {
                    // Drive copy already exists: verify, then delete.
                    guard let remote = entry.remote else {
                        throw PondError.message("No copy on the drive.")
                    }
                    let remoteURL = remote.kind == .managedFolder
                        ? destinationFolder.appendingPathComponent(remote.relativePath)
                        : driveRoot.appendingPathComponent(remote.relativePath)
                    try Self.verifyCopy(at: remoteURL, entry: entry)
                    successes.append(TransferSuccess(
                        entryID: entry.id, name: entry.name, location: nil,
                        clearLocal: false, sha256: entry.sha256, partialNote: nil))
                    pendingDelete.append((entry, assetID, successes.count - 1))
                    continue
                }
                let exported = try await PhotosService.exportAsset(
                    localIdentifier: assetID,
                    toFolder: destinationFolder,
                    existing: existing)
                existing.formUnion(exported.writtenNames)
                let primaryURL = destinationFolder
                    .appendingPathComponent(exported.primaryName)
                let hash = Self.sha256Hex(of: primaryURL)
                let location = PondManagedLocation(
                    kind: .managedFolder, rootName: "MyDataPond",
                    relativePath: exported.primaryName)
                guard action == .moveToDrive else {
                    successes.append(TransferSuccess(
                        entryID: entry.id, name: entry.name, location: location,
                        clearLocal: false, sha256: hash, partialNote: nil))
                    continue
                }
                // Move: delete the asset only after the drive copy
                // verifies (size, and SHA-256 when computed).
                do {
                    try Self.verifyCopy(
                        at: primaryURL, entry: entry, expectedHash: hash)
                } catch {
                    successes.append(TransferSuccess(
                        entryID: entry.id, name: entry.name, location: location,
                        clearLocal: false, sha256: hash,
                        partialNote: "drive copy could not be verified (\(error.localizedDescription)), so the Photos item was kept"))
                    continue
                }
                successes.append(TransferSuccess(
                    entryID: entry.id, name: entry.name, location: location,
                    clearLocal: false, sha256: hash, partialNote: nil))
                pendingDelete.append((entry, assetID, successes.count - 1))
            } catch {
                failures.append(TransferFailure(
                    name: entry.name, message: error.localizedDescription))
            }
        }

        if !pendingDelete.isEmpty {
            let deleted = await PhotosService.deleteAssets(
                localIdentifiers: pendingDelete.map { $0.assetID })
            for pending in pendingDelete {
                if deleted {
                    successes[pending.successIndex].clearLocal = true
                } else {
                    successes[pending.successIndex].partialNote =
                        "the Photos delete was cancelled, so the item stays in Photos"
                }
            }
        }
        return TransferOutcome(successes: successes, failures: failures)
    }

    /// REQ-MI-10 preview: export a Photos asset's original to a
    /// temp file for Quick Look. Nil when the entry has no present
    /// Photos copy or the export fails.
    func exportPhotosPreview(for entry: PondManagedEntry) async -> URL? {
        guard entry.localPresent, entry.local?.kind == .photos,
              let assetID = entry.local?.sourceID
        else { return nil }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MyDataPondPreview", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        guard let exported = try? await PhotosService.exportAsset(
            localIdentifier: assetID, toFolder: folder, existing: [])
        else { return nil }
        return folder.appendingPathComponent(exported.primaryName)
    }

    // MARK: - Picked sources (REQ-MI-5)

    /// Remember a picked file/folder. Throws a plain-language error
    /// when the pick is on the wrong side or already managed.
    func addSource(side: PondManagedSide, pickedURL: URL) throws {
        let accessing = pickedURL.startAccessingSecurityScopedResource()
        defer {
            if accessing { pickedURL.stopAccessingSecurityScopedResource() }
        }
        let isDirectory = (try? pickedURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        let name = pickedURL.lastPathComponent.isEmpty ? "Folder" : pickedURL.lastPathComponent

        switch side {
        case .local:
            if let root = connectedInfo?.root, Self.isPath(pickedURL.path, inside: root.path) {
                throw PondError.message("That is on the drive. Add it under the drive section instead.")
            }
            if Self.isPath(pickedURL.path, inside: driveStore.localRoot.path) {
                throw PondError.message("That is already in the MyDataPond folder, which is always managed.")
            }
            let bookmark: Data
            do {
                bookmark = try pickedURL.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil)
            } catch {
                throw PondError.message("Could not remember that \(isDirectory ? "folder" : "file"): \(error.localizedDescription)")
            }
            if sources.contains(where: { $0.side == .local && $0.bookmark == bookmark }) {
                throw PondError.message("“\(name)” is already managed.")
            }
            sources.append(PickedSource(
                id: UUID().uuidString, side: .local, isDirectory: isDirectory,
                displayName: name, bookmark: bookmark,
                relativePath: nil, driveIdentityKey: nil))

        case .remote:
            guard let info = connectedInfo else {
                throw PondError.message("Connect the drive first.")
            }
            guard info.isManaged else {
                throw PondError.message("Manage this drive first, then add its folders and files.")
            }
            guard let relative = Self.relativePath(of: pickedURL.path, inside: info.root.path),
                  !relative.isEmpty
            else {
                throw PondError.message("Pick a folder or file on the connected drive.")
            }
            let firstComponent = relative.split(separator: "/").first.map(String.init) ?? ""
            if PondManagedDrive.isManagedFolderName(firstComponent) {
                throw PondError.message("The .my-data-pond folder holds the index and cannot be managed as files.")
            }
            if firstComponent.caseInsensitiveCompare("MyDataPond") == .orderedSame {
                throw PondError.message("The drive's MyDataPond folder is always managed.")
            }
            if visibleSources(side: .remote).contains(where: {
                $0.relativePath?.caseInsensitiveCompare(relative) == .orderedSame
            }) {
                throw PondError.message("“\(name)” is already managed.")
            }
            sources.append(PickedSource(
                id: UUID().uuidString, side: .remote, isDirectory: isDirectory,
                displayName: name, bookmark: nil,
                relativePath: relative, driveIdentityKey: info.identityKey))
        }
        saveSources()
        Task { await refresh() }
    }

    /// REQ-MI-11: Settings toggle for one picked source. Off stops
    /// scanning it and drops its entries from the managed set on
    /// the next refresh (Synced entries become one-sided); files
    /// are never deleted and the pick is remembered. On rescans
    /// and re-attaches.
    func setSourceEnabled(id: String, on: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }),
              sources[index].enabled != on
        else { return }
        sources[index].enabled = on
        saveSources()
        Task { await refresh() }
    }

    /// REQ-MI-11: files this source currently accounts for in the
    /// index, for its Settings row (0 while toggled off, since its
    /// locations are dropped on refresh).
    func fileCount(for source: PickedSource) -> Int {
        PondManagedIndex.sourceFileCount(entries, sourceID: source.id)
    }

    /// Stop managing a picked source. Files are not deleted.
    func removeSource(id: String) {
        sources.removeAll { $0.id == id }
        saveSources()
        Task { await refresh() }
    }

    private func saveSources() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(sources) else { return }
        try? FileManager.default.createDirectory(
            at: Self.appSupportFolder, withIntermediateDirectories: true)
        try? data.write(to: Self.sourcesURL, options: .atomic)
    }

    private static func loadSources(from url: URL) -> [PickedSource] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PickedSource].self, from: data)
        else { return [] }
        return decoded
    }

    // MARK: - Preview

    /// URL to preview an entry's present copy (local preferred), plus
    /// a security-scoped URL the caller must stop accessing when the
    /// preview closes (picked local files only).
    func previewTarget(for entry: PondManagedEntry) -> (url: URL, accessing: URL?)? {
        if entry.localPresent, let location = entry.local {
            return resolve(location: location, side: .local)
        }
        if entry.remotePresent, let location = entry.remote {
            return resolve(location: location, side: .remote)
        }
        return nil
    }

    private func resolve(
        location: PondManagedLocation,
        side: PondManagedSide
    ) -> (url: URL, accessing: URL?)? {
        switch (side, location.kind) {
        case (.local, .managedFolder):
            return (driveStore.localRoot.appendingPathComponent(location.relativePath), nil)
        case (.remote, .managedFolder):
            guard let root = connectedInfo?.root else { return nil }
            return (root.appendingPathComponent("MyDataPond", isDirectory: true)
                .appendingPathComponent(location.relativePath), nil)
        case (.remote, .pickedFolder), (.remote, .pickedFile):
            guard let root = connectedInfo?.root else { return nil }
            return (root.appendingPathComponent(location.relativePath), nil)
        case (.local, .photos), (.remote, .photos):
            // REQ-MI-10: no file URL; preview exports to a temp
            // file via exportPhotosPreview(for:).
            return nil
        case (.local, .pickedFolder), (.local, .pickedFile):
            guard let sourceID = location.sourceID,
                  let source = sources.first(where: { $0.id == sourceID }),
                  let bookmark = source.bookmark
            else { return nil }
            var isStale = false
            guard let root = try? URL(
                resolvingBookmarkData: bookmark,
                options: .withoutUI,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale)
            else { return nil }
            let accessing = root.startAccessingSecurityScopedResource() ? root : nil
            let url = location.kind == .pickedFile
                ? root
                : root.appendingPathComponent(location.relativePath)
            return (url, accessing)
        }
    }

    // MARK: - Paths

    private static var appSupportFolder: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MyDataPond", isDirectory: true)
    }

    private static var localIndexURL: URL {
        appSupportFolder.appendingPathComponent(PondManagedIndexFile.fileName)
    }

    private static var sourcesURL: URL {
        appSupportFolder.appendingPathComponent("sources.json")
    }

    private nonisolated static func isPath(_ path: String, inside root: String) -> Bool {
        let root = root.hasSuffix("/") ? String(root.dropLast()) : root
        return path == root || path.hasPrefix(root + "/")
    }

    private nonisolated static func relativePath(of path: String, inside root: String) -> String? {
        let root = root.hasSuffix("/") ? String(root.dropLast()) : root
        if path == root { return "" }
        guard path.hasPrefix(root + "/") else { return nil }
        return String(path.dropFirst(root.count + 1))
    }
}

// MARK: - Background work (nonisolated, Sendable inputs/outputs)

fileprivate enum ManagedTransferAction: Sendable {
    case copyToDrive
    case moveToDrive
    case bringBack
}

private struct ScanInput: Sendable {
    var localRoot: URL
    var driveRoot: URL?
    var driveName: String
    var localSources: [PickedSource]
    var remoteSources: [PickedSource]
    var activeSourceIDs: Set<String>
    var disabledSourceIDs: Set<String>
    var photosFiles: [PondScannedFile]
    var photosManaged: Bool
    var photosScanned: Bool
    var localIndexURL: URL
    var driveIndexURL: URL?
    var now: Date
}

private struct ScanOutcome: Sendable {
    var entries: [PondManagedEntry]
    var errorMessage: String?
}

private struct TransferInput: Sendable {
    var entries: [PondManagedEntry]
    var action: ManagedTransferAction
    var localRoot: URL
    var driveRoot: URL?
    var localSources: [PickedSource]
}

private struct TransferSuccess: Sendable {
    var entryID: String
    var name: String
    /// New location on the destination side; nil for a Synced Move,
    /// whose remote location is already recorded.
    var location: PondManagedLocation?
    /// True when a Move deleted the local copy; the caller clears
    /// the entry's local location.
    var clearLocal: Bool
    var sha256: String?
    /// Set when a Move copied successfully but the local copy could
    /// not be removed: the file is Synced, nothing is lost.
    var partialNote: String?
}

private struct TransferFailure: Sendable {
    var name: String
    var message: String
}

private struct TransferOutcome: Sendable {
    var successes: [TransferSuccess]
    var failures: [TransferFailure]
}

extension ManagedIndexStore {
    fileprivate nonisolated static func scanAndReconcile(_ input: ScanInput) -> ScanOutcome {
        // Load both indexes and merge (REQ-MI-6).
        let localEntries = loadIndex(at: input.localIndexURL)
        let driveEntries = input.driveIndexURL.map { loadIndex(at: $0) } ?? []
        let merged = PondManagedIndex.merge(local: localEntries, remote: driveEntries)

        var scannedLocal = scanFolder(
            root: input.localRoot, side: .local,
            kind: .managedFolder, sourceID: nil, rootName: "MyDataPond",
            relativeBase: nil)
        for source in input.localSources {
            scannedLocal += scanPickedLocal(source)
        }
        // REQ-MI-10: Photos assets are indexed in place.
        scannedLocal += input.photosFiles
        scannedLocal = dedupe(scannedLocal)

        var scannedRemote: [PondScannedFile] = []
        if let driveRoot = input.driveRoot {
            let managedFolder = driveRoot.appendingPathComponent("MyDataPond", isDirectory: true)
            scannedRemote += scanFolder(
                root: managedFolder, side: .remote,
                kind: .managedFolder, sourceID: nil, rootName: "MyDataPond",
                relativeBase: nil)
            for source in input.remoteSources {
                scannedRemote += scanPickedRemote(source, driveRoot: driveRoot, driveName: input.driveName)
            }
            scannedRemote = dedupe(scannedRemote)
        }

        let entries = PondManagedIndex.reconcile(
            entries: merged,
            scannedLocal: scannedLocal,
            scannedRemote: scannedRemote,
            remoteScanned: input.driveRoot != nil,
            activeSourceIDs: input.activeSourceIDs,
            disabledSourceIDs: input.disabledSourceIDs,
            photosManaged: input.photosManaged,
            photosScanned: input.photosScanned,
            now: input.now)

        // Write both indexes back (REQ-MI-1/REQ-MI-6).
        var errorMessage: String?
        let file = PondManagedIndexFile(updatedAt: input.now, entries: entries)
        if let data = try? PondManagedIndex.encode(file) {
            do {
                try FileManager.default.createDirectory(
                    at: input.localIndexURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try data.write(to: input.localIndexURL, options: .atomic)
            } catch {
                errorMessage = "Could not save the local index: \(error.localizedDescription)"
            }
            if let driveIndexURL = input.driveIndexURL {
                do {
                    try data.write(to: driveIndexURL, options: .atomic)
                } catch {
                    errorMessage = "Could not save the drive index: \(error.localizedDescription)"
                }
            }
        }
        return ScanOutcome(entries: entries, errorMessage: errorMessage)
    }

    fileprivate nonisolated static func loadIndex(at url: URL) -> [PondManagedEntry] {
        guard let data = try? Data(contentsOf: url),
              let file = PondManagedIndex.decode(data)
        else { return [] }
        return file.entries
    }

    /// Recursive scan of one root. Hidden files and `.my-data-pond`
    /// are skipped (REQ-DR-7). `relativeBase`, when set, is prepended
    /// to paths inside `root` (remote picks are drive-root-relative).
    fileprivate nonisolated static func scanFolder(
        root: URL,
        side: PondManagedSide,
        kind: PondManagedLocation.Kind,
        sourceID: String?,
        rootName: String,
        relativeBase: String?
    ) -> [PondScannedFile] {
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .fileSizeKey,
            .creationDateKey, .contentModificationDateKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let basePath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var results: [PondScannedFile] = []
        for case let url as URL in enumerator {
            if PondManagedDrive.isManagedFolderName(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory ?? false { continue }
            var relative = url.path
            if relative.hasPrefix(basePath) {
                relative = String(relative.dropFirst(basePath.count))
            }
            if let relativeBase, !relativeBase.isEmpty {
                relative = relativeBase + "/" + relative
            }
            results.append(scannedFile(
                url: url, values: values, side: side,
                location: PondManagedLocation(
                    kind: kind, sourceID: sourceID,
                    rootName: rootName, relativePath: relative)))
        }
        return results
    }

    fileprivate nonisolated static func scanPickedLocal(_ source: PickedSource) -> [PondScannedFile] {
        guard let bookmark = source.bookmark else { return [] }
        var isStale = false
        guard let root = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withoutUI,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale)
        else { return [] }
        let accessing = root.startAccessingSecurityScopedResource()
        defer {
            if accessing { root.stopAccessingSecurityScopedResource() }
        }
        if source.isDirectory {
            return scanFolder(
                root: root, side: .local,
                kind: .pickedFolder, sourceID: source.id,
                rootName: source.displayName, relativeBase: nil)
        }
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let values = try? root.resourceValues(forKeys: [
            .fileSizeKey, .creationDateKey, .contentModificationDateKey,
        ])
        return [scannedFile(
            url: root, values: values, side: .local,
            location: PondManagedLocation(
                kind: .pickedFile, sourceID: source.id,
                rootName: source.displayName,
                relativePath: root.lastPathComponent))]
    }

    fileprivate nonisolated static func scanPickedRemote(
        _ source: PickedSource,
        driveRoot: URL,
        driveName: String
    ) -> [PondScannedFile] {
        guard let relative = source.relativePath else { return [] }
        let root = driveRoot.appendingPathComponent(relative)
        if source.isDirectory {
            return scanFolder(
                root: root, side: .remote,
                kind: .pickedFolder, sourceID: source.id,
                rootName: driveName, relativeBase: relative)
        }
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let values = try? root.resourceValues(forKeys: [
            .fileSizeKey, .creationDateKey, .contentModificationDateKey,
        ])
        return [scannedFile(
            url: root, values: values, side: .remote,
            location: PondManagedLocation(
                kind: .pickedFile, sourceID: source.id,
                rootName: driveName, relativePath: relative))]
    }

    fileprivate nonisolated static func scannedFile(
        url: URL,
        values: URLResourceValues?,
        side: PondManagedSide,
        location: PondManagedLocation
    ) -> PondScannedFile {
        PondScannedFile(
            side: side,
            location: location,
            name: url.lastPathComponent,
            size: Int64(values?.fileSize ?? 0),
            created: values?.creationDate,
            modified: values?.contentModificationDate ?? Date(timeIntervalSince1970: 0),
            type: url.pathExtension.lowercased())
    }

    /// Overlapping roots (a picked folder inside the managed folder)
    /// must not index one physical file twice: first scan wins, and
    /// the managed folder is scanned first.
    fileprivate nonisolated static func dedupe(_ scanned: [PondScannedFile]) -> [PondScannedFile] {
        var seenSlots = Set<String>()
        var seenPaths = Set<String>()
        return scanned.filter { file in
            let pathKey = file.side.rawValue + "|" + physicalKey(file)
            if seenSlots.contains(file.location.slotKey) || seenPaths.contains(pathKey) {
                return false
            }
            seenSlots.insert(file.location.slotKey)
            seenPaths.insert(pathKey)
            return true
        }
    }

    fileprivate nonisolated static func physicalKey(_ file: PondScannedFile) -> String {
        // Managed-folder and remote-picked paths share the drive-root
        // namespace only after prefixing; the slot key already covers
        // exact duplicates, so this guards the common overlap of a
        // picked folder containing the managed folder's files.
        switch file.location.kind {
        case .managedFolder:
            return "MyDataPond/" + file.location.relativePath.lowercased()
        case .pickedFolder, .pickedFile:
            return file.location.relativePath.lowercased()
        case .photos:
            // One asset, one slot; never a physical-path duplicate
            // of a folder file.
            return "Photos/" + (file.location.sourceID ?? file.location.relativePath)
        }
    }

    // MARK: Transfer

    fileprivate nonisolated static func performTransfer(_ input: TransferInput) -> TransferOutcome {
        var successes: [TransferSuccess] = []
        var failures: [TransferFailure] = []
        let destinationFolder: URL?
        switch input.action {
        case .copyToDrive, .moveToDrive:
            destinationFolder = input.driveRoot?
                .appendingPathComponent("MyDataPond", isDirectory: true)
        case .bringBack:
            destinationFolder = input.localRoot
        }
        guard let destinationFolder else {
            return TransferOutcome(
                successes: [],
                failures: input.entries.map {
                    TransferFailure(name: $0.name, message: "Destination is not available.")
                })
        }
        try? FileManager.default.createDirectory(
            at: destinationFolder, withIntermediateDirectories: true)

        for entry in input.entries {
            do {
                successes.append(try performTransfer(
                    entry, input: input, destinationFolder: destinationFolder))
            } catch {
                failures.append(TransferFailure(
                    name: entry.name, message: error.localizedDescription))
            }
        }
        return TransferOutcome(successes: successes, failures: failures)
    }

    /// One file's Copy / Move / Bring Back (REQ-MI-4). A Move
    /// deletes the local copy only after the drive copy is verified
    /// (size, and SHA-256 when known/computable); if that delete
    /// fails, the result is a partial success — Synced, not lost.
    fileprivate nonisolated static func performTransfer(
        _ entry: PondManagedEntry,
        input: TransferInput,
        destinationFolder: URL
    ) throws -> TransferSuccess {
        // Synced Move: the drive copy already exists. Verify it is
        // really there (and matches) before deleting the local copy.
        if input.action == .moveToDrive && entry.status == .synced {
            let (remoteURL, remoteAccessing) = try sourceURL(
                for: entry, action: .bringBack, input: input)
            defer {
                if let remoteAccessing { remoteAccessing.stopAccessingSecurityScopedResource() }
            }
            try verifyCopy(at: remoteURL, entry: entry)
            let (localURL, localAccessing) = try sourceURL(
                for: entry, action: .copyToDrive, input: input)
            defer {
                if let localAccessing { localAccessing.stopAccessingSecurityScopedResource() }
            }
            try FileManager.default.removeItem(at: localURL)
            return TransferSuccess(
                entryID: entry.id, name: entry.name, location: nil,
                clearLocal: true, sha256: entry.sha256, partialNote: nil)
        }

        let (sourceURL, accessing) = try sourceURL(
            for: entry, action: input.action, input: input)
        defer {
            if let accessing { accessing.stopAccessingSecurityScopedResource() }
        }
        // REQ-MI-4: the new copy goes only into the other side's
        // managed folder, unique-named on collision.
        let existing = Set(
            ((try? FileManager.default.contentsOfDirectory(atPath: destinationFolder.path)) ?? []))
        let unique = PondNaming.uniqueName(
            for: entry.name, isDirectory: false, existing: existing)
        let destination = destinationFolder.appendingPathComponent(unique)
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        // Hash lazily at copy time (REQ-MI-2).
        let hash = sha256Hex(of: sourceURL)
        let location = PondManagedLocation(
            kind: .managedFolder, rootName: "MyDataPond",
            relativePath: unique)

        guard input.action == .moveToDrive else {
            return TransferSuccess(
                entryID: entry.id, name: entry.name, location: location,
                clearLocal: false, sha256: hash, partialNote: nil)
        }
        // Move (was Local): delete the local original only after
        // the drive copy verifies against it.
        do {
            try verifyCopy(at: destination, entry: entry, expectedHash: hash)
        } catch {
            return TransferSuccess(
                entryID: entry.id, name: entry.name, location: location,
                clearLocal: false, sha256: hash,
                partialNote: "drive copy could not be verified (\(error.localizedDescription)), so the iPhone copy was kept")
        }
        do {
            try FileManager.default.removeItem(at: sourceURL)
        } catch {
            return TransferSuccess(
                entryID: entry.id, name: entry.name, location: location,
                clearLocal: false, sha256: hash,
                partialNote: error.localizedDescription)
        }
        return TransferSuccess(
            entryID: entry.id, name: entry.name, location: location,
            clearLocal: true, sha256: hash, partialNote: nil)
    }

    /// A copy is trustworthy when it exists, its size matches the
    /// entry, and its SHA-256 matches when a hash is known. Throws
    /// a plain-language error otherwise; callers must not delete
    /// the other copy when this throws.
    fileprivate nonisolated static func verifyCopy(
        at url: URL,
        entry: PondManagedEntry,
        expectedHash: String? = nil
    ) throws {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        guard let values, !(values.isDirectory ?? false),
              let size = values.fileSize
        else {
            throw PondError.message("the drive copy was not found")
        }
        guard Int64(size) == entry.size else {
            throw PondError.message(
                "the drive copy is \(size) bytes, expected \(entry.size)")
        }
        if let expected = expectedHash ?? entry.sha256 {
            guard let actual = sha256Hex(of: url), actual == expected else {
                throw PondError.message("the drive copy's checksum does not match")
            }
        }
    }

    /// The present copy an action reads from: local for Copy/Move
    /// to Drive, remote for Bring Back (and for verifying a Synced
    /// Move's existing drive copy).
    fileprivate nonisolated static func sourceURL(
        for entry: PondManagedEntry,
        action: ManagedTransferAction,
        input: TransferInput
    ) throws -> (url: URL, accessing: URL?) {
        switch action {
        case .copyToDrive, .moveToDrive:
            guard let location = entry.local else {
                throw PondError.message("No local copy on the iPhone.")
            }
            switch location.kind {
            case .photos:
                // Handled by performPhotosTransfer; never a file URL.
                throw PondError.message("Photos items are exported, not copied as files.")
            case .managedFolder:
                return (input.localRoot.appendingPathComponent(location.relativePath), nil)
            case .pickedFolder, .pickedFile:
                guard let sourceID = location.sourceID,
                      let source = input.localSources.first(where: { $0.id == sourceID }),
                      let bookmark = source.bookmark
                else { throw PondError.message("The picked source is no longer configured.") }
                var isStale = false
                let root = try URL(
                    resolvingBookmarkData: bookmark,
                    options: .withoutUI,
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale)
                let accessing = root.startAccessingSecurityScopedResource() ? root : nil
                let url = location.kind == .pickedFile
                    ? root
                    : root.appendingPathComponent(location.relativePath)
                return (url, accessing)
            }
        case .bringBack:
            guard let location = entry.remote, let driveRoot = input.driveRoot else {
                throw PondError.message("No copy on the drive to bring back.")
            }
            switch location.kind {
            case .photos:
                throw PondError.message("No copy on the drive to bring back.")
            case .managedFolder:
                return (driveRoot.appendingPathComponent("MyDataPond", isDirectory: true)
                    .appendingPathComponent(location.relativePath), nil)
            case .pickedFolder, .pickedFile:
                return (driveRoot.appendingPathComponent(location.relativePath), nil)
            }
        }
    }

    /// Streaming SHA-256 (app target only; PondCore stays
    /// Linux-compatible and stores just the hex string).
    fileprivate nonisolated static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            } catch {
                return nil
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
