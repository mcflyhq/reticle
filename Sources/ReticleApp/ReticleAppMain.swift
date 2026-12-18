import AppKit
import CoreGraphics
import Foundation
import ReticleCore
import ReticleInspect

@main
public struct ReticleAppMain {
    public static func main() {
        if CommandLine.arguments.contains("--smoke-test") {
            let code = runSmokeTest()
            Foundation.exit(code)
        }

        #if DEBUG
        if let idx = CommandLine.arguments.firstIndex(of: "--render-toolbar-preview"),
           idx + 1 < CommandLine.arguments.count {
            let outputPath = CommandLine.arguments[idx + 1]
            _ = NSApplication.shared
            let ok = MainActor.assumeIsolated {
                ToolbarPanel.renderPreviewPNG(to: outputPath)
            }
            Foundation.exit(ok ? 0 : 1)
        }

        if let idx = CommandLine.arguments.firstIndex(of: "--render-composer-preview"),
           idx + 1 < CommandLine.arguments.count {
            let outputPath = CommandLine.arguments[idx + 1]
            _ = NSApplication.shared
            let ok = MainActor.assumeIsolated {
                PopoverComposerPanel.renderPreviewPNG(to: outputPath)
            }
            Foundation.exit(ok ? 0 : 1)
        }

        if let idx = CommandLine.arguments.firstIndex(of: "--render-onboarding-preview"),
           idx + 1 < CommandLine.arguments.count {
            let args = CommandLine.arguments
            _ = NSApplication.shared
            let ok = MainActor.assumeIsolated {
                OnboardingWindowController.renderPreviewPNG(
                    to: args[idx + 1], state: args.indices.contains(idx + 2) ? args[idx + 2] : "start"
                )
            }
            Foundation.exit(ok ? 0 : 1)
        }

        if let idx = CommandLine.arguments.firstIndex(of: "--render-review-preview"),
           idx + 1 < CommandLine.arguments.count {
            let args = CommandLine.arguments
            _ = NSApplication.shared
            do {
                try MainActor.assumeIsolated {
                    try FeedbackReviewController.renderPreview(
                        to: URL(fileURLWithPath: args[idx + 1]),
                        state: args.indices.contains(idx + 2) ? args[idx + 2] : "notes"
                    )
                }
                Foundation.exit(0)
            } catch {
                FileHandle.standardError.write(Data("Review preview failed: \(error)\n".utf8))
                Foundation.exit(1)
            }
        }

        if let idx = CommandLine.arguments.firstIndex(of: "--render-screenshot-preview"),
           idx + 2 < CommandLine.arguments.count {
            let args = CommandLine.arguments
            _ = NSApplication.shared
            do {
                let photo = try ScreenshotImport(url: URL(fileURLWithPath: args[idx + 1]))
                try MainActor.assumeIsolated {
                    try ScreenshotEditorController.renderPreview(
                        image: photo.image, to: URL(fileURLWithPath: args[idx + 2]),
                        state: args.indices.contains(idx + 3) ? args[idx + 3] : "pins"
                    )
                }
                Foundation.exit(0)
            } catch {
                FileHandle.standardError.write(Data("Screenshot preview failed: \(error)\n".utf8))
                Foundation.exit(1)
            }
        }

        if CommandLine.arguments.contains("--verify-window-lifecycles") {
            _ = NSApplication.shared
            MainActor.assumeIsolated {
                runWindowLifecycleVerification()
            }
            Foundation.exit(0)
        }

        #else
        if CommandLine.arguments.contains(where: {
            $0.hasPrefix("--render-") || $0.hasPrefix("--verify-")
        }) {
            FileHandle.standardError.write(Data("Preview and verification commands require a development build.\n".utf8))
            Foundation.exit(64)
        }
        #endif

        let app = NSApplication.shared
        MainActor.assumeIsolated {
            let delegate = ReticleAppDelegate()
            app.delegate = delegate
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
    }

    private static func runSmokeTest() -> Int32 {
        let store = AnnotationStore()
        let clipCache = ClipCache()
        let permissions = PermissionManager.currentStatus()
        let input = OverlayInputAccess(accessibility: permissions.accessibility)

        // The installer and permission repair script run this before setup.
        // Reading the store can quarantine a file and listing clips prunes them.
        let storeOK = validDiagnosticDirectory(store.homeDir)
        let clipOK = validDiagnosticDirectory(clipCache.cacheDir)

        let payload: [String: Any] = [
            "status": (storeOK && clipOK) ? "ok" : "degraded",
            "bundleIdentifier": Bundle.main.bundleIdentifier ?? "dev.reticle.Reticle.development",
            "bundlePath": Bundle.main.bundlePath,
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development",
            "reticleHome": store.homeDir,
            "clipDir": clipCache.cacheDir,
            "storeOK": storeOK,
            "clipOK": clipOK,
            "permissions": [
                "screenRecording": permissions.screenRecording,
                "accessibility": permissions.accessibility,
                "canFilterEvents": input.canFilterEvents,
                "canMonitorKeys": input.canMonitorKeys,
            ],
            "timestamp": ISO8601DateFormatter().string(from: Date()),
        ]

        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            print(json)
            fflush(stdout)
        }
        return (storeOK && clipOK) ? 0 : 1
    }

