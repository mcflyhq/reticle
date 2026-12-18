import AppKit
import CoreGraphics
import Foundation
import ReticleCore
import ReticleInspect
import SwiftUI
import UniformTypeIdentifiers

/// Only temporary, read-only copies need installation help. People may
/// legitimately keep Reticle in ~/Applications or on a writable external disk.
enum InstallationSource: Equatable {
    case installed, diskImage, translocated

    var canUseTools: Bool { self == .installed }

    static func classify(url: URL, readOnly: Bool, hasApplicationsLink: Bool) -> Self {
        guard url.pathExtension == "app", readOnly else { return .installed }
        if url.pathComponents.contains("AppTranslocation") { return .translocated }
        if url.path.hasPrefix("/Volumes/"), hasApplicationsLink { return .diskImage }
        return .installed
    }

    static let current: Self = {
        let url = Bundle.main.bundleURL
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
        guard readOnly else { return .installed }
        let link = url.deletingLastPathComponent().appendingPathComponent("Applications")
        let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        return classify(url: url, readOnly: true, hasApplicationsLink: destination == "/Applications")
    }()
}

@MainActor
public final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let permissionsMenuTitle = "Permissions & Sample Pin…"
    public static let dismissedDefaultsKey = "ReticleOnboardingDismissed"
    static func shouldShowAtLaunch(defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: dismissedDefaultsKey) || OnboardingViewModel.pendingStep(in: defaults) != nil
    }

    private var window: NSWindow?
    private var hostingController: NSHostingController<OnboardingView>?
    private let model: OnboardingViewModel
    private let onStartAnnotating: (@MainActor () -> Void)?
    private let onClose: (@MainActor () -> Void)?
    private var leftSetup = false

    public convenience init(
        shortcutAvailable: Bool = true,
        reopenedFor permission: PermissionKind? = nil,
        onContinue: @escaping @MainActor () -> Void,
        onStartAnnotating: (@MainActor () -> Void)? = nil,
        onOpenScreenshots: (@MainActor ([URL]) -> Void)? = nil,
        onRelaunch: (@MainActor (PermissionKind) -> Void)? = nil,
        onClose: (@MainActor () -> Void)? = nil
    ) {
        let model = OnboardingViewModel(onContinue: onContinue, installation: .current, reopenedFor: permission)
        model.shortcutAvailable = shortcutAvailable
        model.onOpenScreenshots = onOpenScreenshots
        model.onRelaunch = onRelaunch
        self.init(model: model, onStartAnnotating: onStartAnnotating, onClose: onClose)
    }

    init(
        model: OnboardingViewModel,
        onStartAnnotating: (@MainActor () -> Void)? = nil,
        onClose: (@MainActor () -> Void)? = nil
    ) {
        self.model = model
        self.onStartAnnotating = onStartAnnotating
        self.onClose = onClose
        super.init()
    }

    var isVisible: Bool { window?.isVisible == true }
    var hasOpenWindow: Bool { window != nil }
    var updateActivity: ReticleUpdater.Activity {
        guard hasOpenWindow else { return .idle }
        if model.restarting { return .restarting }
        if model.choosingScreenshots { return .filePicker }
        return model.sampleEdited ? .sampleNote : .viewing
    }

    public var activeWindowForTesting: NSWindow? { window }

    /// Render the same view with deterministic permission states. Never ask macOS for access.
    static func renderPreviewPNG(to path: String, state: String) -> Bool {
        guard ["start", "screen", "ax", "retry", "reopening", "reopen-failed", "reopened", "reopened-ax", "declined", "ready", "conflict", "settings", "settings-ax",
               "reopened-ready", "reopened-screen", "unavailable", "missing", "installer", "temporary"].contains(state) else { return false }
        let model = OnboardingViewModel(previewState: state)
        let view = OnboardingView(model: model, dismissWindow: {}, startAnnotating: {})
            .environment(\.colorScheme, .dark)
        let renderer = SwiftUI.ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch { return false }
    }

    public func triggerStartForTesting() {
        performStartAnnotating()
    }

    func restartStopped(_ reason: OnboardingViewModel.RestartFailure) {
        model.restartStopped(reason)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool { !model.restarting }

    /// AppKit closes windows after the app commits to quitting. Treating that
    /// close as a dismissal erases the return step for System Settings, which
    /// reopens the app without Reticle's own restart arguments.
    func prepareForApplicationTermination() {
        window?.delegate = nil
    }

    /// App activation can arrive separately from a Dock or Finder reopen.
    func restore() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    /// Menu commands and the setup button share one sheet. Cancel leaves
    /// the sample note and the live-window permissions exactly as they were.
    func chooseScreenshotsIfVisible() -> Bool {
        guard isVisible, model.onOpenScreenshots != nil else { return false }
        NSApp.activate()
        restore()
        model.chooseScreenshots()
        return true
    }

    public func show(forTesting: Bool = false, lastLiveCaptureDeclined: Bool = false) {
        if !forTesting {
            model.refresh()
            model.reportLastCapture(declined: lastLiveCaptureDeclined)
            if NSApp.isHidden { NSApp.unhide(nil) }
        }

        if let existing = window {
            if forTesting {
                existing.setFrameOrigin(NSPoint(x: -10000, y: -10000))
                existing.alphaValue = 0.0
                existing.orderFront(nil)
            } else {
                updateWindowSize(animated: false)
                NSApp.activate()
                restore()
            }
            return
        }

        model.onLayoutChange = { [weak self] in
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.updateWindowSize(animated: true)
            }
        }

        let view = OnboardingView(
            model: model,
            dismissWindow: { [weak self] in
                self?.close()
            },
            startAnnotating: { [weak self] in
                self?.performStartAnnotating()
            }
        )
        let hosting = NSHostingController(rootView: view)
        // The layout reserves its own space for the titlebar controls.
        hosting.safeAreaRegions = []
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        self.hostingController = hosting

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: OnboardingView.width, height: 430),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        win.collectionBehavior = [.managed, .participatesInCycle, .moveToActiveSpace, .fullScreenAuxiliary]
        win.tabbingMode = .disallowed
        win.title = model.installation == .installed ? "Permissions & Sample Pin" : "Install Reticle"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentViewController = hosting
        win.delegate = self

        self.window = win
        if forTesting {
            win.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            win.alphaValue = 0.0
            win.orderFront(nil)
        } else {
            updateWindowSize(animated: false)
            win.center()
            NSApp.activate()
            restore()
            // Settings can still own the key window after relaunch. Surface
            // the requested result once without making it float over other apps.
            if model.reopenedFor != nil && !NSApp.isActive {
                win.orderFrontRegardless()
            }
        }
    }

    private func performStartAnnotating() {
        guard window != nil, model.installation == .installed else { return }
        model.markDismissed()
        close()
        if let handler = onStartAnnotating {
            handler()
        } else {
            model.onContinue()
        }
    }

    public func close() {
        guard let window else { return }
        releaseWindow(window, orderOut: true)
    }

    private func releaseWindow(_ win: NSWindow, orderOut: Bool) {
        leftSetup = false
        model.endGuidance()
        model.choosingScreenshots = false
        model.sampleNote = OnboardingViewModel.initialSample
        let oldHosting = hostingController
        window = nil
        hostingController = nil
        win.delegate = nil
        if orderOut { win.orderOut(nil) }
        DispatchQueue.main.async {
            withExtendedLifetime((win, oldHosting)) {}
        }
        onClose?()
    }

    public func windowDidResignKey(_ notification: Notification) {
        leftSetup = model.guide != nil
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        guard window?.isVisible == true else { return }
        let returning = leftSetup
        leftSetup = false
        model.refresh(checkingAgain: returning)
    }

    public func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === window else { return }
        model.markDismissed()
        releaseWindow(win, orderOut: false)
        model.onContinue()
    }

    private func updateWindowSize(animated: Bool) {
        guard let win = window, let hosting = hostingController else { return }
        hosting.view.layoutSubtreeIfNeeded()
        let fitted = hosting.view.fittingSize
        let targetHeight = max(210, fitted.height)
        let targetWidth = OnboardingView.width

        var frame = win.frame
        let heightDelta = targetHeight - frame.size.height
        if abs(heightDelta) < 0.5 && abs(frame.size.width - targetWidth) < 0.5 {
            return
        }
        frame.origin.y -= heightDelta
        frame.size.width = targetWidth
        frame.size.height = targetHeight
        if let visible = win.screen?.visibleFrame, targetHeight <= visible.height {
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - targetHeight)
        }
        let allowAnimation = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        win.setFrame(frame, display: true, animate: allowAnimation)
    }
}

