import Foundation
import Photos
import PondCore
import UniformTypeIdentifiers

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

/// PhotoKit access (REQ-PH-1, REQ-PH-4, REQ-PH-5, REQ-MI-10). Photos is not a folder, so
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

    // MARK: - Fetch options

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

    /// The original photo/video resource (not an edited rendering), plus
    /// the paired video for Live Photos.
    private nonisolated static func primaryResources(of asset: PHAsset) -> [PHAssetResource] {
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
    static func managedPhotoMetadata(
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) -> [ManagedPhotoMetadata] {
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
            if result.count % 100 == 0 {
                onProgress?(result.count, fetched.count)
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
    /// unique-named against `existingLowercased` — the caller
    /// caches the destination listing once per job (REQ-MI-13)
    /// and folds
    /// `writtenNames` back into it. A Live Photo's paired video
    /// follows with the same base name when free. Returns the
    /// primary file's name, every name written, and REQ-MI-14
    /// phase timings (PhotoKit lookup vs write). iCloud originals
    /// may download (network access allowed).
    static func exportAsset(
        localIdentifier: String,
        toFolder folder: URL,
        existingLowercased: Set<String>
    ) async throws -> (
        primaryName: String, writtenNames: [String],
        lookupSeconds: Double, writeSeconds: Double
    ) {
        let lookupStarted = Date()
        let fetched = PHAsset.fetchAssets(
            withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else {
            throw PondError.message("That item is no longer in Photos.")
        }
        let resources = primaryResources(of: asset)
        guard let primary = resources.first else {
            throw PondError.message("That item has no original file to copy.")
        }
        var taken = existingLowercased
        var written: [String] = []
        let primaryName = PondNaming.uniqueName(
            for: fileName(for: primary, asset: asset),
            isDirectory: false, existingLowercased: taken)
        let lookupSeconds = Date().timeIntervalSince(lookupStarted)
        let writeStarted = Date()
        try await write(resource: primary, to: folder.appendingPathComponent(primaryName))
        taken.insert(primaryName.lowercased())
        written.append(primaryName)
        for resource in resources.dropFirst() {
            // Paired video: same base name as the primary when the
            // extension allows, so the pair stays together.
            let paired = fileName(for: resource, asset: asset)
            let pairedExt = (paired as NSString).pathExtension
            let base = (primaryName as NSString).deletingPathExtension
            let wanted = pairedExt.isEmpty ? paired : "\(base).\(pairedExt)"
            let name = PondNaming.uniqueName(
                for: wanted, isDirectory: false, existingLowercased: taken)
            try await write(resource: resource, to: folder.appendingPathComponent(name))
            taken.insert(name.lowercased())
            written.append(name)
        }
        return (
            primaryName, written, lookupSeconds,
            Date().timeIntervalSince(writeStarted))
    }

    /// Probe whether each asset's original is on device:
    /// request its data with network disallowed; first chunk
    /// means local, error means iCloud download needed.
    /// Returns IDs that need download. Concurrent, cancellable
    /// per request after the first chunk.
    ///
    /// Each asset has a deadline: some PhotoKit requests call
    /// neither handler, which used to hang the whole scan on
    /// "Checking iCloud…". A timed-out asset is treated as
    /// on-device (needsDownload false) — archiving it still
    /// works, PhotoKit just downloads during export — so the
    /// scan always completes. Progress fires per asset.
    nonisolated static func probeNeedsDownload(
        localIdentifiers: [String],
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async -> Set<String> {
        var needs: Set<String> = []
        var done = 0
        onProgress(0, localIdentifiers.count)
        let batchSize = 24
        var index = 0
        while index < localIdentifiers.count {
            let batch = Array(
                localIdentifiers[index..<min(
                    index + batchSize, localIdentifiers.count)])
            index += batch.count
            await withTaskGroup(of: (String, Bool).self) { group in
                for id in batch {
                    group.addTask {
                        (id, await probeOne(localIdentifier: id))
                    }
                }
                for await (id, needsDownload) in group {
                    if needsDownload { needs.insert(id) }
                    done += 1
                    onProgress(done, localIdentifiers.count)
                }
            }
        }
        return needs
    }

    nonisolated private static func probeOne(
        localIdentifier: String
    ) async -> Bool {
        let requestBox = RequestIDBox()
        let result = await PondTimeout.race(
            seconds: 3,
            onTimeout: {
                if let requestID = requestBox.value {
                    PHAssetResourceManager.default()
                        .cancelDataRequest(requestID)
                }
            }
        ) {
            let fetched = PHAsset.fetchAssets(
                withLocalIdentifiers: [localIdentifier], options: nil)
            guard let asset = fetched.firstObject,
                  let resource = primaryResources(of: asset).first
            else { return false }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = false
            return await withCheckedContinuation { continuation in
                let once = ResumeOnce<Bool>()
                once.install(continuation)
                let requestID = PHAssetResourceManager.default()
                    .requestData(
                        for: resource, options: options,
                        dataReceivedHandler: { _ in
                            if once.resume(false) {
                                if let id = requestBox.value {
                                    PHAssetResourceManager.default()
                                        .cancelDataRequest(id)
                                }
                            }
                        },
                        completionHandler: { error in
                            once.resume(error != nil)
                        })
                requestBox.value = requestID
            }
        }
        // Timeout: treat as on-device (see above).
        return result ?? false
    }

    /// Thread-safe holder for the in-flight data request ID,
    /// so the timeout / first-chunk paths can cancel it.
    private final class RequestIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: PHAssetResourceDataRequestID?
        var value: PHAssetResourceDataRequestID? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    /// Lock-guarded single resume for PhotoKit handlers,
    /// which may fire on any queue.
    private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var resumed = false
        func install(_ continuation: CheckedContinuation<T, Never>) {
            lock.lock(); self.continuation = continuation; lock.unlock()
        }
        @discardableResult
        func resume(_ value: T) -> Bool {
            lock.lock()
            guard !resumed, let continuation else {
                lock.unlock(); return false
            }
            resumed = true
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
            return true
        }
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
