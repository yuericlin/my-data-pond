import Foundation

/// Pure, platform-independent description of one file or folder.
/// The app pairs this with a URL; PondCore never touches the file system.
public struct FileEntry: Equatable, Sendable {
    public var name: String
    public var isDirectory: Bool
    /// Size in bytes. Zero for folders (folder sizes are not computed).
    public var size: Int64
    public var modified: Date

    public init(name: String, isDirectory: Bool, size: Int64, modified: Date) {
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }
}

public enum SortField: String, CaseIterable, Sendable {
    case name
    case date
    case size
}

public enum PondSort {
    /// REQ-BR-3: folders always come first; within each group entries are
    /// ordered by `field` in the requested direction. Ties fall back to
    /// name so the order is deterministic.
    public static func sorted(_ entries: [FileEntry], by field: SortField, ascending: Bool) -> [FileEntry] {
        entries.sorted { areInIncreasingOrder($0, $1, by: field, ascending: ascending) }
    }

    /// Strict-weak-ordering comparator behind `sorted`, exposed so callers
    /// can sort their own item types by the entry they carry.
    public static func areInIncreasingOrder(
        _ a: FileEntry,
        _ b: FileEntry,
        by field: SortField,
        ascending: Bool
    ) -> Bool {
        if a.isDirectory != b.isDirectory {
            return a.isDirectory
        }
        let primary: ComparisonResult
        switch field {
        case .name:
            primary = compareNames(a.name, b.name)
        case .date:
            primary = compare(a.modified, b.modified)
        case .size:
            primary = compare(a.size, b.size)
        }
        if primary != .orderedSame {
            return ascending ? primary == .orderedAscending : primary == .orderedDescending
        }
        return compareNames(a.name, b.name) == .orderedAscending
    }

    static func compareNames(_ a: String, _ b: String) -> ComparisonResult {
        let la = a.lowercased()
        let lb = b.lowercased()
        if la == lb {
            if a == b { return .orderedSame }
            return a < b ? .orderedAscending : .orderedDescending
        }
        return la < lb ? .orderedAscending : .orderedDescending
    }

    static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        if a == b { return .orderedSame }
        return a < b ? .orderedAscending : .orderedDescending
    }
}

public enum PondSearch {
    /// REQ-BR-2: case- and diacritic-insensitive substring match on the name.
    /// An empty (or whitespace-only) query matches everything.
    public static func matches(name: String, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let foldedName = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let foldedQuery = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return foldedName.contains(foldedQuery)
    }

    public static func filter(_ entries: [FileEntry], query: String) -> [FileEntry] {
        entries.filter { matches(name: $0.name, query: query) }
    }
}