/// Only explicit button presses can leave Reticle. Refreshes always use preflight
/// checks, including after a denial, a switch of apps, or an app update.
@MainActor
final class OnboardingViewModel: ObservableObject {
    enum RestartFailure {
        case cancelled, unsavedPins, couldNotLaunch
    }

    enum Guide: Equatable {
        case settings(PermissionKind)
        case stillOff(PermissionKind)
        case checkCopy(PermissionKind)
        case unavailable(PermissionKind)

        var kind: PermissionKind {
            switch self {
            case .settings(let kind), .stillOff(let kind), .checkCopy(let kind), .unavailable(let kind): return kind
            }
        }
    }

    @Published private(set) var status: PermissionStatus
    @Published private(set) var guide: Guide?
    @Published private(set) var restarting = false
    @Published private(set) var restartFailure: RestartFailure?
    @Published private(set) var reopenedFor: PermissionKind?
    @Published private(set) var permissionDetailsExpanded = false
    @Published private(set) var lastCaptureDeclined = false
    @Published var choosingScreenshots = false
    @Published var screenshotError: String?
    // The sample stays in memory for the lifetime of this window. Both the
    // permission restart and the updater must protect the same edited text.
    static let initialSample = "Rename this button “Export PNG”."
    @Published var sampleNote = OnboardingViewModel.initialSample
    var sampleEdited: Bool {
        sampleNote != Self.initialSample && !sampleNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var shortcutAvailable = true
    let onContinue: @MainActor () -> Void
    let appURL: URL
    let installation: InstallationSource
    var onLayoutChange: (@MainActor () -> Void)?
    var onOpenScreenshots: (@MainActor ([URL]) -> Void)?
    var onRelaunch: (@MainActor (PermissionKind) -> Void)?

    var previewMissingApp = false
    private let readStatus: @MainActor () -> PermissionStatus
    private let openSettings: @MainActor (PermissionKind) -> Bool
    private let defaults: UserDefaults?
    private var opening = false
    // A restart is a possible remedy once. If it didn't help, identify the
    // exact copy the user needs to add. Never infer a grant from this hint.
    private var missingAfterRestart: [PermissionKind] = []
    private static let returnKey = "ReticleAccessSetupReturn"
    private static let returnInterval: TimeInterval = 15 * 60

    // A user who selects Quit & Reopen in Settings should land back on the
    // relevant step. Never treat this navigation hint as evidence of consent.
    static func pendingStep(in defaults: UserDefaults, now: Date = Date()) -> PermissionKind? {
        guard let entry = defaults.dictionary(forKey: returnKey),
              let date = entry["date"] as? Date,
              (0..<returnInterval).contains(now.timeIntervalSince(date)),
              let raw = entry["kind"] as? String else { return nil }
        return PermissionKind(rawValue: raw)
    }

    private func rememberReturn(_ kind: PermissionKind?) {
        guard installation == .installed, let defaults else { return }
        if let kind {
            defaults.set(["date": Date(), "kind": kind.rawValue], forKey: Self.returnKey)
        } else {
            defaults.removeObject(forKey: Self.returnKey)
        }
    }

    init(
        onContinue: @escaping @MainActor () -> Void,
        readStatus: @escaping @MainActor () -> PermissionStatus = PermissionManager.currentStatus,
        openSettings: @escaping @MainActor (PermissionKind) -> Bool = PermissionManager.openSystemSettings,
        defaults: UserDefaults? = .standard,
        appURL: URL = Bundle.main.bundleURL,
        installation: InstallationSource = .installed,
        reopenedFor permission: PermissionKind? = nil
    ) {
        self.onContinue = onContinue
        self.readStatus = readStatus
        self.openSettings = openSettings
        self.defaults = defaults
        self.appURL = appURL
        self.installation = installation
        let live = installation == .installed ? readStatus() :
            PermissionStatus(screenRecording: false, accessibility: false)
        status = live
        guard installation == .installed else { return }
        // Our own restart carries an explicit argument. macOS can also quit
        // and reopen Reticle from System Settings without passing arguments.
        reopenedFor = permission ?? defaults.flatMap({ Self.pendingStep(in: $0) })
        if let kind = reopenedFor {
            permissionDetailsExpanded = true
            // Both grants were rechecked. Switching panes after an explicit
            // restart must not send someone through a second identical restart.
            let checked = permission == nil ? [kind] : PermissionKind.allCases
            missingAfterRestart = checked.filter { !live.allows($0) }
            if missingAfterRestart.contains(kind) { guide = .checkCopy(kind) }
        }
        rememberReturn(nil)
    }

    convenience init(previewState state: String) {
        let access = PermissionStatus(
            screenRecording: ["screen", "ready", "settings-ax", "reopened-ax", "reopened-ready", "reopened-screen", "declined"].contains(state),
            accessibility: ["ax", "ready", "reopened-ready", "declined"].contains(state)
        )
        let restart: PermissionKind? = switch state {
        case "reopened", "reopened-ready", "reopened-screen": .screenRecording
        case "reopened-ax": .accessibility
        default: nil
        }
        self.init(onContinue: {}, readStatus: { access }, openSettings: { _ in false },
                  defaults: nil, appURL: URL(fileURLWithPath: "/Applications/Reticle.app"),
                  installation: state == "installer" ? .diskImage : state == "temporary" ? .translocated : .installed,
                  reopenedFor: restart)
        switch state {
        case "retry": guide = .stillOff(.screenRecording)
        case "reopening", "reopen-failed":
            guide = .stillOff(.screenRecording)
            restarting = state == "reopening"
            restartFailure = restarting ? nil : .couldNotLaunch
        case "settings", "missing": guide = .settings(.screenRecording)
        case "settings-ax": guide = .settings(.accessibility)
        case "unavailable": guide = .unavailable(.accessibility)
        default: break
        }
        previewMissingApp = state == "missing"
        reportLastCapture(declined: state == "declined")
        shortcutAvailable = installation == .installed && state != "conflict"
        if installation == .installed {
            onOpenScreenshots = { _ in }
            onRelaunch = { _ in }
        }
    }

    // Permission and a particular capture's result are separate. A refusal
    // must not send someone whose permission is already on back to Settings.
    func reportLastCapture(declined: Bool) {
        let show = declined && installation == .installed && status.screenRecording
        guard show != lastCaptureDeclined else { return }
        lastCaptureDeclined = show
        onLayoutChange?()
    }

    func refresh(checkingAgain: Bool = false) {
        guard installation == .installed, !choosingScreenshots, !restarting else { return }
        let live = readStatus()
        if let reopenedFor, status.allows(reopenedFor), !live.allows(reopenedFor) {
            self.reopenedFor = nil
        }
        missingAfterRestart.removeAll(where: live.allows)
        let changed = status != live
        if changed { status = live }
        if !live.screenRecording { lastCaptureDeclined = false }
        if let guide, live.allows(guide.kind) {
            // Settings may offer Quit & Reopen *after* a preflight first
            // reports success. Keep the one-shot handoff until dismissal.
            permissionDetailsExpanded = true
            clearGuidance()
        } else if checkingAgain, case .settings(let kind) = guide {
            self.guide = .stillOff(kind)
            onLayoutChange?()
        } else if changed {
            onLayoutChange?()
        }
    }

    func showSettings(for kind: PermissionKind) {
        guard installation == .installed, !choosingScreenshots, !opening, !restarting else { return }
        // The user may already have enabled this in another window.
        refresh()
        guard !status.allows(kind) else { return }
        opening = true
        defer { opening = false }
        restartFailure = nil
        reopenedFor = nil
        // Opening Settings again must not hide the draggable app the user
        // needs to add, or send them back to the start of the same check.
        if missingAfterRestart.contains(kind) {
            guide = .checkCopy(kind)
        } else if guide != .stillOff(kind) {
            guide = .settings(kind)
        }
        rememberReturn(kind)
        if !openSettings(kind) {
            guide = .unavailable(kind)
            rememberReturn(nil)
        }
        onLayoutChange?()
    }

    func endGuidance() {
        guard !restarting else { return }
        rememberReturn(nil)
        reopenedFor = nil
        permissionDetailsExpanded = false
        clearGuidance()
    }

    func markDismissed() {
        guard installation == .installed else { return }
        defaults?.set(true, forKey: OnboardingWindowController.dismissedDefaultsKey)
    }

    func togglePermissionDetails() {
        guard status.allGranted else { return }
        permissionDetailsExpanded.toggle()
        onLayoutChange?()
    }

    private func clearGuidance() {
        restartFailure = nil
        guard guide != nil else { return }
        guide = nil
        onLayoutChange?()
    }

    func relaunchIfNeeded() {
        guard !choosingScreenshots, !opening, !restarting, restartFailure != .couldNotLaunch,
              let onRelaunch, case .stillOff(let kind) = guide else { return }
        refresh()
        guard !status.allows(kind) else { return }
        restarting = true
        restartFailure = nil
        rememberReturn(kind)
        onLayoutChange?()
        onRelaunch(kind)
    }

    func restartStopped(_ reason: RestartFailure) {
        guard restarting else { return }
        restarting = false
        restartFailure = reason
        // A manual quit should still return to setup after an unsuccessful launch.
        if reason != .couldNotLaunch { rememberReturn(nil) }
        refresh()
        onLayoutChange?()
    }

    func chooseScreenshots() {
        guard installation == .installed, onOpenScreenshots != nil,
              !choosingScreenshots, !opening, !restarting else { return }
        choosingScreenshots = true
    }

    func handleScreenshotSelection(_ result: Result<[URL], Error>) {
        guard installation == .installed else { return }
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            onOpenScreenshots?(urls)
        case .failure(let error):
            guard (error as? CocoaError)?.code != .userCancelled else { return }
            screenshotError = error.localizedDescription
        }
    }
}

