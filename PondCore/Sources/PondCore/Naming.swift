import Foundation

public enum PondNaming {
    /// REQ-CP-2: returns `name` if it is free, otherwise "name 2.ext",
    /// "name 3.ext", ... Folders keep their whole name (a dot in a folder
    /// name is not an extension). Comparison is case-insensitive because
    /// FAT/exFAT volumes are case-insensitive.
    public static func uniqueName(for name: String, isDirectory: Bool, existing: Set<String>) -> String {
        uniqueName(
            for: name, isDirectory: isDirectory,
            existingLowercased: Set(existing.map { $0.lowercased() }))
    }

    /// Same, against a caller-cached set of already-lowercased
    /// names (REQ-MI-13): batch transfers cache the destination
    /// listing once per job, so picking each name is O(1) instead
    /// of re-lowercasing the whole folder per file.
    public static func uniqueName(
        for name: String, isDirectory: Bool,
        existingLowercased taken: Set<String>
    ) -> String {
        if !taken.contains(name.lowercased()) {
            return name
        }
        let base: String
        let ext: String
        if isDirectory {
            base = name
            ext = ""
        } else if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            base = String(name[name.startIndex..<dot])
            ext = String(name[dot...]) // includes the dot
        } else {
            base = name
            ext = ""
        }
        var counter = 2
        while true {
            let candidate = "\(base) \(counter)\(ext)"
            if !taken.contains(candidate.lowercased()) {
                return candidate
            }
            counter += 1
        }
    }

    /// REQ-OP-1: a user-typed file/folder name is valid when it is non-empty
    /// after trimming, contains no path separator, and is not "." or "..".
    public static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if trimmed == "." || trimmed == ".." { return false }
        if trimmed.contains("/") { return false }
        if trimmed.contains(":") { return false }
        return true
    }
}
