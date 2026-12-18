import AppKit
import Foundation
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

/// Keeps every status check, Settings launch and restart inside the test.
@MainActor
private final class SetupEnvironment {
    var status = PermissionStatus(screenRecording: false, accessibility: false)
    var reads = 0
    var opened: [PermissionKind] = []
    var canOpen = true
    var whileOpening: (@MainActor () -> Void)?
    var relaunches = 0
    var layoutChanges = 0

    func makeModel(defaults: UserDefaults? = nil, reopenedFor kind: PermissionKind? = nil) -> OnboardingViewModel {
        let model = OnboardingViewModel(
            onContinue: { XCTFail("Setup must wait for an explicit choice to continue") },
            readStatus: {
                self.reads += 1
                return self.status
            },
            openSettings: { kind in
                self.opened.append(kind)
                let callback = self.whileOpening
                self.whileOpening = nil
                callback?()
                return self.canOpen
            },
            defaults: defaults,
            appURL: URL(fileURLWithPath: "/Applications/Reticle.app"),
            reopenedFor: kind
        )
        model.onLayoutChange = { self.layoutChanges += 1 }
        model.onRelaunch = { _ in self.relaunches += 1 }
        return model
    }
}

final class OnboardingTests: XCTestCase {
    private let none = PermissionStatus(screenRecording: false, accessibility: false)
    private let screenOnly = PermissionStatus(screenRecording: true, accessibility: false)
    private let accessibilityOnly = PermissionStatus(screenRecording: false, accessibility: true)
    private let both = PermissionStatus(screenRecording: true, accessibility: true)

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "dev.reticle.tests.onboarding.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    @MainActor
    func testInstallerHelpIsLimitedToTemporaryCopies() {
        let locations: [(String, Bool, Bool, InstallationSource)] = [
            ("/Volumes/Reticle/Reticle.app", true, true, .diskImage),
            ("/Volumes/Reticle 1/Reticle.app", true, true, .diskImage),
            ("/private/var/folders/ab/T/AppTranslocation/UUID/d/Reticle.app", true, false, .translocated),
            ("/Volumes/External/Reticle.app", false, true, .installed),
            ("/Volumes/Managed/Reticle.app", true, false, .installed),
            ("/Applications/Reticle.app", false, false, .installed),
            ("/Users/example/Applications/Reticle.app", false, false, .installed),
        ]
        for (path, readOnly, link, expected) in locations {
            let url = URL(fileURLWithPath: path)
            XCTAssertEqual(InstallationSource.classify(url: url, readOnly: readOnly, hasApplicationsLink: link),
                           expected, path)
        }
    }

