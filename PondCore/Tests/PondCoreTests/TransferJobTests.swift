import XCTest
@testable import PondCore

final class TransferJobTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func job() -> PondTransferJob {
        PondTransferJob(
            action: .copyToDrive,
            driveIdentityKey: "drive-1",
            driveName: "USB",
            items: [
                .init(entryID: "a", size: 100),
                .init(entryID: "b", size: 300),
                .init(entryID: "c", size: 600),
            ],
            skippedUpFront: 2,
            startedAt: now)
    }

    // REQ-MI-13: progress advances per file whatever the outcome;
    // counts, remaining, and fraction stay consistent.
    func testREQ_MI_13_progressAndCounts() {
        var job = job()
        XCTAssertEqual(job.totalFiles, 3)
        XCTAssertEqual(job.totalBytes, 1000)
        XCTAssertEqual(job.remainingFiles, 3)
        XCTAssertEqual(job.fractionComplete, 0)
        XCTAssertFalse(job.isFinished)

        job.markProcessed(entryID: "a", name: "a.jpg", outcome: .done, now: now)
        XCTAssertEqual(job.processedFiles, 1)
        XCTAssertEqual(job.processedBytes, 100)
        XCTAssertEqual(job.doneCount, 1)
        XCTAssertEqual(job.remainingBytes, 900)
        XCTAssertEqual(job.fractionComplete, 0.1, accuracy: 0.0001)

        job.markProcessed(
            entryID: "b", name: "b.jpg",
            outcome: .failed(message: "drive full"), now: now)
        XCTAssertEqual(job.failedCount, 1)
        XCTAssertEqual(job.failureDetails, ["b.jpg: drive full"])
        XCTAssertEqual(job.fractionComplete, 0.4, accuracy: 0.0001)

        job.markProcessed(entryID: "c", name: "c.jpg", outcome: .skipped, now: now)
        // 2 skipped up front + 1 vanished on resume.
        XCTAssertEqual(job.skippedCount, 3)
        XCTAssertEqual(job.fractionComplete, 1)
        XCTAssertTrue(job.isFinished)

        // Replaying an already-processed file is a no-op (kill
        // between copy and job save must not double-count).
        job.markProcessed(entryID: "a", name: "a.jpg", outcome: .done, now: now)
        XCTAssertEqual(job.doneCount, 1)
        XCTAssertEqual(job.processedFiles, 3)
    }

    // REQ-MI-13: pending Photos deletes are unfinished work even
    // with no files remaining, and survive coding round-trip.
    func testREQ_MI_13_pendingPhotoDeletesAndCoding() throws {
        var job = job()
        for id in ["a", "b", "c"] {
            job.markProcessed(entryID: id, name: id, outcome: .done, now: now)
        }
        job.pendingPhotoDeletes = [
            PondPendingPhotoDelete(entryID: "a", assetID: "asset-a")
        ]
        XCTAssertFalse(job.isFinished)

        let data = try PondTransferJobCoding.encode(job)
        let decoded = PondTransferJobCoding.decode(data)
        XCTAssertEqual(decoded, job)

        // Unknown version: no resume offer, no crash.
        var future = job
        future.version = 99
        let futureData = try PondTransferJobCoding.encode(future)
        XCTAssertNil(PondTransferJobCoding.decode(futureData))
        XCTAssertNil(PondTransferJobCoding.decode(Data("nope".utf8)))
    }

    // REQ-MI-13: summary names done/partial/skipped/failed and a
    // cancelled remainder; clean runs stay one sentence.
    func testREQ_MI_13_summary() {
        var clean = PondTransferJob(
            action: .bringBack, driveIdentityKey: "d", driveName: "USB",
            items: [.init(entryID: "a", size: 1)], startedAt: now)
        clean.markProcessed(entryID: "a", name: "a", outcome: .done, now: now)
        XCTAssertEqual(clean.summary(), "Brought back 1 of 1 file(s).")

        var job = job()
        job.markProcessed(entryID: "a", name: "a.jpg", outcome: .done, now: now)
        job.markProcessed(
            entryID: "b", name: "b.jpg",
            outcome: .partial(note: "kept"), now: now)
        let text = job.summary(cancelledRemaining: 1)
        XCTAssertTrue(text.contains("Copied to drive 1 of 3 file(s)."))
        XCTAssertTrue(text.contains("1 copied to the drive but the iPhone copy could not be removed"))
        XCTAssertTrue(text.contains("b.jpg: kept"))
        XCTAssertTrue(text.contains("Skipped 2 selected file(s) that were not Local"))
        XCTAssertTrue(text.contains("Cancelled with 1 file(s) not started"))
    }

    // REQ-MI-13: rate smoothing + ETA; no rate before samples,
    // zero-byte files do not poison it.
    func testREQ_MI_13_rateAndETA() {
        var rate = PondTransferRate()
        XCTAssertNil(rate.bytesPerSecond)
        XCTAssertNil(rate.etaSeconds(remainingBytes: 1000))
        XCTAssertEqual(rate.etaSeconds(remainingBytes: 0), 0)

        rate.record(bytes: 0, seconds: 2)
        XCTAssertNil(rate.bytesPerSecond)

        rate.record(bytes: 10_000_000, seconds: 1) // 10 MB/s
        XCTAssertEqual(rate.bytesPerSecond ?? 0, 10_000_000, accuracy: 1)
        XCTAssertEqual(rate.etaSeconds(remainingBytes: 30_000_000) ?? 0, 3, accuracy: 0.01)
        XCTAssertEqual(rate.etaText(remainingBytes: 30_000_000), "almost done")
        XCTAssertEqual(rate.etaText(remainingBytes: 450_000_000), "about 45 sec left")

        // A slow file pulls the rate down but does not crater it.
        rate.record(bytes: 1_000_000, seconds: 1) // 1 MB/s
        let smoothed = rate.bytesPerSecond ?? 0
        XCTAssertGreaterThan(smoothed, 5_000_000)
        XCTAssertLessThan(smoothed, 10_000_000)

        XCTAssertEqual(
            PondTransferRate().etaText(remainingBytes: 5), nil)
    }

    // REQ-MI-13: eligibility mirrors the entry rules per action.
    func testREQ_MI_13_actionEligibility() {
        let local = PondManagedEntry(
            name: "a.jpg", size: 1, modified: now, type: "jpg",
            local: PondManagedLocation(
                kind: .photos, sourceID: "x", rootName: "Photos",
                relativePath: "a.jpg"),
            indexedAt: now, updatedAt: now)
        XCTAssertTrue(PondTransferAction.copyToDrive.isEligible(local))
        XCTAssertTrue(PondTransferAction.moveToDrive.isEligible(local))
        XCTAssertFalse(PondTransferAction.bringBack.isEligible(local))
    }

    // REQ-MI-14: phase aggregation, Other remainder, MB/s,
    // summary/breakdown text, and coding round-trip. The job
    // format itself is untouched by profiling.
    func testREQ_MI_14_transferProfile() throws {
        var timings = PondTransferPhaseTimings()
        timings.copyWrite = 82
        // Prefetch overlaps the wall clock (REQ-MI-15), so the
        // accounted total can exceed the elapsed time.
        timings.prefetchDownload = 60
        timings.hashVerify = 3
        timings.destinationListing = 1
        timings.jobSave = 2
        timings.indexCheckpoint = 4
        timings.photosLookup = 5
        var extra = PondTransferPhaseTimings()
        extra.copyWrite = 0
        timings.add(extra)
        XCTAssertEqual(timings.accountedSeconds, 157, accuracy: 0.001)

        let profile = PondTransferProfile(
            action: .copyToDrive,
            startedAt: now,
            endedAt: now.addingTimeInterval(100),
            files: 1684,
            bytes: 1_100_000_000,
            timings: timings)
        XCTAssertEqual(profile.elapsedSeconds, 100, accuracy: 0.001)
        // Overlapping prefetch leaves no unaccounted remainder.
        XCTAssertEqual(profile.otherSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(profile.megabytesPerSecond, 11, accuracy: 0.001)
        XCTAssertEqual(
            profile.summaryText,
            "Last transfer: 1684 file(s), 1.1 GB, 1.7 min, 11.0 MB/s")
        XCTAssertEqual(
            profile.breakdownText,
            "Copy 82% · Prefetch 60% · Hash/verify 3% · Listing 1% "
                + "· Job save 2% · Index 4% · Photos 5% · Other 0%")
        XCTAssertEqual(profile.phaseRows.count, 8)
        XCTAssertEqual(
            profile.phaseRows[1].label, "iCloud prefetch download")
        XCTAssertEqual(profile.phaseRows.last?.label, "Other")

        let data = try PondTransferProfileCoding.encode(profile)
        XCTAssertEqual(PondTransferProfileCoding.decode(data), profile)
        XCTAssertNil(PondTransferProfileCoding.decode(Data("{}".utf8)))

        // A profile saved before the prefetch phase existed
        // still decodes, with prefetch at zero.
        let oldJSON = """
        {"version":1,"action":"copyToDrive",\
        "startedAt":"2026-12-15T00:00:00Z",\
        "endedAt":"2026-12-15T00:01:40Z","files":3,"bytes":1000,\
        "timings":{"copyWrite":82,"hashVerify":3,\
        "destinationListing":1,"jobSave":2,\
        "indexCheckpoint":4,"photosLookup":5}}
        """
        let old = PondTransferProfileCoding.decode(Data(oldJSON.utf8))
        XCTAssertEqual(old?.timings.prefetchDownload, 0)
        XCTAssertEqual(old?.timings.copyWrite, 82)

        // Overlapping clocks never make Other negative.
        var over = PondTransferPhaseTimings()
        over.copyWrite = 50
        let overlapped = PondTransferProfile(
            action: .bringBack, startedAt: now,
            endedAt: now.addingTimeInterval(10),
            files: 1, bytes: 0, timings: over)
        XCTAssertEqual(overlapped.otherSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(overlapped.megabytesPerSecond, 0, accuracy: 0.001)
    }


    // REQ-MI-16: cumulative statistics accumulation, all-time
    // average, phase rows, coding round-trip, and reset value.
    func testREQ_MI_16_statistics() throws {
        var timings = PondTransferPhaseTimings()
        timings.copyWrite = 80
        let first = PondTransferProfile(
            action: .copyToDrive, startedAt: now,
            endedAt: now.addingTimeInterval(100),
            files: 100, bytes: 1_000_000_000, timings: timings)
        let second = PondTransferProfile(
            action: .copyToDrive, startedAt: now,
            endedAt: now.addingTimeInterval(50),
            files: 50, bytes: 1_000_000_000, timings: timings)

        var statistics = PondTransferStatistics()
        XCTAssertEqual(statistics.sessions, 0)
        XCTAssertEqual(statistics.averageMegabytesPerSecond, 0)
        statistics.add(first)
        statistics.add(second)
        XCTAssertEqual(statistics.sessions, 2)
        XCTAssertEqual(statistics.files, 150)
        XCTAssertEqual(statistics.bytes, 2_000_000_000)
        XCTAssertEqual(statistics.elapsedSeconds, 150, accuracy: 0.001)
        // Average is total bytes / total time, not mean of speeds.
        XCTAssertEqual(
            statistics.averageMegabytesPerSecond,
            2_000.0 / 150.0, accuracy: 0.001)
        XCTAssertEqual(statistics.timings.copyWrite, 160, accuracy: 0.001)
        XCTAssertEqual(statistics.otherSeconds, 20, accuracy: 0.001)
        XCTAssertEqual(statistics.phaseRows.count, 8)
        XCTAssertTrue(statistics.summaryText.contains("avg 13.3 MB/s"))

        let data = try PondTransferStatisticsCoding.encode(statistics)
        XCTAssertEqual(PondTransferStatisticsCoding.decode(data), statistics)
        XCTAssertNil(PondTransferStatisticsCoding.decode(Data("{}".utf8)))

        // Reset value: a fresh statistics value is all zero.
        XCTAssertEqual(PondTransferStatistics().sessions, 0)
        XCTAssertEqual(PondTransferStatistics().bytes, 0)
    }

    // REQ-MI-15: the prefetch window holds at most 3 tracked
    // files, taken in job order, skipping non-prefetchable
    // entries and ones already downloading/cached.
    func testREQ_MI_15_prefetchWindow() {
        let remaining = ["a", "file1", "b", "c", "d", "e"]
        let prefetchable: Set<String> = ["a", "b", "c", "d", "e"]

        // Empty window: first 3 prefetchable in job order, the
        // file entry is skipped over.
        XCTAssertEqual(
            PondPrefetchPlanner.candidates(
                remainingIDs: remaining,
                prefetchableIDs: prefetchable,
                trackedIDs: []),
            ["a", "b", "c"])
        // One slot free: next in order only.
        XCTAssertEqual(
            PondPrefetchPlanner.candidates(
                remainingIDs: remaining,
                prefetchableIDs: prefetchable,
                trackedIDs: ["b", "c"]),
            ["a"])
        // Window full: nothing new starts.
        XCTAssertEqual(
            PondPrefetchPlanner.candidates(
                remainingIDs: remaining,
                prefetchableIDs: prefetchable,
                trackedIDs: ["a", "b", "c"]),
            [])
        // Nothing prefetchable (Bring Back / file sources).
        XCTAssertEqual(
            PondPrefetchPlanner.candidates(
                remainingIDs: remaining,
                prefetchableIDs: [],
                trackedIDs: []),
            [])
        // Duplicates in the remaining list start once.
        XCTAssertEqual(
            PondPrefetchPlanner.candidates(
                remainingIDs: ["a", "a", "b"],
                prefetchableIDs: prefetchable,
                trackedIDs: []),
            ["a", "b"])
        XCTAssertEqual(PondPrefetchPlanner.windowLimit, 3)
    }
}
