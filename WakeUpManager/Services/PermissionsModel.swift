//
//  PermissionsModel.swift
//  WakeUpManager
//
//  What the app needs macOS's permission for, and how to ask. The prompts come from macOS itself:
//  notifications show the system alert, and the two background services are registered with
//  SMAppService, which adds them to System Settings > General > Login Items for the user to switch on.
//  Same shape as DynamicNotch's PermissionRequester: one kind per permission, one request call each.
//

import AppKit
import Observation
import OSLog
import Security
import ServiceManagement
import UserNotifications

enum PermissionKind: String, CaseIterable, Identifiable {
    case notifications
    case openAtLogin
    case schedulerAgent
    case wakeHelper
    case fullDiskAccess

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .notifications: "Notifications"
        case .openAtLogin: "Open at login"
        case .schedulerAgent: "Background scheduler"
        case .wakeHelper: "Wake helper"
        case .fullDiskAccess: "Full Disk Access"
        }
    }

    var symbol: String {
        switch self {
        case .notifications: "bell.badge"
        case .openAtLogin: "menubar.rectangle"
        case .schedulerAgent: "alarm"
        case .wakeHelper: "powersleep"
        case .fullDiskAccess: "externaldrive.badge.checkmark"
        }
    }

    /// What it is for, in plain words.
    var summary: LocalizedStringResource {
        switch self {
        case .notifications:
            "Tells you when a job runs past its estimate, a run is skipped, another app books a wake, or a new app asks to be approved."
        case .openAtLogin:
            "Starts this app in the menu bar when you log in, so alerts reach you even when its window is closed."
        case .schedulerAgent:
            "Keeps the scheduler running in your login session so it can start jobs and hold the Mac awake while they run."
        case .wakeHelper:
            "Books and cancels the Mac's wake times. macOS only lets a root process do that, so it's a small helper inside this app."
        case .fullDiskAccess:
            "Lets the jobs you schedule read files in folders macOS protects, like Desktop, Documents and Downloads. Without it a job there fails with \"Operation not permitted\"."
        }
    }

    /// The reassurance shown under the description.
    var privacyNote: LocalizedStringResource {
        switch self {
        case .notifications:
            "Only this app's own alerts. Nothing is read from other apps."
        case .openAtLogin:
            "Only the menu bar item and alerts. Switch it off any time in System Settings > Login Items."
        case .schedulerAgent:
            "Runs as you, not as an administrator. Switch it off any time in System Settings > Login Items."
        case .wakeHelper:
            "It can only book and cancel wakes. macOS will ask for your approval in System Settings."
        case .fullDiskAccess:
            "Only the scheduler's background program uses it, to start your jobs. Switch WakeUpManager on in System Settings > Privacy & Security > Full Disk Access (add it with + if it isn't listed)."
        }
    }

    /// The button on the card.
    var allowTitle: LocalizedStringResource {
        switch self {
        case .notifications: "Allow Notifications"
        case .openAtLogin, .schedulerAgent, .wakeHelper: "Allow in Login Items"
        case .fullDiskAccess: "Open Full Disk Access"
        }
    }
}

enum PermissionStatus: Equatable {
    /// macOS hasn't been asked yet.
    case notAsked
    case allowed
    /// Registered, but the user still has to switch it on in System Settings.
    case needsApproval
    /// The user said no. Only System Settings can change that.
    case denied
    /// Can't be asked for, with the reason (for example, this build doesn't contain the helper yet).
    case unavailable(String)

    var isAllowed: Bool { self == .allowed }
}

@Observable
final class PermissionsModel {
    private(set) var statuses: [PermissionKind: PermissionStatus] = [:]
    /// The permission whose macOS prompt is open right now.
    private(set) var asking: PermissionKind?

    private static let log = Logger(subsystem: "com.Hitjack007.WakeUpManager", category: "permissions")

