import Foundation

/// Quick Look renders in a separate process, so the app's
/// security-scoped access to a drive/picked folder does not
/// reach it: an outside-sandbox URL previews as generic
/// "data" (PDF placeholder). Such files are first copied
/// into the sandbox, preserving name + extension so the
/// type is recognized.
public enum PondPreview {
    public static func needsSandboxCopy(
        path: String, sandboxRoot: String
    ) -> Bool {
        let root = sandboxRoot.hasSuffix("/")
            ? String(sandboxRoot.dropLast()) : sandboxRoot
        return !(path == root || path.hasPrefix(root + "/"))
    }

    /// Temp destination keeping the original filename
    /// (extension drives Quick Look's type detection).
    public static func sandboxCopyDestination(
        tempDirectory: URL, fileName: String, unique: String
    ) -> URL {
        tempDirectory
            .appendingPathComponent(unique, isDirectory: true)
            .appendingPathComponent(fileName)
    }
}
