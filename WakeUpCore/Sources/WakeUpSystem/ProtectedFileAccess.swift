import Foundation

/// Tells whether this process has Full Disk Access, by trying to open a file only that permission allows.
public enum ProtectedFileAccess {
    /// The user's TCC database: it always exists, and macOS refuses to open it without Full Disk Access.
    public static var defaultProbePath: String {
        NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
    }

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
