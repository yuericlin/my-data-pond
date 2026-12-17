import Foundation

/// REQ-MI-13: a batch Copy/Move/Bring Back as a persistent,
/// pausable job. The job is saved after every file, so pausing,
/// quitting the app, or unplugging the drive loses nothing: on
/// return, the remaining files resume where they left off.
/// Pure model + progress math; the app owns copying and storage.
/// Foundation-only (Linux-safe).

public enum PondTransferAction: String, Codable, Equatable, Sendable {
    case copyToDrive
    case moveToDrive
    case bringBack

    /// Button / banner name, e.g. "Archive to Drive".
    public var label: String {
        switch self {
        case .copyToDrive: return "Archive to Drive"
        case .moveToDrive: return "Migrate to Drive"
        case .bringBack: return "Retrieve from Drive"
        }
    }

    /// Past-tense verb for summaries, e.g. "Archived to drive".
    public var doneVerb: String {
        switch self {
        case .copyToDrive: return "Archived to drive"
        case .moveToDrive: return "Migrated to drive"
        case .bringBack: return "Retrieved"
        }
    }

    /// Which status a selection must have to be eligible, for
    /// skipped-count messages.
    public var eligibleKind: String {
        switch self {
        case .copyToDrive: return "Local"
        case .moveToDrive: return "Local or Archived"
        case .bringBack: return "Drive Only"
        }
    }

    public func isEligible(_ entry: PondManagedEntry) -> Bool {
        switch self {
        case .copyToDrive: return entry.canCopyToDrive
        case .moveToDrive: return entry.canMoveToDrive
        case .bringBack: return entry.canBringBack
        }
    }
}

/// How one file in a job ended. Every outcome removes the file
/// from the remaining list and advances progress; only `partial`
/// and `failed` need the user's attention in the summary.
public enum PondTransferOutcome: Equatable, Sendable {
    case done
    /// Copied, but the iPhone copy could not be removed (Move):
    /// the file is Synced, nothing is lost.
    case partial(note: String)
    case failed(message: String)
    /// Vanished or became ineligible before its turn (resume).
    case skipped
}

/// A Photos asset whose drive copy verified during a Move but
/// whose PhotoKit delete has not run yet. Deletes are batched
/// (one system confirmation per chunk) at pause/cancel/finish;
/// persisting these means an app kill mid-Move still deletes
/// them on resume instead of silently leaving the files Synced.
public struct PondPendingPhotoDelete: Codable, Equatable, Sendable {
    public var entryID: String
    public var assetID: String

    public init(entryID: String, assetID: String) {
        self.entryID = entryID
        self.assetID = assetID
    }
}