    /// The property lists inside the app bundle (Contents/Library/LaunchAgents and LaunchDaemons).
    static let agentPlistName = "com.wakeupmanager.agent.plist"
    static let helperPlistName = "com.wakeupmanager.wakehelper.plist"

    /// Whether the scheduler agent can read protected files, as it last reported. It's the agent's own answer that
    /// counts: the permission is checked against the program that starts the jobs, not this app.
    var agentCanReadProtectedFiles: Bool?

    func status(of kind: PermissionKind) -> PermissionStatus {
        if kind == .fullDiskAccess {
            switch agentCanReadProtectedFiles {
            case true?: return .allowed
            case false?: return .notAsked
            case nil: return .unavailable("Waiting for the scheduler to report. Switch the background scheduler on first.")
            }
        }
        return statuses[kind] ?? .notAsked
    }

    var allAllowed: Bool { PermissionKind.allCases.allSatisfy { status(of: $0).isAllowed } }

    /// Permissions still worth asking about, in order.
    var outstanding: [PermissionKind] {
        PermissionKind.allCases.filter {
            switch status(of: $0) {
            case .notAsked, .needsApproval: true
            case .allowed, .denied, .unavailable: false
            }
        }
    }

    // MARK: Registrations launchd can't run

    /// The team that signed this copy of the app.
    private static var ownTeamIdentifier: String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// A background service as launchd knows it.
    private struct LaunchdService {
        let name: String
        let service: SMAppService
        let domain: String
        let label: String

        static let agent = LaunchdService(
            name: "scheduler agent", service: SMAppService.agent(plistName: PermissionsModel.agentPlistName),
            domain: "gui/\(getuid())", label: "com.wakeupmanager.agent")
        static let helper = LaunchdService(
            name: "wake helper", service: SMAppService.daemon(plistName: PermissionsModel.helperPlistName),
            domain: "system", label: "com.wakeupmanager.wakehelper")

        static func of(_ kind: PermissionKind) -> LaunchdService? {
            switch kind {
            case .schedulerAgent: .agent
            case .wakeHelper: .helper
            case .notifications, .openAtLogin, .fullDiskAccess: nil
            }
        }

        /// What launchd holds for the job: the team in the launch constraint it saved when the job was registered,
        /// and whether it has given up starting the job. Nil when launchd has no such job.
        func record() async -> (team: String?, spawnFailed: Bool)? {
            let target = "\(domain)/\(label)"
            return await Task.detached {
                let process = Process()
                process.executableURL = URL(filePath: "/bin/launchctl")
                process.arguments = ["print", target]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = Pipe()
                guard (try? process.run()) != nil else { return nil }
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return nil }
                let team = text.range(of: #""team-identifier" => "([A-Z0-9]+)""#, options: .regularExpression)
                    .flatMap { text[$0].split(separator: "\"").last.map(String.init) }
                return (team, text.contains("job state = spawn failed"))
            }.value
        }

        /// macOS keeps approving a service across updates, but launchd saved the signing team when it was
        /// registered and refuses to start programs signed by another team (the agent exits with EX_CONFIG, the
        /// helper never starts), while the status still reads "enabled". Healthy means launchd holds the job under
        /// this app's team and hasn't given up on it.
        func isHealthy(team: String?) async -> Bool {
            guard let record = await record() else { return false }
            if let team, let held = record.team, held != team { return false }
            return !record.spawnFailed
        }

        /// Takes the job out of launchd. The user's own agent needs nothing special; the helper is a root daemon,
        /// so that needs the user's password (macOS asks).
        func removeJob() async {
            guard await record() != nil else { return }
            let command = "/bin/launchctl bootout \(domain)/\(label)"
            await Task.detached {
                if domain == "system" {
                    var failure: NSDictionary?
                    NSAppleScript(source: "do shell script \"\(command)\" with administrator privileges")?
                        .executeAndReturnError(&failure)
                    if let failure { PermissionsModel.log.error("Removing the \(name, privacy: .public) from launchd failed: \(failure, privacy: .public)") }
                } else {
                    let process = Process()
                    process.executableURL = URL(filePath: "/bin/launchctl")
                    process.arguments = ["bootout", "\(domain)/\(label)"]
                    try? process.run()
                    process.waitUntilExit()
                }
            }.value
        }

