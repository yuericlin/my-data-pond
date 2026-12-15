import Foundation

/// REQ-PH-5: media classification by file extension, used to decide
/// whether a file can be saved to the Photos library. The app also
/// confirms the file's UTType conforms to image/movie before offering
/// the action; this table is the testable mirror of that gate.
public enum PondMediaKind: Equatable, Sendable {
    case image
    case video
}

public enum PondMedia {
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tif", "tiff",
        "bmp", "dng", "avif",
    ]

    private static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "avi", "mpg", "mpeg", "3gp",
    ]

    /// Kind for a file name or bare extension, case-insensitive.
    /// Returns nil for non-media files (including folders' names with
    /// no extension and dotfiles).
    public static func kind(forFileName name: String) -> PondMediaKind? {
        let ext: String
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            ext = String(name[name.index(after: dot)...]).lowercased()
        } else if name.contains(".") {
            return nil // dotfile like ".hidden"
        } else {
            ext = name.lowercased()
        }
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }

    /// REQ-MI-12: whether a Managed Files row should try to load a
    /// thumbnail for this file name — image/video media, plus PDF
    /// (QuickLook thumbnailing renders its first page). Everything
    /// else shows a type icon.
    public static func hasThumbnail(forFileName name: String) -> Bool {
        if kind(forFileName: name) != nil { return true }
        return name.lowercased().hasSuffix(".pdf")
    }
}
