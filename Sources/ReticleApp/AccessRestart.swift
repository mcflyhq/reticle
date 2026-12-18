import AppKit
import ReticleInspect

protocol RestartProcess: Sendable {
    var processIdentifier: pid_t { get }
    var bundleURL: URL? { get }
    var isFinishedLaunching: Bool { get }
    var isTerminated: Bool { get }
}

extension NSRunningApplication: RestartProcess {}

/// A replacement waits for the old process to release its shortcut and exit
/// before it registers anything or reads access. Arguments only resume setup.
struct AccessRestart {
    let permission: PermissionKind
    let previousPID: pid_t
    private static let argument = "--resume-access-setup"

    init(permission: PermissionKind, previousPID: pid_t) {
        self.permission = permission
        self.previousPID = previousPID
    }

    init?(arguments: [String]) {
        guard let index = arguments.firstIndex(of: Self.argument),
              arguments.indices.contains(index + 2),
              let permission = PermissionKind(rawValue: arguments[index + 1]),
              let pid = pid_t(arguments[index + 2]), pid > 0 else { return nil }
        self.init(permission: permission, previousPID: pid)
    }

    @MainActor
    var configuration: NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        config.promptsUserIfNeeded = false
        config.arguments = [Self.argument, permission.rawValue, String(previousPID)]
        return config
    }

    @MainActor
    func launch(
        at url: URL = Bundle.main.bundleURL, timeout: Duration = .seconds(10),
        open: (URL, NSWorkspace.OpenConfiguration, @escaping @Sendable ((any RestartProcess)?) -> Void) -> Void = {
            url, configuration, reply in
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
                reply(error == nil && app != .current ? app : nil)
            }
        }
    ) async -> Bool {
        guard url.pathExtension == "app", !Task.isCancelled else { return false }
        let deadline = ContinuousClock.now + timeout
        let (stream, reply) = AsyncStream<any RestartProcess>.makeStream()
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            reply.finish()
        }
        defer { timer.cancel() }
        open(url, configuration) { app in
            if let app { reply.yield(app) }
            reply.finish()
        }
        var iterator = stream.makeAsyncIterator()
        guard let app = await iterator.next() else { return false }
        while !app.isTerminated, ContinuousClock.now < deadline, !Task.isCancelled {
            if app.isFinishedLaunching {
                guard app.processIdentifier > 0, app.processIdentifier != previousPID,
                      app.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
                else { return false }
                // The verified successor will activate after the old menu-bar app exits.
                if let replacement = app as? NSRunningApplication { NSApp.yieldActivation(to: replacement) }
                return true
            }
            try? await Task.sleep(for: min(.milliseconds(50), ContinuousClock.now.duration(to: deadline)))
        }
        return false
    }

    @MainActor
    func waitForPreviousExit(
        at url: URL = Bundle.main.bundleURL, timeout: Duration = .seconds(15),
        find: (pid_t) -> (any RestartProcess)? = { NSRunningApplication(processIdentifier: $0) }
    ) async -> Bool {
        guard previousPID != ProcessInfo.processInfo.processIdentifier else { return false }
        // A retained NSRunningApplication can still report isTerminated == false
        // after Launch Services has dropped the PID. Look it up on each check.
        let expected = url.resolvingSymlinksInPath().path
        let deadline = ContinuousClock.now + timeout
        while !Task.isCancelled {
            guard let previous = find(previousPID), !previous.isTerminated else { return true }
            // The URL may disappear during exit. Never attach to a different copy.
            if let source = previous.bundleURL, source.resolvingSymlinksInPath().path != expected { return false }
            // A late launch after a timeout must never become a second menu bar app.
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: min(.milliseconds(50), ContinuousClock.now.duration(to: deadline)))
        }
        return false
    }
}
