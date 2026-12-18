import AppKit
import ReticleInspect

/// Keep setup reachable while the user switches to Settings.
/// Leaving setup restores the user's normal menu-bar preference.
@MainActor
final class SetupPresentation {
    static let dockPreference = "ReticleShowInDock"
    private(set) var isOpen = false
    private var previousMenu: NSMenu?

    static func needsPermissionsWindow(
        afterRestart permission: PermissionKind?, openedContent: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        // A Settings restart can arrive without Reticle's launch arguments.
        if permission != nil || OnboardingViewModel.pendingStep(in: defaults) != nil { return true }
        return !openedContent && OnboardingWindowController.shouldShowAtLaunch(defaults: defaults)
    }

    static func policy(setupOpen: Bool, defaults: UserDefaults = .standard) -> NSApplication.ActivationPolicy {
        setupOpen || defaults.bool(forKey: dockPreference) ? .regular : .accessory
    }

    func applyDockPreference() {
        let wanted = Self.policy(setupOpen: isOpen)
        if NSApp.activationPolicy() != wanted { NSApp.setActivationPolicy(wanted) }
    }

    func begin() {
        if !isOpen {
            isOpen = true
            previousMenu = NSApp.mainMenu
            // The Window commands use the responder chain. Changing the
            // application's windowsMenu would leave it registered after setup.
            NSApp.mainMenu = Self.makeMenu()
        }
        applyDockPreference()
    }

    func end() {
        guard isOpen else { return applyDockPreference() }
        isOpen = false
        // A regular app synthesizes a default menu when assigned nil. Restore
        // the accessory policy first so the previous nil menu stays nil.
        applyDockPreference()
        NSApp.mainMenu = previousMenu
        previousMenu = nil
    }

    static func makeMenu() -> NSMenu {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }

        let app = submenu("Reticle")
        app.addItem(withTitle: "Hide Reticle", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Reticle", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let window = submenu("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        return bar
    }
}
