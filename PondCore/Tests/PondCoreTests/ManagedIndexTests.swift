import XCTest
@testable import PondCore

final class ManagedIndexTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func location(
        kind: PondManagedLocation.Kind = .managedFolder,
        sourceID: String? = nil,
        root: String = "MyDataPond",
        path: String,
        present: Bool = true
    ) -> PondManagedLocation {
        PondManagedLocation(
            kind: kind, sourceID: sourceID, rootName: root,
            relativePath: path, present: present)
    }

    private func entry(
        id: String = UUID().uuidString,
        name: String = "cat.jpg",
        size: Int64 = 100,
        created: TimeInterval? = nil,
        modified: TimeInterval = 1_699_000_000,
        type: String = "jpg",
        sha256: String? = nil,
        local: PondManagedLocation? = nil,
        remote: PondManagedLocation? = nil
    ) -> PondManagedEntry {
        PondManagedEntry(
            id: id, name: name, size: size,
            created: created.map { Date(timeIntervalSince1970: $0) },
            modified: Date(timeIntervalSince1970: modified),
            type: type, sha256: sha256,
            local: local, remote: remote,
            indexedAt: now, updatedAt: now)
    }

    // REQ-MI-3: status derivation, "Synced" for both sides present.
    func testREQ_MI_3_statusDerivation() {
        let here = location(path: "cat.jpg")
        let gone = location(path: "cat.jpg", present: false)
        XCTAssertEqual(entry(local: here, remote: here).status, .synced)
        XCTAssertEqual(entry(local: here).status, .local)
        XCTAssertEqual(entry(remote: here).status, .remote)
        XCTAssertEqual(entry(local: gone, remote: gone).status, .missing)
        XCTAssertEqual(entry(local: here, remote: gone).status, .local)
        XCTAssertEqual(entry(local: gone, remote: here).status, .remote)
        XCTAssertEqual(PondManagedStatus.synced.label, "Archived Offline")
    }

    // REQ-MI-4: Copy to Drive only Local, Bring Back only Remote,
    // Move to Drive Local or Synced (present local copy).
    func testREQ_MI_4_twoCopyRule() {
        let here = location(path: "cat.jpg")
        XCTAssertTrue(entry(local: here).canCopyToDrive)
        XCTAssertTrue(entry(local: here).canMoveToDrive)
        XCTAssertFalse(entry(local: here).canBringBack)
        XCTAssertTrue(entry(remote: here).canBringBack)
        XCTAssertFalse(entry(remote: here).canCopyToDrive)
        XCTAssertFalse(entry(remote: here).canMoveToDrive)
        // Synced: no copy either way, but Move (delete local) is allowed.
        XCTAssertFalse(entry(local: here, remote: here).canCopyToDrive)
        XCTAssertTrue(entry(local: here, remote: here).canMoveToDrive)
        XCTAssertFalse(entry(local: here, remote: here).canBringBack)
        let gone = location(path: "cat.jpg", present: false)
        XCTAssertFalse(entry(local: gone).canCopyToDrive)
        XCTAssertFalse(entry(local: gone).canMoveToDrive)
        XCTAssertFalse(entry(remote: gone).canBringBack)
        // Local present, remote copy vanished: still movable.
        XCTAssertTrue(entry(local: here, remote: gone).canMoveToDrive)
        // Local vanished, remote present: Remote, bring back only.
        XCTAssertFalse(entry(local: gone, remote: here).canMoveToDrive)
        XCTAssertTrue(entry(local: gone, remote: here).canBringBack)
    }

    // REQ-MI-4: after Move to Drive the local location is cleared
    // (nil, not not-present), so a rescan that no longer finds the
    // local file keeps the entry Remote — not Missing, not revived.
    func testREQ_MI_4_moveLeavesRemoteAfterReconcile() {
        let here = location(path: "cat.jpg")
        let moved = entry(id: "m", local: nil, remote: here)
        let scannedRemote = [PondScannedFile(
            side: .remote, location: here, name: "cat.jpg", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "jpg")]
        let result = PondManagedIndex.reconcile(
            entries: [moved], scannedLocal: [], scannedRemote: scannedRemote,
            remoteScanned: true, activeSourceIDs: [], now: now)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.status, .remote)
        XCTAssertNil(result.first?.local)
    }

    // REQ-MI-1: index JSON round-trip carries the version.
    func testREQ_MI_1_indexRoundTripWithVersion() throws {
        let file = PondManagedIndexFile(
            updatedAt: now,
            entries: [entry(
                id: "id-1", sha256: "abc",
                local: location(path: "cat.jpg"),
                remote: location(kind: .pickedFolder, sourceID: "s1", root: "Photos", path: "Photos/cat.jpg"))])
        let data = try PondManagedIndex.encode(file)
        // Compact encoding (REQ-MI-13 performance): no pretty
        // printing; checkpoints write this every 50 files.
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\n"))
        let object = try JSONSerialization.jsonObject(with: data)
        XCTAssertEqual((object as? [String: Any])?["version"] as? Int, 1)
        let decoded = PondManagedIndex.decode(data)
        XCTAssertEqual(decoded?.version, 1)
        XCTAssertEqual(decoded?.entries.count, 1)
        XCTAssertEqual(decoded?.entries.first?.id, "id-1")
        XCTAssertEqual(decoded?.entries.first?.sha256, "abc")
        XCTAssertEqual(decoded?.entries.first?.remote?.sourceID, "s1")
        XCTAssertEqual(decoded?.entries.first?.status, .synced)
        // Unknown version / garbage rebuilds instead of crashing.
        XCTAssertNil(PondManagedIndex.decode(Data("{\"version\":99}".utf8)))
        XCTAssertNil(PondManagedIndex.decode(Data("not json".utf8)))
    }

    // REQ-MI-6: merge matches by id, then hash, then name+size+time.
    func testREQ_MI_6_mergeMatching() {
        let localCopy = entry(id: "same", local: location(path: "cat.jpg"))
        let remoteCopy = entry(id: "same", remote: location(path: "cat.jpg"))
        let byID = PondManagedIndex.merge(local: [localCopy], remote: [remoteCopy])
        XCTAssertEqual(byID.count, 1)
        XCTAssertEqual(byID.first?.status, .synced)

        let hashedLocal = entry(id: "a", name: "x.bin", sha256: "ff", local: location(path: "x.bin"))
        let hashedRemote = entry(id: "b", name: "renamed.bin", sha256: "ff", remote: location(path: "renamed.bin"))
        let byHash = PondManagedIndex.merge(local: [hashedLocal], remote: [hashedRemote])
        XCTAssertEqual(byHash.count, 1)
        XCTAssertEqual(byHash.first?.status, .synced)

        let plainLocal = entry(id: "a", local: location(path: "cat.jpg"))
        let plainRemote = entry(id: "b", modified: 1_699_000_001, remote: location(path: "elsewhere/cat.jpg"))
        let byName = PondManagedIndex.merge(local: [plainLocal], remote: [plainRemote])
        XCTAssertEqual(byName.count, 1)
        XCTAssertEqual(byName.first?.status, .synced)

        // Different size: not the same file, stays two entries.
        let other = entry(id: "c", size: 200, remote: location(path: "cat.jpg"))
        XCTAssertEqual(PondManagedIndex.merge(local: [plainLocal], remote: [other]).count, 2)
    }




    // Orphan cleanup: neither-side entries are removed when
    // both sides were scanned; kept without a drive scan.
    func testOrphanCleanup() {
        let orphan = entry(
            id: "o", local: location(path: "gone.jpg"),
            remote: location(path: "gone.jpg"))
        let kept = entry(id: "k", local: location(path: "here.jpg"))
        let scanned = [PondScannedFile(
            side: .local, location: location(path: "here.jpg"),
            name: "here.jpg", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000),
            type: "jpg")]
        let withDrive = PondManagedIndex.reconcile(
            entries: [orphan, kept],
            scannedLocal: scanned, scannedRemote: [],
            remoteScanned: true, activeSourceIDs: [], now: now)
        XCTAssertEqual(withDrive.map(\.id), ["k"])
        let noDrive = PondManagedIndex.reconcile(
            entries: [orphan, kept],
            scannedLocal: scanned, scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [], now: now)
        XCTAssertEqual(Set(noDrive.map(\.id)), ["o", "k"])
    }


    // Duplicate drive copies: Synced pointing at "name 2.ext"
    // plus Remote original merge into one Synced entry; the
    // extra file is reported as orphan for deletion.
    func testMergeDuplicateRemoteCopies() {
        let synced = entry(
            id: "s", name: "cat.jpg", size: 100,
            local: location(path: "cat.jpg"),
            remote: location(path: "cat 2.jpg"))
        let remote = entry(
            id: "r", name: "cat.jpg", size: 100,
            remote: location(path: "cat.jpg"))
        let (merged, orphans) =
            PondManagedIndex.mergeDuplicateRemoteCopies([synced, remote])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.status, .synced)
        XCTAssertEqual(merged.first?.remote?.relativePath, "cat.jpg")
        XCTAssertEqual(orphans, ["cat 2.jpg"])

        // Local + Remote same name/size attach without orphan.
        let local = entry(
            id: "l", name: "dog.jpg", size: 50,
            local: location(path: "dog.jpg"))
        let dogRemote = entry(
            id: "d", name: "dog.jpg", size: 50,
            remote: location(path: "dog.jpg"))
        let (attached, none) =
            PondManagedIndex.mergeDuplicateRemoteCopies([local, dogRemote])
        XCTAssertEqual(attached.count, 1)
        XCTAssertEqual(attached.first?.status, .synced)
        XCTAssertTrue(none.isEmpty)

        // Live Photo paired MOV groups into the Synced photo.
        let photo = entry(
            id: "p", name: "IMG_4402.HEIC", size: 1700,
            local: location(path: "IMG_4402.HEIC"),
            remote: location(path: "IMG_4402.HEIC"))
        let video = entry(
            id: "v", name: "IMG_4402.MOV", size: 3100,
            remote: location(path: "IMG_4402.MOV"))
        let (grouped, noOrphans) =
            PondManagedIndex.mergeDuplicateRemoteCopies([photo, video])
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped.first?.pairedRemote?.relativePath,
                       "IMG_4402.MOV")
        XCTAssertEqual(grouped.first?.displaySize, 4800)
        XCTAssertTrue(noOrphans.isEmpty)
    }

    // Migration-collision extras: "name 2.ext" beside a
    // same-size original in the same date folder is deleted;
    // no original, different size, or different folder keeps it.
    func testUniqueNamedExtraPaths() {
        let extras = PondManagedIndex.uniqueNamedExtraPaths(files: [
            (path: "2026-12-16/IMG_4402.MOV", size: 3100),
            (path: "2026-12-16/IMG_4402 2.MOV", size: 3100),
            (path: "2026-12-16/IMG_4402 3.MOV", size: 999),
            (path: "2026-12-15/IMG_4402 2.MOV", size: 3100),
            (path: "cat.jpg", size: 100),
            (path: "cat 2.jpg", size: 100),
            (path: "dog 2.jpg", size: 50),
        ])
        XCTAssertEqual(Set(extras),
                       ["2026-12-16/IMG_4402 2.MOV", "cat 2.jpg"])
    }

    // REQ-MI-1: split indexes — local index stores only local
    // info, drive index only drive info; Synced is derived by
    // merging (same identity in both).
    func testREQ_MI_1_splitIndexes() {
        let synced = entry(
            id: "s", name: "cat.jpg",
            local: location(path: "cat.jpg"),
            remote: location(path: "cat.jpg"))
        let localOnlyEntry = entry(
            id: "l", name: "dog.jpg", size: 200,
            local: location(path: "dog.jpg"))
        let remoteOnlyEntry = entry(
            id: "r", name: "bird.jpg", size: 300,
            remote: location(path: "bird.jpg"))
        let all = [synced, localOnlyEntry, remoteOnlyEntry]

        let localIndex = PondManagedIndex.localOnly(all)
        XCTAssertEqual(Set(localIndex.map(\.id)), ["s", "l"])
        XCTAssertTrue(localIndex.allSatisfy { $0.remote == nil })
        XCTAssertTrue(localIndex.allSatisfy { $0.local != nil })

        let driveIndex = PondManagedIndex.remoteOnly(all)
        XCTAssertEqual(Set(driveIndex.map(\.id)), ["s", "r"])
        XCTAssertTrue(driveIndex.allSatisfy { $0.local == nil })
        XCTAssertTrue(driveIndex.allSatisfy { $0.remote != nil })

        // No drive: local index alone shows no Remote entries.
        XCTAssertFalse(localIndex.contains { $0.status == .remote })

        // Merging the split indexes derives Synced again.
        let merged = PondManagedIndex.merge(
            local: localIndex, remote: driveIndex)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(
            merged.first { $0.id == "s" }?.status, .synced)
        XCTAssertEqual(
            merged.first { $0.id == "l" }?.status, .local)
        XCTAssertEqual(
            merged.first { $0.id == "r" }?.status, .remote)
    }

    // REQ-MI-6 regression (2026-12-16): a Synced Photos entry
    // plus a Remote-only duplicate sharing the same drive slot
    // (drive-index merge under a different modified time) must
    // collapse to one Synced entry — no orphan duplicates.
    func testREQ_MI_6_dedupeSameSlot() {
        let photos = location(
            kind: .photos, sourceID: "asset-1", root: "Photos",
            path: "cat.jpg")
        let drive = location(path: "cat.jpg")
        let synced = entry(
            id: "a", modified: 1_699_000_000,
            local: photos, remote: drive)
        // Same drive slot, export-time modified: isSameFile
        // alone would NOT match these.
        let duplicate = entry(
            id: "b", modified: 1_700_000_000, remote: drive)
        let deduped = PondManagedIndex.dedupeSameSlot([synced, duplicate])
        XCTAssertEqual(deduped.count, 1)
        XCTAssertEqual(deduped.first?.status, .synced)
        XCTAssertEqual(deduped.first?.local?.kind, .photos)

        // Merge path: drive index brings the duplicate back.
        let merged = PondManagedIndex.merge(
            local: [synced], remote: [duplicate])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.status, .synced)

        // Reconcile path: rescan finds both slots once; the
        // duplicate does not survive as Remote.
        let scannedLocal = PondScannedFile(
            side: .local, location: photos, name: "cat.jpg",
            size: 100, created: nil,
            modified: Date(timeIntervalSince1970: 1_699_000_000),
            type: "jpg", sha256: nil)
        let scannedRemote = PondScannedFile(
            side: .remote, location: drive, name: "cat.jpg",
            size: 100, created: nil,
            modified: Date(timeIntervalSince1970: 1_700_000_000),
            type: "jpg", sha256: nil)
        let reconciled = PondManagedIndex.reconcile(
            entries: [synced, duplicate],
            scannedLocal: [scannedLocal],
            scannedRemote: [scannedRemote],
            remoteScanned: true,
            activeSourceIDs: [], now: now)
        XCTAssertEqual(reconciled.count, 1)
        XCTAssertEqual(reconciled.first?.status, .synced)

        // Different slots stay separate entries.
        let other = entry(id: "c", remote: location(path: "dog.jpg"))
        XCTAssertEqual(
            PondManagedIndex.dedupeSameSlot([synced, other]).count, 2)
    }

    // REQ-MI-6: reconcile marks vanished copies Missing, keeps
    // disconnected-drive state, and drops removed sources.
    func testREQ_MI_6_reconcile() {
        let known = entry(id: "k", local: location(path: "cat.jpg"), remote: location(path: "cat.jpg"))
        let vanished = PondManagedIndex.reconcile(
            entries: [known], scannedLocal: [], scannedRemote: [],
            remoteScanned: true, activeSourceIDs: [], now: now)
        // Orphan cleanup: found on neither side with both
        // scanned -> removed, not shown as Missing.
        XCTAssertEqual(vanished.count, 0)

        // Drive not connected: remote state is preserved.
        let offline = PondManagedIndex.reconcile(
            entries: [known], scannedLocal: [], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [], now: now)
        XCTAssertEqual(offline.first?.status, .remote)

        // Removed picked source: its location is dropped; an entry
        // with nothing left disappears (stop managing, files untouched).
        let picked = entry(
            id: "p",
            local: location(kind: .pickedFolder, sourceID: "gone", root: "Docs", path: "a.txt"))
        let dropped = PondManagedIndex.reconcile(
            entries: [picked], scannedLocal: [], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [], now: now)
        XCTAssertEqual(dropped.count, 0)
    }

    // REQ-MI-6: a scanned copy on the other side attaches to the
    // existing entry (becomes Synced); a new file becomes an entry.
    func testREQ_MI_6_reconcileAttachesAndAdds() {
        let known = entry(id: "k", local: location(path: "cat.jpg"))
        let remoteScan = PondScannedFile(
            side: .remote, location: location(path: "cat.jpg"),
            name: "cat.jpg", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "jpg")
        let newScan = PondScannedFile(
            side: .remote, location: location(path: "dog.jpg"),
            name: "dog.jpg", size: 50,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "jpg")
        let localScan = PondScannedFile(
            side: .local, location: location(path: "cat.jpg"),
            name: "cat.jpg", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "jpg")
        let result = PondManagedIndex.reconcile(
            entries: [known],
            scannedLocal: [localScan],
            scannedRemote: [remoteScan, newScan],
            remoteScanned: true, activeSourceIDs: [], now: now)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first(where: { $0.id == "k" })?.status, .synced)
        XCTAssertEqual(result.first(where: { $0.name == "dog.jpg" })?.status, .remote)
    }

    // REQ-MI-3: keyword filter + top-100 + Load More paging.
    func testREQ_MI_3_filterAndPaging() {
        var entries = (0..<250).map {
            entry(id: "id-\($0)", name: "photo-\($0).jpg", local: location(path: "photo-\($0).jpg"))
        }
        entries.append(entry(id: "doc", name: "Résumé.pdf", type: "pdf", local: location(path: "Résumé.pdf")))
        XCTAssertEqual(PondManagedIndex.filter(entries, query: "resume").map(\.id), ["doc"])
        XCTAssertEqual(PondManagedIndex.filter(entries, query: "PHOTO-7").count, 11) // 7, 70...79
        XCTAssertEqual(PondManagedIndex.filter(entries, query: "  ").count, 251)

        let sorted = PondManagedIndex.sorted(entries, by: .name, ascending: true)
        let first = PondManagedIndex.page(sorted, limit: PondManagedIndex.pageSize)
        XCTAssertEqual(first.visible.count, 100)
        XCTAssertEqual(first.total, 251)
        XCTAssertTrue(first.hasMore)
        let secondLimit = PondManagedIndex.nextLimit(current: 100, total: 251)
        XCTAssertEqual(secondLimit, 200)
        let thirdLimit = PondManagedIndex.nextLimit(current: secondLimit, total: 251)
        XCTAssertEqual(thirdLimit, 251)
        let last = PondManagedIndex.page(sorted, limit: thirdLimit)
        XCTAssertEqual(last.visible.count, 251)
        XCTAssertFalse(last.hasMore)
    }

    // REQ-MI-3: every sort key, both directions.
    func testREQ_MI_3_sortKeys() {
        let here = location(path: "x")
        let a = entry(id: "a", name: "b.txt", size: 30, modified: 300, type: "txt", local: here)
        let b = entry(id: "b", name: "a.jpg", size: 10, modified: 100, type: "jpg", remote: here)
        let c = entry(id: "c", name: "c.pdf", size: 20, modified: 200, type: "pdf", local: here, remote: here)
        let all = [a, b, c]
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .name, ascending: true).map(\.id), ["b", "a", "c"])
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .name, ascending: false).map(\.id), ["c", "a", "b"])
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .time, ascending: true).map(\.id), ["b", "c", "a"])
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .time, ascending: false).map(\.id), ["a", "c", "b"])
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .type, ascending: true).map(\.id), ["b", "c", "a"])
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .size, ascending: true).map(\.id), ["b", "c", "a"])
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .size, ascending: false).map(\.id), ["a", "c", "b"])
        // Status rank: Synced, Local, Remote.
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .status, ascending: true).map(\.id), ["c", "a", "b"])
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .status, ascending: false).map(\.id), ["b", "a", "c"])
        // Location text: "Drive ..." sorts before "iPhone ...".
        XCTAssertEqual(PondManagedIndex.sorted(all, by: .location, ascending: true).first?.id, "b")
    }

    // REQ-MI-8: batch Copy/Move/Bring Back act only on eligible selections.
    func testREQ_MI_8_selectionEligibility() {
        let here = location(path: "x")
        let gone = location(path: "x", present: false)
        let localOnly = entry(id: "l", local: here)
        let remoteOnly = entry(id: "r", remote: here)
        let synced = entry(id: "s", local: here, remote: here)
        let missing = entry(id: "m", local: gone)
        let all = [localOnly, remoteOnly, synced, missing]
        let selected: Set<String> = ["l", "r", "s", "m"]
        XCTAssertEqual(
            PondManagedIndex.copyToDriveEligible(all, selectedIDs: selected).map(\.id), ["l"])
        // Move includes the Synced entry; Remote/Missing are skipped.
        XCTAssertEqual(
            PondManagedIndex.moveToDriveEligible(all, selectedIDs: selected).map(\.id), ["l", "s"])
        XCTAssertEqual(
            PondManagedIndex.bringBackEligible(all, selectedIDs: selected).map(\.id), ["r"])
        XCTAssertEqual(
            PondManagedIndex.copyToDriveEligible(all, selectedIDs: []).count, 0)
        XCTAssertEqual(
            PondManagedIndex.moveToDriveEligible(all, selectedIDs: ["r", "m"]).count, 0)
        XCTAssertEqual(
            PondManagedIndex.bringBackEligible(all, selectedIDs: ["l", "s"]).count, 0)
    }

    // REQ-MI-13: batch transfers process files in Managed Files
    // list order (the full filtered+sorted sequence handed in as
    // orderedIDs), not index order. Eligible entries missing
    // from the sequence keep index order after sequenced ones;
    // ineligible/unselected entries never appear.
    func testREQ_MI_13_listOrderProcessing() {
        let here = location(path: "x")
        // Index order a, b, c, d (all Local) + synced s.
        let all = [
            entry(id: "a", local: here),
            entry(id: "b", local: here),
            entry(id: "c", local: here),
            entry(id: "d", local: here),
            entry(id: "s", local: here, remote: here),
        ]
        let selected: Set<String> = ["a", "b", "c", "d", "s"]
        // List showed c, a, s, b (d selected then filtered out):
        // Copy takes c, a, b in list order, then d appended;
        // s is ineligible for Copy despite being sequenced.
        XCTAssertEqual(
            PondManagedIndex.copyToDriveEligible(
                all, selectedIDs: selected,
                orderedIDs: ["c", "a", "s", "b"]).map(\.id),
            ["c", "a", "b", "d"])
        // Move includes s at its list position.
        XCTAssertEqual(
            PondManagedIndex.moveToDriveEligible(
                all, selectedIDs: selected,
                orderedIDs: ["c", "a", "s", "b"]).map(\.id),
            ["c", "a", "s", "b", "d"])
        // No sequence (single context-menu action): index order.
        XCTAssertEqual(
            PondManagedIndex.copyToDriveEligible(
                all, selectedIDs: selected).map(\.id),
            ["a", "b", "c", "d"])
        // Duplicate IDs in the sequence keep first position.
        XCTAssertEqual(
            PondManagedIndex.inListOrder(
                Array(all.prefix(3)), orderedIDs: ["b", "b", "a"]).map(\.id),
            ["b", "a", "c"])
    }

    // REQ-MI-9: long-press column filters, AND-combined; empty
    // filter matches everything.
    func testREQ_MI_9_columnFilters() {
        let day: TimeInterval = 86_400
        let base: TimeInterval = 1_699_000_000
        let photos = location(kind: .pickedFolder, sourceID: "p", root: "Photos", path: "cat.jpg")
        let a = entry(id: "a", name: "Résumé.pdf", size: 500, created: base,
                      type: "pdf", local: location(path: "Résumé.pdf"))
        let b = entry(id: "b", name: "cat.jpg", size: 2_000_000, created: base + day,
                      type: "jpg", local: photos, remote: location(path: "cat.jpg"))
        let c = entry(id: "c", name: "dog.jpg", size: 3_000_000, created: base + 2 * day,
                      type: "jpg", remote: location(path: "dog.jpg"))
        let d = entry(id: "d", name: "notes.txt", size: 50,
                      type: "txt", local: location(path: "notes.txt"))
        let all = [a, b, c, d]
        func ids(_ filter: PondManagedFilter) -> [String] {
            PondManagedIndex.apply(filter, to: all).map(\.id)
        }

        XCTAssertEqual(ids(PondManagedFilter()), ["a", "b", "c", "d"])

        var byName = PondManagedFilter(); byName.nameSubstring = "resume"
        XCTAssertEqual(ids(byName), ["a"]) // diacritic-insensitive

        var byType = PondManagedFilter(); byType.types = ["JPG", "PDF"]
        XCTAssertEqual(ids(byType), ["a", "b", "c"])

        // Single day (inclusive bounds) and range; no created date
        // (d) never matches an active time filter.
        var oneDay = PondManagedFilter()
        oneDay.createdFrom = Date(timeIntervalSince1970: base + day)
        oneDay.createdTo = Date(timeIntervalSince1970: base + day)
        XCTAssertEqual(ids(oneDay), ["b"])
        var range = PondManagedFilter()
        range.createdFrom = Date(timeIntervalSince1970: base)
        range.createdTo = Date(timeIntervalSince1970: base + day)
        XCTAssertEqual(ids(range), ["a", "b"])
        var fromOnly = PondManagedFilter()
        fromOnly.createdFrom = Date(timeIntervalSince1970: base + day)
        XCTAssertEqual(ids(fromOnly), ["b", "c"])

        var byStatus = PondManagedFilter(); byStatus.statuses = [.synced, .remote]
        XCTAssertEqual(ids(byStatus), ["b", "c"])

        // Location matches either copy's label.
        var byLocation = PondManagedFilter(); byLocation.locations = ["Drive MyDataPond"]
        XCTAssertEqual(ids(byLocation), ["b", "c"])
        byLocation.locations = ["iPhone Photos"]
        XCTAssertEqual(ids(byLocation), ["b"])

        var bySize = PondManagedFilter()
        bySize.minSize = 1_000_000; bySize.maxSize = 2_000_000
        XCTAssertEqual(ids(bySize), ["b"]) // bounds inclusive

        // AND combination across columns.
        var combined = PondManagedFilter()
        combined.types = ["JPG"]
        combined.statuses = [.remote]
        combined.nameSubstring = "dog"
        XCTAssertEqual(ids(combined), ["c"])
        combined.nameSubstring = "cat"
        XCTAssertEqual(ids(combined), [])

        // Active-count indicators per column.
        XCTAssertEqual(byType.activeCount(for: .type), 2)
        XCTAssertEqual(byName.activeCount(for: .name), 1)
        XCTAssertEqual(PondManagedFilter().activeCount(for: .status), 0)
        XCTAssertTrue(PondManagedFilter().isEmpty)
        XCTAssertFalse(bySize.isEmpty)

        // Distinct checklist values with counts.
        XCTAssertEqual(
            PondManagedIndex.distinctTypes(all).map { "\($0.label):\($0.count)" },
            ["JPG:2", "PDF:1", "TXT:1"])
        XCTAssertEqual(
            PondManagedIndex.distinctLocations(all).map { "\($0.label):\($0.count)" },
            ["Drive MyDataPond:2", "iPhone MyDataPond:2", "iPhone Photos:1"])
    }

    // REQ-MI-9: hierarchical Location filter — tree nodes are
    // folder prefixes of full copy paths; selecting any node
    // matches copies under it. Detached drive: Archived counts
    // as the phone copy alone.
    func testREQ_MI_9_locationHierarchyAndDetachedCounts() {
        let deep = entry(
            id: "deep", name: "IMG_E6807.JPG",
            remote: location(
                kind: .pickedFolder, sourceID: "k", root: "kingston",
                path: "old-backups/106APPLE/IMG_E6807.JPG"))
        let shallow = entry(
            id: "shallow", name: "IMG_1.JPG",
            remote: location(
                kind: .pickedFolder, sourceID: "k", root: "kingston",
                path: "old-backups/IMG_1.JPG"))
        let archived = entry(
            id: "arch", name: "IMG_2.JPG",
            local: location(
                kind: .photos, sourceID: "a2", root: "Photos",
                path: "IMG_2.JPG"),
            remote: location(path: "2026-12-16/IMG_2.JPG"))
        let all = [deep, shallow, archived]

        XCTAssertEqual(
            deep.locationPaths,
            ["Drive kingston/old-backups/106APPLE/IMG_E6807.JPG"])
        XCTAssertEqual(
            deep.locationPrefixes,
            ["Drive kingston", "Drive kingston/old-backups",
             "Drive kingston/old-backups/106APPLE"])
        XCTAssertEqual(archived.locationPrefixes,
                       ["iPhone Photos", "Drive MyDataPond",
                        "Drive MyDataPond/2026-12-16"])

        let tree = PondManagedIndex.locationTree(all)
        XCTAssertEqual(tree.map(\.path),
                       ["Drive kingston", "Drive MyDataPond",
                        "iPhone Photos"])
        let kingston = tree.first { $0.path == "Drive kingston" }
        XCTAssertEqual(kingston?.count, 2)
        XCTAssertEqual(kingston?.children.map(\.name), ["old-backups"])
        XCTAssertEqual(kingston?.children.first?.count, 2)
        XCTAssertEqual(
            kingston?.children.first?.children.map(\.name),
            ["106APPLE"])
        XCTAssertEqual(
            kingston?.children.first?.children.first?.count, 1)
        XCTAssertEqual(
            tree.first { $0.path == "iPhone Photos" }?.children, [])

        func ids(_ prefix: String) -> [String] {
            var filter = PondManagedFilter()
            filter.locations = [prefix]
            return PondManagedIndex.apply(filter, to: all).map(\.id)
        }
        XCTAssertEqual(ids("Drive kingston"), ["deep", "shallow"])
        XCTAssertEqual(ids("Drive kingston/old-backups"),
                       ["deep", "shallow"])
        XCTAssertEqual(ids("Drive kingston/old-backups/106APPLE"),
                       ["deep"])
        XCTAssertEqual(ids("Drive MyDataPond/2026-12-16"), ["arch"])
        XCTAssertEqual(ids("iPhone Photos"), ["arch"])
        // Prefix must end at a folder boundary.
        XCTAssertEqual(ids("Drive king"), [])

        // Detached: Archived -> Offline/iCloud, others unchanged.
        XCTAssertEqual(archived.status, .synced)
        XCTAssertEqual(
            archived.effectiveStatus(driveConnected: true), .synced)
        XCTAssertEqual(
            archived.effectiveStatus(driveConnected: false), .local)
        var downloading = archived
        downloading.needsDownload = true
        XCTAssertEqual(downloading.status, .syncedICloud)
        XCTAssertEqual(
            downloading.effectiveStatus(driveConnected: false),
            .iCloud)
        XCTAssertEqual(
            deep.effectiveStatus(driveConnected: false), .remote)
    }

    // REQ-MI-10: Photos is a built-in local source; the Settings
    // toggle can turn it off. Off drops Photos locations only
    // (Photos-only entries disappear, Synced becomes Remote);
    // on again rescans and re-attaches. Access not granted keeps
    // last known state; an asset deleted externally goes Missing.
    func testREQ_MI_10_photosToggle() {
        let photo = location(kind: .photos, sourceID: "asset-1", root: "Photos", path: "cat.jpg")
        let drive = location(path: "cat.jpg")
        let photosOnly = entry(id: "ph", local: photo)
        let synced = entry(id: "sy", local: photo, remote: drive)
        XCTAssertEqual(photosOnly.status, .local)
        XCTAssertEqual(photosOnly.locationLabels, ["iPhone Photos"])
        XCTAssertTrue(photosOnly.canCopyToDrive)
        XCTAssertTrue(photosOnly.canMoveToDrive)

        // Toggle OFF: Photos-only entry drops, Synced becomes Remote.
        let off = PondManagedIndex.reconcile(
            entries: [photosOnly, synced],
            scannedLocal: [], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [],
            photosManaged: false, photosScanned: false, now: now)
        XCTAssertEqual(off.map(\.id), ["sy"])
        XCTAssertEqual(off.first?.status, .remote)
        XCTAssertNil(off.first?.local)

        // Toggle back ON: the rescan re-attaches by name+size+time.
        let scan = PondScannedFile(
            side: .local, location: photo, name: "cat.jpg", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "jpg")
        let backOn = PondManagedIndex.reconcile(
            entries: off, scannedLocal: [scan], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [],
            photosManaged: true, photosScanned: true, now: now)
        XCTAssertEqual(backOn.count, 1)
        XCTAssertEqual(backOn.first?.status, .synced)
        XCTAssertEqual(backOn.first?.local?.kind, .photos)
        XCTAssertEqual(backOn.first?.local?.sourceID, "asset-1")

        // Toggle ON but access not granted: not scanned, last known
        // Photos state is kept (not marked Missing).
        let unauthorized = PondManagedIndex.reconcile(
            entries: [photosOnly], scannedLocal: [], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [],
            photosManaged: true, photosScanned: false, now: now)
        XCTAssertEqual(unauthorized.first?.status, .local)

        // Asset deleted in Photos: scanned and not found -> Missing
        // (kept in the index, like any vanished copy).
        let deleted = PondManagedIndex.reconcile(
            entries: [photosOnly], scannedLocal: [], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [],
            photosManaged: true, photosScanned: true, now: now)
        XCTAssertEqual(deleted.count, 1)
        XCTAssertEqual(deleted.first?.status, .missing)

        // A fresh Photos scan creates a Local entry, and the photos
        // kind round-trips through index version 1 JSON.
        let fresh = PondManagedIndex.reconcile(
            entries: [], scannedLocal: [scan], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: [],
            photosManaged: true, photosScanned: true, now: now)
        XCTAssertEqual(fresh.first?.status, .local)
        let file = PondManagedIndexFile(updatedAt: now, entries: fresh)
        let decoded = PondManagedIndex.decode(
            try! PondManagedIndex.encode(file))
        XCTAssertEqual(decoded?.entries.first?.local?.kind, .photos)
        XCTAssertEqual(decoded?.entries.first?.local?.sourceID, "asset-1")
    }

    // REQ-MI-11: each picked source has a Settings toggle. Off
    // drops that source's locations only (local-only entries
    // disappear, Synced becomes Remote, a disabled remote source
    // leaves Local) without marking anything Missing; the source
    // stays configured, so on again rescans and re-attaches.
    func testREQ_MI_11_sourceToggle() {
        let localPick = location(
            kind: .pickedFolder, sourceID: "docs", root: "Docs", path: "a.txt")
        let remotePick = location(
            kind: .pickedFolder, sourceID: "drive-docs", root: "Docs", path: "b.txt")
        let localOnly = entry(
            id: "lo", name: "c.txt",
            local: location(
                kind: .pickedFolder, sourceID: "docs", root: "Docs", path: "c.txt"))
        let synced = entry(
            id: "sy", name: "a.txt", local: localPick,
            remote: location(path: "a.txt"))
        let remoteOnly = entry(
            id: "ro", name: "b.txt",
            local: location(path: "b.txt"), remote: remotePick)
        let all = [localOnly, synced, remoteOnly]
        let active: Set<String> = ["docs", "drive-docs"]

        // Settings row counts come from the index entries.
        XCTAssertEqual(
            PondManagedIndex.sourceFileCount(all, sourceID: "docs"), 2)
        XCTAssertEqual(
            PondManagedIndex.sourceFileCount(all, sourceID: "drive-docs"), 1)
        XCTAssertEqual(
            PondManagedIndex.sourceFileCount(all, sourceID: "nope"), 0)

        // Local source OFF (still configured, not scanned): its
        // entries drop / become Remote; nothing goes Missing.
        let off = PondManagedIndex.reconcile(
            entries: all, scannedLocal: [], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: active,
            disabledSourceIDs: ["docs"], now: now)
        XCTAssertEqual(Set(off.map(\.id)), ["sy", "ro"])
        XCTAssertEqual(off.first(where: { $0.id == "sy" })?.status, .remote)
        XCTAssertNil(off.first(where: { $0.id == "sy" })?.local)
        XCTAssertEqual(
            PondManagedIndex.sourceFileCount(off, sourceID: "docs"), 0)

        // Remote source OFF too: the Synced entry's local copy
        // (managed folder) keeps it Local, remote pick dropped.
        let managedLocal = PondScannedFile(
            side: .local, location: location(path: "b.txt"),
            name: "b.txt", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "txt")
        let managedRemote = PondScannedFile(
            side: .remote, location: location(path: "a.txt"),
            name: "a.txt", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "txt")
        let bothOff = PondManagedIndex.reconcile(
            entries: all, scannedLocal: [managedLocal],
            scannedRemote: [managedRemote],
            remoteScanned: true, activeSourceIDs: active,
            disabledSourceIDs: ["docs", "drive-docs"], now: now)
        XCTAssertEqual(Set(bothOff.map(\.id)), ["sy", "ro"])
        XCTAssertEqual(bothOff.first(where: { $0.id == "ro" })?.status, .local)
        XCTAssertNil(bothOff.first(where: { $0.id == "ro" })?.remote)

        // Back ON: the rescan re-attaches to the surviving entry
        // (name+size+time) and recreates the dropped one as Local.
        let scan = PondScannedFile(
            side: .local, location: localPick, name: "a.txt", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "txt")
        let scanC = PondScannedFile(
            side: .local,
            location: location(
                kind: .pickedFolder, sourceID: "docs", root: "Docs", path: "c.txt"),
            name: "c.txt", size: 100,
            modified: Date(timeIntervalSince1970: 1_699_000_000), type: "txt")
        let backOn = PondManagedIndex.reconcile(
            entries: off, scannedLocal: [scan, scanC], scannedRemote: [],
            remoteScanned: false, activeSourceIDs: active,
            disabledSourceIDs: [], now: now)
        XCTAssertEqual(backOn.count, 3)
        XCTAssertEqual(backOn.first(where: { $0.id == "sy" })?.status, .synced)
        XCTAssertEqual(
            backOn.first(where: { $0.id == "sy" })?.local?.sourceID, "docs")
    }

    // REQ-DR-8: managed bytes on the drive count each present
    // remote copy once; local-only and missing-remote entries
    // add nothing.
    func testREQ_DR_8_managedRemoteBytes() {
        let here = location(path: "cat.jpg")
        let gone = location(path: "cat.jpg", present: false)
        let entries = [
            entry(size: 100, local: here, remote: here),   // Synced: once
            entry(size: 200, remote: here),                // Remote
            entry(size: 400, local: here),                 // Local only
            entry(size: 800, local: here, remote: gone),   // remote missing
            entry(size: -50, remote: here),                // clamped
        ]
        XCTAssertEqual(PondManagedIndex.managedRemoteBytes(entries), 300)
        XCTAssertEqual(PondManagedIndex.managedRemoteBytes([]), 0)
    }
}