    static func validDiagnosticDirectory(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var metadata = stat()
        guard Darwin.lstat(path, &metadata) == 0 else { return errno == ENOENT }
        return metadata.st_mode & S_IFMT == S_IFDIR && metadata.st_uid == Darwin.getuid()
    }

    #if DEBUG
    @MainActor
    private static func runWindowLifecycleVerification() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let defaults = UserDefaults.standard
        let dismissedKey = OnboardingWindowController.dismissedDefaultsKey
        let prevDismissed = defaults.object(forKey: dismissedKey)

        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("reticle-lifecycle-\(UUID().uuidString)", isDirectory: true)

        func finish(exitCode: Int32, errorMessage: String? = nil, startCount: Int = 0) -> Never {
            if let prevDismissed {
                defaults.set(prevDismissed, forKey: dismissedKey)
            } else {
                defaults.removeObject(forKey: dismissedKey)
            }
            try? FileManager.default.removeItem(at: tmpRoot)
            if let errorMessage {
                fputs("reticle lifecycle check failed: \(errorMessage)\n", stderr)
                fflush(stderr)
            } else {
                print("{\"status\":\"ok\",\"startCount\":\(startCount)}")
                fflush(stdout)
            }
            Foundation.exit(exitCode)
        }

        Task { @MainActor in
            var startCount = 0
            var controller: OnboardingWindowController? = OnboardingWindowController(
                onContinue: {},
                onStartAnnotating: {
                    startCount += 1
                }
            )

            // 1. Onboarding "Start" button lifecycle
            controller?.show(forTesting: true)
            controller?.activeWindowForTesting?.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 30_000_000)
            autoreleasepool {
                controller?.triggerStartForTesting()
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
            if startCount != 1 {
                finish(exitCode: 1, errorMessage: "Expected startCount == 1, got \(startCount)")
            }
            if controller?.activeWindowForTesting != nil {
                finish(exitCode: 1, errorMessage: "Expected onboarding window to be cleared after Start")
            }

            // 2. Onboarding native close (windowWillClose) lifecycle
            controller?.show(forTesting: true)
            controller?.activeWindowForTesting?.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 30_000_000)
            autoreleasepool {
                controller?.activeWindowForTesting?.close()
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
            if controller?.activeWindowForTesting != nil {
                finish(exitCode: 1, errorMessage: "Expected onboarding window to be cleared after close()")
            }
            controller = nil
            try? await Task.sleep(nanoseconds: 30_000_000)

            // 3. Overlay panels dismissal lifecycle
            let store = AnnotationStore(homeDir: tmpRoot.appendingPathComponent("home").path)
            let clipCache = ClipCache(cacheDir: tmpRoot.appendingPathComponent("clips").path)
            let board = NSPasteboard.withUniqueName()
            let clipboardOK = autoreleasepool {
                defer { board.releaseGlobally() }
                let writer = PasteboardExporter(store: store, clipCache: clipCache, pasteboard: board)
                guard let first = writer.writeToPasteboard(markdown: "pin 1", pngData: nil),
                      let enhanced = writer.writeToPasteboard(markdown: "pin 1 with crop", pngData: nil, replacing: first),
                      board.string(forType: .string) == "pin 1 with crop" else { return false }
                board.clearContents()
                guard board.setString("a later copy", forType: .string) else { return false }
                return writer.writeToPasteboard(markdown: "late image", pngData: nil, replacing: enhanced) == nil
                    && board.string(forType: .string) == "a later copy"
            }
            guard clipboardOK else {
                finish(exitCode: 1, errorMessage: "Delayed export overwrote the next clipboard item")
            }
            let coordinator = OverlayCoordinator(store: store, clipCache: clipCache, pipeline: TargetPipeline())
            let offscreenRect = NSRect(x: -10000, y: -10000, width: 640, height: 400)

            autoreleasepool {
                let canvas = OverlayCanvasPanel(contentRect: offscreenRect, coordinator: coordinator)
                canvas.alphaValue = 0.0
                canvas.orderFront(nil)

                let toolbar = ToolbarPanel(coordinator: coordinator, anchorScreenRect: offscreenRect)
                toolbar.setFrameOrigin(offscreenRect.origin)
                toolbar.alphaValue = 0.0
                toolbar.orderFront(nil)

                let popover = PopoverComposerPanel(coordinator: coordinator)
                popover.setFrameOrigin(offscreenRect.origin)
                popover.alphaValue = 0.0
                popover.orderFront(nil)

                popover.onClosed = nil
                popover.closeComposer()
                toolbar.prepareForDismissal()
                canvas.orderOut(nil)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)

            finish(exitCode: 0, startCount: startCount)
        }