        /// Unregisters, clears launchd's job and registers again, so launchd saves this app's team afresh.
        /// `askForPassword` allows the root helper to be removed, which shows the macOS password prompt.
        /// Returns whether launchd now holds a healthy job (a service waiting for approval has none yet).
        @discardableResult
        func repair(team: String?, askForPassword: Bool) async -> Bool {
            let log = PermissionsModel.log
            do {
                try await service.unregister()
            } catch {
                log.error("Unregistering the \(name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
            if askForPassword || domain != "system" { await removeJob() }
            // macOS can still be finishing the removal, which refuses the new registration: give it a moment.
            for attempt in 1...3 {
                do {
                    try service.register()
                    break
                } catch {
                    log.error("Registering the \(name, privacy: .public) failed (try \(attempt)): \(String(describing: error), privacy: .public)")
                    if attempt < 3 { try? await Task.sleep(for: .seconds(Double(attempt))) }
                }
            }
            let healthy = await isHealthy(team: team)
            log.notice("The \(name, privacy: .public) is now \(String(describing: service.status), privacy: .public), healthy: \(healthy)")
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            return healthy
        }
    }

    /// At launch: fix what can be fixed without asking, a service macOS has approved that launchd can't run (see
    /// `LaunchdService.isHealthy`). The helper can't be cleared without the user's password, so if it stays stuck
    /// the Permissions screen shows it as needing "Allow in Login Items", and that button finishes the job.
    /// Services that aren't switched on are left alone: the user hasn't been asked for those yet.
    static func repairServicesLaunchdCantRun() async {
        // Before 1.0.1 the helper was registered as com.wakeupmanager.helper. macOS kept that record, with the old
        // signing team in it, through every unregister and register, so the helper got a new name (a new record).
        // Drop the old entry if it's still around; nothing to do if it isn't.
        let legacyHelper = SMAppService.daemon(plistName: "com.wakeupmanager.helper.plist")
        if legacyHelper.status != .notRegistered && legacyHelper.status != .notFound {
            do { try await legacyHelper.unregister() } catch {
                log.notice("Dropping the old helper entry failed: \(String(describing: error), privacy: .public)")
            }
        }
        let team = ownTeamIdentifier
        for entry in [LaunchdService.agent, .helper] where entry.service.status == .enabled {
            guard !(await entry.isHealthy(team: team)) else { continue }
            log.notice("The \(entry.name, privacy: .public) is approved but launchd can't run it: registering it again")
            await entry.repair(team: team, askForPassword: false)
        }
    }

    // MARK: Reading the current state

    func refresh() async {
        for kind in PermissionKind.allCases {
            statuses[kind] = await currentStatus(of: kind)
        }
    }

    private func currentStatus(of kind: PermissionKind) async -> PermissionStatus {
        switch kind {
        case .notifications:
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            switch settings.authorizationStatus {
            case .notDetermined: return .notAsked
            case .denied: return .denied
            default: return .allowed
            }
        case .openAtLogin:
            return status(of: SMAppService.mainApp, kind: kind, bundledFile: nil)
        case .schedulerAgent:
            return await launchdChecked(status(of: LaunchdService.agent.service, kind: kind,
                                               bundledFile: "Contents/Library/LaunchAgents/\(Self.agentPlistName)"), kind: kind)
        case .wakeHelper:
            return await launchdChecked(status(of: LaunchdService.helper.service, kind: kind,
                                               bundledFile: "Contents/Library/LaunchDaemons/\(Self.helperPlistName)"), kind: kind)
        case .fullDiskAccess:
            return status(of: .fullDiskAccess)
        }
    }

    /// Approved in Login Items isn't the same as running: if launchd can't run the service (usually because it was
    /// registered under another signing team), show it as needing to be allowed again instead of green.
    private func launchdChecked(_ status: PermissionStatus, kind: PermissionKind) async -> PermissionStatus {
        guard status == .allowed, let entry = LaunchdService.of(kind) else { return status }
        return await entry.isHealthy(team: Self.ownTeamIdentifier) ? status : .notAsked
    }

    /// Why macOS refused to register a service, kept so the row can show it.
    private var registrationErrors: [PermissionKind: String] = [:]

    /// macOS answers `notFound` for a service it has no record of yet, which is every service before its first
    /// `register()`. So `notFound` only means "unavailable" if the file isn't in the app, or registering was tried and failed.
    private func status(of service: SMAppService, kind: PermissionKind, bundledFile: String?) -> PermissionStatus {
        switch service.status {
        case .enabled: return .allowed
        case .requiresApproval: return .needsApproval
        case .notRegistered: return .notAsked
        case .notFound:
            if let reason = registrationErrors[kind] { return .unavailable(reason) }
            if let bundledFile, !FileManager.default.fileExists(
                atPath: Bundle.main.bundleURL.appending(path: bundledFile).path) {
                return .unavailable("This copy of the app doesn't contain the scheduler programs. Rebuild it so the \"Run Script\" build phase runs.")
            }
            return .notAsked
        @unknown default: return .unavailable("macOS reported a state this version doesn't know.")
        }
    }

    // MARK: Asking

    /// Triggers the macOS prompt for `kind`, then re-reads the state.
    func request(_ kind: PermissionKind) async {
        asking = kind
        defer { asking = nil }

        switch kind {
        case .notifications:
            let current = await currentStatus(of: .notifications)
            if current == .denied {
                openSystemSettings(for: .notifications)
            } else {
                do {
                    let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                    Self.log.notice("Permission request (notifications): granted=\(granted)")
                } catch {
                    Self.log.error("Permission request (notifications) threw, \(type(of: error))")
                }
            }

        case .openAtLogin:
            register(SMAppService.mainApp, kind: kind, name: "open at login")

        case .schedulerAgent, .wakeHelper:
            guard let entry = LaunchdService.of(kind) else { break }
            if entry.service.status == .enabled {
                // Approved but stuck (see `launchdChecked`): remove it completely and register it again.
                registrationErrors[kind] = nil
                await entry.repair(team: Self.ownTeamIdentifier, askForPassword: true)
            } else {
                register(entry.service, kind: kind, name: entry.name)
            }

        case .fullDiskAccess:
            // macOS has no prompt for this one: the user has to switch it on in System Settings.
            openSystemSettings(for: kind)
        }
        await refresh()
    }

    /// Registering adds the service to Login Items. If macOS wants the user's say-so, send them there.
    private func register(_ service: SMAppService, kind: PermissionKind, name: String) {
        registrationErrors[kind] = nil
        do {
            try service.register()
        } catch {
            // `requiresApproval` also arrives as an error on some versions, so look at the state after.
            Self.log.notice("Registering the \(name) reported: \(error.localizedDescription)")
            if service.status == .notFound { registrationErrors[kind] = error.localizedDescription }
        }
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        Self.log.notice("Permission request (\(name)): status=\(String(describing: service.status))")
    }

    /// For a permission the user has turned off: the page in System Settings that changes it.
    func openSystemSettings(for kind: PermissionKind) {
        switch kind {
        case .notifications:
            let bundleId = Bundle.main.bundleIdentifier ?? ""
            let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleId)")
            if let url { NSWorkspace.shared.open(url) }
        case .openAtLogin, .schedulerAgent, .wakeHelper:
            SMAppService.openSystemSettingsLoginItems()
        case .fullDiskAccess:
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
