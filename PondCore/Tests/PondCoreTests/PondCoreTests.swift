import XCTest
@testable import PondCore

final class PondCoreTests: XCTestCase {
    private func entry(_ name: String, dir: Bool = false, size: Int64 = 0, modified: TimeInterval = 0) -> FileEntry {
        FileEntry(name: name, isDirectory: dir, size: size, modified: Date(timeIntervalSince1970: modified))
    }

    // REQ-BR-3: folders first, then name ascending, case-insensitive.
    func testREQ_BR_3_foldersFirstThenName() {
        let entries = [entry("banana.txt"), entry("Photos", dir: true), entry("Apple.txt"), entry("docs", dir: true)]
        let sorted = PondSort.sorted(entries, by: .name, ascending: true)
        XCTAssertEqual(sorted.map(\.name), ["docs", "Photos", "Apple.txt", "banana.txt"])
    }

    // REQ-BR-3: descending reverses within each group, folders still first.
    func testREQ_BR_3_descendingKeepsFoldersFirst() {
        let entries = [entry("a.txt"), entry("z.txt"), entry("m", dir: true)]
        let sorted = PondSort.sorted(entries, by: .name, ascending: false)
        XCTAssertEqual(sorted.map(\.name), ["m", "z.txt", "a.txt"])
    }

    // REQ-BR-3: sort by size and by date.
    func testREQ_BR_3_sortBySizeAndDate() {
        let entries = [
            entry("big.bin", size: 900, modified: 100),
            entry("small.bin", size: 10, modified: 300),
            entry("mid.bin", size: 100, modified: 200),
        ]
        XCTAssertEqual(
            PondSort.sorted(entries, by: .size, ascending: true).map(\.name),
            ["small.bin", "mid.bin", "big.bin"]
        )
        XCTAssertEqual(
            PondSort.sorted(entries, by: .date, ascending: false).map(\.name),
            ["small.bin", "mid.bin", "big.bin"]
        )
    }

    // REQ-BR-2: search is case- and diacritic-insensitive.
    func testREQ_BR_2_searchFolding() {
        XCTAssertTrue(PondSearch.matches(name: "Résumé.pdf", query: "resume"))
        XCTAssertTrue(PondSearch.matches(name: "PHOTO_001.JPG", query: "photo"))
        XCTAssertFalse(PondSearch.matches(name: "notes.txt", query: "photo"))
        XCTAssertTrue(PondSearch.matches(name: "anything", query: "  "))
    }

    func testREQ_BR_2_filter() {
        let entries = [entry("cat.jpg"), entry("dog.jpg"), entry("catalog.pdf")]
        XCTAssertEqual(PondSearch.filter(entries, query: "cat").map(\.name), ["cat.jpg", "catalog.pdf"])
    }

    // REQ-CP-2: unique destination names.
    func testREQ_CP_2_uniqueNameFree() {
        XCTAssertEqual(
            PondNaming.uniqueName(for: "a.txt", isDirectory: false, existing: ["b.txt"]),
            "a.txt"
        )
    }

    func testREQ_CP_2_uniqueNameCollision() {
        XCTAssertEqual(
            PondNaming.uniqueName(for: "a.txt", isDirectory: false, existing: ["a.txt"]),
            "a 2.txt"
        )
        XCTAssertEqual(
            PondNaming.uniqueName(for: "a.txt", isDirectory: false, existing: ["a.txt", "a 2.txt", "A 3.TXT"]),
            "a 4.txt"
        )
    }

    // REQ-MI-13: the cached-lowercased variant used by batch
    // transfers matches the plain one, case-insensitively.
    func testREQ_CP_2_uniqueNameLowercasedCache() {
        XCTAssertEqual(
            PondNaming.uniqueName(
                for: "a.txt", isDirectory: false,
                existingLowercased: ["a.txt", "a 2.txt"]),
            "a 3.txt")
        XCTAssertEqual(
            PondNaming.uniqueName(
                for: "B.txt", isDirectory: false,
                existingLowercased: ["a.txt"]),
            "B.txt")
    }

