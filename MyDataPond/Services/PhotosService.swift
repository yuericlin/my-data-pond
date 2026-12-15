import Foundation
import Photos
import PondCore
import UniformTypeIdentifiers

/// One browsable Photos collection: Recents, or a user album (REQ-PH-2).
struct PhotoAlbumInfo: Identifiable, Equatable {
    /// "recents" for the whole library, otherwise the collection's
    /// local identifier.
    var id: String
    var title: String
    var count: Int
    var isRecents: Bool { id == PhotoAlbumInfo.recentsID }

    static let recentsID = "recents"
}

/// Metadata for one Photos asset in the managed index (REQ-MI-10).
/// Plain Sendable values extracted from PHAsset/PHAssetResource, so
/// scanning never carries PhotoKit objects across tasks.
struct ManagedPhotoMetadata: Sendable {
    var localIdentifier: String
    var name: String
    /// Primary (original photo/video) resource size; a Live Photo's
    /// paired video is exported alongside but is not counted here,
    /// so the entry size matches the primary drive copy.
    var size: Int64
    var created: Date?
    var modified: Date
    var type: String
}

/// PhotoKit access (REQ-PH-1...REQ-PH-5). Photos is not a folder, so
/// there is no bookmark to save: iOS remembers the user's authorization
/// answer, and the library is read through PhotoKit each time.
enum PhotosService {
    // MARK: - Authorization

    static func readWriteStatus() -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    /// Ask once; iOS remembers the answer (full, limited, or denied).
    static func requestReadWrite() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    // MARK: - Browsing

