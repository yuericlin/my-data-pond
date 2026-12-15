import Foundation
import PondCore

/// One row in the browser: PondCore metadata plus where it lives.
struct BrowserItem: Identifiable, Equatable {
    var url: URL
    var entry: FileEntry
    /// Path relative to the searched folder; set only for search results.
    var relativePath: String?

    var id: String { url.path }
    var isDirectory: Bool { entry.isDirectory }
    var name: String { entry.name }
}

/// File-system work. All functions are synchronous and may block on a slow
/// drive, so callers run them off the main thread. Mutations on the external
/// drive go through NSFileCoordinator where practical (REQ-OP-5).
enum FileOperations {
    private static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey,
        .fileSizeKey,
        .contentModificationDateKey,
    ]

    // MARK: - Listing and search

    static func list(folder: URL) throws -> [BrowserItem] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles]
        )
        // REQ-DR-7: never show the managed folder, even on volumes
        // where dotfiles are not flagged hidden.
        return urls
            .filter { !PondManagedDrive.isManagedFolderName($0.lastPathComponent) }
            .map { item(for: $0, relativePath: nil) }
    }

    /// REQ-BR-2: recursive name search under `folder`, capped so a huge
    /// drive cannot stall the UI. Hidden files/folders are skipped.
    static func search(folder: URL, query: String, cap: Int = 200) -> [BrowserItem] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var results: [BrowserItem] = []
        let basePath = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        for case let url as URL in enumerator {
            if PondManagedDrive.isManagedFolderName(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            if PondSearch.matches(name: url.lastPathComponent, query: query) {
                var relative = url.path
                if relative.hasPrefix(basePath) {
                    relative = String(relative.dropFirst(basePath.count))
                }
                results.append(item(for: url, relativePath: relative))
                if results.count >= cap { break }
            }
        }
        return results
    }

    static func subfolders(of folder: URL, excluding excluded: URL?) -> [BrowserItem] {
        let items = (try? list(folder: folder)) ?? []
        return items.filter { item in
            guard item.isDirectory else { return false }
            if let excluded {
                if item.url.path == excluded.path { return false }
                if item.url.path.hasPrefix(excluded.path + "/") { return false }
            }
            return true
        }
    }

    private static func item(for url: URL, relativePath: String?) -> BrowserItem {
        let values = try? url.resourceValues(forKeys: Set(resourceKeys))
        let entry = FileEntry(
            name: url.lastPathComponent,
            isDirectory: values?.isDirectory ?? false,
            size: Int64(values?.fileSize ?? 0),
            modified: values?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
        )
        return BrowserItem(url: url, entry: entry, relativePath: relativePath)
    }

    // MARK: - Mutations

    static func createFolder(named name: String, in folder: URL) throws {
        let destination = folder.appendingPathComponent(name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw PondError.message("A file or folder named “\(name)” already exists here.")
        }
        try coordinatedWrite(at: destination) {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        }
    }

    static func rename(item: BrowserItem, to newName: String) throws {
        let destination = item.url.deletingLastPathComponent()
            .appendingPathComponent(newName, isDirectory: item.isDirectory)
        guard destination.path != item.url.path else { return }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw PondError.message("A file or folder named “\(newName)” already exists here.")
        }
        try coordinatedWrite(at: item.url, options: .forMoving) {
            try FileManager.default.moveItem(at: item.url, to: destination)
        }
    }

    static func delete(item: BrowserItem) throws {
        try coordinatedWrite(at: item.url, options: .forDeleting) {
            try FileManager.default.removeItem(at: item.url)
        }
    }

    static func move(item: BrowserItem, toFolder folder: URL) throws {
        let destination = folder.appendingPathComponent(item.name, isDirectory: item.isDirectory)
        guard destination.path != item.url.path else {
            throw PondError.message("“\(item.name)” is already in that folder.")
        }
        guard !destination.path.hasPrefix(item.url.path + "/") else {
            throw PondError.message("A folder cannot be moved inside itself.")
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw PondError.message("A file or folder named “\(item.name)” already exists in that folder.")
        }
        try coordinatedWrite(at: item.url, options: .forMoving) {
            try FileManager.default.moveItem(at: item.url, to: destination)
        }
    }

    /// REQ-CP-1/REQ-CP-2: copy into `folder`, picking a unique name on
    /// collision instead of overwriting. Returns the destination URL.
    @discardableResult
    static func copy(source: URL, isDirectory: Bool, toFolder folder: URL) throws -> URL {
        let existing = Set(((try? list(folder: folder)) ?? []).map(\.name))
        let unique = PondNaming.uniqueName(
            for: source.lastPathComponent,
            isDirectory: isDirectory,
            existing: existing
        )
        let destination = folder.appendingPathComponent(unique, isDirectory: isDirectory)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    /// REQ-CP-3: import a picked file/folder. The picked URL is
    /// security-scoped; access is held only for the copy.
    static func importCopy(pickedURL: URL, toFolder folder: URL) throws {
        let accessing = pickedURL.startAccessingSecurityScopedResource()
        defer {
            if accessing { pickedURL.stopAccessingSecurityScopedResource() }
        }
        let values = try? pickedURL.resourceValues(forKeys: [.isDirectoryKey])
        try copy(source: pickedURL, isDirectory: values?.isDirectory ?? false, toFolder: folder)
    }

    // MARK: - Coordination

    private static func coordinatedWrite(
        at url: URL,
        options: NSFileCoordinator.WritingOptions = [],
        _ body: () throws -> Void
    ) throws {
        var coordinatorError: NSError?
        var bodyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinatorError) { _ in
            do {
                try body()
            } catch {
                bodyError = error
            }
        }
        if let coordinatorError {
            throw PondError.message(coordinatorError.localizedDescription)
        }
        if let bodyError {
            throw bodyError
        }
    }
}