    func testREQ_CP_2_uniqueNameFolderAndExtensionless() {
        XCTAssertEqual(
            PondNaming.uniqueName(for: "My.Folder", isDirectory: true, existing: ["My.Folder"]),
            "My.Folder 2"
        )
        XCTAssertEqual(
            PondNaming.uniqueName(for: "README", isDirectory: false, existing: ["README"]),
            "README 2"
        )
        XCTAssertEqual(
            PondNaming.uniqueName(for: ".hidden", isDirectory: false, existing: [".hidden"]),
            ".hidden 2"
        )
    }

    // REQ-OP-1: name validation.
    func testREQ_OP_1_validNames() {
        XCTAssertTrue(PondNaming.isValidName("Report 2026.pdf"))
        XCTAssertFalse(PondNaming.isValidName(""))
        XCTAssertFalse(PondNaming.isValidName("   "))
        XCTAssertFalse(PondNaming.isValidName("a/b"))
        XCTAssertFalse(PondNaming.isValidName(".."))
        XCTAssertFalse(PondNaming.isValidName("a:b"))
    }

    // REQ-BR-1 / REQ-DR-3: byte formatting.
    func testREQ_BR_1_byteSize() {
        XCTAssertEqual(PondFormat.byteSize(0), "0 B")
        XCTAssertEqual(PondFormat.byteSize(512), "512 B")
        XCTAssertEqual(PondFormat.byteSize(1000), "1 KB")
        XCTAssertEqual(PondFormat.byteSize(1500), "1.5 KB")
        XCTAssertEqual(PondFormat.byteSize(2_000_000_000), "2 GB")
        XCTAssertEqual(PondFormat.byteSize(64_000_000_000), "64 GB")
    }

    func testREQ_DR_1_rejectInternalVolume() {
        XCTAssertFalse(PondManagedDrive.isAcceptableDriveVolume(isInternal: true))
        XCTAssertTrue(PondManagedDrive.isAcceptableDriveVolume(isInternal: false))
        XCTAssertTrue(PondManagedDrive.isAcceptableDriveVolume(isInternal: nil))
        // Detached drive: mount point may still "exist" while
        // listing fails / capacity reads 0 (device screenshot
        // 2026-12-16: stale kingston line + index-save alert).
        XCTAssertTrue(PondManagedDrive.isDriveReachable(
            rootExists: true, listingSucceeded: true,
            totalCapacity: 123_800_000_000))
        XCTAssertTrue(PondManagedDrive.isDriveReachable(
            rootExists: true, listingSucceeded: true,
            totalCapacity: nil))
        XCTAssertFalse(PondManagedDrive.isDriveReachable(
            rootExists: true, listingSucceeded: false,
            totalCapacity: 123_800_000_000))
        XCTAssertFalse(PondManagedDrive.isDriveReachable(
            rootExists: true, listingSucceeded: true,
            totalCapacity: 0))
        XCTAssertFalse(PondManagedDrive.isDriveReachable(
            rootExists: false, listingSucceeded: false,
            totalCapacity: nil))
    }

    // REQ-DR-3 regression: important-usage reading is 0 on external
    // FAT/exFAT drives; a later positive reading must win.
    func testREQ_DR_3_freeCapacityCandidates() {
        XCTAssertEqual(PondFormat.freeCapacity(candidates: [3_000_000_000, 0]), 3_000_000_000)
        XCTAssertEqual(PondFormat.freeCapacity(candidates: [0, nil, 3_000_000_000]), 3_000_000_000)
        XCTAssertEqual(PondFormat.freeCapacity(candidates: [0, nil]), 0)
        XCTAssertEqual(PondFormat.freeCapacity(candidates: []), 0)
    }