    @MainActor
    func testTemporaryCopiesCannotChangeInstalledSetupOrOpenSettings() throws {
        let defaults = try isolatedDefaults()
        let installed = SetupEnvironment().makeModel(defaults: defaults)
        installed.showSettings(for: .accessibility)
        for source in [InstallationSource.diskImage, .translocated] {
            let model = OnboardingViewModel(
                onContinue: { XCTFail() }, readStatus: { XCTFail("Temporary app checked live access"); return self.both },
                openSettings: { _ in XCTFail("Opened Settings for a temporary copy"); return false },
                defaults: defaults, installation: source
            )
            for kind in PermissionKind.allCases {
                model.showSettings(for: kind)
                model.refresh(checkingAgain: true)
                XCTAssertNil(model.guide)
                XCTAssertEqual(model.status, none)
            }
            model.endGuidance()
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), .accessibility)
        }
    }

    @MainActor
    func testLaunchAndRepeatedActivationRespectExistingGrants() {
        for initial in [none, screenOnly, accessibilityOnly, both] {
            let env = SetupEnvironment()
            env.status = initial
            let model = env.makeModel()
            XCTAssertEqual(model.status, initial)
            model.refresh()
            model.refresh(checkingAgain: true)
            if initial.screenRecording { model.showSettings(for: .screenRecording) }
            if initial.accessibility { model.showSettings(for: .accessibility) }

            XCTAssertEqual(model.status, initial)
            XCTAssertNil(model.guide)
            XCTAssertTrue(env.opened.isEmpty)
            XCTAssertEqual(env.relaunches, 0)
        }
    }

    @MainActor
    func testSettingsButtonRechecksStaleStatusAndRefreshDetectsRevocation() {
        for kind in PermissionKind.allCases {
            let env = SetupEnvironment()
            let model = env.makeModel()
            env.status = both
            model.showSettings(for: kind)
            XCTAssertEqual(model.status, both)
            XCTAssertNil(model.guide)
            XCTAssertTrue(env.opened.isEmpty)

            env.status = kind == .screenRecording ? accessibilityOnly : screenOnly
            let previousLayout = env.layoutChanges
            model.refresh()
            XCTAssertEqual(model.status, env.status)
            XCTAssertGreaterThan(env.layoutChanges, previousLayout)
            XCTAssertNil(model.guide)
            XCTAssertTrue(env.opened.isEmpty)
        }
    }

    @MainActor
    func testReturningAfterEachGrantNeverOpensTheNextPaneAutomatically() throws {
        for first in PermissionKind.allCases {
            let second: PermissionKind = first == .screenRecording ? .accessibility : .screenRecording
            let defaults = try isolatedDefaults()
            let env = SetupEnvironment()
            let model = env.makeModel(defaults: defaults)
            model.showSettings(for: first)
            XCTAssertEqual(model.guide, .settings(first))
            env.status = first == .screenRecording ? screenOnly : accessibilityOnly
            model.refresh(checkingAgain: true)
            XCTAssertEqual(model.status, env.status)
            XCTAssertNil(model.guide)
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), first)
            XCTAssertEqual(env.opened, [first])

            model.showSettings(for: second)
            env.status = both
            model.refresh(checkingAgain: true)
            model.refresh()
            XCTAssertEqual(model.status, both)
            XCTAssertNil(model.guide)
            XCTAssertTrue(model.permissionDetailsExpanded)
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), second)
            model.endGuidance()
            XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
            XCTAssertEqual(env.opened, [first, second])
            XCTAssertEqual(env.relaunches, 0)
        }
    }

    @MainActor
    func testOpeningSettingsAfterFailedCheckKeepsTheCorrectAppVisible() {
        for kind in PermissionKind.allCases {
            let env = SetupEnvironment()
            let model = env.makeModel()
            model.showSettings(for: kind)
            model.refresh(checkingAgain: true)
            model.showSettings(for: kind)
            XCTAssertEqual(model.guide, .stillOff(kind))
            XCTAssertEqual(env.opened, [kind, kind])
            XCTAssertEqual(env.relaunches, 0)
            model.refresh()
            XCTAssertEqual(model.guide, .stillOff(kind))
            env.status = both
            model.refresh()
            XCTAssertNil(model.guide)
            XCTAssertEqual(env.relaunches, 0)
            XCTAssertEqual(env.opened, [kind, kind])
        }
    }

    @MainActor
    func testCheckingAgainAfterDenialWaitsForLateGrantWithoutReopeningSettings() {
        let env = SetupEnvironment()
        let model = env.makeModel()
        model.showSettings(for: .screenRecording)
        env.status = accessibilityOnly
        model.refresh()
        XCTAssertEqual(model.guide, .settings(.screenRecording))
        model.refresh(checkingAgain: true)
        XCTAssertEqual(model.guide, .stillOff(.screenRecording))
        model.refresh(checkingAgain: true)
        XCTAssertEqual(model.guide, .stillOff(.screenRecording))
        XCTAssertEqual(env.opened, [.screenRecording])
        XCTAssertEqual(env.relaunches, 0)

        env.status = both
        model.refresh()
        XCTAssertEqual(model.status, both)
        XCTAssertNil(model.guide)
        XCTAssertEqual(env.opened, [.screenRecording])
        XCTAssertEqual(env.relaunches, 0)
    }

    @MainActor
    func testOnlyAnotherButtonPressCanReopenSettings() {
        let env = SetupEnvironment()
        let model = env.makeModel()
        model.onOpenScreenshots = { _ in XCTFail("Unexpected file selection") }
        env.whileOpening = { [weak model] in
            model?.showSettings(for: .accessibility)
            model?.chooseScreenshots()
        }
        model.showSettings(for: .screenRecording)
        XCTAssertFalse(model.choosingScreenshots)
        model.refresh(checkingAgain: true)
        model.refresh()
        XCTAssertEqual(env.opened, [.screenRecording])
        model.showSettings(for: .screenRecording)
        XCTAssertEqual(env.opened, [.screenRecording, .screenRecording])
        XCTAssertEqual(model.guide, .stillOff(.screenRecording))
        XCTAssertEqual(env.relaunches, 0)
        model.showSettings(for: .accessibility)
        XCTAssertEqual(model.guide, .settings(.accessibility))
        XCTAssertEqual(env.opened, [.screenRecording, .screenRecording, .accessibility])
    }

    @MainActor
    func testFailedSettingsOpenLeavesNoReturnHintAndSupportsManualRetry() throws {
        let defaults = try isolatedDefaults()
        let env = SetupEnvironment()
        let model = env.makeModel(defaults: defaults)
        env.canOpen = false
        model.showSettings(for: .accessibility)
        model.refresh(checkingAgain: true)
        model.relaunchIfNeeded()
        XCTAssertEqual(model.guide, .unavailable(.accessibility))
        XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
        XCTAssertEqual(env.opened, [.accessibility])
        XCTAssertEqual(env.relaunches, 0)

        env.canOpen = true
        model.showSettings(for: .accessibility)
        XCTAssertEqual(model.guide, .settings(.accessibility))
        XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), .accessibility)
        model.endGuidance()
        XCTAssertNil(model.guide)
        XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
    }

    @MainActor
    func testRelaunchRequiresExplicitChoiceAndFreshMissingGrant() throws {
        for grantArrived in [false, true] {
            let defaults = try isolatedDefaults()
            let env = SetupEnvironment()
            let model = env.makeModel(defaults: defaults)
            model.relaunchIfNeeded()
            model.showSettings(for: .screenRecording)
            model.relaunchIfNeeded()
            model.refresh(checkingAgain: true)
            XCTAssertEqual(model.guide, .stillOff(.screenRecording))
            XCTAssertEqual(env.relaunches, 0)

            env.status = grantArrived ? screenOnly : accessibilityOnly
            model.relaunchIfNeeded()
            XCTAssertEqual(model.status, env.status)
            XCTAssertEqual(env.relaunches, grantArrived ? 0 : 1)
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), .screenRecording)
            XCTAssertEqual(env.opened, [.screenRecording])
        }
    }

    @MainActor
    func testRestartRejectsReentryAndCancellationRestoresSetup() throws {
        for reason in [OnboardingViewModel.RestartFailure.cancelled, .unsavedPins] {
            let defaults = try isolatedDefaults()
            let env = SetupEnvironment()
            let model = env.makeModel(defaults: defaults)
            model.showSettings(for: .accessibility)
            model.refresh(checkingAgain: true)
            model.onOpenScreenshots = { _ in XCTFail("Opened a file while restarting") }
            model.onRelaunch = { [weak model] kind in
                XCTAssertEqual(kind, .accessibility)
                XCTAssertEqual(model?.restarting, true)
                env.relaunches += 1
            }
            model.relaunchIfNeeded()
            let reads = env.reads
            model.relaunchIfNeeded()
            model.refresh(checkingAgain: true)
            model.showSettings(for: .screenRecording)
            model.chooseScreenshots()
            model.endGuidance()
            XCTAssertEqual(env.reads, reads)
            XCTAssertTrue(model.restarting)
            XCTAssertFalse(model.choosingScreenshots)
            XCTAssertEqual(env.opened, [.accessibility])
            XCTAssertEqual(env.relaunches, 1)
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), .accessibility)

            model.restartStopped(reason)
            XCTAssertEqual(model.restartFailure, reason)
            XCTAssertFalse(model.restarting)
            XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
            XCTAssertEqual(model.guide, .stillOff(.accessibility))
            model.relaunchIfNeeded()
            XCTAssertTrue(model.restarting)
            XCTAssertNil(model.restartFailure)
            XCTAssertEqual(env.relaunches, 2)
        }
    }

    @MainActor
    func testRestartPreviewsOffscreen() throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: output) }
        var sizes: [String: CGSize] = [:]
        for state in ["retry", "reopening", "reopen-failed", "reopened", "reopened-ax",
                      "reopened-screen", "ready", "reopened-ready"] {
            XCTAssertTrue(OnboardingWindowController.renderPreviewPNG(to: output.path, state: state), state)
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: output)))
            sizes[state] = CGSize(width: image.pixelsWide, height: image.pixelsHigh)
        }
        let compact = try XCTUnwrap(sizes["ready"])
        let confirmation = try XCTUnwrap(sizes["reopened-ready"])
        XCTAssertEqual(confirmation.width, compact.width)
        // The confirmation shows two full status rows at 2x, not just a changed title.
        XCTAssertGreaterThan(confirmation.height, compact.height + 200)
    }

    @MainActor
    func testSystemSettingsCanQuitAndReopenAfterTheGrantAlreadyArrived() throws {
        _ = NSApplication.shared
        for kind in PermissionKind.allCases {
            let defaults = try isolatedDefaults()
            defaults.set(true, forKey: OnboardingWindowController.dismissedDefaultsKey)
            let env = SetupEnvironment()
            let before = env.makeModel(defaults: defaults)
            let setup = OnboardingWindowController(model: before, onClose: {
                XCTFail("System termination is not a manual dismissal")
            })
            setup.show(forTesting: true)
            before.showSettings(for: kind)
            env.status = both
            before.refresh(checkingAgain: true)
            before.refresh()
            XCTAssertNil(before.guide)
            // System Settings asks AppKit to quit, then launches a separate
            // process without arguments. Close the first window *before*
            // deciding whether the new process should present Permissions.
            setup.prepareForApplicationTermination()
            try XCTUnwrap(setup.activeWindowForTesting).close()
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), kind)
            XCTAssertTrue(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))

            let after = env.makeModel(defaults: defaults)
            for _ in 0..<3 { after.refresh(checkingAgain: true) }
            XCTAssertEqual(after.reopenedFor, kind)
            XCTAssertEqual(after.status, both)
            XCTAssertNil(after.guide)
            XCTAssertTrue(after.permissionDetailsExpanded)
            XCTAssertFalse(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
            after.togglePermissionDetails()
            after.refresh()
            XCTAssertFalse(after.permissionDetailsExpanded)
            after.togglePermissionDetails()
            after.endGuidance()
            XCTAssertNil(after.reopenedFor)
            XCTAssertFalse(after.permissionDetailsExpanded)
            let ordinary = env.makeModel(defaults: defaults)
            XCTAssertNil(ordinary.reopenedFor)
            XCTAssertFalse(ordinary.permissionDetailsExpanded)
            XCTAssertEqual(env.opened, [kind])
            XCTAssertEqual(env.relaunches, 0)
        }
    }

    @MainActor
    func testClosingPermissionsWhileWaitingInSettingsCancelsTheReturn() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        var continued = 0
        let status = none
        let model = OnboardingViewModel(onContinue: { continued += 1 }, readStatus: { status },
                                        openSettings: { _ in true }, defaults: defaults)
        let setup = OnboardingWindowController(model: model)
        setup.show(forTesting: true)
        model.showSettings(for: .screenRecording)
        XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), .screenRecording)
        try XCTUnwrap(setup.activeWindowForTesting).performClose(nil)
        XCTAssertFalse(setup.hasOpenWindow)
        XCTAssertEqual(continued, 1)
        XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
        XCTAssertFalse(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
    }

    @MainActor
    func testInstallAndRelaunchIsSafeWithOnlyThePermissionsWindowOpen() throws {
        _ = NSApplication.shared
        for kind in PermissionKind.allCases {
            let defaults = try isolatedDefaults()
            defaults.set(true, forKey: OnboardingWindowController.dismissedDefaultsKey)
            let env = SetupEnvironment()
            let model = env.makeModel(defaults: defaults)
            let setup = OnboardingWindowController(model: model)
            defer { setup.close() }
            XCTAssertEqual(setup.updateActivity, .idle)
            setup.show(forTesting: true)
            XCTAssertEqual(setup.updateActivity, .viewing)
            XCTAssertFalse(setup.updateActivity.allowsScheduledOffer)
            XCTAssertNil(setup.updateActivity.relaunchWarning)
            model.showSettings(for: kind)
            model.refresh(checkingAgain: true)
            XCTAssertEqual(model.guide, .stillOff(kind))
            XCTAssertTrue(setup.hasOpenWindow)
            XCTAssertNil(setup.updateActivity.relaunchWarning)
            // Sparkle relaunches without the arguments used by Quit & Reopen.
            setup.prepareForApplicationTermination()
            try XCTUnwrap(setup.activeWindowForTesting).close()
            XCTAssertTrue(SetupPresentation.needsPermissionsWindow(
                afterRestart: nil, openedContent: false, defaults: defaults
            ))
            env.status = both
            let reopened = env.makeModel(defaults: defaults)
            XCTAssertEqual(reopened.reopenedFor, kind)
            XCTAssertTrue(reopened.status.allGranted)
            XCTAssertTrue(reopened.permissionDetailsExpanded)
            XCTAssertEqual(env.opened, [kind])
            XCTAssertEqual(env.relaunches, 0)
        }
    }

    @MainActor
    func testSampleNoteFilePickerAndPendingRestartStayProtected() {
        _ = NSApplication.shared
        let env = SetupEnvironment()
        let model = env.makeModel()
        let setup = OnboardingWindowController(model: model)
        defer { setup.close() }
        setup.show(forTesting: true)
        let original = model.sampleNote
        model.sampleNote = "My test note"
        XCTAssertEqual(setup.updateActivity, .sampleNote)
        model.showSettings(for: .screenRecording)
        XCTAssertEqual(setup.updateActivity, .sampleNote, "A hidden draft is still a draft")
        model.sampleNote = "  \n"
        XCTAssertEqual(setup.updateActivity, .viewing)
        model.sampleNote = original
        XCTAssertNil(setup.updateActivity.relaunchWarning)
        model.choosingScreenshots = true
        XCTAssertEqual(setup.updateActivity, .filePicker)
        model.choosingScreenshots = false
        model.refresh(checkingAgain: true)
        model.relaunchIfNeeded()
        XCTAssertEqual(setup.updateActivity, .restarting)
        model.restartStopped(.cancelled)
        XCTAssertEqual(setup.updateActivity, .viewing)
        model.sampleNote = "Temporary example"
        setup.close()
        XCTAssertEqual(setup.updateActivity, .idle)
        setup.show(forTesting: true)
        XCTAssertEqual(model.sampleNote, original)
        XCTAssertEqual(setup.updateActivity, .viewing)
    }

    @MainActor
    func testReopenedWindowKeepsBothChecksUntilClosedAndReleasesEachWindowOnce() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        var continued = 0
        var started = 0
        var closed = 0
        let live = both
        let model = OnboardingViewModel(
            onContinue: { continued += 1 }, readStatus: { live },
            openSettings: { _ in XCTFail("Unexpected Settings request"); return false },
            defaults: defaults, reopenedFor: .screenRecording
        )
        weak var owner: OnboardingWindowController?
        let controller = OnboardingWindowController(model: model, onStartAnnotating: { started += 1 }, onClose: {
            XCTAssertNil(owner?.activeWindowForTesting)
            closed += 1
        })
        owner = controller
        controller.show(forTesting: true)
        let first = try XCTUnwrap(controller.activeWindowForTesting)
        XCTAssertTrue(first.styleMask.contains(.miniaturizable))
        XCTAssertTrue(first.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertFalse(first.isRestorable)
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: first))
        controller.show(forTesting: true)
        XCTAssertTrue(controller.activeWindowForTesting === first)
        XCTAssertTrue(controller.hasOpenWindow)
        XCTAssertTrue(model.permissionDetailsExpanded)
        XCTAssertEqual(continued + started + closed, 0)
        controller.close()
        controller.close()
        XCTAssertEqual(closed, 1)
        XCTAssertNil(model.reopenedFor)
        XCTAssertFalse(controller.hasOpenWindow)

        controller.show(forTesting: true)
        let second = try XCTUnwrap(controller.activeWindowForTesting)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: first))
        XCTAssertTrue(controller.activeWindowForTesting === second)
        second.close()
        XCTAssertFalse(controller.hasOpenWindow)
        XCTAssertEqual(continued, 1)
        XCTAssertEqual(closed, 2)
        XCTAssertFalse(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))

        controller.show(forTesting: true)
        controller.triggerStartForTesting()
        XCTAssertFalse(controller.hasOpenWindow)
        XCTAssertEqual(started, 1)
        XCTAssertEqual(closed, 3)
    }

    @MainActor
    func testFailedLaunchKeepsCurrentCopyAvailableForManualRecovery() throws {
        let defaults = try isolatedDefaults()
        let env = SetupEnvironment()
        let model = env.makeModel(defaults: defaults)
        model.showSettings(for: .screenRecording)
        model.refresh(checkingAgain: true)
        model.relaunchIfNeeded()
        model.restartStopped(.couldNotLaunch)
        XCTAssertFalse(model.restarting)
        XCTAssertEqual(model.restartFailure, .couldNotLaunch)
        XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), .screenRecording)
        model.refresh(checkingAgain: true)
        model.relaunchIfNeeded()
        XCTAssertEqual(env.relaunches, 1)
        XCTAssertEqual(env.opened, [.screenRecording])
        let manual = env.makeModel(defaults: defaults)
        XCTAssertEqual(manual.guide, .checkCopy(.screenRecording))
        XCTAssertEqual(manual.reopenedFor, .screenRecording)
        XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
    }

    @MainActor
    func testReplacementUsesRequestedPaneAndReadsFreshAccessWithoutDependingOnDefaults() throws {
        for kind in PermissionKind.allCases {
            let other: PermissionKind = kind == .accessibility ? .screenRecording : .accessibility
            for live in [none, both] {
                let defaults = try isolatedDefaults()
                let env = SetupEnvironment()
                env.makeModel(defaults: defaults).showSettings(for: other)
                env.status = live
                let model = env.makeModel(defaults: defaults, reopenedFor: kind)
                XCTAssertEqual(model.status, live)
                XCTAssertEqual(model.guide, live.allGranted ? nil : .checkCopy(kind))
                XCTAssertEqual(model.reopenedFor, kind)
                XCTAssertTrue(model.permissionDetailsExpanded)
                XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
                model.refresh(checkingAgain: true)
                model.relaunchIfNeeded()
                XCTAssertEqual(env.relaunches, 0)
                XCTAssertEqual(env.opened, [other])
                env.status = both
                model.refresh()
                XCTAssertNil(model.guide)
                XCTAssertEqual(model.reopenedFor, kind)
                XCTAssertTrue(model.permissionDetailsExpanded)
                env.status = none
                model.refresh()
                XCTAssertNil(model.reopenedFor)
            }
        }
    }

    @MainActor
    func testSwitchingBetweenTwoMissingPermissionsCannotCauseAlternatingRestarts() {
        let env = SetupEnvironment()
        let model = env.makeModel(reopenedFor: .screenRecording)
        for kind in [PermissionKind.accessibility, .screenRecording, .accessibility] {
            model.endGuidance()
            model.showSettings(for: kind)
            model.refresh(checkingAgain: true)
            XCTAssertEqual(model.guide, .checkCopy(kind))
            model.relaunchIfNeeded()
        }
        XCTAssertEqual(env.relaunches, 0)
        env.status = accessibilityOnly
        model.refresh()
        env.status = none
        model.showSettings(for: .accessibility)
        XCTAssertEqual(model.guide, .settings(.accessibility))
        model.showSettings(for: .screenRecording)
        XCTAssertEqual(model.guide, .checkCopy(.screenRecording))
    }

    #if SWIFT_PACKAGE
    // The Xcode UI test bundle excludes ReticleAppMain.swift.
    private struct Candidate: RestartProcess {
        var processIdentifier: pid_t = 5678
        var bundleURL: URL?
        var isFinishedLaunching = true
        var isTerminated = false
    }

    @MainActor
    func testRestartConfigurationOnlyCarriesPreviousProcessAndRequestedPane() throws {
        for kind in PermissionKind.allCases {
            let request = AccessRestart(permission: kind, previousPID: 1234)
            let config = request.configuration
            XCTAssertTrue(config.createsNewApplicationInstance)
            XCTAssertFalse(config.allowsRunningApplicationSubstitution)
            XCTAssertFalse(config.promptsUserIfNeeded)
            let parsed = try XCTUnwrap(AccessRestart(arguments: ["ReticleApp"] + config.arguments))
            XCTAssertEqual(parsed.permission, kind)
            XCTAssertEqual(parsed.previousPID, 1234)
            for args in [[], ["--smoke-test"], Array(config.arguments.dropLast()),
                         [config.arguments[0], "invalid", "1234"], [config.arguments[0], kind.rawValue, "-1"]] {
                XCTAssertNil(AccessRestart(arguments: args))
            }
        }
    }

    @MainActor
    func testOnlyAFinishedNewProcessAtTheOriginalURLCanCompleteRestart() async {
        let original = URL(fileURLWithPath: "/Example Folder/Reticle.app")
        let request = AccessRestart(permission: .screenRecording, previousPID: 1234)
        let cases: [(Candidate?, Bool)] = [
            (nil, false),
            (Candidate(processIdentifier: 1234, bundleURL: original), false),
            (Candidate(processIdentifier: -1, bundleURL: original), false),
            (Candidate(bundleURL: nil), false),
            (Candidate(bundleURL: URL(fileURLWithPath: "/Other/Reticle.app")), false),
            (Candidate(bundleURL: original, isTerminated: true), false),
            (Candidate(bundleURL: original), true)
        ]
        for (candidate, expected) in cases {
            let ready = await request.launch(at: original) { url, config, reply in
                XCTAssertEqual(url, original)
                XCTAssertTrue(config.createsNewApplicationInstance)
                reply(candidate)
            }
            XCTAssertEqual(ready, expected)
        }
        let timeout = await request.launch(at: original, timeout: .milliseconds(5)) { _, _, _ in }
        XCTAssertFalse(timeout)
        let incomplete = await request.launch(at: original, timeout: .milliseconds(5)) { _, _, reply in
            reply(Candidate(bundleURL: original, isFinishedLaunching: false))
        }
        XCTAssertFalse(incomplete)
        let unbundled = await request.launch(at: original.deletingLastPathComponent()) { _, _, _ in
            XCTFail("Unbundled process must stay open")
        }
        XCTAssertFalse(unbundled)
    }

    @MainActor
    func testReplacementCannotRegisterShortcutWhilePreviousProcessStillRuns() async {
        let url = URL(fileURLWithPath: "/Example Folder/Reticle.app")
        let expectedPID = ProcessInfo.processInfo.processIdentifier + 1
        let restart = AccessRestart(permission: .accessibility, previousPID: expectedPID)
        let blocked = await restart.waitForPreviousExit(at: url, timeout: .milliseconds(5)) { pid in
            XCTAssertEqual(pid, expectedPID)
            return Candidate(processIdentifier: pid, bundleURL: url)
        }
        XCTAssertFalse(blocked)
        let wrongCopy = await restart.waitForPreviousExit(at: url) { pid in
            Candidate(processIdentifier: pid, bundleURL: URL(fileURLWithPath: "/Other/Reticle.app"))
        }
        XCTAssertFalse(wrongCopy)
        let exited = await restart.waitForPreviousExit(at: url) { pid in
            Candidate(processIdentifier: pid, bundleURL: url, isTerminated: true)
        }
        XCTAssertTrue(exited)
        let gone = await restart.waitForPreviousExit(at: url) { _ in nil }
        XCTAssertTrue(gone)
    }

    @MainActor
    func testRestartHandlesStaleRunningApplicationAfterProcessDisappears() async {
        let url = URL(fileURLWithPath: "/Applications/Reticle.app")
        let pid = ProcessInfo.processInfo.processIdentifier + 1
        let restart = AccessRestart(permission: .screenRecording, previousPID: pid)
        let stale = Candidate(processIdentifier: pid, bundleURL: url)
        var calls = 0
        let finished = await restart.waitForPreviousExit(at: url, timeout: .seconds(1)) { _ in
            calls += 1
            return calls == 1 ? stale : nil
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(calls, 2)
        XCTAssertFalse(stale.isTerminated)
    }
    #endif

    @MainActor
    func testDismissalFromAnEarlierVersionSurvivesRepeatedLaunches() throws {
        let defaults = try isolatedDefaults()
        XCTAssertTrue(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
        // Preserve the key stored by earlier releases even when the bundle version changes.
        defaults.set(true, forKey: "ReticleOnboardingDismissed")
        for status in [both, none, screenOnly, accessibilityOnly] {
            XCTAssertFalse(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
            let env = SetupEnvironment()
            env.status = status
            XCTAssertEqual(env.makeModel(defaults: defaults).status, status)
            XCTAssertFalse(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
        }
    }

    @MainActor
    func testRecentSettingsReturnResumesLatestPaneOnceAndReadsActualGrant() throws {
        for live in [none, screenOnly, accessibilityOnly, both] {
            let defaults = try isolatedDefaults()
            defaults.set(true, forKey: OnboardingWindowController.dismissedDefaultsKey)
            let env = SetupEnvironment()
            let model = env.makeModel(defaults: defaults)
            model.showSettings(for: .screenRecording)
            model.showSettings(for: .accessibility)
            XCTAssertTrue(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), .accessibility)

            env.status = live
            let resumed = env.makeModel(defaults: defaults)
            XCTAssertEqual(resumed.status, live)
            XCTAssertEqual(resumed.guide, live.accessibility ? nil : .checkCopy(.accessibility))
            XCTAssertEqual(resumed.reopenedFor, .accessibility)
            XCTAssertTrue(resumed.permissionDetailsExpanded)
            XCTAssertFalse(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
            XCTAssertNil(env.makeModel(defaults: defaults).guide)
            XCTAssertEqual(env.opened, [.screenRecording, .accessibility])
            XCTAssertEqual(env.relaunches, 0)
        }
    }

    @MainActor
    func testDeclinedCaptureDoesNotRewriteConsentOrSendUserToSettings() {
        for live in [none, screenOnly, accessibilityOnly, both] {
            let env = SetupEnvironment()
            env.status = live
            let model = env.makeModel()
            model.reportLastCapture(declined: true)
            XCTAssertEqual(model.lastCaptureDeclined, live.screenRecording)
            XCTAssertEqual(model.status, live)
            model.refresh(checkingAgain: true)
            XCTAssertEqual(model.lastCaptureDeclined, live.screenRecording)
            XCTAssertNil(model.guide)
            XCTAssertEqual(env.opened, [])
            model.reportLastCapture(declined: false)
            XCTAssertFalse(model.lastCaptureDeclined)
            model.reportLastCapture(declined: true)
            env.status = none
            model.refresh()
            XCTAssertFalse(model.lastCaptureDeclined)
            XCTAssertEqual(model.status, none)
            XCTAssertEqual(env.relaunches, 0)
        }
    }

    @MainActor
    func testRestartThatDidNotHelpShowsExactCopyInsteadOfAnotherRestart() throws {
        for kind in PermissionKind.allCases {
            let defaults = try isolatedDefaults()
            let env = SetupEnvironment()
            let first = env.makeModel(defaults: defaults)
            first.showSettings(for: kind)
            first.refresh(checkingAgain: true)
            first.relaunchIfNeeded()
            XCTAssertEqual(env.relaunches, 1)

            let restarted = env.makeModel(defaults: defaults)
            XCTAssertEqual(restarted.guide, .checkCopy(kind))
            XCTAssertEqual(restarted.appURL.path, "/Applications/Reticle.app")
            for _ in 0..<4 {
                restarted.refresh(checkingAgain: true)
                restarted.relaunchIfNeeded()
            }
            XCTAssertEqual(env.relaunches, 1)
            XCTAssertEqual(env.opened, [kind])
            XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
            restarted.endGuidance()
            restarted.showSettings(for: kind)
            restarted.refresh(checkingAgain: true)
            XCTAssertEqual(restarted.guide, .checkCopy(kind))
            restarted.relaunchIfNeeded()
            XCTAssertEqual(env.relaunches, 1)
            XCTAssertEqual(env.opened, [kind, kind])

            env.status = both
            restarted.refresh()
            XCTAssertNil(restarted.guide)
            XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults), kind)
            restarted.endGuidance()
            XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults))
            env.status = none
            restarted.showSettings(for: kind)
            XCTAssertEqual(restarted.guide, .settings(kind))
        }
    }

    @MainActor
    func testExpiredFutureAndMalformedSettingsReturnsCannotReopenSetup() throws {
        let defaults = try isolatedDefaults()
        defaults.set(true, forKey: OnboardingWindowController.dismissedDefaultsKey)
        let now = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
        let kind = PermissionKind.screenRecording.rawValue
        defaults.set(["kind": kind, "date": now], forKey: "ReticleAccessSetupReturn")
        XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults, now: now), .screenRecording)
        XCTAssertEqual(OnboardingViewModel.pendingStep(in: defaults, now: now.addingTimeInterval(899)), .screenRecording)
        XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults, now: now.addingTimeInterval(900)))
        let entries: [[String: Any]] = [
            ["kind": kind, "date": now.addingTimeInterval(-901)],
            ["kind": kind, "date": now.addingTimeInterval(3600)],
            ["kind": "unknown", "date": now],
            ["kind": kind, "date": "invalid"],
            ["date": now]
        ]
        for entry in entries {
            defaults.set(entry, forKey: "ReticleAccessSetupReturn")
            XCTAssertNil(OnboardingViewModel.pendingStep(in: defaults, now: now))
            XCTAssertFalse(OnboardingWindowController.shouldShowAtLaunch(defaults: defaults))
            let env = SetupEnvironment()
            XCTAssertNil(env.makeModel(defaults: defaults).guide)
            XCTAssertTrue(env.opened.isEmpty)
        }
    }

    @MainActor
    func testChoosingScreenshotsNeverRequestsLiveAccessOrCompletesSetup() {
        let files = [URL(fileURLWithPath: "/Example 1.png"), URL(fileURLWithPath: "/Example 2.jpg")]
        for initial in [none, screenOnly, accessibilityOnly, both] {
            let env = SetupEnvironment()
            env.status = initial
            let model = env.makeModel()
            var opened: [[URL]] = []
            model.onOpenScreenshots = { opened.append($0) }
            let reads = env.reads

            model.chooseScreenshots()
            XCTAssertTrue(model.choosingScreenshots)
            XCTAssertTrue(opened.isEmpty)
            model.refresh(checkingAgain: true)
            model.showSettings(for: .accessibility)
            model.choosingScreenshots = false // SwiftUI resets the binding before delivering URLs.
            model.handleScreenshotSelection(.success(files))

            XCTAssertEqual(opened, [files])
            XCTAssertEqual(model.status, initial)
            XCTAssertEqual(env.reads, reads)
            XCTAssertTrue(env.opened.isEmpty)
            XCTAssertNil(model.screenshotError)
        }
    }

    @MainActor
    func testPickerRequiresAHandlerAndSuspendsOutstandingGuidance() {
        let env = SetupEnvironment()
        let model = env.makeModel()
        model.shortcutAvailable = false
        model.chooseScreenshots()
        XCTAssertFalse(model.choosingScreenshots)

        model.showSettings(for: .accessibility)
        model.refresh(checkingAgain: true)
        model.onOpenScreenshots = { _ in XCTFail("Unexpected file selection") }
        model.chooseScreenshots()
        model.relaunchIfNeeded()
        XCTAssertEqual(env.relaunches, 0)
        XCTAssertEqual(model.guide, .stillOff(.accessibility))
        model.choosingScreenshots = false
        model.handleScreenshotSelection(.failure(CocoaError(.userCancelled)))
        XCTAssertEqual(model.guide, .stillOff(.accessibility))
        XCTAssertEqual(env.opened, [.accessibility])
    }

    @MainActor
    func testCancelledOrFailedPickerLeavesSetupAvailableForRetry() {
        let env = SetupEnvironment()
        let model = env.makeModel()
        var opened: [[URL]] = []
        model.onOpenScreenshots = { opened.append($0) }
        model.handleScreenshotSelection(.success([]))
        model.handleScreenshotSelection(.failure(CocoaError(.userCancelled)))
        XCTAssertTrue(opened.isEmpty)
        XCTAssertNil(model.screenshotError)

        let failure = CocoaError(.fileReadNoSuchFile)
        model.handleScreenshotSelection(.failure(failure))
        XCTAssertEqual(model.screenshotError, failure.localizedDescription)
        XCTAssertTrue(opened.isEmpty)

        model.screenshotError = nil
        let file = URL(fileURLWithPath: "/Retry.png")
        model.handleScreenshotSelection(.success([file]))
        XCTAssertEqual(opened, [[file]])
        XCTAssertTrue(env.opened.isEmpty)
    }

    @MainActor
    func testSampleUsesDaylightFixtureInLogicalPoints() {
        let output = SamplePin.markdown(for: "Label this “Export PNG”.")
        XCTAssertTrue(output.contains("Daylight"))
        XCTAssertTrue(output.contains("ExportSheet.export"))
        XCTAssertTrue(output.contains("x:498, y:320, w:90, h:32"))
    }
}