/// The persisted job (version 1, Application Support). Remaining
/// items keep their size snapshot so byte progress and ETA stay
/// meaningful across a resume even if entries changed meanwhile.
public struct PondTransferJob: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let fileName = "transfer-job.json"
    /// Failure/partial details kept for the summary; counts stay
    /// exact even when details are capped.
    public static let maxKeptDetails = 50

    public struct Item: Codable, Equatable, Sendable {
        public var entryID: String
        public var size: Int64

        public init(entryID: String, size: Int64) {
            self.entryID = entryID
            self.size = size
        }
    }

    public var version: Int
    public var id: String
    public var action: PondTransferAction
    /// The drive this job belongs to; resume requires the same
    /// drive connected (all three actions need it).
    public var driveIdentityKey: String
    public var driveName: String
    public var remaining: [Item]
    public var totalFiles: Int
    public var totalBytes: Int64
    /// Files fully processed (done + partial + failed + skipped
    /// during the job; selections skipped up front are counted in
    /// `skippedCount` only, never in totals).
    public var processedFiles: Int
    public var processedBytes: Int64
    public var doneCount: Int
    public var partialCount: Int
    public var failedCount: Int
    public var skippedCount: Int
    public var partialDetails: [String]
    public var failureDetails: [String]
    public var pendingPhotoDeletes: [PondPendingPhotoDelete]
    public var startedAt: Date
    public var updatedAt: Date

    public init(
        version: Int = PondTransferJob.currentVersion,
        id: String = UUID().uuidString,
        action: PondTransferAction,
        driveIdentityKey: String,
        driveName: String,
        items: [Item],
        skippedUpFront: Int = 0,
        startedAt: Date
    ) {
        self.version = version
        self.id = id
        self.action = action
        self.driveIdentityKey = driveIdentityKey
        self.driveName = driveName
        self.remaining = items
        self.totalFiles = items.count
        self.totalBytes = items.reduce(0) { $0 + max(0, $1.size) }
        self.processedFiles = 0
        self.processedBytes = 0
        self.doneCount = 0
        self.partialCount = 0
        self.failedCount = 0
        self.skippedCount = skippedUpFront
        self.partialDetails = []
        self.failureDetails = []
        self.pendingPhotoDeletes = []
        self.startedAt = startedAt
        self.updatedAt = startedAt
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, action, driveIdentityKey, driveName
        case remaining, totalFiles, totalBytes
        case processedFiles, processedBytes
        case doneCount, partialCount, failedCount, skippedCount
        case partialDetails, failureDetails, pendingPhotoDeletes
        case startedAt, updatedAt
    }

    /// Additive fields decode with defaults so a job saved by an
    /// older build still resumes.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        id = try container.decode(String.self, forKey: .id)
        action = try container.decode(PondTransferAction.self, forKey: .action)
        driveIdentityKey = try container.decode(String.self, forKey: .driveIdentityKey)
        driveName = try container.decode(String.self, forKey: .driveName)
        remaining = try container.decode([Item].self, forKey: .remaining)
        totalFiles = try container.decode(Int.self, forKey: .totalFiles)
        totalBytes = try container.decode(Int64.self, forKey: .totalBytes)
        processedFiles = try container.decode(Int.self, forKey: .processedFiles)
        processedBytes = try container.decode(Int64.self, forKey: .processedBytes)
        doneCount = try container.decode(Int.self, forKey: .doneCount)
        partialCount = try container.decode(Int.self, forKey: .partialCount)
        failedCount = try container.decode(Int.self, forKey: .failedCount)
        skippedCount = try container.decode(Int.self, forKey: .skippedCount)
        partialDetails = try container.decodeIfPresent(
            [String].self, forKey: .partialDetails) ?? []
        failureDetails = try container.decodeIfPresent(
            [String].self, forKey: .failureDetails) ?? []
        pendingPhotoDeletes = try container.decodeIfPresent(
            [PondPendingPhotoDelete].self, forKey: .pendingPhotoDeletes) ?? []
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public var remainingFiles: Int { remaining.count }
    public var remainingBytes: Int64 {
        remaining.reduce(0) { $0 + max(0, $1.size) }
    }
    /// Nothing left to do — the job file can be deleted. Pending
    /// Photos deletes still count as work.
    public var isFinished: Bool {
        remaining.isEmpty && pendingPhotoDeletes.isEmpty
    }

    /// Byte fraction complete (file fraction when every file is
    /// zero-byte), clamped to 0...1.
    public var fractionComplete: Double {
        if totalBytes > 0 {
            return min(1, max(0, Double(processedBytes) / Double(totalBytes)))
        }
        if totalFiles > 0 {
            return min(1, Double(processedFiles) / Double(totalFiles))
        }
        return 1
    }

    /// Record one file's outcome: it leaves `remaining`, progress
    /// advances by its snapshot size whatever the outcome, and
    /// counts/details update. Unknown IDs are ignored (already
    /// processed before a kill, say) so replaying is safe.
    public mutating func markProcessed(
        entryID: String,
        name: String,
        outcome: PondTransferOutcome,
        now: Date
    ) {
        guard let index = remaining.firstIndex(where: { $0.entryID == entryID })
        else { return }
        let item = remaining.remove(at: index)
        processedFiles += 1
        processedBytes += max(0, item.size)
        switch outcome {
        case .done:
            doneCount += 1
        case .partial(let note):
            partialCount += 1
            if partialDetails.count < Self.maxKeptDetails {
                partialDetails.append("\(name): \(note)")
            }
        case .failed(let message):
            failedCount += 1
            if failureDetails.count < Self.maxKeptDetails {
                failureDetails.append("\(name): \(message)")
            }
        case .skipped:
            skippedCount += 1
        }
        updatedAt = now
    }

    /// The end-of-job summary (also used on Cancel, with the
    /// not-started remainder named). Nil-partial/failed/skipped
    /// clauses are omitted.
    public func summary(cancelledRemaining: Int = 0) -> String {
        var parts = [
            "\(action.doneVerb) \(doneCount) of \(totalFiles) file(s)."
        ]
        if partialCount > 0 {
            parts.append(
                "\(partialCount) copied to the drive but the iPhone copy could not be removed (now Archived, nothing lost):\n"
                    + partialDetails.joined(separator: "\n"))
        }
        if skippedCount > 0 {
            parts.append(
                "Skipped \(skippedCount) selected file(s) that were not \(action.eligibleKind), or no longer were when their turn came.")
        }
        if failedCount > 0 {
            var text = "\(failedCount) failed:\n"
                + failureDetails.joined(separator: "\n")
            if failedCount > failureDetails.count {
                text += "\n…and \(failedCount - failureDetails.count) more."
            }
            parts.append(text)
        }
        if cancelledRemaining > 0 {
            parts.append(
                "Cancelled with \(cancelledRemaining) file(s) not started; completed files are kept.")
        }
        return parts.joined(separator: " ")
    }
}