extension ManagedIndexTests {
    func testModeDefaultsAndStateRoundTrip() throws {
        let roots = [
            "iPhone Photos", "iPhone MyDataPond",
            "iPhone god-s-word-export", "Drive kingston",
            "Drive MyDataPond",
        ]
        let archive = PondMode.archive.defaultState(roots: roots)
        XCTAssertEqual(archive.sortField, .size)
        XCTAssertFalse(archive.ascending)
        // Pre-selections are visible root nodes, individually
        // checked in the tree — no hidden bare "iPhone".
        XCTAssertEqual(archive.locations, [
            "iPhone Photos", "iPhone MyDataPond",
            "iPhone god-s-word-export",
        ])
        XCTAssertEqual(
            PondMode.duplicates.defaultState(roots: roots).sortField,
            .name)
        XCTAssertTrue(
            PondMode.duplicates.defaultState(roots: roots)
                .filter.isEmpty)
        XCTAssertEqual(
            PondMode.retrieve.defaultState(roots: roots).locations,
            ["Drive kingston", "Drive MyDataPond"])
        // One canvas, one word per mode; Settings is a mode
        // with no filter/sort state.
        XCTAssertEqual(
            PondMode.allCases.map(\.label),
            ["Archive", "Duplicates", "Retrieve", "Settings"])
        XCTAssertEqual(
            PondMode.allCases.map(\.rawValue),
            ["archive", "duplicates", "retrieve", "settings"])
        XCTAssertTrue(PondMode.archive.showsFiles)
        XCTAssertFalse(PondMode.settings.showsFiles)
        XCTAssertTrue(
            PondMode.settings.defaultState(roots: roots)
                .filter.isEmpty)
        XCTAssertEqual(
            try JSONDecoder().decode(
                PondMode.self,
                from: JSONEncoder().encode(PondMode.settings)),
            .settings)
        // Legacy stored hidden prefixes expand to visible roots;
        // user selections beside them are kept.
        let legacy = PondModeState(
            sortField: .size, ascending: false,
            locations: ["iPhone", "iPhone MyDataPond"])
        XCTAssertEqual(legacy.sanitized(roots: roots).locations, [
            "iPhone Photos", "iPhone MyDataPond",
            "iPhone god-s-word-export",
        ])
        // A user-cleared selection stays cleared.
        let cleared = PondModeState(
            sortField: .size, ascending: false, locations: [])
        XCTAssertTrue(cleared.sanitized(roots: roots).locations.isEmpty)
        // Bare side prefix no longer matches anything.
        var bare = PondManagedFilter()
        bare.locations = ["iPhone"]
        let photo = entry(
            size: 1, local: PondManagedLocation(
                kind: .photos, sourceID: nil, rootName: "Photos",
                relativePath: "IMG_1.JPG", present: true))
        XCTAssertFalse(bare.matches(photo))
        var visible = PondManagedFilter()
        visible.locations = ["iPhone MyDataPond"]
        XCTAssertFalse(visible.matches(photo))
        visible.locations = ["iPhone Photos"]
        XCTAssertTrue(visible.matches(photo))
        var filter = PondManagedFilter()
        filter.locations = ["Drive kingston/old-backups"]
        filter.types = ["JPG"]
        let state = PondModeState(
            sortField: .size, ascending: false, filter: filter)
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(
            PondModeState.self, from: data)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.filter.locations, filter.locations)
    }
}