private extension PermissionStatus {
    func allows(_ kind: PermissionKind) -> Bool {
        kind == .screenRecording ? screenRecording : accessibility
    }
}

struct ReticleAppMarkView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var eyeScaleY: CGFloat = 1.0
    @State private var gazeShift: CGFloat = 0.0

    private let obsidian = Color(red: 17.0 / 255.0, green: 18.0 / 255.0, blue: 21.0 / 255.0)
    private let ivory = Color(red: 244.0 / 255.0, green: 245.0 / 255.0, blue: 247.0 / 255.0)
    private let quadTint = Color(red: 203.0 / 255.0, green: 224.0 / 255.0, blue: 250.0 / 255.0)
    private let signalBlue = Color(red: 20.0 / 255.0, green: 124.0 / 255.0, blue: 229.0 / 255.0)

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 108.0
            let ox = (size.width - 108.0 * s) / 2.0 - 10.0 * s
            let oy = (size.height - 108.0 * s) / 2.0 - 10.0 * s

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * s, y: oy + y * s)
            }

            // Solid pointed 3/4-circle external character silhouette
            let cx: CGFloat = 66.0
            let cy: CGFloat = 66.0
            let outerR: CGFloat = 34.0
            let tipR: CGFloat = 7.5
            var loupe = Path()
            loupe.move(to: pt(cx - outerR, cy))
            loupe.addLine(to: pt(cx - outerR, cy - outerR + tipR))
            loupe.addArc(
                tangent1End: pt(cx - outerR, cy - outerR),
                tangent2End: pt(cx - outerR + tipR, cy - outerR),
                radius: tipR * s
            )
            loupe.addLine(to: pt(cx, cy - outerR))
            loupe.addArc(
                center: pt(cx, cy),
                radius: outerR * s,
                startAngle: .degrees(-90),
                endAngle: .degrees(180),
                clockwise: false
            )
            loupe.closeSubpath()

            // Integrated reticle geometry and obsidian eyes clipped inside the solid ivory body
            var clipped = ctx
            clipped.clip(to: loupe)
            clipped.fill(Path(CGRect(origin: pt(28, 28), size: CGSize(width: 76 * s, height: 76 * s))), with: .color(ivory))

            let rx: CGFloat = 54.0 - gazeShift
            let ry: CGFloat = 65.0 - gazeShift
            clipped.fill(
                Path(CGRect(origin: pt(20, 20), size: CGSize(width: (rx - 20.0) * s, height: (ry - 20.0) * s))),
                with: .color(quadTint)
            )

            var cross = Path()
            cross.move(to: pt(rx, 20))
            cross.addLine(to: pt(rx, 108))
            cross.move(to: pt(20, ry))
            cross.addLine(to: pt(108, ry))
            clipped.stroke(cross, with: .color(obsidian.opacity(0.22)), lineWidth: max(0.75, 1.5 * s))

            let eyeW = 6.4 * s
            let eyeH = max(1.4, 13.4 * s * eyeScaleY)
            let eyeCorner = eyeW / 2.0
            let midY = oy + ry * s

            let collarPad = 1.6 * s
            let collarW = eyeW + collarPad * 2.0
            let collarH = eyeH + collarPad * 2.0
            let leftCenterX = ox + rx * s
            let collarRect = CGRect(
                x: leftCenterX - collarW / 2.0,
                y: midY - collarH / 2.0,
                width: collarW,
                height: collarH
            )
            clipped.fill(
                Path(roundedRect: collarRect, cornerSize: CGSize(width: collarW / 2.0, height: min(collarW / 2.0, collarH / 2.0))),
                with: .color(ivory)
            )

            let eyes: [(CGFloat, Color)] = [(54.0, signalBlue), (74.0, obsidian)]
            for (centerX, fillColor) in eyes {
                let ex = ox + (centerX - gazeShift) * s - eyeW / 2.0
                let rect = CGRect(x: ex, y: midY - eyeH / 2.0, width: eyeW, height: eyeH)
                clipped.fill(
                    Path(roundedRect: rect, cornerSize: CGSize(width: eyeCorner, height: min(eyeCorner, eyeH / 2.0))),
                    with: .color(fillColor)
                )
            }
        }
        .frame(width: 44, height: 44)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(obsidian)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onTapGesture {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.07)) {
                eyeScaleY = 0.14
                gazeShift = 1.6
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.easeOut(duration: 0.10)) {
                    eyeScaleY = 1.0
                    gazeShift = 0.0
                }
            }
        }
    }
}

