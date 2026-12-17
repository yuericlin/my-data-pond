import Foundation
import CryptoKit
import Photos
import PondCore

enum PondDeleteScope { case device, drive, both }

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

/// Live progress of a running transfer job (REQ-MI-13), for the
/// progress card. `job` is the persisted snapshot after the last
/// finished file; `currentEntry` is the file in flight.
struct TransferProgressState {
    var job: PondTransferJob
    var currentEntry: PondManagedEntry?
    /// REQ-MI-15: the current file's original is being fetched
    /// from iCloud (writer waiting on its download).
    var currentFetchingFromiCloud = false
    /// REQ-MI-15: upcoming originals downloading from iCloud now.
    var prefetchingCount = 0
    var rate = PondTransferRate()
    var pauseRequested = false
    var cancelRequested = false
}

/// One Photos original (plus Live Photo paired video) already
/// downloaded into the temp cache by the prefetcher (REQ-MI-15).
/// `writtenNames` is primary first, as exported; destination
/// names are assigned serially at write time, never here, so
/// parallel downloads cannot race the destination listing.
private struct PrefetchedPhoto: Sendable {
    var folder: URL
    var primaryName: String
    var writtenNames: [String]
}

/// How one prefetch ended. A failure is not reported when it
/// happens; it becomes that file's failure at its turn, counted
/// once, and the pipeline continues with the next files.
private enum PrefetchOutcome: Sendable {
    case success(
        PrefetchedPhoto, lookupSeconds: Double, downloadSeconds: Double)
    case failure(message: String, downloadSeconds: Double)

    var timings: PondTransferPhaseTimings {
        var timings = PondTransferPhaseTimings()
        switch self {
        case .success(_, let lookupSeconds, let downloadSeconds):
            timings.photosLookup += lookupSeconds
            timings.prefetchDownload += downloadSeconds
        case .failure(_, let downloadSeconds):
            timings.prefetchDownload += downloadSeconds
        }
        return timings
    }
}

/// REQ-MI-15: parallel iCloud prefetch for Copy/Move to Drive.
/// With Photos Optimize Storage the originals live in iCloud,
/// so a serial export-then-write pays network and USB one after
/// the other. This pipeline downloads upcoming Photos originals
/// (plus paired videos) into a temp cache, up to
/// `PondPrefetchPlanner.windowLimit` tracked at once, while the
/// writer copies earlier files to the drive in job order; at a
/// file's turn its cached files are moved to the destination
/// with names picked serially against the cached listing.
///
/// Pause/Cancel/unplug: no new prefetches start once the loop
/// observes the stop (refill happens only at file boundaries),
/// and teardown cancels in-flight downloads and deletes the
/// cache, so Resume re-downloads at most the window. PhotoKit's
/// writeData cannot be cancelled mid-download; a download that
/// finishes anyway lands in the temp cache and is cleaned at
/// the next launch/job start. Non-Photos entries are never
/// prefetched. All state is main-actor; downloads run detached.
@MainActor
private final class PhotoPrefetcher {
    static var cacheRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MyDataPondPrefetch", isDirectory: true)
    }

    static func cleanCache() {
        try? FileManager.default.removeItem(at: cacheRoot)
    }

    private var tasks: [String: Task<PrefetchOutcome, Never>] = [:]
    private var folders: [String: URL] = [:]
    /// Outcomes that already finished, for teardown timings.
    private var finished: [String: PrefetchOutcome] = [:]
    /// Entry IDs whose timings the caller already folded in.
    private var accounted: Set<String> = []
    private var stopped = false

    /// Start downloads for the next window of upcoming Photos
    /// entries. `assetIDs` maps prefetchable entry IDs to
    /// PhotoKit local identifiers (built once per job).
    func refill(
        remainingIDs: [String],
        prefetchableIDs: Set<String>,
        assetIDs: [String: String]
    ) {
        guard !stopped else { return }
        let candidates = PondPrefetchPlanner.candidates(
            remainingIDs: remainingIDs,
            prefetchableIDs: prefetchableIDs,
            trackedIDs: Set(tasks.keys))
        for entryID in candidates {
            guard let assetID = assetIDs[entryID] else { continue }
            // Unique temp folder per entry: parallel exports
            // never share a directory or a filename.
            let folder = Self.cacheRoot.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            folders[entryID] = folder
            tasks[entryID] = Task.detached(priority: .userInitiated) {
                [weak self] in
                let outcome = await Self.download(
                    assetID: assetID, folder: folder)
                await self?.record(entryID: entryID, outcome: outcome)
                return outcome
            }
        }
    }

    /// Downloads still in flight (tracked, not finished).
    var inFlightCount: Int {
        tasks.keys.filter { finished[$0] == nil }.count
    }

    func isInFlight(entryID: String) -> Bool {
        tasks[entryID] != nil && finished[entryID] == nil
    }

    private func record(entryID: String, outcome: PrefetchOutcome) {
        // Ignore completions after take/discard/teardown.
        guard tasks[entryID] != nil else { return }
        finished[entryID] = outcome
    }

    /// The outcome for a file whose turn has come, waiting for
    /// its download if still in flight. Nil when the entry was
    /// never prefetched (file source, Synced Move, ...); the
    /// caller then exports directly as before. The caller folds
    /// `outcome.timings` into the run profile exactly once.
    func take(entryID: String) async -> PrefetchOutcome? {
        guard let task = tasks.removeValue(forKey: entryID)
        else { return nil }
        folders.removeValue(forKey: entryID)
        let outcome = await task.value
        finished.removeValue(forKey: entryID)
        accounted.insert(entryID)
        return outcome
    }

    /// Drop a tracked entry that will not be written (skipped
    /// at its turn): cancel its download, delete its cache, and
    /// return any finished timings for the profile.
    func discard(entryID: String) -> PondTransferPhaseTimings {
        var timings = PondTransferPhaseTimings()
        if let outcome = finished.removeValue(forKey: entryID),
           !accounted.contains(entryID) {
            timings.add(outcome.timings)
            accounted.insert(entryID)
        }
        tasks.removeValue(forKey: entryID)?.cancel()
        if let folder = folders.removeValue(forKey: entryID) {
            try? FileManager.default.removeItem(at: folder)
        }
        return timings
    }

    /// Stop the pipeline at a stopping point (pause, cancel,
    /// unplug, finish): cancel in-flight downloads, delete the
    /// whole cache, return finished-but-unwritten timings.
    func teardown() -> PondTransferPhaseTimings {
        stopped = true
        var timings = PondTransferPhaseTimings()
        for (entryID, outcome) in finished
        where !accounted.contains(entryID) {
            timings.add(outcome.timings)
            accounted.insert(entryID)
        }
        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll()
        folders.removeAll()
        finished.removeAll()
        Self.cleanCache()
        return timings
    }

    private nonisolated static func download(
        assetID: String, folder: URL
    ) async -> PrefetchOutcome {
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let started = Date()
        do {
            let exported = try await PhotosService.exportAsset(
                localIdentifier: assetID,
                toFolder: folder,
                existingLowercased: [])
            return .success(
                PrefetchedPhoto(
                    folder: folder,
                    primaryName: exported.primaryName,
                    writtenNames: exported.writtenNames),
                lookupSeconds: exported.lookupSeconds,
                downloadSeconds: exported.writeSeconds)
        } catch {
            return .failure(
                message: error.localizedDescription,
                downloadSeconds: Date().timeIntervalSince(started))
        }
    }
}

