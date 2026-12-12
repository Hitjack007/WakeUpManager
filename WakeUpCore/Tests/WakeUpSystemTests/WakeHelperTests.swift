import Foundation
import Testing
import WakeUpCore
@testable import WakeUpSystem

private final class RecordingRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var commands: [[String]] = []
    var result = CommandResult(status: 0, output: "")

    func run(_ executable: String, arguments: [String]) throws -> CommandResult {
        lock.lock(); defer { lock.unlock() }
        commands.append([executable] + arguments)
        return result
    }
}

/// A helper and a booker joined by an in-process XPC listener, with no signing requirement (tests only).
private struct Link {
    let runner = RecordingRunner()
    let listener = NSXPCListener.anonymous()
    let delegate: WakeHelperListenerDelegate
    let booker: XPCWakeBooker

    init() {
        let service = WakeHelperService(runner: runner, timeZone: TimeZone(identifier: "Pacific/Auckland")!)
        delegate = WakeHelperListenerDelegate(service: service, requirement: nil)
        listener.delegate = delegate
        listener.resume()
        let endpoint = listener.endpoint
        booker = XPCWakeBooker(timeout: 5) { NSXPCConnection(listenerEndpoint: endpoint) }
    }
}

private let soon = Date().addingTimeInterval(3_600)

@Suite("Wake helper", .serialized)
struct WakeHelperTests {
    @Test func booksAWakeAsRootWithoutSudo() throws {
        let link = Link()
        try link.booker.book(at: soon, owner: "com.wakeupmanager.scheduler")

        let command = try #require(link.runner.commands.first { $0.contains("schedule") })
        #expect(command[0] == "/usr/bin/pmset")
        #expect(Array(command[1...2]) == ["schedule", "wake"])
        #expect(command.last == "com.wakeupmanager.scheduler")
    }

    @Test func cancelsAnyWakeKindButNotOtherEvents() throws {
        let link = Link()
        try link.booker.cancelEvent(kind: "wakepoweron", at: soon, owner: "nightshift")
        #expect(link.runner.commands.first?.contains("wakepoweron") == true)

        #expect(throws: XPCWakeBooker.HelperError.self) {
            try link.booker.cancelEvent(kind: "shutdown", at: soon, owner: "nightshift")
        }
        #expect(link.runner.commands.count == 1)
    }

    @Test func neverTouchesEventsOwnedByMacOS() throws {
        let link = Link()
        #expect(throws: XPCWakeBooker.HelperError.self) {
            try link.booker.cancelEvent(kind: "wake", at: soon, owner: "com.apple.alarm.user-invisible-x")
        }
        #expect(throws: XPCWakeBooker.HelperError.self) {
            try link.booker.book(at: soon, owner: "com.apple.something")
        }
        #expect(link.runner.commands.isEmpty)
    }

    @Test func refusesBadOwnersAndTimes() throws {
        let link = Link()
        for owner in ["", "-flag", "line\nbreak", String(repeating: "x", count: 500)] {
            #expect(throws: XPCWakeBooker.HelperError.self) { try link.booker.book(at: soon, owner: owner) }
        }
        #expect(throws: XPCWakeBooker.HelperError.self) {
            try link.booker.book(at: Date().addingTimeInterval(-60), owner: "ok")
        }
        #expect(throws: XPCWakeBooker.HelperError.self) {
            try link.booker.book(at: Date().addingTimeInterval(1000 * 86_400), owner: "ok")
        }
        #expect(link.runner.commands.isEmpty)
    }

    @Test func passesPmsetFailuresBack() throws {
        let link = Link()
        link.runner.result = CommandResult(status: 1, output: "Error in scheduling operation")
        let error = #expect(throws: XPCWakeBooker.HelperError.self) {
            try link.booker.book(at: soon, owner: "ok")
        }
        #expect(error?.errorDescription?.contains("Error in scheduling operation") == true)
    }

    @Test func reportsItsVersion() throws {
        let link = Link()
        #expect(try link.booker.helperVersion() == WakeHelperConstants.version)
    }

    @Test func buildsASigningRequirement() {
        let text = WakeHelperConstants.requirement(identifiers: ["a.b", "c.d"], teamIdentifier: "TEAM123456")
        #expect(text == "anchor apple generic and (identifier \"a.b\" or identifier \"c.d\") and certificate leaf[subject.OU] = \"TEAM123456\"")
    }
}

@Suite("Stale program watcher")
struct StaleProgramWatcherTests {
    private func makeProgram(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("helper-\(UUID().uuidString)")
        try Data(contents.utf8).write(to: url)
        return url
    }

    @Test func noticesWhenTheFileIsReplaced() throws {
        let url = try makeProgram("old")
        defer { try? FileManager.default.removeItem(at: url) }
        let made = StaleProgramWatcher(programURL: url, onStale: {})
        let watcher = try #require(made)
        #expect(!watcher.hasChanged())
        try Data("new".utf8).write(to: url)
        #expect(watcher.hasChanged())
    }

    @Test func aMissingFileIsNotAChange() throws {
        let url = try makeProgram("old")
        let made = StaleProgramWatcher(programURL: url, onStale: {})
        let watcher = try #require(made)
        try FileManager.default.removeItem(at: url)
        #expect(!watcher.hasChanged())
    }

    @Test func hasNothingToWatchWhenItsOwnFileCantBeRead() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)")
        #expect(StaleProgramWatcher(programURL: url, onStale: {}) == nil)
    }

    @Test func callsBackAfterTheFileChanges() async throws {
        let url = try makeProgram("old")
        defer { try? FileManager.default.removeItem(at: url) }
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let made = StaleProgramWatcher(programURL: url, interval: 0.05) { continuation.yield() }
        let watcher = try #require(made)
        watcher.start()
        try Data("new".utf8).write(to: url)
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }
}

@Suite("Protected file access")
struct ProtectedFileAccessTests {
    @Test func aReadableFileCounts() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(ProtectedFileAccess.canRead(url.path) == true)
    }

    @Test func aFileTheProcessIsRefusedCountsAsNo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
        try Data("x".utf8).write(to: url)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        // root ignores file permissions, so there is nothing to refuse
        if getuid() != 0 { #expect(ProtectedFileAccess.canRead(url.path) == false) }
    }

    @Test func aMissingFileIsUnknown() {
        #expect(ProtectedFileAccess.canRead("/nonexistent/\(UUID().uuidString)") == nil)
    }
}