/// This example deliberately has no connection to the capture pipeline or
/// annotation store. Copy is the only operation that leaves the view.
struct SamplePin: View {
    @Binding var note: String
    @State private var editing = false
    @State private var copied = false
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var badgeColor: Color { Color(nsColor: ReticleTheme.badgeNS(for: .blue)) }

    var body: some View {
        HStack(spacing: 16) {
            Button(action: editSample) {
                VStack(spacing: 14) {
                    Text("Sunset.png")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.black.opacity(0.72))
                    Text("Export")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(Color(red: 0.02, green: 0.42, blue: 0.88), in: .rect(cornerRadius: 7))
                        .overlay {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(Color(nsColor: ReticleTheme.selectionAccentNS), lineWidth: 1.5)
                                .padding(-3)
                        }
                        .overlay(alignment: .topLeading) {
                            Text("1")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(editing ? .black : .white)
                                .frame(width: 21, height: 21)
                                .background(editing ? .white : badgeColor, in: Circle())
                                .overlay { Circle().strokeBorder(editing ? badgeColor : .white, lineWidth: 2) }
                                .shadow(color: .black.opacity(0.24), radius: 2, y: 1)
                                .offset(x: -13, y: -14)
                        }
                }
                .padding(.horizontal, 21)
                .padding(.vertical, 13)
                .frame(width: 132)
                .foregroundStyle(.black)
                .background(Color(white: 0.965), in: .rect(cornerRadius: 10))
                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit sample pin on the Export button")
            .help("Try editing the sample note")
            VStack(alignment: .leading, spacing: 6) {
                Text("Sample pin  ·  Export button")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(red: 0.63, green: 0.8, blue: 1))
                if editing {
                    TextField("Describe the change", text: $note, axis: .vertical)
                        .textFieldStyle(.plain)
                        .focused($inputFocused)
                        .lineLimit(1...2)
                        .font(.system(size: 13, weight: .medium))
                        .padding(5)
                        .background(.black.opacity(0.2), in: .rect(cornerRadius: 5))
                        .overlay { RoundedRectangle(cornerRadius: 5).stroke(Color.blue) }
                        .onSubmit { finishEditing() }
                        .onExitCommand { finishEditing() }
                        .onAppear { inputFocused = true }
                } else {
                    Text(trimmedNote.isEmpty ? "Describe the change" : trimmedNote)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(trimmedNote)
                }
                HStack(spacing: 14) {
                    Button(editing ? "Done" : "Edit note") { editing ? finishEditing() : editSample() }
                        .accessibilityLabel(editing ? "Finish sample note" : "Edit sample note")
                    Button(action: copySample) {
                        Label(copied ? "Copied" : "Copy sample", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .help("Copy this example as Markdown. No screen capture or agent connection.")
                    .disabled(trimmedNote.isEmpty)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(red: 0.71, green: 0.84, blue: 1))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .frame(height: 116)
        .background(Color(red: 0.12, green: 0.135, blue: 0.17), in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.11)) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: copied)
        .onChange(of: note) { copied = false }
    }

    private func editSample() {
        copied = false
        editing = true
        inputFocused = true
    }

    private func finishEditing() {
        inputFocused = false
        editing = false
    }

    private func copySample() {
        guard !trimmedNote.isEmpty else { return }
        let output = Self.markdown(for: trimmedNote)
        copied = Self.write(output, to: .general)
        finishEditing()
    }

    static func write(_ output: String, to board: NSPasteboard) -> Bool {
        board.clearContents()
        return board.setString(output, forType: .string)
    }

    static func markdown(for text: String) -> String {
        // The Export button in the sample window, in screen points.
        let rect = RectF(x: 498, y: 320, width: 90, height: 32)
        let sample = Annotation(
            id: "sample_export", pinNumber: 1, sessionId: "sample", kind: .element,
            comment: text, bounds: rect,
            targets: [TargetElementMeta(role: "AXButton", identifier: "ExportSheet.export", title: "Export", screenRect: rect)]
        )
        let session = AnnotationSession(
            id: "sample", title: "Sample · Export Image",
            surface: TargetSurfaceContext(surfaceKind: .nativeMacOS, appName: "Daylight", windowTitle: "Export Image"),
            annotations: [sample]
        )
        return MarkdownExporter.export(annotation: sample, session: session)
    }
}

// Emphasis follows screen access. Neither action binds Return, which belongs
// to the sample note while the user edits it.
struct OnboardingActionStyle: ButtonStyle {
    let primary: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: primary ? .semibold : .medium))
            .foregroundStyle(.white.opacity(primary ? 1 : 0.88))
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background(primary ? Color(red: 0.04, green: 0.38, blue: 0.84) : .white.opacity(0.09),
                        in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.09)) }
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

