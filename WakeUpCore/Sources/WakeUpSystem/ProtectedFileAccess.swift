import Foundation

/// Tells whether this process has Full Disk Access, by trying to open a file only that permission allows.
public enum ProtectedFileAccess {
    /// The Mac's TCC database: it exists on every Mac, and macOS refuses to open it without Full Disk Access.
    /// (The user's own copy under ~/Library can't be used: without the permission it looks like it doesn't exist.)
    public static let defaultProbePath = "/Library/Application Support/com.apple.TCC/TCC.db"

    /// - Returns: true if the file opened, false if macOS refused, nil if the answer isn't clear (for example
    ///   the file doesn't exist).
    public static func canRead(_ path: String = defaultProbePath) -> Bool? {
        let descriptor = open(path, O_RDONLY)
        if descriptor >= 0 {
            close(descriptor)
            return true
        }
        return errno == EPERM || errno == EACCES ? false : nil
    }
}