/// Owns the managed-files index (REQ-MI-1...REQ-MI-13): scanning the
/// managed set, reconciling the local + drive indexes, Copy/Move
/// to Drive and Bring Back, and the picked-source configuration. Pure logic lives in
/// PondCore (`PondManagedIndex`); this class is file-system glue.
/// Blocking work runs in detached tasks; published state is main-actor.
@MainActor
final class ManagedIndexStore: ObservableObject {
    @Published private(set) var entries: [PondManagedEntry] = []
    @Published private(set) var duplicateGroups: [[PondManagedEntry]] = []
    @Published private(set) var sources: [PickedSource] = []
    /// REQ-MI-10: Photos is a built-in local source the user can
    /// turn off in Settings. Default ON; persisted in UserDefaults.
    @Published private(set) var managePhotos: Bool
    /// Last known Photos read/write authorization, for the banner
    /// and Settings row. Refreshed on every index refresh.
    @Published private(set) var photosAuthorization: PHAuthorizationStatus
    @Published private(set) var isBusy = false
    /// What the app is doing while busy (refresh phases),
    /// shown with the spinner instead of a bare spinner.
    @Published private(set) var activityMessage: String?
    @Published var errorMessage: String?
    @Published var summaryMessage: String?
    /// REQ-MI-13: the running transfer job, if any (progress card).
    @Published private(set) var activeTransfer: TransferProgressState?
    /// REQ-MI-13: an unfinished job waiting to resume (paused,
    /// or left over from a previous launch / drive unplug).
    @Published private(set) var pendingJob: PondTransferJob?
    /// REQ-MI-14: per-phase timing profile of the last transfer
    /// run, for Settings > Statistics.
    @Published private(set) var lastTransferProfile: PondTransferProfile?
    /// REQ-MI-16: cumulative all-time transfer statistics.
    @Published private(set) var transferStatistics = PondTransferStatistics()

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
        // REQ-MI-13: offer to resume an unfinished job from a
        // previous launch; completed files are already indexed.
        if let data = try? Data(contentsOf: Self.transferJobURL),
           let job = PondTransferJobCoding.decode(data),
           !job.isFinished {
            pendingJob = job
        }
        // Local index loads immediately: counts and list show
        // local files at launch, drive or no drive; refresh
        // then reconciles against scans (and the drive index
        // when connected).
        entries = PondManagedIndex.localOnly(
            Self.loadIndex(at: Self.localIndexURL))
        if let data = try? Data(contentsOf: Self.transferProfileURL) {
            lastTransferProfile = PondTransferProfileCoding.decode(data)
        }
        if let data = try? Data(contentsOf: Self.transferStatisticsURL),
           let statistics = PondTransferStatisticsCoding.decode(data) {
            transferStatistics = statistics
        }
        // Created once here so per-file job saves and index
        // checkpoints never pay a createDirectory (REQ-MI-13).
        try? FileManager.default.createDirectory(
            at: Self.appSupportFolder, withIntermediateDirectories: true)
        // REQ-MI-15: a kill mid-job can orphan prefetched
        // originals in the temp cache; clear them on launch.
        // Resume simply re-downloads at most the window.
        PhotoPrefetcher.cleanCache()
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
        // Guard: called from Settings onAppear; assigning an
        // unchanged @Published during a view update warns
        // "Publishing changes from within view updates".
        let status = PhotosService.readWriteStatus()
        if status != photosAuthorization {
            photosAuthorization = status
        }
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
        // Detached drive flips to unavailable before scanning,
        // so no empty-drive scan wipes remote state.
        driveStore.recheck()
        activityMessage = "Scanning Photos…"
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
            let metadata = await Task.detached(priority: .userInitiated) { [weak self] in
                PhotosService.managedPhotoMetadata { count, total in
                    Task { @MainActor in
                        self?.activityMessage =
                            "Scanning Photos… \(count) of \(total)"
                    }
                }
            }.value
            activityMessage = "Checking iCloud… 0 of \(metadata.count)"
            let needsDownload = await PhotosService
                .probeNeedsDownload(
                    localIdentifiers: metadata.map(\.localIdentifier)
                ) { [weak self] done, total in
                    Task { @MainActor in
                        self?.activityMessage =
                            "Checking iCloud… \(done) of \(total)"
                    }
                }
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
                    type: photo.type,
                    needsDownload: needsDownload.contains(
                        photo.localIdentifier))
            }
            photosScanned = true
        }
        activityMessage = connectedInfo?.isManaged == true
            ? "Scanning folders and drive…"
            : "Scanning folders…"
        var input = makeScanInput(
            photosFiles: photosFiles, photosScanned: photosScanned)
        input.onProgress = { [weak self] message in
            Task { @MainActor in
                self?.activityMessage = message
            }
        }
        let result = await Task.detached(priority: .userInitiated) {
            Self.scanAndReconcile(input)
        }.value
        if result.driveUnreachable {
            driveStore.markUnavailable()
        }
        activityMessage = "Updating file list…"
        entries = result.entries
        activityMessage = nil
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
            preservedRemoteEntries: info == nil
                ? PondManagedIndex.remoteOnly(entries) : [],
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
    /// `orderedIDs` is the Managed Files list order (full
    /// filtered+sorted sequence) at action time; the job
    /// processes files in that order (REQ-MI-13). Resume keeps
    /// the order saved in the job.
    func copyToDrive(selectedIDs: Set<String>, orderedIDs: [String] = []) async {
        await transfer(
            selectedIDs: selectedIDs, orderedIDs: orderedIDs,
            action: .copyToDrive)
    }

    /// Move to Drive: Local selections are copied to the drive's
    /// `MyDataPond/` folder and the local original is deleted only
    /// after the copy is verified; Synced selections just have
    /// their local copy deleted. Either way the file ends Remote.
    /// Callers confirm with the user first (files leave the iPhone).
    func moveToDrive(selectedIDs: Set<String>, orderedIDs: [String] = []) async {
        await transfer(
            selectedIDs: selectedIDs, orderedIDs: orderedIDs,
            action: .moveToDrive)
    }

    /// Bring Back from Drive: only Remote selections; copies land
    /// in the iPhone `MyDataPond/YYYY-MM-DD/` folder, the drive copy stays,
    /// and the file becomes Synced.
    func bringBack(selectedIDs: Set<String>, orderedIDs: [String] = []) async {
        await transfer(
            selectedIDs: selectedIDs, orderedIDs: orderedIDs,
            action: .bringBack)
    }

    private func transfer(
        selectedIDs: Set<String>, orderedIDs: [String],
        action: PondTransferAction
    ) async {
        guard !isBusy else { return }
        driveStore.probeConnected()
        // REQ-MI-13: one job at a time. A paused/unfinished job
        // must be resumed or discarded before starting another.
        if let pendingJob {
            errorMessage = "A \(pendingJob.action.label) job is paused with \(pendingJob.remainingFiles) file(s) remaining. Resume or discard it first (banner at the top)."
            return
        }
        let eligible: [PondManagedEntry]
        switch action {
        case .copyToDrive:
            eligible = PondManagedIndex.copyToDriveEligible(
                entries, selectedIDs: selectedIDs, orderedIDs: orderedIDs)
        case .moveToDrive:
            eligible = PondManagedIndex.moveToDriveEligible(
                entries, selectedIDs: selectedIDs, orderedIDs: orderedIDs)
        case .bringBack:
            eligible = PondManagedIndex.bringBackEligible(
                entries, selectedIDs: selectedIDs, orderedIDs: orderedIDs)
        }
        let skipped = selectedIDs.count - eligible.count
        guard !eligible.isEmpty else {
            switch action {
            case .copyToDrive:
                summaryMessage = "Nothing to archive: only Local Offline or Local iCloud files can be archived."
            case .moveToDrive:
                summaryMessage = "Nothing to migrate: only files on this device can be migrated."
            case .bringBack:
                summaryMessage = "Nothing to retrieve: only Drive Only files can be retrieved."
            }
            return
        }
        if action != .bringBack && !isDriveManaged {
            errorMessage = "Connect and manage a drive first."
            return
        }
        if action == .bringBack && !isDriveConnected {
            errorMessage = "Connect the drive to retrieve files from it."
            return
        }
        guard let info = connectedInfo else { return }
        let job = PondTransferJob(
            action: action,
            driveIdentityKey: info.identityKey,
            driveName: info.name,
            items: eligible.map { .init(entryID: $0.id, size: $0.size) },
            skippedUpFront: skipped,
            startedAt: Date())
        await runJob(job)
    }

    // MARK: - Transfer job engine (REQ-MI-13)

    /// Pause after the current file finishes (never mid-file, so
    /// no partial copies). The job stays saved for Resume.
    func pauseTransfer() {
        activeTransfer?.pauseRequested = true
    }

    /// Cancel after the current file finishes. Completed files
    /// are kept; the rest are dropped and the job is deleted.
    func cancelTransfer() {
        activeTransfer?.cancelRequested = true
    }

    /// True when the pending job's drive is the connected one
    /// (managed, for Copy/Move), so Resume can run.
    var canResumePendingJob: Bool {
        guard let pendingJob, let info = connectedInfo,
              info.identityKey == pendingJob.driveIdentityKey
        else { return false }
        return pendingJob.action == .bringBack || info.isManaged
    }

    func resumePendingJob() async {
        guard !isBusy, let job = pendingJob else { return }
        driveStore.recheck()
        guard canResumePendingJob else {
            errorMessage = "Connect \(job.driveName) to resume \(job.action.label)."
            return
        }
        pendingJob = nil
        await runJob(job)
    }

    /// Drop the paused job. Completed files stay completed;
    /// verified Photos copies whose delete never ran stay Synced.
    func discardPendingJob() {
        guard activeTransfer == nil else { return }
        pendingJob = nil
        try? FileManager.default.removeItem(at: Self.transferJobURL)
        // REQ-MI-15: no prefetched originals outlive their job.
        PhotoPrefetcher.cleanCache()
    }

    /// Persist the job after every file (REQ-MI-13 exact
    /// resume). Encode + atomic write run off the main actor;
    /// the caller awaits it, so the saved job is never behind
    /// the file just finished. The job format is unchanged, so
    /// a job paused by an older build resumes here.
    private func saveJob(_ job: PondTransferJob) async {
        let url = Self.transferJobURL
        await Task.detached(priority: .userInitiated) {
            guard let data = try? PondTransferJobCoding.encode(job)
            else { return }
            try? data.write(to: url, options: .atomic)
        }.value
    }

    /// REQ-MI-14/16: persist the last run's phase profile and
    /// fold it into the cumulative statistics, for Settings >
    /// Statistics. Separate files; the job format is untouched.
    private func saveProfile(_ profile: PondTransferProfile) async {
        lastTransferProfile = profile
        transferStatistics.add(profile)
        let statistics = transferStatistics
        let profileURL = Self.transferProfileURL
        let statisticsURL = Self.transferStatisticsURL
        await Task.detached(priority: .utility) {
            if let data = try? PondTransferProfileCoding.encode(profile) {
                try? data.write(to: profileURL, options: .atomic)
            }
            if let data = try? PondTransferStatisticsCoding.encode(statistics) {
                try? data.write(to: statisticsURL, options: .atomic)
            }
        }.value
    }

    /// REQ-MI-16: Reset Statistics — clears the all-time totals
    /// (and so the average); the last session's profile stays.
    func resetStatistics() {
        transferStatistics = PondTransferStatistics()
        let url = Self.transferStatisticsURL
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// REQ-MI-13 performance: the destination folder is created
    /// and listed once per job; names written during the job are
    /// folded into this lowercased cache, so picking a unique
    /// name per file never re-lists a growing folder over USB.
    /// (Files added to the destination by someone else mid-job
    /// are picked up on the next job, or after a failure refresh
    /// in the Photos path.)
    private struct DestinationCache {
        var folder: URL
        var namesLowercased: Set<String>
    }

    private nonisolated static func prepareDestination(
        folder: URL
    ) -> Set<String> {
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        return listDestination(folder: folder)
    }

    private nonisolated static func listDestination(
        folder: URL
    ) -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(
            atPath: folder.path)) ?? []).map { $0.lowercased() })
    }

    /// Run a job file by file. After every file: fold the result
    /// into a working copy of the index, save the job (so a
    /// kill/unplug resumes from the next file), and checkpoint
    /// both indexes every 50 files or 10 seconds and at every
    /// stopping point. The published `entries` and progress card
    /// update at checkpoint / a few times a second, not per
    /// file, so list re-rendering never dominates small-file
    /// transfers (REQ-MI-13). REQ-MI-14 phase timings aggregate
    /// over the run and persist as the last-transfer profile.
    private func runJob(_ initialJob: PondTransferJob) async {
        var job = initialJob
        isBusy = true
        activeTransfer = TransferProgressState(job: job)
        let runStarted = Date()
        var timings = PondTransferPhaseTimings()
        var runFiles = 0
        var runBytes: Int64 = 0
        var rate = PondTransferRate()
        var lastPublish = Date.distantPast
        var currentShown: PondManagedEntry?
        var currentFetching = false
        var prefetchingCount = 0

        // Working copy + ID index: per-file lookup and mutation
        // are O(1), and the published list is only replaced at
        // checkpoints/stopping points. Refresh cannot replace
        // `entries` mid-job (it queues behind isBusy).
        var working = entries
        let indexByID = Dictionary(
            working.enumerated().map { ($1.id, $0) },
            uniquingKeysWith: { first, _ in first })
        let localSources = visibleSources(side: .local)
        // Resolve picked-local bookmarks once per job instead of
        // per file; security scope is held for the run and
        // released on pause/finish (resume re-resolves).
        var resolvedRoots: [String: URL] = [:]
        var accessingRoots: [URL] = []
        for source in localSources {
            guard let bookmark = source.bookmark else { continue }
            var isStale = false
            guard let root = try? URL(
                resolvingBookmarkData: bookmark,
                options: .withoutUI,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale)
            else { continue }
            if root.startAccessingSecurityScopedResource() {
                accessingRoots.append(root)
            }
            resolvedRoots[source.id] = root
        }
        defer {
            for root in accessingRoots {
                root.stopAccessingSecurityScopedResource()
            }
        }

        func publishProgress(force: Bool = false) {
            let now = Date()
            guard force || now.timeIntervalSince(lastPublish) >= 0.25
            else { return }
            lastPublish = now
            if var active = activeTransfer {
                active.job = job
                active.rate = rate
                active.currentEntry = currentShown
                active.currentFetchingFromiCloud = currentFetching
                active.prefetchingCount = prefetchingCount
                activeTransfer = active
            }
        }
        func timedSaveJob() async {
            let started = Date()
            await saveJob(job)
            timings.jobSave += Date().timeIntervalSince(started)
        }
        func timedCheckpoint() async {
            entries = working
            let started = Date()
            await persistIndexes(snapshot: working)
            timings.indexCheckpoint += Date().timeIntervalSince(started)
        }

        await timedSaveJob()

        // A resumed Move may owe Photos deletes from before a
        // pause/kill: flush them first (one system confirmation).
        if !job.pendingPhotoDeletes.isEmpty {
            let started = Date()
            await flushPendingPhotoDeletes(
                &job, working: &working, indexByID: indexByID)
            timings.photosLookup += Date().timeIntervalSince(started)
            publishProgress(force: true)
            await timedSaveJob()
            await timedCheckpoint()
        }

        // Destination folder created + listed once per job.
        var destination: DestinationCache?
        if let folder = destinationFolder(for: job.action) {
            let started = Date()
            let names = await Task.detached(priority: .userInitiated) {
                Self.prepareDestination(folder: folder)
            }.value
            timings.destinationListing += Date().timeIntervalSince(started)
            destination = DestinationCache(
                folder: folder, namesLowercased: names)
        }

        // REQ-MI-15: prefetch upcoming Photos originals (3 at a
        // time) into a temp cache while the writer works in job
        // order, overlapping iCloud download with USB write.
        // Prefetchable = Copy/Move entries whose local copy is a
        // Photos asset that still needs exporting (a Synced
        // Move verifies the existing drive copy instead). Built
        // once per job; eligibility is rechecked at each turn.
        PhotoPrefetcher.cleanCache()
        let prefetcher = PhotoPrefetcher()
        var prefetchAssetIDs: [String: String] = [:]
        if job.action != .bringBack {
            for item in job.remaining {
                guard let index = indexByID[item.entryID] else { continue }
                let entry = working[index]
                guard entry.local?.kind == .photos,
                      let assetID = entry.local?.sourceID,
                      !(job.action == .moveToDrive
                        && (entry.status == .synced || entry.status == .syncedICloud))
                else { continue }
                prefetchAssetIDs[entry.id] = assetID
            }
        }
        let prefetchableIDs = Set(prefetchAssetIDs.keys)

        var sinceCheckpoint = 0
        var lastCheckpoint = Date()
        var cancelledRemaining = 0
        var driveLost = false

        while let item = job.remaining.first {
            if activeTransfer?.cancelRequested == true {
                cancelledRemaining = job.remainingFiles
                break
            }
            if activeTransfer?.pauseRequested == true {
                break
            }
            // Drive unplugged mid-job: auto-pause instead of
            // failing every remaining file. The banner offers
            // Resume when the same drive reconnects.
            if !driveStore.probeConnected()
                || connectedInfo?.identityKey != job.driveIdentityKey {
                driveLost = true
                break
            }
            guard let index = indexByID[item.entryID],
                  job.action.isEligible(working[index])
            else {
                // Vanished or became ineligible while paused.
                let name = indexByID[item.entryID].map { working[$0].name }
                    ?? "A file"
                job.markProcessed(
                    entryID: item.entryID, name: name,
                    outcome: .skipped, now: Date())
                timings.add(prefetcher.discard(entryID: item.entryID))
                publishProgress()
                await timedSaveJob()
                continue
            }
            let entry = working[index]

            // Top up the prefetch window, then take this file's
            // outcome (waiting only if its download is still in
            // flight; the next downloads keep running while it
            // writes). The progress card shows this file — the
            // one being written next — not the ones downloading
            // behind it.
            currentShown = entry
            let started = Date()
            prefetcher.refill(
                remainingIDs: job.remaining.map { $0.entryID },
                prefetchableIDs: prefetchableIDs,
                assetIDs: prefetchAssetIDs)
            // REQ-MI-15: show iCloud fetching in the progress
            // card — current file waiting on its download, and
            // how many upcoming originals are downloading.
            currentFetching = prefetcher.isInFlight(entryID: entry.id)
            prefetchingCount = prefetcher.inFlightCount
            publishProgress(force: true)
            let prefetched = await prefetcher.take(entryID: entry.id)
            currentFetching = false
            prefetchingCount = prefetcher.inFlightCount
            publishProgress(force: true)
            if let prefetched {
                timings.add(prefetched.timings)
            }
            let (result, fileTimings) = await performOne(
                entry, action: job.action,
                destination: &destination,
                localSources: localSources,
                resolvedRoots: resolvedRoots,
                prefetched: prefetched)
            let elapsed = Date().timeIntervalSince(started)
            timings.add(fileTimings)
            currentShown = nil
            rate.record(bytes: entry.size, seconds: elapsed)
            runFiles += 1

            switch result {
            case .success(let success, let pendingDelete):
                applySuccess(
                    success, action: job.action,
                    working: &working, indexByID: indexByID)
                runBytes += entry.size
                if let pendingDelete {
                    job.pendingPhotoDeletes.append(pendingDelete)
                }
                if let note = success.partialNote {
                    job.markProcessed(
                        entryID: entry.id, name: entry.name,
                        outcome: .partial(note: note), now: Date())
                } else {
                    job.markProcessed(
                        entryID: entry.id, name: entry.name,
                        outcome: .done, now: Date())
                }
            case .failure(let message):
                job.markProcessed(
                    entryID: entry.id, name: entry.name,
                    outcome: .failed(message: message), now: Date())
            }
            publishProgress()
            await timedSaveJob()

            sinceCheckpoint += 1
            if sinceCheckpoint >= 50
                || Date().timeIntervalSince(lastCheckpoint) >= 10 {
                await timedCheckpoint()
                publishProgress(force: true)
                sinceCheckpoint = 0
                lastCheckpoint = Date()
            }
        }

        // REQ-MI-15: every stopping point (pause, cancel,
        // unplug, finish) stops the pipeline and deletes the
        // temp cache; Resume re-downloads at most the window.
        timings.add(prefetcher.teardown())

        let paused = (activeTransfer?.pauseRequested == true || driveLost)
            && cancelledRemaining == 0 && !job.remaining.isEmpty
        // Photos deletes flush at every stopping point — pause,
        // cancel, finish — one system confirmation per chunk.
        // Cancelling it leaves those entries Synced (partial).
        if !job.pendingPhotoDeletes.isEmpty {
            let started = Date()
            await flushPendingPhotoDeletes(
                &job, working: &working, indexByID: indexByID)
            timings.photosLookup += Date().timeIntervalSince(started)
            publishProgress(force: true)
            await timedSaveJob()
        }
        await timedCheckpoint()
        let profile = PondTransferProfile(
            action: job.action,
            startedAt: runStarted,
            endedAt: Date(),
            files: runFiles,
            bytes: runBytes,
            timings: timings)
        await saveProfile(profile)
        activeTransfer = nil
        isBusy = false

        if paused {
            pendingJob = job
            await saveJob(job)
        } else {
            pendingJob = nil
            try? FileManager.default.removeItem(at: Self.transferJobURL)
            summaryMessage = job.summary(cancelledRemaining: cancelledRemaining)
                + "\n\n" + profile.summaryText
                + "\n" + profile.breakdownText
        }
        if refreshPending {
            refreshPending = false
            await refresh()
        }
    }

    /// Where new copies land for an action: the dated
    /// subfolder `MyDataPond/YYYY-MM-DD/` (by transfer date)
    /// on the drive for Archive/Migrate, on this device for
    /// Retrieve — same layout both sides.
    private func destinationFolder(
        for action: PondTransferAction
    ) -> URL? {
        let dateFolder = PondDateFolder.name(for: Date())
        switch action {
        case .copyToDrive, .moveToDrive:
            return connectedInfo?.root
                .appendingPathComponent("MyDataPond", isDirectory: true)
                .appendingPathComponent(dateFolder, isDirectory: true)
        case .bringBack:
            return driveStore.localRoot
                .appendingPathComponent(dateFolder, isDirectory: true)
        }
    }

    /// Fold one file's success into the working index. A
    /// completed Move clears the local location entirely (nil,
    /// not not-present): the entry is Remote, and a rescan that
    /// no longer finds the local file must not mark it Missing
    /// or resurrect it (REQ-MI-4).
    private func applySuccess(
        _ success: TransferSuccess,
        action: PondTransferAction,
        working: inout [PondManagedEntry],
        indexByID: [String: Int]
    ) {
        guard let index = indexByID[success.entryID] else { return }
        if let location = success.location {
            working[index].setLocation(
                location,
                on: action == .bringBack ? .local : .remote)
        }
        if success.clearLocal {
            working[index].local = nil
        }
        if let hash = success.sha256 {
            working[index].sha256 = hash
        }
        working[index].updatedAt = Date()
    }

    /// Delete verified Photos assets in one PhotoKit request.
    /// Success clears their local locations (Remote); cancelling
    /// the system confirmation marks them partial (Synced).
    private func flushPendingPhotoDeletes(
        _ job: inout PondTransferJob,
        working: inout [PondManagedEntry],
        indexByID: [String: Int]
    ) async {
        let pending = job.pendingPhotoDeletes
        guard !pending.isEmpty else { return }
        let deleted = await PhotosService.deleteAssets(
            localIdentifiers: pending.map { $0.assetID })
        job.pendingPhotoDeletes = []
        for item in pending {
            guard let index = indexByID[item.entryID] else { continue }
            if deleted {
                working[index].local = nil
                working[index].updatedAt = Date()
            } else {
                // It was counted done when its copy verified;
                // reclassify as partial now the delete is known
                // to have been cancelled.
                job.doneCount = max(0, job.doneCount - 1)
                job.partialCount += 1
                if job.partialDetails.count < PondTransferJob.maxKeptDetails {
                    job.partialDetails.append(
                        "\(working[index].name): the Photos delete was cancelled, so the item stays in Photos")
                }
            }
        }
        job.updatedAt = Date()
    }

    private enum OneResult {
        case success(TransferSuccess, pendingDelete: PondPendingPhotoDelete?)
        case failure(String)
    }

    /// One file's transfer: Photos assets through PhotoKit,
    /// everything else as a detached file copy. Returns the
    /// result plus REQ-MI-14 phase timings, and folds written
    /// names into the destination cache.
    private func performOne(
        _ entry: PondManagedEntry,
        action: PondTransferAction,
        destination: inout DestinationCache?,
        localSources: [PickedSource],
        resolvedRoots: [String: URL],
        prefetched: PrefetchOutcome? = nil
    ) async -> (OneResult, PondTransferPhaseTimings) {
        if action != .bringBack, entry.local?.kind == .photos {
            return await performPhotosOne(
                entry, action: action, destination: &destination,
                prefetched: prefetched)
        }
        let input = TransferInput(
            entries: [entry],
            action: action,
            localRoot: driveStore.localRoot,
            driveRoot: connectedInfo?.root,
            localSources: localSources,
            destinationFolder: destination?.folder,
            destinationNamesLowercased: destination?.namesLowercased ?? [],
            resolvedLocalRoots: resolvedRoots)
        let outcome = await Task.detached(priority: .userInitiated) {
            Self.performTransfer(input)
        }.value
        if let success = outcome.successes.first {
            if let location = success.location {
                destination?.namesLowercased.insert(
                    location.relativePath.lowercased())
            }
            return (.success(success, pendingDelete: nil), outcome.timings)
        }
        let failure = outcome.failures.first
        if let attempted = failure?.attemptedName {
            // A partial copy may hold this name; never reuse it
            // within this job.
            destination?.namesLowercased.insert(attempted.lowercased())
        }
        return (
            .failure(failure?.message ?? "The copy did not finish."),
            outcome.timings)
    }

    /// Checkpoint both indexes (compact JSON, REQ-MI-13).
    /// Encode + writes run off the main actor; the drive write
    /// is part of the index-checkpoint phase timing.
    private func persistIndexes(snapshot: [PondManagedEntry]) async {
        let localURL = Self.localIndexURL
        let driveURL: URL? = if let info = connectedInfo, info.isManaged {
            info.root
                .appendingPathComponent(PondManagedDrive.folderName, isDirectory: true)
                .appendingPathComponent(PondManagedIndexFile.fileName)
        } else {
            nil
        }
        await Task.detached(priority: .userInitiated) {
            // REQ-MI-1: each index stores only its own side.
            let localFile = PondManagedIndexFile(
                updatedAt: Date(),
                entries: PondManagedIndex.localOnly(snapshot))
            if let data = try? PondManagedIndex.encode(localFile) {
                try? data.write(to: localURL, options: .atomic)
            }
            if let driveURL,
               DriveStore.isReachable(
                   root: driveURL.deletingLastPathComponent()
                       .deletingLastPathComponent()) {
                let driveFile = PondManagedIndexFile(
                    updatedAt: Date(),
                    entries: PondManagedIndex.remoteOnly(snapshot))
                if let data = try? PondManagedIndex.encode(driveFile) {
                    try? data.write(to: driveURL, options: .atomic)
                }
            }
        }.value
    }

    // MARK: - Photos transfer (REQ-MI-10, REQ-MI-13)

    /// Copy/Move to Drive for one entry whose local copy is a
    /// Photos asset. Copy exports the original (plus Live Photo
    /// paired video) into the drive's `MyDataPond/` and the
    /// entry becomes Synced — no hash read-back, since nothing
    /// is deleted (REQ-MI-13). Move verifies the drive copy
    /// (size + one SHA-256 read, off the main actor), then
    /// returns the asset as a pending delete — the caller
    /// batches deletes at stopping points (one system
    /// confirmation per chunk; cancelling leaves entries
    /// Synced, nothing lost). A Synced Photos Move verifies the
    /// existing drive copy first. With REQ-MI-15 the original
    /// usually arrives prefetched in the temp cache and is
    /// moved to the drive here; without a prefetch outcome it
    /// exports directly as before. A prefetch failure becomes
    /// this file's failure, counted once.
    private func performPhotosOne(
        _ entry: PondManagedEntry,
        action: PondTransferAction,
        destination: inout DestinationCache?,
        prefetched: PrefetchOutcome? = nil
    ) async -> (OneResult, PondTransferPhaseTimings) {
        var timings = PondTransferPhaseTimings()
        guard let driveRoot = connectedInfo?.root,
              let destinationFolder = destination?.folder
        else {
            return (.failure("Connect and manage a drive first."), timings)
        }
        guard let assetID = entry.local?.sourceID else {
            return (.failure("That item is no longer in Photos."), timings)
        }
        do {
            if action == .moveToDrive && (entry.status == .synced || entry.status == .syncedICloud) {
                guard let remote = entry.remote else {
                    throw PondError.message("No copy on the drive.")
                }
                let remoteURL = URL(fileURLWithPath: PondPath.resolved(
                    root: (remote.kind == .managedFolder
                        ? destinationFolder.deletingLastPathComponent()
                        : driveRoot).path,
                    relativePath: remote.relativePath))
                let started = Date()
                let hash = try await Task.detached(priority: .userInitiated) {
                    try Self.verifyCopy(at: remoteURL, entry: entry)
                }.value
                timings.hashVerify += Date().timeIntervalSince(started)
                return (
                    .success(
                        TransferSuccess(
                            entryID: entry.id, name: entry.name, location: nil,
                            clearLocal: false, sha256: hash ?? entry.sha256,
                            partialNote: nil),
                        pendingDelete: PondPendingPhotoDelete(
                            entryID: entry.id, assetID: assetID)),
                    timings)
            }
            // Already on the drive with same name+size: adopt
            // it instead of copying a duplicate.
            let existingURL = destinationFolder
                .appendingPathComponent(entry.name)
            if entry.size > 0,
               let existingSize = (try? existingURL.resourceValues(
                   forKeys: [.fileSizeKey]))?.fileSize,
               Int64(existingSize) == entry.size {
                let location = PondManagedLocation(
                    kind: .managedFolder, rootName: "MyDataPond",
                    relativePath: "\(destinationFolder.lastPathComponent)/\(entry.name)")
                if action == .moveToDrive {
                    return (
                        .success(
                            TransferSuccess(
                                entryID: entry.id, name: entry.name,
                                location: location, clearLocal: false,
                                sha256: entry.sha256, partialNote: nil),
                            pendingDelete: PondPendingPhotoDelete(
                                entryID: entry.id, assetID: assetID)),
                        timings)
                }
                return (
                    .success(
                        TransferSuccess(
                            entryID: entry.id, name: entry.name,
                            location: location, clearLocal: false,
                            sha256: nil, partialNote: nil),
                        pendingDelete: nil),
                    timings)
            }
            // The primary file's destination name, however the
            // original got here: moved from the prefetch cache
            // (REQ-MI-15) or exported straight to the drive.
            let primaryName: String
            if let prefetched {
                switch prefetched {
                case .failure(let message, _):
                    // Nothing was written to the drive; this is
                    // the file's one counted failure.
                    return (.failure(message), timings)
                case .success(let photo, _, _):
                    do {
                        primaryName = try await movePrefetched(
                            photo,
                            destinationFolder: destinationFolder,
                            destination: &destination,
                            timings: &timings)
                    } catch {
                        try? FileManager.default.removeItem(
                            at: photo.folder)
                        return (
                            .failure(error.localizedDescription),
                            timings)
                    }
                    try? FileManager.default.removeItem(at: photo.folder)
                }
            } else {
                let exported = try await PhotosService.exportAsset(
                    localIdentifier: assetID,
                    toFolder: destinationFolder,
                    existingLowercased: destination?.namesLowercased ?? [])
                timings.photosLookup += exported.lookupSeconds
                timings.copyWrite += exported.writeSeconds
                for name in exported.writtenNames {
                    destination?.namesLowercased.insert(name.lowercased())
                }
                primaryName = exported.primaryName
            }
            let primaryURL = destinationFolder
                .appendingPathComponent(primaryName)
            let location = PondManagedLocation(
                kind: .managedFolder, rootName: "MyDataPond",
                relativePath: "\(destinationFolder.lastPathComponent)/\(primaryName)")
            guard action == .moveToDrive else {
                return (
                    .success(
                        TransferSuccess(
                            entryID: entry.id, name: entry.name,
                            location: location, clearLocal: false,
                            sha256: nil, partialNote: nil),
                        pendingDelete: nil),
                    timings)
            }
            // Move: verify before the asset may be deleted. One
            // hash read of the drive copy (the old code read it
            // twice: hash, then verify against that same hash).
            let started = Date()
            let verifiedHash: String?
            do {
                verifiedHash = try await Task.detached(
                    priority: .userInitiated
                ) {
                    try Self.verifyCopy(
                        at: primaryURL, entry: entry,
                        expectedHash: entry.sha256)
                }.value
            } catch {
                timings.hashVerify += Date().timeIntervalSince(started)
                return (
                    .success(
                        TransferSuccess(
                            entryID: entry.id, name: entry.name,
                            location: location, clearLocal: false,
                            sha256: nil,
                            partialNote: "drive copy could not be verified (\(error.localizedDescription)), so the Photos item was kept"),
                        pendingDelete: nil),
                    timings)
            }
            timings.hashVerify += Date().timeIntervalSince(started)
            return (
                .success(
                    TransferSuccess(
                        entryID: entry.id, name: entry.name,
                        location: location, clearLocal: false,
                        sha256: verifiedHash, partialNote: nil),
                    pendingDelete: PondPendingPhotoDelete(
                        entryID: entry.id, assetID: assetID)),
                timings)
        } catch {
            // A failed export may have written a partial file
            // under a name the cache does not know; refresh the
            // listing once so later files do not collide with it.
            if let folder = destination?.folder {
                let started = Date()
                destination?.namesLowercased = await Task.detached(
                    priority: .userInitiated
                ) {
                    Self.listDestination(folder: folder)
                }.value
                timings.destinationListing += Date().timeIntervalSince(started)
            }
            return (.failure(error.localizedDescription), timings)
        }
    }

    /// REQ-MI-15: move a prefetched original (plus paired
    /// video) from the temp cache to the drive. Destination
    /// names are assigned here, serially, against the cached
    /// listing — parallel downloads never touch it — and
    /// reserved in the cache before the move, so a failed move
    /// cannot make a later file collide with a partial copy.
    /// The paired video keeps the primary's destination base
    /// name, as in a direct export. Returns the primary's
    /// destination name; the move itself is the copy/write
    /// phase (the download was profiled as prefetch).
    private func movePrefetched(
        _ photo: PrefetchedPhoto,
        destinationFolder: URL,
        destination: inout DestinationCache?,
        timings: inout PondTransferPhaseTimings
    ) async throws -> String {
        var moves: [(source: URL, destinationName: String)] = []
        var primaryDestinationName = ""
        for (offset, name) in photo.writtenNames.enumerated() {
            let wanted: String
            if offset == 0 {
                wanted = name
            } else {
                let ext = (name as NSString).pathExtension
                let base = (primaryDestinationName as NSString)
                    .deletingPathExtension
                wanted = ext.isEmpty ? name : "\(base).\(ext)"
            }
            let destinationName = PondNaming.uniqueName(
                for: wanted, isDirectory: false,
                existingLowercased: destination?.namesLowercased ?? [])
            destination?.namesLowercased.insert(
                destinationName.lowercased())
            if offset == 0 {
                primaryDestinationName = destinationName
            }
            moves.append((
                source: photo.folder.appendingPathComponent(name),
                destinationName: destinationName))
        }
        guard !primaryDestinationName.isEmpty else {
            throw PondError.message("That item has no original file to copy.")
        }
        let started = Date()
        do {
            try await Task.detached(priority: .userInitiated) {
                for move in moves {
                    try FileManager.default.moveItem(
                        at: move.source,
                        to: destinationFolder.appendingPathComponent(
                            move.destinationName))
                }
            }.value
        } catch {
            timings.copyWrite += Date().timeIntervalSince(started)
            throw error
        }
        timings.copyWrite += Date().timeIntervalSince(started)
        return primaryDestinationName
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
            localIdentifier: assetID, toFolder: folder, existingLowercased: [])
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
                throw PondError.message("That folder is used by My Data Pond itself and cannot be added.")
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
    /// Delete whichever copies exist for the selected entries:
    /// local copy, drive copy, or both (Synced). Photos assets
    /// delete in one PhotoKit request. Entries with no copies
    /// left are removed; indexes are rewritten split by side.
    /// Duplicate groups: distinct entries, same size, same
    /// content hash. Archived phone+drive pair is one entry,
    /// never a duplicate. iCloud originals skipped (no download).
    func findDuplicates() async {
        guard !isBusy else { return }
        isBusy = true
        activityMessage = "Finding duplicates…"
        let bySize = Dictionary(grouping: entries.filter {
            $0.size > 0 && $0.needsDownload != true
                && ($0.localPresent || $0.remotePresent)
        }, by: \.size).filter { $0.value.count > 1 }
        var groups: [[PondManagedEntry]] = []
        var done = 0
        let total = bySize.values.reduce(0) { $0 + $1.count }
        for (_, candidates) in bySize {
            var byHash: [String: [PondManagedEntry]] = [:]
            for entry in candidates {
                done += 1
                activityMessage =
                    "Finding duplicates… \(done) of \(total)"
                if let hash = await hash(of: entry) {
                    byHash[hash, default: []].append(entry)
                }
            }
            for (_, group) in byHash where group.count > 1 {
                groups.append(group.sorted {
                    ($0.created ?? $0.modified)
                        < ($1.created ?? $1.modified)
                })
            }
        }
        duplicateGroups = groups.sorted {
            ($0.first?.name ?? "") < ($1.first?.name ?? "")
        }
        activityMessage = nil
        isBusy = false
    }

    private func hash(of entry: PondManagedEntry) async -> String? {
        if let hash = entry.sha256 { return hash }
        // Prefer a file copy; Photos exports to temp.
        for side in [PondManagedSide.local, .remote] {
            guard let location = entry.location(on: side),
                  location.present, location.kind != .photos,
                  let resolved = resolve(location: location, side: side)
            else { continue }
            let hash = Self.sha256Hex(of: resolved.url)
            resolved.accessing?.stopAccessingSecurityScopedResource()
            if let hash { return hash }
        }
        if entry.local?.kind == .photos,
           let id = entry.local?.sourceID {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "pond-dup-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            if let exported = try? await PhotosService.exportAsset(
                localIdentifier: id, toFolder: folder,
                existingLowercased: []) {
                return Self.sha256Hex(
                    of: folder.appendingPathComponent(
                        exported.primaryName))
            }
        }
        return nil
    }

    /// Keep oldest in each group, delete extras everywhere.
    func mergeDuplicates(groups: [[PondManagedEntry]]) async {
        let extraIDs = Set(groups.flatMap { $0.dropFirst().map(\.id) })
        guard !extraIDs.isEmpty else { return }
        await deleteSelected(selectedIDs: extraIDs, scope: .both)
        duplicateGroups.removeAll { group in
            groups.contains { $0.first?.id == group.first?.id }
        }
    }

    func deleteSelected(selectedIDs: Set<String>, scope: PondDeleteScope) async {
        guard !isBusy else { return }
        let targets = entries.filter {
            selectedIDs.contains($0.id)
                && ($0.localPresent || $0.remotePresent)
        }
        guard !targets.isEmpty else { return }
        isBusy = true
        var working = entries
        var failures = 0

        // Photos assets first, one system confirmation.
        let photoIDs = targets.compactMap { entry -> String? in
            guard scope != .drive, entry.localPresent,
                  entry.local?.kind == .photos
            else { return nil }
            return entry.local?.sourceID
        }
        var photosDeleted = true
        if !photoIDs.isEmpty {
            photosDeleted = await PhotosService.deleteAssets(
                localIdentifiers: photoIDs)
        }

        for target in targets {
            if scope != .device, let paired = target.pairedRemote,
               let resolved = resolve(location: paired, side: .remote) {
                try? FileManager.default.removeItem(at: resolved.url)
                resolved.accessing?.stopAccessingSecurityScopedResource()
            }
            guard let index = working.firstIndex(
                where: { $0.id == target.id }) else { continue }
            for side in scope == .device
                ? [PondManagedSide.local]
                : scope == .drive
                    ? [PondManagedSide.remote]
                    : [PondManagedSide.local, .remote] {
                guard let location = target.location(on: side),
                      location.present else { continue }
                if location.kind == .photos {
                    if photosDeleted {
                        working[index].setLocation(nil, on: side)
                    } else {
                        failures += 1
                    }
                    continue
                }
                guard let resolved = resolve(
                    location: location, side: side) else {
                    failures += 1
                    continue
                }
                do {
                    try FileManager.default.removeItem(at: resolved.url)
                    working[index].setLocation(nil, on: side)
                } catch {
                    failures += 1
                }
                resolved.accessing?.stopAccessingSecurityScopedResource()
            }
        }
        working.removeAll {
            $0.local == nil && $0.remote == nil
        }
        entries = working
        await persistIndexes(snapshot: working)
        isBusy = false
        if failures > 0 {
            errorMessage = "Could not delete \(failures) file(s)."
        }
    }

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
            return (URL(fileURLWithPath: PondPath.resolved(root: driveStore.localRoot.path, relativePath: location.relativePath)), nil)
        case (.remote, .managedFolder):
            guard let root = connectedInfo?.root else { return nil }
            let accessing = root.startAccessingSecurityScopedResource() ? root : nil
            return (URL(fileURLWithPath: PondPath.resolved(
                root: root.appendingPathComponent("MyDataPond", isDirectory: true).path,
                relativePath: location.relativePath)), accessing)
        case (.remote, .pickedFolder), (.remote, .pickedFile):
            guard let root = connectedInfo?.root else { return nil }
            let accessing = root.startAccessingSecurityScopedResource() ? root : nil
            return (URL(fileURLWithPath: PondPath.resolved(root: root.path, relativePath: location.relativePath)), accessing)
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
                : URL(fileURLWithPath: PondPath.resolved(root: root.path, relativePath: location.relativePath))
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

    private static var transferJobURL: URL {
        appSupportFolder.appendingPathComponent(PondTransferJob.fileName)
    }

    private static var transferProfileURL: URL {
        appSupportFolder.appendingPathComponent(PondTransferProfile.fileName)
    }

    private static var transferStatisticsURL: URL {
        appSupportFolder.appendingPathComponent(PondTransferStatistics.fileName)
    }

    private nonisolated static func isPath(_ path: String, inside root: String) -> Bool {
        PondPath.isInside(path: path, root: root)
    }

    private nonisolated static func relativePath(of path: String, inside root: String) -> String? {
        PondPath.relative(path: path, inside: root)
    }
}