private struct OnboardingView: View {
    static let width: CGFloat = 476
    @ObservedObject var model: OnboardingViewModel
    let dismissWindow: @MainActor () -> Void
    let startAnnotating: @MainActor () -> Void
    @State private var expandSample = false

    private var compact: Bool { model.status.hasAnyCapability || model.installation != .installed }
    private var preferScreenshot: Bool { !model.status.screenRecording && model.onOpenScreenshots != nil }

    private var startTitle: String {
        if model.lastCaptureDeclined { return "Try live capture again" }
        if model.status.allGranted { return "Annotate a window" }
        if model.status.accessibility { return "Pin a control" }
        return "Pin an area"
    }

    private var startDescription: String {
        if model.lastCaptureDeclined { return "Starts a new annotation." }
        switch (model.status.screenRecording, model.status.accessibility) {
        case (false, false): return "Coordinates only."
        case (true, false): return "Includes a screenshot."
        case (false, true): return "Control details only."
        case (true, true): return "Click a control or drag an area."
        }
    }

    private var headline: String {
        if model.installation != .installed { return "Install Reticle" }
        if model.lastCaptureDeclined { return "Screen capture paused" }
        if model.status.allGranted { return "Reticle is ready" }
        return model.status.hasAnyCapability ? "Ready to annotate" : "Welcome to Reticle"
    }