    // REQ-PH-5: media classification for Save to Photos.
    func testREQ_PH_5_mediaKind() {
        XCTAssertEqual(PondMedia.kind(forFileName: "IMG_0001.HEIC"), .image)
        XCTAssertEqual(PondMedia.kind(forFileName: "photo.jpg"), .image)
        XCTAssertEqual(PondMedia.kind(forFileName: "clip.MOV"), .video)
        XCTAssertEqual(PondMedia.kind(forFileName: "movie.mp4"), .video)
        XCTAssertNil(PondMedia.kind(forFileName: "notes.txt"))
        XCTAssertNil(PondMedia.kind(forFileName: "archive.zip"))
        XCTAssertNil(PondMedia.kind(forFileName: "README"))
        XCTAssertNil(PondMedia.kind(forFileName: ".hidden"))
        XCTAssertNil(PondMedia.kind(forFileName: "Photos"))
    }

    // REQ-MI-12: row-thumbnail eligibility — media plus PDF.
    func testREQ_MI_12_thumbnailEligibility() {
        XCTAssertTrue(PondMedia.hasThumbnail(forFileName: "IMG_0001.HEIC"))
        XCTAssertTrue(PondMedia.hasThumbnail(forFileName: "clip.mov"))
        XCTAssertTrue(PondMedia.hasThumbnail(forFileName: "report.PDF"))
        XCTAssertFalse(PondMedia.hasThumbnail(forFileName: "notes.txt"))
        XCTAssertFalse(PondMedia.hasThumbnail(forFileName: "archive.zip"))
        XCTAssertFalse(PondMedia.hasThumbnail(forFileName: "README"))
        XCTAssertFalse(PondMedia.hasThumbnail(forFileName: ".hidden"))
    }

    // REQ-DR-5/7: managed folder name, case-insensitive for FAT/exFAT.
    func testREQ_DR_5_managedFolderName() {
        XCTAssertTrue(PondManagedDrive.isManagedFolderName(".my-data-pond"))
        XCTAssertTrue(PondManagedDrive.isManagedFolderName(".MY-DATA-POND"))
        XCTAssertFalse(PondManagedDrive.isManagedFolderName("my-data-pond"))
        XCTAssertFalse(PondManagedDrive.isManagedFolderName(".my-data-pond2"))
    }

    // REQ-DR-6: identity key prefers volume UUID, else name + capacity.
    func testREQ_DR_6_identityKey() {
        XCTAssertEqual(
            PondManagedDrive.identityKey(volumeUUID: "ABC-123", name: "USB", totalCapacity: 100),
            "uuid:abc-123")
        XCTAssertEqual(
            PondManagedDrive.identityKey(volumeUUID: nil, name: "USB", totalCapacity: 100),
            "name:usb|100")
        XCTAssertEqual(
            PondManagedDrive.identityKey(volumeUUID: "", name: "USB", totalCapacity: 100),
            "name:usb|100")
    }

    // REQ-DR-5: drive.json metadata round-trips.
    func testREQ_DR_5_metadataRoundTrip() throws {
        let metadata = PondManagedDrive.Metadata(
            driveID: "id-1", displayName: "USB", managedAt: "2026-12-15T00:00:00Z")
        let data = try JSONEncoder().encode(metadata)
        XCTAssertEqual(try JSONDecoder().decode(PondManagedDrive.Metadata.self, from: data), metadata)
    }

    // REQ-DR-3: capacity fraction clamping.
    func testREQ_DR_3_capacityFraction() {
        XCTAssertEqual(PondFormat.capacityFraction(used: 50, total: 100), 0.5, accuracy: 0.0001)
        XCTAssertEqual(PondFormat.capacityFraction(used: 10, total: 0), 0)
        XCTAssertEqual(PondFormat.capacityFraction(used: 200, total: 100), 1)
        XCTAssertEqual(PondFormat.capacityFraction(used: -5, total: 100), 0)
    }