// MARK: - Background work (nonisolated, Sendable inputs/outputs)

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
    /// Last known remote entries, kept while the drive is
    /// detached so Archived state survives a local refresh.
    var preservedRemoteEntries: [PondManagedEntry]
    var localIndexURL: URL
    var driveIndexURL: URL?
    var now: Date
    var onProgress: (@Sendable (String) -> Void)?
}

private struct ScanOutcome: Sendable {
    var entries: [PondManagedEntry]
    var errorMessage: String?
    var driveUnreachable = false
}

private struct TransferInput: Sendable {
    var entries: [PondManagedEntry]
    var action: PondTransferAction
    var localRoot: URL
    var driveRoot: URL?
    var localSources: [PickedSource]
    /// REQ-MI-13: destination folder + its cached lowercased
    /// listing, prepared once per job by the caller.
    var destinationFolder: URL?
    var destinationNamesLowercased: Set<String>
    /// Picked-local roots resolved once per job (security scope
    /// held by the caller for the run).
    var resolvedLocalRoots: [String: URL]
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
    /// Destination name a failed copy may have partially
    /// written; the caller keeps it out of reuse this job.
    var attemptedName: String? = nil
}

private struct TransferOutcome: Sendable {
    var successes: [TransferSuccess]
    var failures: [TransferFailure]
    var timings = PondTransferPhaseTimings()
}