public enum PondTransferJobCoding {
    public static func encode(_ job: PondTransferJob) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(job)
    }

    /// Nil for unreadable data or an unknown version; the caller
    /// then treats it as no job (completed files are already in
    /// the index, so nothing is lost but the resume offer).
    public static func decode(_ data: Data) -> PondTransferJob? {
        let decoder = JSONDecoder()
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
        guard let job = try? decoder.decode(PondTransferJob.self, from: data),
              job.version == PondTransferJob.currentVersion
        else { return nil }
        return job
    }
}

/// Smoothed transfer rate for the progress card. Each finished
/// file contributes an instantaneous bytes/second sample, folded
/// in with an exponential moving average so one tiny or huge
/// file does not make the ETA jump around.
public struct PondTransferRate: Equatable, Sendable {
    public private(set) var bytesPerSecond: Double?
    private var sampledBytes: Int64 = 0
    private var sampledSeconds: Double = 0

    public init() {}

    /// Record one finished file. Zero/negative elapsed times and
    /// zero-byte files carry no rate information and are ignored
    /// for the instantaneous sample, but their bytes/time still
    /// count toward the overall average used before smoothing
    /// has enough samples.
    public mutating func record(bytes: Int64, seconds: Double) {
        guard seconds > 0 else { return }
        sampledBytes += max(0, bytes)
        sampledSeconds += seconds
        guard bytes > 0 else { return }
        let instant = Double(bytes) / seconds
        if let current = bytesPerSecond {
            // Weight by sample size a little: big files are the
            // trustworthy samples.
            let alpha = min(0.5, max(0.1, Double(bytes) / 50_000_000))
            bytesPerSecond = current * (1 - alpha) + instant * alpha
        } else {
            bytesPerSecond = instant
        }
    }

    /// Seconds remaining at the smoothed rate; nil until a rate
    /// exists, 0 when nothing remains.
    public func etaSeconds(remainingBytes: Int64) -> Double? {
        if remainingBytes <= 0 { return 0 }
        guard let rate = bytesPerSecond, rate > 0 else { return nil }
        return Double(remainingBytes) / rate
    }

    /// "about 3 min left" / "about 45 sec left"; nil with no ETA.
    public func etaText(remainingBytes: Int64) -> String? {
        guard let eta = etaSeconds(remainingBytes: remainingBytes) else {
            return nil
        }
        if eta < 5 { return "almost done" }
        if eta < 90 { return "about \(Int(eta.rounded())) sec left" }
        if eta < 5400 {
            return "about \(Int((eta / 60).rounded())) min left"
        }
        let hours = eta / 3600
        return String(format: "about %.1f hr left", hours)
    }
}


