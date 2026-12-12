import Foundation
import WakeUpCore

/// Notices when the program file this process started from has been replaced, so a long-running process
/// can stop and let launchd start the new one.
///
/// The root helper needs this: the app can't restart a root daemon itself, and after an update or a
/// reinstall the old helper keeps running. macOS checks a running process against the file it came from,
/// so the agent then refuses every reply from it and wake booking fails.
public final class StaleProgramWatcher: @unchecked Sendable {
    private let programURL: URL
    private let startedAs: String
    private let timer: DispatchSourceTimer
    private let lock = NSLock()
    private var started = false

    /// - Returns: nil if this process's own file can't be read, because then there is nothing to compare with.
    /// - Parameter onStale: Called on a background queue, once, when the file has changed.
    public init?(programURL: URL, interval: TimeInterval = 30, onStale: @escaping @Sendable () -> Void) {
        guard let fingerprint = BuildFingerprint.ofFile(at: programURL) else { return nil }
        self.programURL = programURL
        startedAs = fingerprint
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "wakeup.stale-program-watcher"))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            if self?.hasChanged() == true { onStale() }
        }
    }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        timer.resume()
    }

    deinit {
        timer.cancel()
        // libdispatch crashes if a timer that was never started is released.
        if !started { timer.resume() }
    }

    /// True when the file now holds a different program. A file that can't be read (it may be mid-replacement)
    /// doesn't count, so the helper isn't stopped for nothing.
    func hasChanged() -> Bool {
        guard let now = BuildFingerprint.ofFile(at: programURL) else { return false }
        return now != startedAs
    }
}