extension ManagedIndexTests {
    func testPondPathAbsoluteRelativeBug() {
        let root = "/var/mobile/Containers/Data/Application/ABC/Documents/MyDataPond"
        let abs = "/private/var/mobile/Containers/Data/Application/ABC/Documents/MyDataPond/校園團契邀請夏季2026.pdf"
        XCTAssertEqual(
            PondPath.relative(path: abs, inside: root),
            "校園團契邀請夏季2026.pdf")
        XCTAssertEqual(
            PondPath.relative(path: root + "/a/b.pdf", inside: "/private" + root),
            "a/b.pdf")
        XCTAssertNil(PondPath.relative(path: "/etc/passwd", inside: root))
        // Existing stored absolute path: display + resolve repaired.
        let loc = PondManagedLocation(
            kind: .managedFolder, rootName: "MyDataPond",
            relativePath: abs)
        XCTAssertEqual(loc.displayPath, "MyDataPond/校園團契邀請夏季2026.pdf")
        XCTAssertEqual(
            PondPath.resolved(root: root, relativePath: abs),
            root + "/校園團契邀請夏季2026.pdf")
        XCTAssertEqual(
            PondPath.resolved(root: root, relativePath: "2026-12-16/x.pdf"),
            root + "/2026-12-16/x.pdf")
        XCTAssertEqual(
            PondPath.resolved(root: root, relativePath: "/Volumes/USB/x.pdf"),
            "/Volumes/USB/x.pdf")
        // Slot identity matches a correctly-scanned entry.
        let scanned = PondManagedLocation(
            kind: .managedFolder, rootName: "MyDataPond",
            relativePath: "校園團契邀請夏季2026.pdf")
        XCTAssertEqual(loc.slotKey, scanned.slotKey)
    }
}

extension ManagedIndexTests {
    func testPondDateFolderDestination() {
        // 2026-12-17 13:06 CST = 19:06 UTC.
        let date = Date(timeIntervalSince1970: 1_797_534_360)
        let chicago = TimeZone(identifier: "America/Chicago")!
        XCTAssertEqual(
            PondDateFolder.name(for: date, timeZone: chicago),
            "2026-12-17")
        // Retrieve and Archive share the dated layout.
        XCTAssertEqual(
            PondDateFolder.relativePath(
                fileName: "song.mp3", date: date,
                timeZone: chicago),
            "2026-12-17/song.mp3")
        XCTAssertTrue(PondDateFolder.isDateFolderName("2026-12-17"))
        XCTAssertFalse(PondDateFolder.isDateFolderName("MyDataPond"))
        XCTAssertFalse(PondDateFolder.isDateFolderName("2026-12-7"))
    }
}