/// REQ-MI-14: aggregated per-phase timings for one transfer run
/// (a whole job, or one pause/resume segment of it). The engine
/// reads a clock around each phase of each file and adds the
/// elapsed seconds here — no per-file logs, negligible overhead.
/// Whatever the phases do not account for is reported as Other,
/// so a slow phase cannot hide.
public struct PondTransferPhaseTimings: Codable, Equatable, Sendable {
    /// Writing the copy to its destination: file copy, Photos
    /// export straight to the drive, or moving a prefetched
    /// original from the temp cache to the drive.
    public var copyWrite: Double = 0
    /// REQ-MI-15: downloading/exporting upcoming Photos
    /// originals into the temp cache, up to 3 at a time, while
    /// the writer copies earlier files. This phase overlaps the
    /// wall clock (and itself), so phase shares can sum past
    /// 100% — that overlap is the point.
    public var prefetchDownload: Double = 0
    /// SHA-256 hashing and copy verification reads (Move only).
    public var hashVerify: Double = 0
    /// Listing the destination folder / picking a unique name.
    public var destinationListing: Double = 0
    /// Persisting the job after each file.
    public var jobSave: Double = 0
    /// Checkpointing the local + drive indexes.
    public var indexCheckpoint: Double = 0
    /// PhotoKit asset lookup and batched deletes.
    public var photosLookup: Double = 0

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case copyWrite, prefetchDownload, hashVerify
        case destinationListing, jobSave, indexCheckpoint
        case photosLookup
    }

    /// Additive fields decode with defaults so a profile saved
    /// by an older build (no prefetch phase) still loads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        copyWrite = try container.decodeIfPresent(
            Double.self, forKey: .copyWrite) ?? 0
        prefetchDownload = try container.decodeIfPresent(
            Double.self, forKey: .prefetchDownload) ?? 0
        hashVerify = try container.decodeIfPresent(
            Double.self, forKey: .hashVerify) ?? 0
        destinationListing = try container.decodeIfPresent(
            Double.self, forKey: .destinationListing) ?? 0
        jobSave = try container.decodeIfPresent(
            Double.self, forKey: .jobSave) ?? 0
        indexCheckpoint = try container.decodeIfPresent(
            Double.self, forKey: .indexCheckpoint) ?? 0
        photosLookup = try container.decodeIfPresent(
            Double.self, forKey: .photosLookup) ?? 0
    }

    public var accountedSeconds: Double {
        copyWrite + prefetchDownload + hashVerify
            + destinationListing + jobSave + indexCheckpoint
            + photosLookup
    }

    public mutating func add(_ other: PondTransferPhaseTimings) {
        copyWrite += other.copyWrite
        prefetchDownload += other.prefetchDownload
        hashVerify += other.hashVerify
        destinationListing += other.destinationListing
        jobSave += other.jobSave
        indexCheckpoint += other.indexCheckpoint
        photosLookup += other.photosLookup
    }
}