    private var subhead: String {
        if model.installation == .diskImage { return "This copy is on the disk image." }
        if model.installation == .translocated { return "This copy is running from a temporary folder." }
        if model.lastCaptureDeclined { return "macOS declined the last capture." }
        if let kind = model.reopenedFor, model.status.allows(kind) {
            if model.status.allGranted { return "Permissions checked on restart." }
            return "Reticle reopened. \(kind.title) is allowed."
        }
        if !model.shortcutAvailable { return "Choose Annotate in the menu bar." }
        if model.status.allGranted { return "Use the shortcut in any app." }
        if model.status.screenRecording { return "Drag an area to include a screenshot." }
        if model.status.accessibility { return "Select a control to include its name." }
        return "Try a pin here or open a screenshot."
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ReticleAppMarkView().accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline)
                        .font(.system(size: 21, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text(subhead)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if model.shortcutAvailable && model.installation == .installed {
                    HStack(spacing: 4) {
                        ForEach(["⇧", "⌘", "A"], id: \.self) { key in
                            Text(key)
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 26, height: 26)
                                .background(.white.opacity(0.09), in: .rect(cornerRadius: 6))
                                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.12)) }
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Annotate a live window with Command Shift A")
                    .help("Annotate a live window")
                }
            }
            .padding(.top, 32)
            .padding(.bottom, 18)

            if compact && !model.status.allGranted && model.installation == .installed {
                Button {
                    expandSample.toggle()
                    model.onLayoutChange?()
                } label: {
                    Label(expandSample ? "Hide sample pin" : "Try a sample pin",
                          systemImage: expandSample ? "chevron.down" : "chevron.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(red: 0.62, green: 0.78, blue: 1))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 16)
            }

            if !compact || expandSample {
                SamplePin(note: $model.sampleNote)
                    .padding(.bottom, 19)
            }

            if model.installation == .installed {
                permissions
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    if model.onOpenScreenshots != nil {
                        VStack(spacing: 6) {
                            Button(action: model.chooseScreenshots) {
                                HStack(spacing: 7) {
                                    Image(systemName: "photo")
                                    Text("Open screenshot…")
                                    Text("⌘O")
                                        .foregroundStyle(.white.opacity(preferScreenshot ? 0.85 : 0.65))
                                        .accessibilityHidden(true)
                                }
                            }
                            .buttonStyle(OnboardingActionStyle(primary: preferScreenshot))
                            .keyboardShortcut("o", modifiers: .command)
                            .accessibilityLabel("Open screenshot")
                            .help("Annotate a PNG or JPEG without granting access to live windows.")
                            Text(model.status.allGranted ? "Choose a PNG or JPEG." : "No permissions required.")
                        }
                    }
                    VStack(spacing: 6) {
                        Button(startTitle, action: startAnnotating)
                            .buttonStyle(OnboardingActionStyle(primary: !preferScreenshot))
                        Text(startDescription)
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.76))
                .multilineTextAlignment(.center)
                .padding(.vertical, 17)
            } else {
                InstallationHelp(source: model.installation)
            }
        }
    }

    var body: some View {
        Group {
            if let guide = model.guide {
                SettingsGuide(model: model, guide: guide)
            } else {
                overview
            }
        }
        .padding(.horizontal, 22)
        .frame(width: Self.width)
        .fixedSize(horizontal: true, vertical: true)
        .background(Color(red: 0.078, green: 0.085, blue: 0.104))
        .clipShape(.rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.1)) }
        .preferredColorScheme(.dark)
        .fileImporter(isPresented: $model.choosingScreenshots, allowedContentTypes: [.png, .jpeg],
                      allowsMultipleSelection: true) { result in
            model.handleScreenshotSelection(result)
        }
        .fileDialogConfirmationLabel("Annotate")
        .fileDialogMessage("Save & Copy stores the image and your pins on this Mac. Your original stays unchanged.")
        .alert("Couldn’t open the screenshot", isPresented: Binding(
            get: { model.screenshotError != nil }, set: { if !$0 { model.screenshotError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.screenshotError ?? "")
        }
        .onExitCommand {
            guard !model.choosingScreenshots, model.screenshotError == nil else { return }
            if model.guide != nil {
                model.endGuidance()
                return
            }
            model.markDismissed()
            dismissWindow()
            model.onContinue()
        }
    }

    @ViewBuilder
    private var permissions: some View {
        if model.status.allGranted {
            HStack(spacing: 10) {
                Button(action: model.togglePermissionDetails) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(red: 0.46, green: 0.87, blue: 0.68))
                        Text("Both permissions allowed")
                        Image(systemName: model.permissionDetailsExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityValue(model.permissionDetailsExpanded ? "Expanded" : "Collapsed")
                Spacer()
                Button(expandSample ? "Hide sample pin" : "Try a sample pin") {
                    expandSample.toggle()
                    model.onLayoutChange?()
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(red: 0.64, green: 0.81, blue: 1))
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.bottom, model.permissionDetailsExpanded ? 2 : 16)
        } else {
            HStack(spacing: 8) {
                Text("Optional access for live windows")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .accessibilityAddTraits(.isHeader)
                Rectangle().fill(.white.opacity(0.1)).frame(height: 1)
            }
        }

        if !model.status.allGranted || model.permissionDetailsExpanded {
            accessRow(.screenRecording)
            Divider()
            accessRow(.accessibility)
        }
        if !model.status.allGranted {
            Text("Reticle saves screenshots locally. A connected agent can send pins and images to its provider.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.70))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 16)
        }
    }

    private func accessRow(_ kind: PermissionKind) -> some View {
        HStack(spacing: 12) {
            Image(systemName: kind.icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 25)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(kind.title)
                    .font(.system(size: 14, weight: .semibold))
                Text(kind == .screenRecording ? "Captures your display during live annotation." : "Identifies controls and helps pins follow scrolling.")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if model.status.allows(kind) {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.46, green: 0.87, blue: 0.68))
                    .accessibilityLabel("\(kind.title) allowed")
            } else {
                Button {
                    model.showSettings(for: kind)
                } label: {
                    HStack(spacing: 5) {
                        Text("Open Settings")
                        Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 116, height: 30)
                    .background(.white.opacity(0.09), in: .rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.09)) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(kind.title) in System Settings")
                .help("Open Privacy & Security in System Settings")
            }
        }
        .padding(.vertical, 14)
    }
}