extension ManagedIndexStore {
    /// Move loose files in MyDataPond/ into YYYY-MM-DD/
    /// folders by modified date. Subfolders untouched.
    fileprivate nonisolated static func migrateToDateFolders(
        managedFolder: URL
    ) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: managedFolder,
            includingPropertiesForKeys: [
                .isDirectoryKey, .contentModificationDateKey])
        else { return }
        for item in items {
            let values = try? item.resourceValues(forKeys: [
                .isDirectoryKey, .contentModificationDateKey])
            guard values?.isDirectory != true,
                  !item.lastPathComponent.hasPrefix(".")
            else { continue }
            let date = values?.contentModificationDate ?? Date()
            let folder = managedFolder.appendingPathComponent(
                PondDateFolder.name(for: date), isDirectory: true)
            try? fm.createDirectory(
                at: folder, withIntermediateDirectories: true)
            var destination = folder.appendingPathComponent(
                item.lastPathComponent)
            if fm.fileExists(atPath: destination.path) {
                // Same name+size already archived: loose copy
                // is a duplicate, delete instead of renaming.
                let looseSize = (try? item.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize
                let destSize = (try? destination.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize
                if let looseSize, looseSize == destSize {
                    try? fm.removeItem(at: item)
                    continue
                }
                let base = (item.lastPathComponent as NSString)
                    .deletingPathExtension
                let ext = (item.lastPathComponent as NSString)
                    .pathExtension
                var counter = 2
                repeat {
                    let name = ext.isEmpty
                        ? "\(base) \(counter)"
                        : "\(base) \(counter).\(ext)"
                    destination = folder.appendingPathComponent(name)
                    counter += 1
                } while fm.fileExists(atPath: destination.path)
            }
            try? fm.moveItem(at: item, to: destination)
        }
        // Delete unique-named extras ("name 2.ext") left by
        // migration collisions, in the managed folder and its
        // date subfolders. Same name+size original beside it
        // in the same folder is the keeper.
        var physical: [(path: String, size: Int64)] = []
        var foldersToCheck = [managedFolder]
        if let subs = try? fm.contentsOfDirectory(
            at: managedFolder,
            includingPropertiesForKeys: [.isDirectoryKey]) {
            foldersToCheck += subs.filter {
                (try? $0.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
        }
        for folder in foldersToCheck {
            let prefix = folder == managedFolder
                ? "" : folder.lastPathComponent + "/"
            guard let files = try? fm.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [
                    .isDirectoryKey, .fileSizeKey])
            else { continue }
            for file in files {
                let values = try? file.resourceValues(
                    forKeys: [.isDirectoryKey, .fileSizeKey])
                guard values?.isDirectory != true,
                      let size = values?.fileSize else { continue }
                physical.append((
                    path: prefix + file.lastPathComponent,
                    size: Int64(size)))
            }
        }
        for extra in PondManagedIndex.uniqueNamedExtraPaths(
            files: physical) {
            try? fm.removeItem(
                at: managedFolder.appendingPathComponent(extra))
        }
        // Remove empty date folders left behind.
        if let folders = try? fm.contentsOfDirectory(
            at: managedFolder,
            includingPropertiesForKeys: [.isDirectoryKey]) {
            for folder in folders {
                let isDir = (try? folder.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true
                guard isDir,
                      PondDateFolder.isDateFolderName(
                        folder.lastPathComponent),
                      (try? fm.contentsOfDirectory(
                        atPath: folder.path))?.isEmpty == true
                else { continue }
                try? fm.removeItem(at: folder)
            }
        }
    }

    fileprivate nonisolated static func scanAndReconcile(_ input: ScanInput) -> ScanOutcome {
        // Load both indexes and merge (REQ-MI-6).
        let driveReachable = input.driveRoot.map {
            DriveStore.isReachable(root: $0)
        } ?? false
        let effectiveDriveRoot = driveReachable ? input.driveRoot : nil
        let localEntries = loadIndex(at: input.localIndexURL)
        let driveEntries = effectiveDriveRoot != nil
            ? (input.driveIndexURL.map { loadIndex(at: $0) } ?? [])
            : input.preservedRemoteEntries
        let merged = PondManagedIndex.merge(local: localEntries, remote: driveEntries)

        // Loose files in the device MyDataPond/ root (e.g.
        // retrieved before dated folders) move into
        // YYYY-MM-DD/ by modified date, mirroring the drive;
        // the scan below then indexes the new locations.
        migrateToDateFolders(managedFolder: input.localRoot)
        var scannedLocal = scanFolder(
            root: input.localRoot, side: .local,
            kind: .managedFolder, sourceID: nil, rootName: "MyDataPond",
            relativeBase: nil,
            onProgress: input.onProgress.map { report in
                { count, folder in
                    report("Scanning folders… \(count) files · \(folder)")
                }
            })
        for source in input.localSources {
            scannedLocal += scanPickedLocal(
                source, onProgress: input.onProgress)
        }
        // REQ-MI-10: Photos assets are indexed in place.
        scannedLocal += input.photosFiles
        scannedLocal = dedupe(scannedLocal)

        var scannedRemote: [PondScannedFile] = []
        if let driveRoot = effectiveDriveRoot {
            let managedFolder = driveRoot.appendingPathComponent("MyDataPond", isDirectory: true)
            migrateToDateFolders(managedFolder: managedFolder)
            scannedRemote += scanFolder(
                root: managedFolder, side: .remote,
                kind: .managedFolder, sourceID: nil, rootName: "MyDataPond",
                relativeBase: nil,
                onProgress: input.onProgress.map { report in
                    { count, folder in
                        report("Scanning drive… \(count) files · \(folder)")
                    }
                })
            for source in input.remoteSources {
                scannedRemote += scanPickedRemote(
                    source, driveRoot: driveRoot,
                    driveName: input.driveName,
                    onProgress: input.onProgress)
            }
            scannedRemote = dedupe(scannedRemote)
        }

        let reconciled = PondManagedIndex.reconcile(
            entries: merged,
            scannedLocal: scannedLocal,
            scannedRemote: scannedRemote,
            remoteScanned: effectiveDriveRoot != nil,
            activeSourceIDs: input.activeSourceIDs,
            disabledSourceIDs: input.disabledSourceIDs,
            photosManaged: input.photosManaged,
            photosScanned: input.photosScanned,
            now: input.now,
            onProgress: input.onProgress.map { report in
                { done, total in
                    report("Updating file list… \(done) of \(total)")
                }
            })
        // Merge duplicate drive copies and delete the extra
        // physical files from the drive managed folder.
        let (entries, orphanPaths) =
            PondManagedIndex.mergeDuplicateRemoteCopies(reconciled)
        if let driveRoot = effectiveDriveRoot {
            let managedFolder = driveRoot.appendingPathComponent(
                "MyDataPond", isDirectory: true)
            for path in orphanPaths {
                try? FileManager.default.removeItem(
                    at: managedFolder.appendingPathComponent(path))
            }
        }

        // Write both indexes back (REQ-MI-1/REQ-MI-6), each
        // storing only its own side; Synced is derived by
        // merging them at load.
        var errorMessage: String?
        let localFile = PondManagedIndexFile(
            updatedAt: input.now,
            entries: PondManagedIndex.localOnly(entries))
        if let data = try? PondManagedIndex.encode(localFile) {
            do {
                try FileManager.default.createDirectory(
                    at: input.localIndexURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try data.write(to: input.localIndexURL, options: .atomic)
            } catch {
                errorMessage = "Could not save the file list on this device: \(error.localizedDescription)"
            }
        }
        var driveUnreachable = input.driveRoot != nil && !driveReachable
        if let driveIndexURL = input.driveIndexURL,
           effectiveDriveRoot != nil {
            let driveFile = PondManagedIndexFile(
                updatedAt: input.now,
                entries: PondManagedIndex.remoteOnly(entries))
            if let data = try? PondManagedIndex.encode(driveFile) {
                do {
                    try data.write(to: driveIndexURL, options: .atomic)
                } catch {
                    // Detached mid-scan: skip silently and flip
                    // to unavailable; a reachable drive's real
                    // write failure still alerts.
                    if let root = input.driveRoot,
                       !DriveStore.isReachable(root: root) {
                        driveUnreachable = true
                    } else {
                        errorMessage = "Could not save the file list on the drive: \(error.localizedDescription)"
                    }
                }
            }
        }
        return ScanOutcome(
            entries: entries, errorMessage: errorMessage,
            driveUnreachable: driveUnreachable)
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
        relativeBase: String?,
        onProgress: ((Int, String) -> Void)? = nil
    ) -> [PondScannedFile] {
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .fileSizeKey,
            .creationDateKey, .contentModificationDateKey, .contentAccessDateKey,
        ]
        onProgress?(0, rootName)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var results: [PondScannedFile] = []
        for case let url as URL in enumerator {
            if PondManagedDrive.isManagedFolderName(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory ?? false { continue }
            var relative = PondPath.relative(
                path: url.path, inside: root.path)
                ?? PondPath.relative(
                    path: url.resolvingSymlinksInPath().path,
                    inside: root.resolvingSymlinksInPath().path)
                ?? url.lastPathComponent
            if let relativeBase, !relativeBase.isEmpty {
                relative = relativeBase + "/" + relative
            }
            if results.count % 50 == 0 {
                let folder = (relative as NSString)
                    .deletingLastPathComponent
                onProgress?(
                    results.count,
                    folder.isEmpty ? rootName : folder)
            }
            results.append(scannedFile(
                url: url, values: values, side: side,
                location: PondManagedLocation(
                    kind: kind, sourceID: sourceID,
                    rootName: rootName, relativePath: relative)))
        }
        return results
    }

    fileprivate nonisolated static func scanPickedLocal(
        _ source: PickedSource,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) -> [PondScannedFile] {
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
                rootName: source.displayName, relativeBase: nil,
                onProgress: onProgress.map { report in
                    { count, folder in
                        report("Scanning folders… \(count) files · \(folder)")
                    }
                })
        }
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let values = try? root.resourceValues(forKeys: [
            .fileSizeKey, .creationDateKey, .contentModificationDateKey, .contentAccessDateKey, .contentAccessDateKey,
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
        driveName: String,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) -> [PondScannedFile] {
        guard let relative = source.relativePath else { return [] }
        let root = driveRoot.appendingPathComponent(relative)
        if source.isDirectory {
            return scanFolder(
                root: root, side: .remote,
                kind: .pickedFolder, sourceID: source.id,
                rootName: driveName, relativeBase: relative,
                onProgress: onProgress.map { report in
                    { count, folder in
                        report("Scanning drive… \(count) files · \(folder)")
                    }
                })
        }
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let values = try? root.resourceValues(forKeys: [
            .fileSizeKey, .creationDateKey, .contentModificationDateKey, .contentAccessDateKey, .contentAccessDateKey,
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
            accessed: values?.contentAccessDate,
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
        var outcome = TransferOutcome(successes: [], failures: [])
        guard let destinationFolder = input.destinationFolder else {
            outcome.failures = input.entries.map {
                TransferFailure(name: $0.name, message: "Destination is not available.")
            }
            return outcome
        }
        // The destination folder was created and listed once
        // per job by the caller (REQ-MI-13); names written here
        // join the local copy of the cache so a multi-entry
        // input cannot collide with itself.
        var namesLowercased = input.destinationNamesLowercased
        for entry in input.entries {
            let result = performTransfer(
                entry, input: input,
                destinationFolder: destinationFolder,
                namesLowercased: namesLowercased)
            outcome.timings.add(result.timings)
            switch result.outcome {
            case .success(let success):
                if let location = success.location {
                    namesLowercased.insert(
                        (location.relativePath as NSString)
                            .lastPathComponent.lowercased())
                }
                outcome.successes.append(success)
            case .failure(let failure):
                if let attempted = failure.attemptedName {
                    namesLowercased.insert(attempted.lowercased())
                }
                outcome.failures.append(failure)
            }
        }
        return outcome
    }

    fileprivate enum OneFileOutcome {
        case success(TransferSuccess)
        case failure(TransferFailure)
    }

    /// One file's Copy / Move / Bring Back (REQ-MI-4, REQ-MI-13).
    /// Copy and Bring Back never hash: nothing is deleted, so a
    /// full read-back would only double the USB traffic, and
    /// identity matches by name+size+modified. A Move deletes
    /// the local copy only after the drive copy verifies (size
    /// + SHA-256: local source hashed once, drive copy read
    /// once); if that delete fails, the result is a partial
    /// success — Synced, not lost.
    fileprivate nonisolated static func performTransfer(
        _ entry: PondManagedEntry,
        input: TransferInput,
        destinationFolder: URL,
        namesLowercased: Set<String>
    ) -> (outcome: OneFileOutcome, timings: PondTransferPhaseTimings) {
        var timings = PondTransferPhaseTimings()
        do {
            // Synced Move: the drive copy already exists. Hash
            // the local source once and verify the drive copy
            // against it before deleting the local copy.
            if input.action == .moveToDrive && (entry.status == .synced || entry.status == .syncedICloud) {
                let (remoteURL, remoteAccessing) = try sourceURL(
                    for: entry, action: .bringBack, input: input)
                defer {
                    if let remoteAccessing { remoteAccessing.stopAccessingSecurityScopedResource() }
                }
                let (localURL, localAccessing) = try sourceURL(
                    for: entry, action: .copyToDrive, input: input)
                defer {
                    if let localAccessing { localAccessing.stopAccessingSecurityScopedResource() }
                }
                var started = Date()
                let localHash = sha256Hex(of: localURL)
                let verifiedHash = try verifyCopy(
                    at: remoteURL, entry: entry,
                    expectedHash: localHash ?? entry.sha256)
                timings.hashVerify += Date().timeIntervalSince(started)
                started = Date()
                try FileManager.default.removeItem(at: localURL)
                timings.copyWrite += Date().timeIntervalSince(started)
                return (
                    .success(TransferSuccess(
                        entryID: entry.id, name: entry.name, location: nil,
                        clearLocal: true,
                        sha256: verifiedHash ?? localHash ?? entry.sha256,
                        partialNote: nil)),
                    timings)
            }

            let (sourceURL, accessing) = try sourceURL(
                for: entry, action: input.action, input: input)
            defer {
                if let accessing { accessing.stopAccessingSecurityScopedResource() }
            }
            // REQ-MI-4: the new copy goes only into the other
            // side's managed folder, unique-named on collision
            // against the job's cached listing.
            // Already at destination with same name+size:
            // adopt it instead of copying a duplicate. Move
            // still verifies before deleting the local copy.
            let existingURL = destinationFolder
                .appendingPathComponent(entry.name)
            if entry.size > 0,
               let existingSize = (try? existingURL.resourceValues(
                   forKeys: [.fileSizeKey]))?.fileSize,
               Int64(existingSize) == entry.size {
                let location = PondManagedLocation(
                    kind: .managedFolder, rootName: "MyDataPond",
                    relativePath: "\(destinationFolder.lastPathComponent)/\(entry.name)")
                guard input.action == .moveToDrive else {
                    return (
                        .success(TransferSuccess(
                            entryID: entry.id, name: entry.name,
                            location: location, clearLocal: false,
                            sha256: nil, partialNote: nil)),
                        timings)
                }
                var started = Date()
                let localHash = sha256Hex(of: sourceURL)
                let verifiedHash = try verifyCopy(
                    at: existingURL, entry: entry,
                    expectedHash: localHash ?? entry.sha256)
                timings.hashVerify += Date().timeIntervalSince(started)
                started = Date()
                try FileManager.default.removeItem(at: sourceURL)
                timings.copyWrite += Date().timeIntervalSince(started)
                return (
                    .success(TransferSuccess(
                        entryID: entry.id, name: entry.name,
                        location: location, clearLocal: true,
                        sha256: verifiedHash ?? localHash,
                        partialNote: nil)),
                    timings)
            }
            var started = Date()
            let unique = PondNaming.uniqueName(
                for: entry.name, isDirectory: false,
                existingLowercased: namesLowercased)
            timings.destinationListing += Date().timeIntervalSince(started)
            let destination = destinationFolder.appendingPathComponent(unique)
            let location = PondManagedLocation(
                kind: .managedFolder, rootName: "MyDataPond",
                relativePath:
                    "\(destinationFolder.lastPathComponent)/\(unique)")

            // Move hashes the local source once, before copying,
            // so the drive copy can be verified against it.
            var sourceHash: String?
            if input.action == .moveToDrive {
                started = Date()
                sourceHash = sha256Hex(of: sourceURL)
                timings.hashVerify += Date().timeIntervalSince(started)
            }
            started = Date()
            do {
                try FileManager.default.copyItem(at: sourceURL, to: destination)
            } catch {
                timings.copyWrite += Date().timeIntervalSince(started)
                return (
                    .failure(TransferFailure(
                        name: entry.name,
                        message: error.localizedDescription,
                        attemptedName: unique)),
                    timings)
            }
            timings.copyWrite += Date().timeIntervalSince(started)

            guard input.action == .moveToDrive else {
                return (
                    .success(TransferSuccess(
                        entryID: entry.id, name: entry.name,
                        location: location, clearLocal: false,
                        sha256: nil, partialNote: nil)),
                    timings)
            }
            // Move (was Local): delete the local original only
            // after the drive copy verifies against it.
            started = Date()
            let verifiedHash: String?
            do {
                verifiedHash = try verifyCopy(
                    at: destination, entry: entry,
                    expectedHash: sourceHash ?? entry.sha256)
            } catch {
                timings.hashVerify += Date().timeIntervalSince(started)
                return (
                    .success(TransferSuccess(
                        entryID: entry.id, name: entry.name,
                        location: location, clearLocal: false,
                        sha256: sourceHash,
                        partialNote: "drive copy could not be verified (\(error.localizedDescription)), so the \(PondDevice.name) copy was kept")),
                    timings)
            }
            timings.hashVerify += Date().timeIntervalSince(started)
            started = Date()
            do {
                try FileManager.default.removeItem(at: sourceURL)
            } catch {
                timings.copyWrite += Date().timeIntervalSince(started)
                return (
                    .success(TransferSuccess(
                        entryID: entry.id, name: entry.name,
                        location: location, clearLocal: false,
                        sha256: verifiedHash ?? sourceHash,
                        partialNote: error.localizedDescription)),
                    timings)
            }
            timings.copyWrite += Date().timeIntervalSince(started)
            return (
                .success(TransferSuccess(
                    entryID: entry.id, name: entry.name,
                    location: location, clearLocal: true,
                    sha256: verifiedHash ?? sourceHash,
                    partialNote: nil)),
                timings)
        } catch {
            return (
                .failure(TransferFailure(
                    name: entry.name,
                    message: error.localizedDescription)),
                timings)
        }
    }

    /// A copy is trustworthy when it exists, its size matches
    /// the entry, and its SHA-256 matches when an expected hash
    /// is known. Reads the copy once and returns its hash (nil
    /// when unreadable but no hash was expected — size alone
    /// verified, as before). Throws a plain-language error
    /// otherwise; callers must not delete the other copy when
    /// this throws. Move-only: Copy/Bring Back never call this.
    @discardableResult
    fileprivate nonisolated static func verifyCopy(
        at url: URL,
        entry: PondManagedEntry,
        expectedHash: String? = nil
    ) throws -> String? {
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
        let actual = sha256Hex(of: url)
        if let expected = expectedHash ?? entry.sha256 {
            guard actual == expected else {
                throw PondError.message("the drive copy's checksum does not match")
            }
        }
        return actual
    }

    /// The present copy an action reads from: local for Copy/Move
    /// to Drive, remote for Bring Back (and for verifying a Synced
    /// Move's existing drive copy).
    fileprivate nonisolated static func sourceURL(
        for entry: PondManagedEntry,
        action: PondTransferAction,
        input: TransferInput
    ) throws -> (url: URL, accessing: URL?) {
        switch action {
        case .copyToDrive, .moveToDrive:
            guard let location = entry.local else {
                throw PondError.message("No local copy on the \(PondDevice.name).")
            }
            switch location.kind {
            case .photos:
                // Handled by performPhotosOne; never a file URL.
                throw PondError.message("Photos items are exported, not copied as files.")
            case .managedFolder:
                return (URL(fileURLWithPath: PondPath.resolved(root: input.localRoot.path, relativePath: location.relativePath)), nil)
            case .pickedFolder, .pickedFile:
                guard let sourceID = location.sourceID else {
                    throw PondError.message("The picked source is no longer configured.")
                }
                // Resolved once per job by the caller, security
                // scope held for the run (REQ-MI-13).
                if let root = input.resolvedLocalRoots[sourceID] {
                    let url = location.kind == .pickedFile
                        ? root
                        : URL(fileURLWithPath: PondPath.resolved(root: root.path, relativePath: location.relativePath))
                    return (url, nil)
                }
                guard let source = input.localSources.first(where: { $0.id == sourceID }),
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
                    : URL(fileURLWithPath: PondPath.resolved(root: root.path, relativePath: location.relativePath))
                return (url, accessing)
            }
        case .bringBack:
            guard let location = entry.remote, let driveRoot = input.driveRoot else {
                throw PondError.message("No copy on the drive to retrieve.")
            }
            switch location.kind {
            case .photos:
                throw PondError.message("No copy on the drive to retrieve.")
            case .managedFolder:
                return (URL(fileURLWithPath: PondPath.resolved(
                    root: driveRoot.appendingPathComponent("MyDataPond", isDirectory: true).path,
                    relativePath: location.relativePath)), nil)
            case .pickedFolder, .pickedFile:
                return (URL(fileURLWithPath: PondPath.resolved(root: driveRoot.path, relativePath: location.relativePath)), nil)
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