        app.run()
    }
    #endif
}

@MainActor
public final class ReticleAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let setup = SetupPresentation()

    private lazy var store = AnnotationStore()
    private lazy var clipCache = ClipCache()
    private lazy var pipeline = TargetPipeline()
    private lazy var coordinator = OverlayCoordinator(store: store, clipCache: clipCache, pipeline: pipeline)
    private let installation = InstallationSource.current
    // Finder and URL events can arrive before applicationDidFinishLaunching.
    private var canUseTools: Bool { !waitingToQuit && installation.canUseTools }
    private let updates = ReticleUpdater()
    private let hotkeyManager = HotkeyManager()
    private var pendingActivation: Task<Void, Never>?
    private var annotationInProgress: Bool { coordinator.isActive || pendingActivation != nil }
    private var onboardingController: OnboardingWindowController?
    private var feedbackController: FeedbackReviewController?
    private lazy var screenshots = ScreenshotWorkspace(exporter: coordinator.exporter)
    private var filesAwaitingDismissal: [ScreenshotSource] = []

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var launchHandledURL = false
    private let restart = AccessRestart(arguments: CommandLine.arguments)
    private enum QuitState { case idle, quitting, restarting, ready }
    private var quitState = QuitState.idle
    private var waitingToQuit: Bool { quitState != .idle }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        // A permission handoff must finish before an early Finder or URL event
        // can start an overlay in the replacement process.
        if restart != nil { quitState = .restarting }
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleAppleEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if let restart {
            // Return to AppKit so the original can verify didFinishLaunching.
            quitState = .restarting
            Task { @MainActor in
                guard await restart.waitForPreviousExit() else {
                    quitState = .ready
                    NSApp.terminate(nil)
                    return
                }
                quitState = .idle
                finishLaunch(reopenedFor: restart.permission)
            }
        } else {
            finishLaunch()
        }
    }

    private func finishLaunch(reopenedFor permission: PermissionKind? = nil) {
        setupStatusBar()

        if installation.canUseTools {
            startTools(reopenedFor: permission)
            return
        }
        // A temporary copy only offers the move-to-Applications instructions.
        onboardingController = OnboardingWindowController(shortcutAvailable: false, onContinue: {
            DispatchQueue.main.async { NSApp.terminate(nil) }
        })
        rebuildMenu()
        showLaunchRequirement()
    }

    private func showLaunchRequirement() {
        guard !waitingToQuit, !installation.canUseTools else { return }
        setup.begin()
        onboardingController?.show()
    }

    private func startTools(reopenedFor permission: PermissionKind?) {
        guard canUseTools else { return }
        hotkeyManager.onTrigger = { [weak self] in self?.toggleAnnotateAction() }
        hotkeyManager.onStatusChange = { [weak self] _, _ in self?.rebuildMenu() }
        hotkeyManager.registerDefaultHotkey()

        coordinator.onShowOnboardingRequested = { [weak self] in
            self?.openOnboarding()
        }
        coordinator.onSessionStateChanged = { [weak self] in
            guard let self, !self.filesAwaitingDismissal.isEmpty, !self.coordinator.isActive,
                  !self.waitingToQuit else { return }
            let files = self.filesAwaitingDismissal
            self.filesAwaitingDismissal.removeAll()
            self.screenshots.open(files)
        }
        coordinator.onUnsavedPinCountChanged = { [weak self] count in
            guard let button = self?.statusItem?.button else { return }
            button.imagePosition = count == 0 ? .imageOnly : .imageLeading
            button.title = count == 0 ? "" : "!"
            button.toolTip = count == 0 ? "Reticle" : "Reticle has unsaved pins"
            button.setAccessibilityLabel(button.toolTip)
        }
        // An open overlay can refresh at pointer speed. Its status menu is
        // rebuilt on demand by menuNeedsUpdate, never on every cursor change.

        rebuildMenu()

        if SetupPresentation.needsPermissionsWindow(afterRestart: permission, openedContent: launchHandledURL) {
            openOnboarding(reopenedFor: permission)
        } else {
            setup.end()
        }
    }

    public func application(_ sender: NSApplication, openFiles filenames: [String]) {
        guard canUseTools else {
            showLaunchRequirement()
            sender.reply(toOpenOrPrint: .cancel)
            return
        }
        launchHandledURL = true
        openScreenshots(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }

    private func openScreenshots(_ urls: [URL]) {
        guard canUseTools else { return }
        // Finder can open a file during a live annotation. Preserve the draft
        // and show the new window when the user dismisses the overlay.
        let sources = urls.map(ScreenshotSource.file)
        if coordinator.isActive {
            filesAwaitingDismissal.append(contentsOf: sources)
        } else {
            onboardingController?.close()
            screenshots.open(sources)
        }
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        guard !waitingToQuit, setup.isOpen, NSApp.modalWindow == nil else { return }
        // Command-Tab from Settings does not necessarily send a reopen event.
        onboardingController?.restore()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows visible: Bool) -> Bool {
        guard canUseTools else {
            showLaunchRequirement()
            return false
        }
        guard !coordinator.isActive else { return false }
        if let onboardingController, onboardingController.hasOpenWindow {
            onboardingController.show(lastLiveCaptureDeclined: coordinator.lastLiveCaptureDeclined)
            return false
        }
        if visible { return true }
        openOnboardingAction()
        return false
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !installation.canUseTools
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch quitState {
        case .ready: return .terminateNow
        case .restarting: return .terminateCancel
        case .quitting: return .terminateLater
        case .idle: break
        }
        guard canUseTools else { return .terminateNow }
        guard editorsAllowQuit else { return .terminateCancel }
        quitState = .quitting
        dismissAnnotation()
        Task { @MainActor in
            var canQuit = await coordinator.prepareToQuit()
            if !canQuit {
                let warning = NSAlert()
                warning.alertStyle = .warning
                warning.messageText = "Reticle couldn’t save all your pins."
                warning.informativeText = "Keep Reticle open to retry from the menu bar. Quitting will discard the unsaved pins."
                warning.addButton(withTitle: "Keep Open")
                warning.addButton(withTitle: "Copy Notes")
                warning.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
                sender.activate(ignoringOtherApps: true)
                switch warning.runModal() {
                case .alertSecondButtonReturn: coordinator.copyUnsavedNotes()
                case .alertThirdButtonReturn: canQuit = true
                default: break
                }
            }
            self.quitState = .idle
            sender.reply(toApplicationShouldTerminate: canQuit)
        }
        return .terminateLater
    }

    public func applicationWillTerminate(_ notification: Notification) {
        onboardingController?.prepareForApplicationTermination()
        hotkeyManager.unregister()
    }

    private var editorsAllowQuit: Bool {
        screenshots.shouldAllowTermination() && feedbackController?.shouldAllowTermination() != false
    }

    private func restartForAccess(_ kind: PermissionKind) {
        guard canUseTools, !annotationInProgress else {
            onboardingController?.restartStopped(.cancelled)
            return
        }
        quitState = .restarting
        // Keep the main run loop available for persistence and Launch Services.
        // Only enter AppKit's termination flow after a verified handoff.
        Task { @MainActor in
            let restart = AccessRestart(permission: kind, previousPID: ProcessInfo.processInfo.processIdentifier)
            let reason: OnboardingViewModel.RestartFailure
            if !(await coordinator.prepareToQuit()) {
                reason = .unsavedPins
            } else if !editorsAllowQuit {
                reason = .cancelled
            } else {
                // A user could otherwise edit an already-approved draft while
                // Launch Services is still starting the replacement.
                let editors = NSApp.windows.filter {
                    $0.isVisible && ($0.windowController is ScreenshotEditorController || $0 is ReviewWindow)
                }
                for editor in editors { editor.orderOut(nil) }
                if await restart.launch() {
                    quitState = .ready
                    NSApp.terminate(nil)
                    return
                }
                for editor in editors where editor.delegate != nil { editor.orderFront(nil) }
                reason = .couldNotLaunch
            }
            quitState = .idle
            onboardingController?.restartStopped(reason)
        }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    // MARK: - Status Bar & Menu

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = makeReticleTemplateIcon()
            button.toolTip = switch installation {
            case .installed: "Reticle"
            case .diskImage: "Reticle on the disk image"
            case .translocated: "Reticle in a temporary folder"
            }
            button.setAccessibilityLabel(button.toolTip)
        }
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        if !installation.canUseTools {
            menu.addItem(withTitle: "How to Install Reticle…", action: #selector(openOnboardingAction),
                         keyEquivalent: "").target = self
            menu.addItem(.separator())
            addVersionAndQuit()
            return
        }

        let unsaved = coordinator.unsavedPinCount
        if unsaved > 0 {
            let title = unsaved == 1 ? "Retry Saving 1 Pin" : "Retry Saving \(unsaved) Pins"
            let retry = NSMenuItem(title: title, action: #selector(retrySavingPins), keyEquivalent: "")
            retry.target = self
            menu.addItem(retry)
            let copy = NSMenuItem(title: "Copy Unsaved Notes", action: #selector(copyUnsavedNotes), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
            menu.addItem(.separator())
        }
        if !hotkeyManager.isAvailable {
            let noticeItem = NSMenuItem(title: "⇧⌘A is unavailable", action: nil, keyEquivalent: "")
            noticeItem.isEnabled = false
            menu.addItem(noticeItem)
        }

        let annotateTitle = annotationInProgress ? "Dismiss Overlay" : "Annotate"
        let annotateKey = hotkeyManager.isAvailable ? "A" : ""
        let annotateItem = NSMenuItem(
            title: annotateTitle,
            action: #selector(toggleAnnotateAction),
            keyEquivalent: annotateKey
        )
        if hotkeyManager.isAvailable {
            annotateItem.keyEquivalentModifierMask = [.command, .shift]
        }
        annotateItem.target = self
        menu.addItem(annotateItem)

        if !annotationInProgress {
            let freeze = NSMenuItem(title: "Annotate Frozen Screen", action: #selector(annotateFrozenAction), keyEquivalent: "")
            freeze.target = self
            menu.addItem(freeze)
            addImageCommands()
            menu.addItem(.separator())
        }

        let copyLastItem = NSMenuItem(
            title: coordinator.isActive ? "Copy Current Pins (\(coordinator.copyablePinCount))" : "Copy Last Feedback",
            action: #selector(copyLastPromptAction),
            keyEquivalent: ""
        )
        copyLastItem.target = self
        if coordinator.isActive && coordinator.copyablePinCount == 0 {
            copyLastItem.action = nil
            copyLastItem.isEnabled = false
        }
        menu.addItem(copyLastItem)
        if !annotationInProgress { addReviewCommand() }
        if coordinator.canUndoRemoval {
            let undo = NSMenuItem(title: coordinator.undoRemovalTitle, action: #selector(undoRemovalAction), keyEquivalent: "")
            undo.target = self
            menu.addItem(undo)
        }

        menu.addItem(.separator())

        let onboardingItem = NSMenuItem(
            title: OnboardingWindowController.permissionsMenuTitle,
            action: #selector(openOnboardingAction),
            keyEquivalent: ""
        )
        onboardingItem.target = self
        menu.addItem(onboardingItem)

        let showInDock = UserDefaults.standard.bool(forKey: SetupPresentation.dockPreference)
        let dockItem = NSMenuItem(
            title: setup.isOpen ? "Always Show in Dock" : "Show in Dock",
            action: #selector(toggleDockAction),
            keyEquivalent: ""
        )
        dockItem.target = self
        dockItem.state = showInDock ? .on : .off
        menu.addItem(dockItem)

        let openStoreItem = NSMenuItem(
            title: "Show Local Files in Finder",
            action: #selector(openStoreFolderAction),
            keyEquivalent: ""
        )
        openStoreItem.target = self
        menu.addItem(openStoreItem)

        menu.addItem(.separator())
        addVersionAndQuit()
    }

    private func addImageCommands() {
        menu.addItem(withTitle: "Annotate Image…", action: #selector(openScreenshot), keyEquivalent: "o").target = self
        menu.addItem(withTitle: "Annotate Clipboard Image", action: #selector(pasteScreenshot),
                     keyEquivalent: "").target = self
    }

    private func addReviewCommand() {
        menu.addItem(withTitle: "Review Feedback…", action: #selector(reviewFeedbackAction),
                     keyEquivalent: "").target = self
    }

    private func addVersionAndQuit() {
        let shortVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.10"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let buildLabel = build.map { " (build \($0))" } ?? ""
        let versionItem = NSMenuItem(
            title: "Reticle v\(shortVersion)\(buildLabel)",
            action: nil,
            keyEquivalent: ""
        )
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        updates.addCommands(to: menu)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Reticle",
            action: #selector(quitAction),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func makeReticleTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let color = NSColor.labelColor.cgColor

            // Solid pointed 3/4-circle body with integrated knocked-out reticle hairlines and eyes
            let center = CGPoint(x: 9.6, y: 8.4)
            let outerR: CGFloat = 6.2
            let tipR: CGFloat = 1.4
            let leftX = center.x - outerR
            let topY = center.y + outerR

            let body = CGMutablePath()
            body.move(to: CGPoint(x: leftX, y: center.y))
            body.addLine(to: CGPoint(x: leftX, y: topY - tipR))
            body.addArc(
                tangent1End: CGPoint(x: leftX, y: topY),
                tangent2End: CGPoint(x: leftX + tipR, y: topY),
                radius: tipR
            )
            body.addLine(to: CGPoint(x: center.x, y: topY))
            body.addArc(
                center: center,
                radius: outerR,
                startAngle: .pi / 2.0,
                endAngle: .pi,
                clockwise: true
            )
            body.closeSubpath()

            ctx.saveGState()
            ctx.addPath(body)
            ctx.clip()
            ctx.setFillColor(color)
            ctx.fill(CGRect(origin: .zero, size: size))

            // Clean clear knockouts inside the solid silhouette intersecting at the left eye
            ctx.setBlendMode(.clear)
            ctx.setLineWidth(1.0)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 7.5, y: 0.0))
            ctx.addLine(to: CGPoint(x: 7.5, y: 18.0))
            ctx.move(to: CGPoint(x: 0.0, y: 8.6))
            ctx.addLine(to: CGPoint(x: 18.0, y: 8.6))
            ctx.strokePath()

            let eyeW: CGFloat = 1.5
            let eyeH: CGFloat = 3.1
            let eyeR: CGFloat = eyeW / 2.0
            for ex in [7.5, 11.1] as [CGFloat] {
                let rect = CGRect(x: ex - eyeW / 2.0, y: 8.6 - eyeH / 2.0, width: eyeW, height: eyeH)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: eyeR, cornerHeight: eyeR, transform: nil))
            }
            ctx.fillPath()
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Actions

    private func cancelPendingActivation() {
        pendingActivation?.cancel()
        pendingActivation = nil
    }

    private func dismissAnnotation() {
        cancelPendingActivation()
        coordinator.dismissOverlay()
    }

    @objc private func toggleAnnotateAction() {
        guard canUseTools else { return }
        if annotationInProgress {
            dismissAnnotation()
        } else {
            startAnnotation()
        }
    }

    @objc private func annotateFrozenAction() {
        startAnnotation(freeze: true)
    }

    private func startAnnotation(
        targetAppName: String? = nil,
        freeze: Bool = false,
        verbosity: OutputVerbosity? = nil,
        afterOnboarding: Bool = false
    ) {
        guard canUseTools, pendingActivation == nil else { return }
        feedbackController?.close()
        if !afterOnboarding { onboardingController?.close() }
        pendingActivation = Task { @MainActor [weak self] in
            if afterOnboarding { try? await Task.sleep(for: .milliseconds(150)) }
            guard let self, !self.waitingToQuit, !Task.isCancelled else { return }
            // A cancelled capture may finish after a new activation was queued.
            defer { if !Task.isCancelled { self.pendingActivation = nil } }
            await self.coordinator.activateOverlay(targetAppName: targetAppName, freeze: freeze, verbosity: verbosity)
        }
    }

    @objc private func openScreenshot() {
        guard canUseTools else { return }
        if onboardingController?.chooseScreenshotsIfVisible() == true { return }
        screenshots.chooseFiles()
    }

    @objc private func pasteScreenshot() {
        guard canUseTools else { return }
        onboardingController?.close()
        screenshots.pasteImage()
    }

    @objc private func undoRemovalAction() {
        guard canUseTools else { return }
        coordinator.undoRemoval()
    }

    @objc private func copyLastPromptAction() {
        guard canUseTools else { return }
        if coordinator.isActive {
            coordinator.copyAllToPasteboard()
            return
        }
        let copy = coordinator.copyLastPromptWhenInactive()
        Task { @MainActor [weak self] in
            let result = await copy.value
            guard let self, !self.waitingToQuit, !self.coordinator.isActive else { return }
            let notice = NSAlert()
            switch result {
            case .copied, .superseded:
                return
            case .unsaved:
                notice.messageText = "Your last pin hasn’t been saved."
                notice.informativeText = "You can copy the notes now and retry saving from the Reticle menu."
                notice.addButton(withTitle: "Copy Unsaved Notes")
                notice.addButton(withTitle: "Cancel")
                if notice.runModal() == .alertFirstButtonReturn { self.coordinator.copyUnsavedNotes() }
            case .unavailable:
                notice.messageText = "Couldn’t copy saved feedback."
                notice.informativeText = "Open Review Feedback to check your saved pins."
                notice.addButton(withTitle: "Review Feedback")
                notice.addButton(withTitle: "Cancel")
                if notice.runModal() == .alertFirstButtonReturn { self.reviewFeedbackAction() }
            case .empty:
                notice.messageText = "No feedback copied"
                notice.informativeText = "Create a pin, then choose Copy. Reticle skips dismissed pins."
                notice.addButton(withTitle: "Annotate")
                notice.addButton(withTitle: "Cancel")
                if notice.runModal() == .alertFirstButtonReturn { self.toggleAnnotateAction() }
            }
        }
    }

    @objc private func reviewFeedbackAction() {
        guard canUseTools, !coordinator.isActive else { return }
        onboardingController?.close()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.coordinator.flushPendingPersistence()
            guard !self.waitingToQuit, !self.coordinator.isActive else { return }
            if self.feedbackController == nil {
                self.feedbackController = FeedbackReviewController(store: self.store)
            }
            self.feedbackController?.show()
        }
    }

    @objc private func openOnboardingAction() {
        guard canUseTools else {
            showLaunchRequirement()
            return
        }
        feedbackController?.close()
        // Dismiss even while capture is still in flight. The coordinator
        // invalidates its capture before calling onShowOnboardingRequested.
        coordinator.openPermissionsFromOverlay()
    }

    @objc private func toggleDockAction() {
        guard canUseTools else { return }
        let current = UserDefaults.standard.bool(forKey: SetupPresentation.dockPreference)
        UserDefaults.standard.set(!current, forKey: SetupPresentation.dockPreference)
        setup.applyDockPreference()
        rebuildMenu()
    }

    @objc private func openStoreFolderAction() {
        guard canUseTools else { return }
        try? SecurityFS.ensureSecureDir(store.homeDir)
        NSWorkspace.shared.open(URL(fileURLWithPath: store.homeDir))
    }

    @objc private func retrySavingPins() {
        guard canUseTools else { return }
        coordinator.retryUnsavedPins()
    }
    @objc private func copyUnsavedNotes() {
        guard canUseTools else { return }
        coordinator.copyUnsavedNotes()
    }
    @objc private func quitAction() { NSApp.terminate(nil) }

    private func openOnboarding(reopenedFor permission: PermissionKind? = nil) {
        guard canUseTools else { return }
        cancelPendingActivation()
        setup.begin()
        if onboardingController == nil {
            onboardingController = OnboardingWindowController(
                shortcutAvailable: hotkeyManager.isAvailable,
                reopenedFor: permission,
                onContinue: { [weak self] in
                    self?.rebuildMenu()
                },
                onStartAnnotating: { [weak self] in
                    self?.rebuildMenu()
                    self?.startAnnotation(afterOnboarding: true)
                },
                onOpenScreenshots: { [weak self] urls in self?.openScreenshots(urls) },
                onRelaunch: { [weak self] kind in self?.restartForAccess(kind) },
                onClose: { [weak self] in self?.setup.end() }
            )
        }
        onboardingController?.show(lastLiveCaptureDeclined: coordinator.lastLiveCaptureDeclined)
    }

    // MARK: - URL scheme

    @objc private func handleAppleEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let scheme = (types?.first?["CFBundleURLSchemes"] as? [String])?.first ?? "reticle-dev"
        guard let urlStr = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: urlStr),
              url.scheme?.lowercased() == scheme.lowercased() else {
            return
        }

        guard canUseTools else {
            showLaunchRequirement()
            return
        }
        launchHandledURL = true
        let host = url.host?.lowercased() ?? ""
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary(
            (components?.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )

        switch host {
        case "annotate":
            let targetApp = query["app"].flatMap { $0.isEmpty ? nil : $0 }
            let freeze: Bool
            if let rawFreeze = query["freeze"]?.lowercased() {
                freeze = (rawFreeze == "1" || rawFreeze == "true" || rawFreeze == "yes")
            } else {
                freeze = false
            }
            let verbosity = query["verbosity"].flatMap { OutputVerbosity(rawValue: $0.lowercased()) }
            startAnnotation(targetAppName: targetApp, freeze: freeze, verbosity: verbosity)
        case "dismiss":
            dismissAnnotation()
        default:
            break
        }
    }
}