#if DEBUG
#Preview("After reopening", traits: .sizeThatFitsLayout) {
    OnboardingView(
        model: OnboardingViewModel(previewState: "reopened-ready"),
        dismissWindow: {},
        startAnnotating: {}
    )
    .preferredColorScheme(.dark)
}
#endif

private struct InstallationHelp: View {
    let source: InstallationSource

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Drag Reticle into Applications, eject the disk image, then open Reticle from Applications to finish setup.")
                .fixedSize(horizontal: false, vertical: true)
                .font(.system(size: 14))
                .lineSpacing(2)
            Button {
                if source == .diskImage {
                    PermissionManager.revealAppInFinder()
                } else {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
                }
                NSApp.terminate(nil)
            } label: {
                Label(source == .diskImage ? "Show installer and quit" : "Show Applications and quit",
                      systemImage: "folder")
            }
            .buttonStyle(OnboardingActionStyle(primary: true))
        }
        .padding(.bottom, 18)
    }
}

private extension PermissionKind {
    var title: String { self == .screenRecording ? "Screen Recording" : "Accessibility" }
    var icon: String { self == .screenRecording ? "display" : "accessibility" }
    var pane: String { self == .screenRecording ? "Screen & System Audio Recording" : "Accessibility" }
}

private struct SettingsGuide: View {
    @ObservedObject var model: OnboardingViewModel
    let guide: OnboardingViewModel.Guide
    @State private var showApp = false
    @State private var checkedAgain = false
    @State private var confirmDiscard = false

    private var appExpanded: Bool { showApp || model.previewMissingApp }
    private var appName: String {
        model.appURL.lastPathComponent == "Reticle Dev.app" || Bundle.main.bundleIdentifier == "dev.reticle.Reticle.development"
            ? "Reticle Dev" : "Reticle"
    }

    private var replaceEntry: String {
        "If the switch is already on, it may belong to another copy. Select only \(appName), click −, then drag this app into the list and turn it on."
    }

    private var canRestart: Bool {
        if case .stillOff = guide { return model.onRelaunch != nil && model.restartFailure != .couldNotLaunch }
        return false
    }

    private var needsCopyCheck: Bool {
        if case .checkCopy = guide { return true }
        return model.restartFailure == .couldNotLaunch
    }

    private var showRepair: Bool {
        if case .stillOff = guide { return model.restartFailure == nil && !model.restarting }
        return false
    }

    private var subtitle: String {
        if model.restarting { return "Reopening Reticle…" }
        switch model.restartFailure {
        case .cancelled: return "Restart canceled."
        case .unsavedPins: return "Reticle couldn’t save all your pins."
        case .couldNotLaunch: return "Reticle couldn’t reopen. This copy is still running."
        case nil: break
        }
        if checkedAgain { return "Checked just now. This copy still needs access." }
        switch guide {
        case .checkCopy:
            return model.reopenedFor == guide.kind
                ? "Reticle reopened. This copy still needs access."
                : "This copy still needs access."
        case .stillOff: return "macOS hasn’t granted this copy access."
        case .unavailable: return "Reticle couldn’t open System Settings."
        case .settings:
            return guide.kind == .screenRecording ? "Include a screenshot with your pins." : "Pin controls by name and position."
        }
    }