/// REQ-MI-14: the persisted profile of the last transfer run
/// (Application Support, separate from the job file so the job
/// format is unchanged). Surfaced in the finish summary and in
/// Settings > About, so "why is it slow" has numbers.
public struct PondTransferProfile: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let fileName = "transfer-profile.json"

    public var version: Int
    public var action: PondTransferAction
    public var startedAt: Date
    public var endedAt: Date
    /// Files processed in this run (done + partial + failed).
    public var files: Int
    /// Bytes of files that completed (done + partial).
    public var bytes: Int64
    public var timings: PondTransferPhaseTimings

    public init(
        action: PondTransferAction,
        startedAt: Date,
        endedAt: Date,
        files: Int,
        bytes: Int64,
        timings: PondTransferPhaseTimings
    ) {
        self.version = Self.currentVersion
        self.action = action
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.files = files
        self.bytes = bytes
        self.timings = timings
    }

    public var elapsedSeconds: Double {
        max(0, endedAt.timeIntervalSince(startedAt))
    }

    /// Time no phase accounted for (UI, scheduling, deletes,
    /// bookkeeping). Never negative: overlapping phase clocks
    /// cannot make the total exceed the wall clock.
    public var otherSeconds: Double {
        max(0, elapsedSeconds - timings.accountedSeconds)
    }

    public var megabytesPerSecond: Double {
        guard elapsedSeconds > 0 else { return 0 }
        return Double(bytes) / 1_000_000 / elapsedSeconds
    }

    /// Phase rows in display order. Other is always last.
    public var phaseRows: [PondTransferPhaseRow] {
        let rows: [(String, Double)] = [
            ("Copy / export write", timings.copyWrite),
            ("iCloud prefetch download", timings.prefetchDownload),
            ("Hash / verify", timings.hashVerify),
            ("Destination listing", timings.destinationListing),
            ("Job save", timings.jobSave),
            ("Index checkpoint", timings.indexCheckpoint),
            ("Photos lookup", timings.photosLookup),
            ("Other", otherSeconds),
        ]
        let elapsed = elapsedSeconds
        return rows.map { label, seconds in
            PondTransferPhaseRow(
                label: label, seconds: seconds,
                share: elapsed > 0 ? min(1, seconds / elapsed) : 0)
        }
    }

    /// "Last transfer: 1,684 files, 2.1 GB, 3.2 min, 11 MB/s"
    public var summaryText: String {
        "Last transfer: \(files) file(s), "
            + "\(PondFormat.byteSize(bytes)), "
            + "\(Self.durationText(elapsedSeconds)), "
            + String(format: "%.1f MB/s", megabytesPerSecond)
    }

    /// "Copy 82% · Prefetch 60% · Hash/verify 3% · Listing 1% ·
    /// Job save 2% · Index 4% · Photos 5% · Other 3%" (Prefetch
    /// overlaps the rest, so shares can sum past 100%.)
    public var breakdownText: String {
        let short = [
            "Copy", "Prefetch", "Hash/verify", "Listing",
            "Job save", "Index", "Photos", "Other",
        ]
        return zip(short, phaseRows).map { name, row in
            "\(name) \(Int((row.share * 100).rounded()))%"
        }.joined(separator: " · ")
    }

    public static func durationText(_ seconds: Double) -> String {
        if seconds < 90 {
            return String(format: "%.0f sec", seconds)
        }
        if seconds < 5400 {
            return String(format: "%.1f min", seconds / 60)
        }
        return String(format: "%.1f hr", seconds / 3600)
    }
}

/// One REQ-MI-14 phase row for display: label, seconds, and
/// share of elapsed (0...1).
public struct PondTransferPhaseRow: Equatable, Sendable {
    public var label: String
    public var seconds: Double
    public var share: Double

    public init(label: String, seconds: Double, share: Double) {
        self.label = label
        self.seconds = seconds
        self.share = share
    }
}

public enum PondTransferProfileCoding {
    public static func encode(_ profile: PondTransferProfile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(profile)
    }

    /// Nil for unreadable data or an unknown version; the caller
    /// then shows no diagnostics row.
    public static func decode(_ data: Data) -> PondTransferProfile? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let profile = try? decoder.decode(
                PondTransferProfile.self, from: data),
              profile.version == PondTransferProfile.currentVersion
        else { return nil }
        return profile
    }
}