    // REQ-DR-8: segmented capacity (Managed / Other / Free).
    func testREQ_DR_8_capacitySegments() {
        // Normal split; segments sum to total.
        let segments = PondFormat.capacitySegments(
            total: 1000, free: 300, managed: 200)
        XCTAssertEqual(segments?.usedBytes, 700)
        XCTAssertEqual(segments?.managedBytes, 200)
        XCTAssertEqual(segments?.otherBytes, 500)
        XCTAssertEqual(segments?.freeBytes, 300)
        XCTAssertEqual(segments?.managedFraction ?? -1, 0.2, accuracy: 0.0001)
        XCTAssertEqual(segments?.otherFraction ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(segments?.freeFraction ?? -1, 0.3, accuracy: 0.0001)

        // Unknown total hides the bar.
        XCTAssertNil(PondFormat.capacitySegments(total: 0, free: 0, managed: 0))
        XCTAssertNil(PondFormat.capacitySegments(total: -5, free: 0, managed: 0))

        // Managed larger than used (stale index) clamps to used;
        // Other never goes negative.
        let stale = PondFormat.capacitySegments(
            total: 1000, free: 900, managed: 5000)
        XCTAssertEqual(stale?.managedBytes, 100)
        XCTAssertEqual(stale?.otherBytes, 0)

        // Free reading above total clamps; nothing used.
        let overFree = PondFormat.capacitySegments(
            total: 1000, free: 2000, managed: 10)
        XCTAssertEqual(overFree?.freeBytes, 1000)
        XCTAssertEqual(overFree?.usedBytes, 0)
        XCTAssertEqual(overFree?.managedBytes, 0)
        XCTAssertEqual(overFree?.freeFraction ?? -1, 1, accuracy: 0.0001)

        // Negative readings clamp to zero.
        let negative = PondFormat.capacitySegments(
            total: 1000, free: -50, managed: -10)
        XCTAssertEqual(negative?.freeBytes, 0)
        XCTAssertEqual(negative?.managedBytes, 0)
        XCTAssertEqual(negative?.otherBytes, 1000)
    }

    func testPreviewNeedsSandboxCopy() {
        let home = "/var/mobile/Containers/Data/Application/UUID"
        XCTAssertFalse(PondPreview.needsSandboxCopy(
            path: home + "/Documents/MyDataPond/a.pdf",
            sandboxRoot: home))
        XCTAssertFalse(PondPreview.needsSandboxCopy(
            path: home + "/tmp/preview-x/a.pdf", sandboxRoot: home))
        // Drive / picked files: Quick Look cannot use the
        // app's security-scoped access, copy first.
        XCTAssertTrue(PondPreview.needsSandboxCopy(
            path: "/Volumes/kingston/MyDataPond/2026-12-16/校園.pdf",
            sandboxRoot: home))
        XCTAssertTrue(PondPreview.needsSandboxCopy(
            path: home + "-other/a.pdf", sandboxRoot: home))
        let dest = PondPreview.sandboxCopyDestination(
            tempDirectory: URL(fileURLWithPath: "/tmp"),
            fileName: "校園團契邀請夏季2026.pdf", unique: "preview-1")
        XCTAssertEqual(dest.lastPathComponent, "校園團契邀請夏季2026.pdf")
        XCTAssertEqual(dest.pathExtension, "pdf")
    }

    /// Regression: iCloud probe hung forever when PhotoKit
    /// called neither handler. The race must return nil at
    /// the deadline (and fire onTimeout), and return the
    /// value when the operation finishes first.
    func testPondTimeoutRace() async {
        let fast = await PondTimeout.race(seconds: 5) { 42 }
        XCTAssertEqual(fast, 42)

        final class Flag: @unchecked Sendable {
            var fired = false
        }
        let flag = Flag()
        let started = Date()
        let hung: Bool? = await PondTimeout.race(
            seconds: 0.1,
            onTimeout: { flag.fired = true }
        ) {
            // Simulates a request whose handlers never fire:
            // ignores cancellation, completes very late.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return true
        }
        XCTAssertNil(hung)
        XCTAssertTrue(flag.fired)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    }
}