    private var instructions: String {
        if model.restarting { return "Reticle will check \(guide.kind.title) again when it reopens." }
        switch model.restartFailure {
        case .cancelled:
            return "Finish editing or saving your work, then choose Quit & Reopen again."
        case .unsavedPins:
            return "Retry saving your pins from the Reticle menu before restarting. You can also copy your unsaved notes there."
        case .couldNotLaunch:
            return "Choose Show in Finder, then Quit Reticle from the menu bar. Double-click the selected app to check access again."
        case nil: break
        }
        switch guide {
        case .unavailable:
            return "Open System Settings, choose Privacy & Security, then select \(guide.kind.pane)."
        case .settings:
            return "Turn on \(appName) in \(guide.kind.pane). Reticle checks again when you return."
        case .stillOff:
            return "If you just turned on \(appName), quit and reopen it once. If the switch was already on, it may belong to another copy."
        case .checkCopy:
            return "In \(guide.kind.pane), find \(appName). If the switch is off, turn it on. If it’s already on, replace the old entry below."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button(action: model.endGuidance) {
                Label("Back to setup", systemImage: "chevron.left")
            }
            .font(.system(size: 12, weight: .medium))
            .buttonStyle(.plain)
            .foregroundStyle(Color(red: 0.64, green: 0.81, blue: 1))

            HStack(spacing: 12) {
                Image(systemName: guide.kind.icon)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color(red: 0.64, green: 0.81, blue: 1))
                    .frame(width: 44, height: 44)
                    .background(Color.blue.opacity(0.13), in: .rect(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(guide.kind.title)
                        .font(.system(size: 20, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.73))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(instructions)
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.9))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("access.instructions")

            VStack(alignment: .leading, spacing: 11) {
                if needsCopyCheck || showRepair {
                    if model.restartFailure != .couldNotLaunch {
                        Text("Switch already on?")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Select only \(appName) and click −. If it’s missing, skip this step. Drag this app into the list and turn it on.")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.82))
                            .fixedSize(horizontal: false, vertical: true)
                            .lineSpacing(1)
                        Divider()
                    }
                    appReference
                } else {
                    Button {
                        showApp.toggle()
                        model.onLayoutChange?()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: appExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 12)
                            Text("Switch already on or app missing?")
                                .font(.system(size: 13, weight: .medium))
                            Spacer()
                        }
                        .frame(minHeight: 18)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(red: 0.64, green: 0.81, blue: 1))
                    .accessibilityValue(appExpanded ? "Expanded" : "Collapsed")
                    if appExpanded {
                        Divider()
                        Text("\(replaceEntry) If it’s missing, drag it in or click + to add it.")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.82))
                            .fixedSize(horizontal: false, vertical: true)
                            .lineSpacing(1)
                        appReference
                    }
                }
            }
            .padding(13)
            .background(.white.opacity(0.046), in: .rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.09)) }

            HStack(spacing: 10) {
                Button("Check again") {
                    model.refresh(checkingAgain: true)
                    checkedAgain = true
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(red: 0.64, green: 0.81, blue: 1))
                .accessibilityLabel("Check access again")
                .accessibilityValue(checkedAgain ? "This copy still needs access" : "")
                .task(id: checkedAgain) {
                    guard checkedAgain else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { checkedAgain = false }
                }
                Spacer(minLength: 6)
                if needsCopyCheck {
                    Button("Show in Finder") { PermissionManager.revealAppInFinder() }
                        .buttonStyle(OnboardingActionStyle(primary: model.restartFailure == .couldNotLaunch))
                        .frame(width: 132)
                }
                if canRestart {
                    Button(model.restarting ? "Reopening…" : "Quit & Reopen") {
                        if model.sampleEdited { confirmDiscard = true }
                        else { model.relaunchIfNeeded() }
                    }
                    .buttonStyle(OnboardingActionStyle(primary: false))
                    .frame(width: 128)
                    .alert("Discard your sample note?", isPresented: $confirmDiscard) {
                        Button("Keep Editing", role: .cancel, action: model.endGuidance)
                        Button("Discard & Reopen", role: .destructive, action: model.relaunchIfNeeded)
                    } message: {
                        Text("The sample note is only kept while Reticle is open. Copy it before restarting if you want to keep it.")
                    }
                }
                if model.restartFailure != .couldNotLaunch {
                    Button("Open Settings") { model.showSettings(for: guide.kind) }
                        .buttonStyle(OnboardingActionStyle(primary: true))
                        .frame(width: 132)
                }
            }
        }
        .disabled(model.restarting)
        .padding(.top, 32)
        .padding(.bottom, 20)
    }

    private var appReference: some View {
        HStack(spacing: 10) {
            ReticleAppMarkView()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.appURL.lastPathComponent)
                    .font(.system(size: 13, weight: .semibold))
                Text(model.appURL.deletingLastPathComponent().path)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Label("Drag to Settings", systemImage: "hand.draw")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.60))
                .accessibilityHidden(true)
        }
        .contentShape(.rect)
        .onDrag { NSItemProvider(object: model.appURL as NSURL) }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Show in Finder") { PermissionManager.revealAppInFinder() }
        .help("Drag this copy of Reticle into the list in System Settings.")
    }
}
