import AppKit
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class SetupPresentationTests: XCTestCase {
    @MainActor
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "dev.reticle.tests.setup.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    @MainActor
    func testReturningFromSettingsOverridesDismissalAndEarlyOpenExactlyOnce() throws {
        for kind in PermissionKind.allCases {
            let defaults = try isolatedDefaults()
            defaults.set(true, forKey: OnboardingWindowController.dismissedDefaultsKey)
            func shouldShow(_ permission: PermissionKind? = nil) -> Bool {
                SetupPresentation.needsPermissionsWindow(afterRestart: permission,
                                                         openedContent: true, defaults: defaults)
            }
            XCTAssertFalse(shouldShow())
            XCTAssertTrue(shouldShow(kind))
            let first = OnboardingViewModel(onContinue: {}, readStatus: {
                PermissionStatus(screenRecording: false, accessibility: false)
            }, openSettings: { _ in true }, defaults: defaults)
            first.showSettings(for: kind)
            XCTAssertTrue(shouldShow())
            let reopened = OnboardingViewModel(onContinue: {}, readStatus: {
                PermissionStatus(screenRecording: true, accessibility: true)
            }, openSettings: { _ in XCTFail("Relaunch must not request access"); return false }, defaults: defaults)
            XCTAssertEqual(reopened.reopenedFor, kind)
            XCTAssertTrue(reopened.status.allGranted)
            XCTAssertTrue(reopened.permissionDetailsExpanded)
            XCTAssertFalse(shouldShow())
        }
    }

    @MainActor
    func testNormalLaunchAndDocumentOpenHonorTheOriginalPreference() throws {
        let defaults = try isolatedDefaults()
        func shouldShow(open: Bool = false) -> Bool {
            SetupPresentation.needsPermissionsWindow(afterRestart: nil,
                                                     openedContent: open, defaults: defaults)
        }
        XCTAssertTrue(shouldShow())
        XCTAssertFalse(shouldShow(open: true))
        defaults.set(true, forKey: OnboardingWindowController.dismissedDefaultsKey)
        XCTAssertFalse(shouldShow())
        XCTAssertFalse(shouldShow(open: true))
    }

    @MainActor
    func testTemporaryDockPresenceRespectsChangesToTheSavedPreference() throws {
        let defaults = try isolatedDefaults()
        for preference in [false, true, false] {
            defaults.set(preference, forKey: SetupPresentation.dockPreference)
            XCTAssertEqual(SetupPresentation.policy(setupOpen: true, defaults: defaults), .regular)
            XCTAssertEqual(SetupPresentation.policy(setupOpen: false, defaults: defaults),
                           preference ? .regular : .accessory)
            XCTAssertEqual(defaults.bool(forKey: SetupPresentation.dockPreference), preference)
        }
    }

    @MainActor
    func testPermissionSetupKeepsOneMenuAndRestoresThePreviousOneOnClose() {
        let application = NSApplication.shared
        let original = application.mainMenu
        let windows = application.windowsMenu
        let originalPolicy = application.activationPolicy()
        defer { if application.activationPolicy() != originalPolicy { application.setActivationPolicy(originalPolicy) } }
        let setup = SetupPresentation()
        setup.begin()
        let first = application.mainMenu
        XCTAssertTrue(setup.isOpen)
        XCTAssertEqual(application.activationPolicy(), .regular)
        XCTAssertNotNil(first?.item(withTitle: "Window")?.submenu)
        XCTAssertTrue(application.windowsMenu === windows)
        setup.begin()
        XCTAssertTrue(application.mainMenu === first)
        setup.end()
        setup.end()
        XCTAssertFalse(setup.isOpen)
        XCTAssertTrue(application.mainMenu === original)
        XCTAssertTrue(application.windowsMenu === windows)
        XCTAssertEqual(application.activationPolicy(), SetupPresentation.policy(setupOpen: false))
    }

    @MainActor
    func testSetupUsesNativeWindowAndEditingShortcutsWithoutStaleTargets() throws {
        _ = NSApplication.shared
        let menu = SetupPresentation.makeMenu()
        let commands = menu.items.flatMap { $0.submenu?.items ?? [] }.filter { !$0.keyEquivalent.isEmpty }
        let expected = ["m": "performMiniaturize:", "w": "performClose:", "h": "hide:", "q": "terminate:",
                        "v": "paste:", "c": "copy:", "x": "cut:", "a": "selectAll:"]
        for (key, action) in expected {
            let matches = commands.filter { $0.keyEquivalent == key }
            XCTAssertEqual(matches.count, 1)
            let command = try XCTUnwrap(matches.first)
            XCTAssertEqual(command.action.map(NSStringFromSelector), action)
            XCTAssertTrue(command.keyEquivalentModifierMask.contains(.command))
            XCTAssertNil(command.target)
        }
    }
}