    private static func mediaOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue,
            PHAssetMediaType.video.rawValue
        )
        return options
    }

    /// Recents first, then user albums by title.
    static func albums() -> [PhotoAlbumInfo] {
        var result = [
            PhotoAlbumInfo(
                id: PhotoAlbumInfo.recentsID,
                title: "Recents",
                count: PHAsset.fetchAssets(with: mediaOptions()).count
            )
        ]
        let collections = PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .albumRegular,
            options: nil
        )
        var userAlbums: [PhotoAlbumInfo] = []
        collections.enumerateObjects { collection, _, _ in
            userAlbums.append(
                PhotoAlbumInfo(
                    id: collection.localIdentifier,
                    title: collection.localizedTitle ?? "Album",
                    count: PHAsset.fetchAssets(in: collection, options: mediaOptions()).count
                )
            )
        }
        userAlbums.sort {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        result.append(contentsOf: userAlbums)
        return result
    }

    /// Assets in an album, newest first. The fetch result stays lazy, so
    /// a large library does not materialize every asset up front.
    static func assets(in album: PhotoAlbumInfo) -> PHFetchResult<PHAsset> {
        if album.isRecents {
            return PHAsset.fetchAssets(with: mediaOptions())
        }
        let collections = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [album.id],
            options: nil
        )
        guard let collection = collections.firstObject else {
            return PHAsset.fetchAssets(withLocalIdentifiers: [], options: nil)
        }
        return PHAsset.fetchAssets(in: collection, options: mediaOptions())
    }

    // MARK: - Copy out of Photos

    /// REQ-PH-3: copy the original file of each selected photo/video
    /// into `folder`, unique-naming on collision (REQ-CP-2). Live Photos
    /// also copy their paired video. Returns how many assets were copied;
    /// throws a summary if any failed (the rest still copy).
    static func copyAssets(withIDs ids: [String], toFolder folder: URL) async throws -> Int {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var byID: [String: PHAsset] = [:]
        fetched.enumerateObjects { asset, _, _ in
            byID[asset.localIdentifier] = asset
        }
        var existing = Set(((try? FileOperations.list(folder: folder)) ?? []).map(\.name))
        var copied = 0
        var failures: [String] = []
        for id in ids {
            guard let asset = byID[id] else {
                failures.append("One selected item is no longer in Photos.")
                continue
            }
            do {
                for resource in primaryResources(of: asset) {
                    let name = PondNaming.uniqueName(
                        for: fileName(for: resource, asset: asset),
                        isDirectory: false,
                        existing: existing
                    )
                    let destination = folder.appendingPathComponent(name)
                    try await write(resource: resource, to: destination)
                    existing.insert(name)
                }
                copied += 1
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        if !failures.isEmpty {
            throw PondError.message(
                "Copied \(copied) of \(ids.count). \(failures.first ?? "Some items could not be copied.")"
            )
        }
        return copied
    }

    /// The original photo/video resource (not an edited rendering), plus
    /// the paired video for Live Photos.
    private static func primaryResources(of asset: PHAsset) -> [PHAssetResource] {
        let resources = PHAssetResource.assetResources(for: asset)
        let primaryType: PHAssetResourceType = asset.mediaType == .video ? .video : .photo
        var chosen = resources.filter { $0.type == primaryType }
        if chosen.isEmpty, let first = resources.first {
            chosen = [first]
        }
        chosen.append(contentsOf: resources.filter { $0.type == .pairedVideo })
        return chosen
    }

    private static func fileName(for resource: PHAssetResource, asset: PHAsset) -> String {
        if !resource.originalFilename.isEmpty {
            return resource.originalFilename
        }
        let ext = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension
            ?? (asset.mediaType == .video ? "mov" : "jpg")
        return "IMG.\(ext)"
    }

    private static func write(resource: PHAssetResource, to destination: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        // Originals may live only in iCloud; allow downloading them.
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(
                for: resource,
                toFile: destination,
                options: options
            ) { error in
                if let error {
                    continuation.resume(throwing: PondError.message(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Managed index (REQ-MI-10)

    /// Metadata for every image/video asset, newest first. Reads no
    /// thumbnails or file data; with limited access this is only the
    /// assets the user selected. Call only when authorized/limited.
    static func managedPhotoMetadata() -> [ManagedPhotoMetadata] {
        let fetched = PHAsset.fetchAssets(with: mediaOptions())
        var result: [ManagedPhotoMetadata] = []
        result.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            guard let resource = primaryResources(of: asset).first else { return }
            let name = fileName(for: resource, asset: asset)
            // PHAssetResource has no public fileSize; the KVC value
            // is the long-standing way to read it. Guarded: unknown
            // size records 0 rather than crashing.
            var size: Int64 = 0
            if resource.responds(to: NSSelectorFromString("fileSize")),
               let value = resource.value(forKey: "fileSize") as? NSNumber {
                size = value.int64Value
            }
            result.append(ManagedPhotoMetadata(
                localIdentifier: asset.localIdentifier,
                name: name,
                size: size,
                created: asset.creationDate,
                modified: asset.modificationDate ?? asset.creationDate
                    ?? Date(timeIntervalSince1970: 0),
                type: (name as NSString).pathExtension.lowercased()))
        }
        return result
    }

    /// Export one asset's original resource(s) into `folder`
    /// (REQ-MI-10 Copy/Move to Drive, preview). The primary file is
    /// unique-named against `existing`; a Live Photo's paired video
    /// follows with the same base name when free. Returns the
    /// primary file's name and every name written. iCloud originals
    /// may download (network access allowed).
    static func exportAsset(
        localIdentifier: String,
        toFolder folder: URL,
        existing: Set<String>
    ) async throws -> (primaryName: String, writtenNames: [String]) {
        let fetched = PHAsset.fetchAssets(
            withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else {
            throw PondError.message("That item is no longer in Photos.")
        }
        let resources = primaryResources(of: asset)
        guard let primary = resources.first else {
            throw PondError.message("That item has no original file to copy.")
        }
        var taken = existing
        var written: [String] = []
        let primaryName = PondNaming.uniqueName(
            for: fileName(for: primary, asset: asset),
            isDirectory: false, existing: taken)
        try await write(resource: primary, to: folder.appendingPathComponent(primaryName))
        taken.insert(primaryName)
        written.append(primaryName)
        for resource in resources.dropFirst() {
            // Paired video: same base name as the primary when the
            // extension allows, so the pair stays together.
            let paired = fileName(for: resource, asset: asset)
            let pairedExt = (paired as NSString).pathExtension
            let base = (primaryName as NSString).deletingPathExtension
            let wanted = pairedExt.isEmpty ? paired : "\(base).\(pairedExt)"
            let name = PondNaming.uniqueName(
                for: wanted, isDirectory: false, existing: taken)
            try await write(resource: resource, to: folder.appendingPathComponent(name))
            taken.insert(name)
            written.append(name)
        }
        return (primaryName, written)
    }

    /// Delete assets in ONE PhotoKit change request, so iOS shows a
    /// single system confirmation for the whole Move batch
    /// (REQ-MI-10). Returns false when the user cancels that
    /// confirmation (or PhotoKit refuses); the assets stay.
    static func deleteAssets(localIdentifiers: [String]) async -> Bool {
        guard !localIdentifiers.isEmpty else { return true }
        let fetched = PHAsset.fetchAssets(
            withLocalIdentifiers: localIdentifiers, options: nil)
        guard fetched.count > 0 else { return true }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(fetched)
            } completionHandler: { success, _ in
                continuation.resume(returning: success)
            }
        }
    }

    // MARK: - Save into Photos

    /// REQ-PH-4: add an image/video file to the Photos library. Asks for
    /// add-only authorization when it has not been decided yet.
    static func saveToPhotos(fileURL: URL, isVideo: Bool) async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard status == .authorized || status == .limited else {
            throw PondError.message(
                "MyDataPond does not have permission to add to Photos. "
                    + "Allow it in Settings > Privacy & Security > Photos > MyDataPond."
            )
        }
        let created = CreationFlag()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = isVideo
                    ? PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                    : PHAssetCreationRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
                created.value = request != nil
            } completionHandler: { success, error in
                if success && created.value {
                    continuation.resume()
                } else if let error {
                    continuation.resume(throwing: PondError.message(error.localizedDescription))
                } else {
                    continuation.resume(
                        throwing: PondError.message("Photos could not import “\(fileURL.lastPathComponent)”.")
                    )
                }
            }
        }
    }
}

/// Written inside PhotoKit's change block, read in its completion
/// handler; PhotoKit runs them in order.
private final class CreationFlag: @unchecked Sendable {
    var value = false
}