/// REQ-MI-16: cumulative transfer statistics across all
/// sessions, shown in Settings > Statistics (before About)
/// alongside the previous session's profile (REQ-MI-14).
/// The average speed is total bytes / total elapsed; Reset
/// clears these totals so the average starts fresh (the last
/// session's profile is kept). Persisted in its own versioned
/// file; added to at every transfer stopping point.
public struct PondTransferStatistics: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let fileName = "transfer-statistics.json"

    public var version: Int
    public var sessions: Int
    public var files: Int
    public var bytes: Int64
    public var elapsedSeconds: Double
    public var otherSeconds: Double
    public var timings: PondTransferPhaseTimings

    public init() {
        self.version = Self.currentVersion
        self.sessions = 0
        self.files = 0
        self.bytes = 0
        self.elapsedSeconds = 0
        self.otherSeconds = 0
        self.timings = PondTransferPhaseTimings()
    }

    public mutating func add(_ profile: PondTransferProfile) {
        sessions += 1
        files += profile.files
        bytes += profile.bytes
        elapsedSeconds += profile.elapsedSeconds
        otherSeconds += profile.otherSeconds
        timings.add(profile.timings)
    }

    /// All-time average speed (total bytes / total elapsed).
    public var averageMegabytesPerSecond: Double {
        guard elapsedSeconds > 0 else { return 0 }
        return Double(bytes) / 1_000_000 / elapsedSeconds
    }

    public var phaseRows: [PondTransferPhaseRow] {
        let rows: [(String, Double)] = [
            ("Copy / export write", timings.copyWrite),
            ("iCloud prefetch download", timings.prefetchDownload),
            ("Hash / verify", timings.hashVerify),
            ("Destination listing", timings.destinationListing),
            ("Job save", timings.jobSave),
            ("Index checkpoint", timings.indexCheckpoint),
            ("Photos lookup", timings.photosLookup),
            ("Other", otherSeconds),
        ]
        return rows.map { label, seconds in
            PondTransferPhaseRow(
                label: label, seconds: seconds,
                share: elapsedSeconds > 0
                    ? min(1, seconds / elapsedSeconds) : 0)
        }
    }

    /// "12 session(s), 3,400 file(s), 4.2 GB, 6.5 min, avg 10.8 MB/s"
    public var summaryText: String {
        "\(sessions) session(s), \(files) file(s), "
            + "\(PondFormat.byteSize(bytes)), "
            + "\(PondTransferProfile.durationText(elapsedSeconds)), "
            + String(format: "avg %.1f MB/s", averageMegabytesPerSecond)
    }
}

public enum PondTransferStatisticsCoding {
    public static func encode(
        _ statistics: PondTransferStatistics
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(statistics)
    }

    /// Nil for unreadable data or an unknown version; the
    /// caller then starts from zero.
    public static func decode(_ data: Data) -> PondTransferStatistics? {
        guard let statistics = try? JSONDecoder().decode(
                PondTransferStatistics.self, from: data),
              statistics.version == PondTransferStatistics.currentVersion
        else { return nil }
        return statistics
    }
}

/// REQ-MI-15: which upcoming files to prefetch. Pure window
/// logic: at most `limit` files are tracked at once (downloading
/// or downloaded into the temp cache, including the file whose
/// turn is next), so the cache is bounded by the window and at
/// most `limit` iCloud downloads run concurrently. Candidates
/// are taken in job order; non-prefetchable files (file sources,
/// Bring Back, Synced Moves) are skipped over, so downloads
/// overlap whatever the writer is doing.
public enum PondPrefetchPlanner {
    /// Downloads in flight / files held in the temp cache.
    public static let windowLimit = 3

    /// Entry IDs to start prefetching now, in job order.
    /// `remainingIDs` is the job's remaining order (current file
    /// first); `prefetchableIDs` are the entries worth
    /// downloading ahead; `trackedIDs` are already downloading
    /// or cached. Returns at most `limit - trackedIDs.count`
    /// IDs, never a tracked or non-prefetchable one.
    public static func candidates(
        remainingIDs: [String],
        prefetchableIDs: Set<String>,
        trackedIDs: Set<String>,
        limit: Int = windowLimit
    ) -> [String] {
        var slots = limit - trackedIDs.count
        guard slots > 0 else { return [] }
        var result: [String] = []
        for id in remainingIDs {
            if slots == 0 { break }
            guard prefetchableIDs.contains(id),
                  !trackedIDs.contains(id),
                  !result.contains(id)
            else { continue }
            result.append(id)
            slots -= 1
        }
        return result
    }
}
