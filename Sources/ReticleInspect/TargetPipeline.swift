import AppKit
import CoreGraphics
import Foundation
import ReticleCore

public struct CaptureSessionBootstrap: Sendable {
    public var surface: TargetSurfaceContext
    public var frozenImage: SendableCGImage?
    public var displayID: CGDirectDisplayID
    public var displayBounds: RectF
    public var imageOriginPoints: CGPoint
    public var displayScale: Double
    public var warmUp: AXWarmUpSnapshot?
    public var permissions: PermissionStatus
    public var captureError: ScreenCaptureError?
    public var activationDurationMs: Double
    public var onScreenWindows: [FrontmostWindowInfo]

    public init(
        surface: TargetSurfaceContext,
        frozenImage: SendableCGImage?,
        displayID: CGDirectDisplayID,
        displayBounds: RectF,
        imageOriginPoints: CGPoint,
        displayScale: Double,
        warmUp: AXWarmUpSnapshot?,
        permissions: PermissionStatus,
        captureError: ScreenCaptureError?,
        activationDurationMs: Double,
        onScreenWindows: [FrontmostWindowInfo] = []
    ) {
        self.surface = surface
        self.frozenImage = frozenImage
        self.displayID = displayID
        self.displayBounds = displayBounds
        self.imageOriginPoints = imageOriginPoints
        self.displayScale = displayScale
        self.warmUp = warmUp
        self.permissions = permissions
        self.captureError = captureError
        self.activationDurationMs = activationDurationMs
        self.onScreenWindows = onScreenWindows
        if let captureError { recordCaptureFailure(captureError) }
    }

    /// Keep a refusal local to this overlay. A subsequent explicit activation
    /// reads the system's current state again.
    public var captureSuspension: ScreenCaptureError? {
        if let captureError, captureError.suspendsCapture { return captureError }
        return permissions.screenRecording ? nil : .permissionDenied
    }

    public mutating func recordCaptureFailure(_ error: ScreenCaptureError) {
        frozenImage = nil
        captureError = error
        if error == .permissionDenied || error == .userDeclined {
            permissions = PermissionStatus(screenRecording: false, accessibility: permissions.accessibility)
        }
    }

    public func windowInfo(atCGPoint point: CGPoint) -> FrontmostWindowInfo? {
        onScreenWindows.first { win in
            guard let bounds = win.windowBounds, !bounds.isEmpty else { return false }
            return bounds.cgRect.contains(point)
        }
    }

    public func windowInfo(overlapping rect: RectF) -> FrontmostWindowInfo? {
        let center = CGPoint(x: rect.x + rect.width / 2.0, y: rect.y + rect.height / 2.0)
        if let atCenter = windowInfo(atCGPoint: center) {
            return atCenter
        }
        let query = rect.cgRect
        var best: (win: FrontmostWindowInfo, area: CGFloat)?
        for win in onScreenWindows {
            guard let bounds = win.windowBounds, !bounds.isEmpty else { continue }
            let inter = bounds.cgRect.intersection(query)
            guard !inter.isNull, !inter.isEmpty else { continue }
            let area = inter.width * inter.height
            if best == nil || area > best!.area {
                best = (win, area)
            }
        }
        return best?.win
    }
}

public struct TargetSelectionResult: Sendable, Equatable {
    public var element: TargetElementMeta?
    public var surface: TargetSurfaceContext
    public var selectedText: String?
    public var isSecureField: Bool
    public var webAreaFrame: RectF?

    public init(
        element: TargetElementMeta?,
        surface: TargetSurfaceContext,
        selectedText: String? = nil,
        isSecureField: Bool = false,
        webAreaFrame: RectF? = nil
    ) {
        self.element = element
        self.surface = surface
        self.selectedText = selectedText
        self.isSecureField = isSecureField
        self.webAreaFrame = webAreaFrame
    }
}

public extension CaptureSessionBootstrap {
    func secureFieldBounds(including selection: TargetElementMeta? = nil) -> [RectF] {
        secureFieldBounds(including: TargetSelectionResult(element: selection, surface: surface))
    }

    /// A raw capture can have no pin and still contain a known secure field.
    func secureFieldBounds(including selection: TargetSelectionResult) -> [RectF] {
        var bounds: [RectF] = []
        func include(_ element: TargetElementMeta?, in window: RectF?) {
            if let rect = element?.screenRect, !rect.isEmpty {
                bounds.append(rect)
            } else if let window, !window.isEmpty {
                if let relative = element?.windowRelativeRect, !relative.isEmpty {
                    bounds.append(RectF(cgRect: relative.cgRect.offsetBy(dx: window.x, dy: window.y)))
                } else {
                    bounds.append(window)
                }
            } else {
                bounds.append(displayBounds)
            }
        }
        if let warmUp {
            let window = warmUp.windowBounds ?? surface.windowBounds
            for element in warmUp.cachedElements where element.isSecureField {
                include(element, in: window)
            }
            if let focused = warmUp.focusedElement, focused.isSecureField {
                include(focused, in: window)
            }
        }
        if selection.isSecureField || selection.element?.isSecureField == true ||
            selection.selectedText == ReticleConstants.redactedSecureFieldValue {
            include(selection.element, in: selection.surface.windowBounds)
        }
        return bounds
    }
}

public struct HeadlessCaptureResult: Sendable {
    public var bootstrap: CaptureSessionBootstrap
    public var selection: TargetSelectionResult

    public init(bootstrap: CaptureSessionBootstrap, selection: TargetSelectionResult) {
        self.bootstrap = bootstrap
        self.selection = selection
    }
}

public final class TargetPipeline: Sendable {
    private static let axWarmUp = BoundedProbe<AXWarmUpSnapshot>()
    typealias ActivationSnapshot = @Sendable (Int32) -> ([FrontmostWindowInfo], PermissionStatus)
    private let activationSnapshot: ActivationSnapshot
    public let simulatorInspector: SimulatorInspector
    public let webInspector: WebInspector

    public convenience init(
        simulatorInspector: SimulatorInspector = SimulatorInspector(),
        webInspector: WebInspector = WebInspector()
    ) {
        self.init(simulatorInspector: simulatorInspector, webInspector: webInspector,
                  activationSnapshot: ScreenCapture.activationSnapshot(excludingPID:))
    }

    init(
        simulatorInspector: SimulatorInspector = SimulatorInspector(),
        webInspector: WebInspector = WebInspector(),
        activationSnapshot: @escaping ActivationSnapshot
    ) {
        self.simulatorInspector = simulatorInspector
        self.webInspector = webInspector
        self.activationSnapshot = activationSnapshot
    }

    // MARK: - Concurrent Activation Capture

    static func requestedWindow(
        in windows: [FrontmostWindowInfo],
        pid: Int32?,
        windowID: UInt32?
    ) -> FrontmostWindowInfo? {
        guard let pid else { return nil }
        if let windowID, let exact = windows.first(where: { $0.pid == pid && $0.windowID == windowID }) {
            return exact
        }
        return windows.first { $0.pid == pid }
    }

    public func activateCaptureSession(
        excludePID: Int32 = ProcessInfo.processInfo.processIdentifier,
        targetAppName: String? = nil,
        targetPID: Int32? = nil,
        targetWindowID: UInt32? = nil,
        cursorLocationAppKit: CGPoint? = nil,
        cursorLocationCG: CGPoint? = nil,
        captureScreen: Bool = true
    ) async -> CaptureSessionBootstrap {
        let start = ContinuousClock.now

        let resolvedCursorCG: CGPoint?
        if let cursorLocationCG {
            resolvedCursorCG = cursorLocationCG
        } else if let cursorLocationAppKit {
            resolvedCursorCG = AXInspector.appKitToCG(point: cursorLocationAppKit)
        } else {
            resolvedCursorCG = nil
        }

        let (windows, permissions) = activationSnapshot(excludePID)
        let preferredByPID = Self.requestedWindow(in: windows, pid: targetPID, windowID: targetWindowID)
        let frontmost = preferredByPID ?? ScreenCapture.frontmostWindowInfo(
            in: windows,
            excludingPID: excludePID,
            targetAppName: targetAppName,
            preferredPointCG: resolvedCursorCG
        )
        let preferCursorDisplay = (targetAppName == nil && targetPID == nil)
        // Warm-up inspects the focused AX window. If a different window of
        // this process was explicitly chosen, its sibling's cached controls
        // and page URL cannot be used as a fallback.
        let hasFocusedSibling = frontmost.map { selected in
            windows.first(where: { $0.pid == selected.pid })?.windowID != selected.windowID
        } ?? false

        let displayFallback = ScreenCapture.displayBounds(forCGPoint: resolvedCursorCG)

        enum TaskOutcome: Sendable {
            case capture(Result<ScreenCaptureResult, ScreenCaptureError>)
            case warmUp(AXWarmUpSnapshot?)
            case simulator(SimulatorMeta?)
        }

        var captureResult: ScreenCaptureResult?
        var captureError: ScreenCaptureError?
        var warmUp: AXWarmUpSnapshot?
        var simulatorMeta: SimulatorMeta?

        await withTaskGroup(of: TaskOutcome.self) { group in
            if captureScreen && !permissions.screenRecording {
                captureError = .permissionDenied
            } else if captureScreen {
                group.addTask {
                    do {
                        let res = try await ScreenCapture.captureDisplay(
                            containingCGPoint: resolvedCursorCG,
                            targetWindow: frontmost,
                            excludingPID: excludePID,
                            preferCursorDisplay: preferCursorDisplay
                        )
                        return .capture(.success(res))
                    } catch let err as ScreenCaptureError {
                        return .capture(.failure(err))
                    } catch {
                        return .capture(.failure(.captureFailed(error.localizedDescription)))
                    }
                }
            }

            if let frontmost, permissions.accessibility, !hasFocusedSibling {
                group.addTask {
                    let snapshot = await Self.runAXWarmUpWithTimeout(
                        pid: frontmost.pid,
                        bundleIdentifier: frontmost.bundleIdentifier,
                        windowBoundsHint: frontmost.windowBounds,
                        timeoutSeconds: AXInspector.warmUpTimeoutSeconds
                    )
                    return .warmUp(snapshot)
                }
            }

            if let frontmost, SimulatorInspector.isSimulatorApp(bundleIdentifier: frontmost.bundleIdentifier) {
                group.addTask {
                    let sim = await self.simulatorInspector.inspectContext(
                        windowTitle: frontmost.windowTitle,
                        windowBounds: frontmost.windowBounds,
                        pid: frontmost.pid
                    )
                    return .simulator(sim)
                }
            }

            for await outcome in group {
                switch outcome {
                case .capture(let result):
                    switch result {
                    case .success(let captured):
                        captureResult = captured
                    case .failure(let err):
                        captureError = err
                    }
                case .warmUp(let snap):
                    warmUp = snap
                case .simulator(let sim):
                    simulatorMeta = sim
                }
            }
        }

        let resolvedDisplayID = captureResult?.displayID ?? displayFallback.id
        let resolvedDisplayBounds = captureResult?.displayBounds ?? displayFallback.bounds
        let resolvedDisplayScale = captureResult?.displayScale ?? displayFallback.scale
        let resolvedWindowBounds = warmUp?.windowBounds ?? frontmost?.windowBounds
        let resolvedWindowTitle = warmUp?.windowTitle ?? frontmost?.windowTitle

        let surfaceKind = Self.resolveSurfaceKind(
            frontmost: frontmost,
            warmUp: warmUp,
            simulatorMeta: simulatorMeta,
            permissions: permissions,
            resolvedWindowBounds: resolvedWindowBounds
        )

        var webMeta: WebPageMeta? = nil
        if surfaceKind == .webBrowser {
            webMeta = WebPageMeta(
                url: warmUp?.webArea?.url,
                pageTitle: warmUp?.webArea?.pageTitle ?? resolvedWindowTitle,
                browserBundleID: frontmost?.bundleIdentifier,
                cdpConnected: false
            )
        }

        let surface = TargetSurfaceContext(
            surfaceKind: surfaceKind,
            appName: frontmost?.appName ?? "Desktop",
            bundleIdentifier: frontmost?.bundleIdentifier,
            pid: frontmost?.pid,
            windowTitle: resolvedWindowTitle,
            viewContext: warmUp?.viewContext,
            windowID: frontmost?.windowID,
            windowBounds: resolvedWindowBounds,
            displayScale: resolvedDisplayScale,
            simulator: simulatorMeta,
            web: webMeta
        )

        let elapsed = start.duration(to: .now).components
        let elapsedMs = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        return CaptureSessionBootstrap(
            surface: surface,
            frozenImage: captureResult?.image,
            displayID: resolvedDisplayID,
            displayBounds: resolvedDisplayBounds,
            imageOriginPoints: captureResult?.imageOriginPoints ?? CGPoint(x: resolvedDisplayBounds.x, y: resolvedDisplayBounds.y),
            displayScale: resolvedDisplayScale,
            warmUp: warmUp,
            permissions: permissions,
            captureError: captureError,
            activationDurationMs: elapsedMs,
            onScreenWindows: windows
        )
    }

    // MARK: - Target Window Locking

    public static func isPointInActiveTargetWindow(
        _ cgPoint: CGPoint,
        context: CaptureSessionBootstrap,
        tolerance: CGFloat = 2.0
    ) -> Bool {
        guard let activePID = context.surface.pid else {
            return true
        }
        let winRect = context.surface.windowBounds.flatMap { $0.isEmpty ? nil : $0.cgRect }
        let insideActiveRect = winRect.map { $0.insetBy(dx: -tolerance, dy: -tolerance).contains(cgPoint) } ?? false

        if let topWin = context.windowInfo(atCGPoint: cgPoint) {
            if topWin.pid != activePID {
                return false
            }
            if let activeWinID = context.surface.windowID,
               let topWinID = topWin.windowID,
               topWinID != activeWinID,
               !insideActiveRect {
                return false
            }
            return true
        }

        if let winRect {
            return winRect.insetBy(dx: -tolerance, dy: -tolerance).contains(cgPoint)
        }
        return true
    }

    // MARK: - Hover Hit-Testing (Zero CDP, Fast Synchronous Path)

    public func hitTestHover(
        at cgPoint: CGPoint,
        in context: CaptureSessionBootstrap
    ) -> TargetElementMeta? {
        guard Self.isPointInActiveTargetWindow(cgPoint, context: context) else {
            return nil
        }
        let targetPID = context.surface.pid
        let targetBundle = context.surface.bundleIdentifier
        let targetBounds = context.surface.windowBounds

        var element: TargetElementMeta? = nil

        if context.permissions.accessibility, let pid = targetPID {
            if let hit = AXInspector.hitTest(
                at: cgPoint,
                pid: pid,
                bundleIdentifier: targetBundle,
                windowBoundsHint: targetBounds,
                forHover: true
            ), !AXInspector.isRootOrFullWindowContainer(
                role: hit.element.role,
                subrole: hit.element.subrole,
                frame: hit.element.screenRect,
                windowBounds: targetBounds
            ) {
                element = hit.element
            }
        }

        if element == nil,
           targetPID == context.warmUp?.pid,
           let cached = context.warmUp?.cachedElements {
            // A sheet or second window can cover the cached element within the same process.
            if let window = context.windowInfo(atCGPoint: cgPoint), window.windowID != context.surface.windowID {
                return nil
            }
            element = Self.bestCachedElement(at: cgPoint, in: cached, windowBounds: targetBounds)
        }

        guard var resolved = element else {
            return nil
        }

        if targetPID == context.surface.pid,
           context.surface.surfaceKind == .iosSimulator,
           let simMeta = context.surface.simulator {
            resolved = simulatorInspector.normalizeElement(
                resolved,
                windowBounds: context.surface.windowBounds,
                simulatorMeta: simMeta
            )
        }

        return resolved
    }

    // MARK: - Selection / Capture Inspection (Optional Loopback CDP Allowed)

    public func resolvedSurface(
        for hitWin: FrontmostWindowInfo?,
        in context: CaptureSessionBootstrap,
        fallback: TargetSurfaceContext? = nil
    ) -> TargetSurfaceContext {
        guard let hitWin else {
            return fallback ?? context.surface
        }
        guard hitWin.pid != context.surface.pid || hitWin.windowID != context.surface.windowID else {
            return context.surface
        }
        let switchedKind: SurfaceKind
        if SimulatorInspector.isSimulatorApp(bundleIdentifier: hitWin.bundleIdentifier) {
            switchedKind = .iosSimulator
        } else if WebInspector.isWebSurface(bundleIdentifier: hitWin.bundleIdentifier, webArea: nil) {
            switchedKind = .webBrowser
        } else {
            switchedKind = .nativeMacOS
        }
        return TargetSurfaceContext(
            surfaceKind: switchedKind,
            appName: hitWin.appName,
            bundleIdentifier: hitWin.bundleIdentifier,
            pid: hitWin.pid,
            windowTitle: hitWin.windowTitle,
            windowID: hitWin.windowID,
            windowBounds: hitWin.windowBounds,
            displayScale: context.displayScale,
            simulator: nil,
            web: nil
        )
    }

    public func inspectSelection(
        at cgPoint: CGPoint,
        in context: CaptureSessionBootstrap,
        enableCDP: Bool? = nil,
        lockToContextSurface: Bool = false
    ) async -> TargetSelectionResult {
        var updatedSurface: TargetSurfaceContext
        if lockToContextSurface {
            updatedSurface = context.surface
        } else {
            let hitWin = context.windowInfo(atCGPoint: cgPoint)
            updatedSurface = resolvedSurface(for: hitWin, in: context)
        }

        let warmUpMatchesWindow = updatedSurface.pid == context.warmUp?.pid &&
            updatedSurface.windowID == context.surface.windowID
        let warmUpWebArea = warmUpMatchesWindow ? context.warmUp?.webArea : nil

        var hitResult: AXHitResult? = nil
        if context.permissions.accessibility, let pid = updatedSurface.pid {
            hitResult = AXInspector.hitTest(
                at: cgPoint,
                pid: pid,
                bundleIdentifier: updatedSurface.bundleIdentifier,
                windowBoundsHint: updatedSurface.windowBounds
            )
        }

        if let hitResult {
            updatedSurface.windowTitle = hitResult.windowTitle ?? updatedSurface.windowTitle
            updatedSurface.windowBounds = hitResult.windowBounds ?? updatedSurface.windowBounds
        }

        if hitResult == nil,
           warmUpMatchesWindow,
           let cached = context.warmUp?.cachedElements,
           let bestCached = Self.bestCachedElement(at: cgPoint, in: cached, windowBounds: updatedSurface.windowBounds) {
            let isSec = bestCached.role == "AXSecureTextField" ||
                bestCached.subrole == "AXSecureTextField" ||
                bestCached.valuePreview == ReticleConstants.redactedSecureFieldValue
            hitResult = AXHitResult(
                element: bestCached,
                selectedText: isSec ? ReticleConstants.redactedSecureFieldValue : nil,
                isSecureField: isSec,
                webArea: warmUpWebArea,
                windowTitle: updatedSurface.windowTitle,
                windowBounds: updatedSurface.windowBounds
            )
        }

        var element = hitResult?.element

        if updatedSurface.surfaceKind == .iosSimulator ||
            SimulatorInspector.isSimulatorApp(bundleIdentifier: updatedSurface.bundleIdentifier) {
            let simMeta: SimulatorMeta?
            if updatedSurface.pid == context.surface.pid, let existing = updatedSurface.simulator {
                simMeta = existing
            } else {
                simMeta = await simulatorInspector.inspectContext(
                    windowTitle: updatedSurface.windowTitle,
                    windowBounds: updatedSurface.windowBounds,
                    pid: updatedSurface.pid
                )
            }
            updatedSurface.surfaceKind = .iosSimulator
            updatedSurface.simulator = simMeta
            if let elem = element {
                element = simulatorInspector.normalizeElement(
                    elem,
                    windowBounds: updatedSurface.windowBounds,
                    simulatorMeta: simMeta
                )
            }
        }

        if WebInspector.isWebSurface(
            bundleIdentifier: updatedSurface.bundleIdentifier,
            webArea: hitResult?.webArea ?? warmUpWebArea
        ) {
            updatedSurface.surfaceKind = .webBrowser
            let allowCDP = WebInspector.shouldEnableCDP(explicitOverride: enableCDP)
            if let webOut = await webInspector.inspect(
                bundleIdentifier: updatedSurface.bundleIdentifier,
                windowTitle: updatedSurface.windowTitle,
                windowBounds: updatedSurface.windowBounds,
                hitResult: hitResult,
                warmUpWebArea: warmUpWebArea,
                allowCDP: allowCDP
            ) {
                updatedSurface.web = webOut.meta
                if let enriched = webOut.enrichedElement {
                    element = enriched
                }
            }
        }

        let isSecure = hitResult?.isSecureField ?? false
        let selectedText = isSecure ? ReticleConstants.redactedSecureFieldValue : hitResult?.selectedText
        let resolvedWebAreaFrame = hitResult?.webArea?.frame ?? warmUpWebArea?.frame

        return TargetSelectionResult(
            element: element,
            surface: updatedSurface,
            selectedText: selectedText,
            isSecureField: isSecure,
            webAreaFrame: resolvedWebAreaFrame
        )
    }

    // MARK: - Marquee / Multi-Element Inspection

    public func inspectMarquee(
        rect cgRect: RectF,
        in context: CaptureSessionBootstrap
    ) -> [TargetElementMeta] {
        let targetPID = context.surface.pid
        let targetBundle = context.surface.bundleIdentifier
        let targetBounds = context.surface.windowBounds

        var effectiveRect = cgRect
        if let winBounds = targetBounds, !winBounds.isEmpty {
            let inter = cgRect.cgRect.intersection(winBounds.cgRect)
            guard !inter.isNull, !inter.isEmpty else {
                return []
            }
            effectiveRect = RectF(cgRect: inter)
        }

        var elements: [TargetElementMeta] = []

        if context.permissions.accessibility, let pid = targetPID {
            let collected = AXInspector.collectElements(
                in: effectiveRect,
                pid: pid,
                bundleIdentifier: targetBundle,
                windowBoundsHint: targetBounds
            )
            elements = collected.elements
        }

        if elements.isEmpty,
           targetPID == context.warmUp?.pid,
           let cached = context.warmUp?.cachedElements {
            elements = cached.filter { !$0.screenRect.cgRect.intersection(effectiveRect.cgRect).isNull }
        }

        if targetPID == context.surface.pid,
           context.surface.surfaceKind == .iosSimulator,
           let simMeta = context.surface.simulator {
            elements = elements.map {
                simulatorInspector.normalizeElement(
                    $0,
                    windowBounds: context.surface.windowBounds,
                    simulatorMeta: simMeta
                )
            }
        }

        return elements
    }

    // MARK: - Text Selection Hover & Drag Geometry

    public static let textBearingRoles: Set<String> = [
        "AXStaticText",
        "AXHeading",
        "AXLink",
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSecureTextField",
        "AXCell",
        "AXMenuItem",
    ]

    public static func filterTextHoverCandidate(
        _ hit: TargetElementMeta?,
        viewportBounds: RectF?
    ) -> TargetElementMeta? {
        guard let hit, !hit.screenRect.isEmpty else {
            return nil
        }
        if let role = hit.role, textBearingRoles.contains(role), hit.screenRect.height <= 320.0 {
            return hit
        }
        guard hit.screenRect.height <= 180.0 else {
            return nil
        }
        if let vp = viewportBounds, !vp.isEmpty {
            let vpArea = vp.width * vp.height
            let hitArea = hit.screenRect.width * hit.screenRect.height
            guard hitArea <= vpArea * 0.25 else {
                return nil
            }
        }
        let text = (hit.valuePreview ?? hit.title ?? hit.label)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? hit : nil
    }

    public static func resolveTextSelectionRect(
        start: CGPoint,
        current: CGPoint,
        anchorElementRect: RectF?
    ) -> RectF {
        let rawMinX = Double(min(start.x, current.x))
        let rawMaxX = Double(max(start.x, current.x))
        let rawMinY = Double(min(start.y, current.y))
        let rawMaxY = Double(max(start.y, current.y))
        let verticalTravel = abs(Double(current.y - start.y))

        let minX: Double
        let maxX: Double
        let minY: Double
        let maxY: Double

        if verticalTravel < 18.0 {
            minX = rawMinX
            maxX = max(rawMinX + 4.0, rawMaxX)
            if let anchor = anchorElementRect,
               !anchor.isEmpty,
               anchor.height >= 10.0,
               anchor.height <= 52.0 {
                minY = anchor.y
                maxY = anchor.y + anchor.height
            } else {
                let midY = (Double(start.y) + Double(current.y)) * 0.5
                minY = midY - 13.0
                maxY = midY + 13.0
            }
        } else {
            minY = rawMinY - 11.0
            maxY = rawMaxY + 11.0
            if let anchor = anchorElementRect,
               !anchor.isEmpty,
               anchor.width >= 60.0 {
                minX = min(rawMinX, anchor.x)
                maxX = max(max(rawMinX + 12.0, rawMaxX), anchor.x + anchor.width)
            } else {
                minX = rawMinX
                maxX = max(rawMinX + 12.0, rawMaxX)
            }
        }

        return RectF(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static func defaultRearrangeComment(
        bounds: RectF,
        proposedBounds: RectF?,
        targetCount: Int,
        layoutIntent: LayoutIntent
    ) -> String {
        guard layoutIntent == .rearrange, let proposed = proposedBounds else {
            return ""
        }
        let dx = Int((proposed.x - bounds.x).rounded())
        let dy = Int((proposed.y - bounds.y).rounded())
        guard dx != 0 || dy != 0 else {
            return ""
        }
        let sdx = dx >= 0 ? "+\(dx)" : "\(dx)"
        let sdy = dy >= 0 ? "+\(dy)" : "\(dy)"
        if targetCount > 1 {
            return "Move \(targetCount) elements by \(sdx), \(sdy)pt."
        }
        return "Move element by \(sdx), \(sdy)pt."
    }

    // MARK: - Similar elements

    private static let ignoredSimilarityClasses: Set<String> = [
        "active",
        "is-active",
        "selected",
        "is-selected",
        "hover",
        "is-hover",
        "focus",
        "focused",
        "open",
        "is-open",
        "first",
        "last",
    ]

    private static func terminalSelectorClasses(from cssSelector: String?) -> Set<String> {
        guard let cssSelector, !cssSelector.isEmpty else { return [] }
        let segment = cssSelector.components(separatedBy: ">").last?
            .components(separatedBy: " ").last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !segment.isEmpty else { return [] }
        let parts = segment.split(separator: ".", omittingEmptySubsequences: true)
        guard parts.count > 1 || segment.hasPrefix(".") else { return [] }
        let classParts = segment.hasPrefix(".") ? Array(parts) : Array(parts.dropFirst())
        var result: Set<String> = []
        for raw in classParts {
            let cleaned = raw.prefix { ch in
                ch.isLetter || ch.isNumber || ch == "-" || ch == "_"
            }
            let token = String(cleaned).lowercased()
            if !token.isEmpty && !ignoredSimilarityClasses.contains(token) {
                result.insert(token)
            }
        }
        return result
    }

    /// Finds visible sibling/repeated elements visually or structurally matching any element in `seeds`,
    /// excluding root containers, ancestors/descendants of seeds, and duplicates.
    public static func findSimilarElements(
        matching seeds: [TargetElementMeta],
        candidates: [TargetElementMeta],
        viewport: RectF?
    ) -> [TargetElementMeta] {
        guard !seeds.isEmpty, !candidates.isEmpty else { return [] }

        func rectsOverlapStrongly(_ a: RectF, _ b: RectF) -> Bool {
            if abs(a.x - b.x) <= 3.0 &&
                abs(a.y - b.y) <= 3.0 &&
                abs(a.width - b.width) <= 3.0 &&
                abs(a.height - b.height) <= 3.0 {
                return true
            }
            let inter = a.cgRect.intersection(b.cgRect)
            guard !inter.isNull, !inter.isEmpty else { return false }
            let interArea = Double(inter.width * inter.height)
            let minArea = max(1.0, min(a.width * a.height, b.width * b.height))
            return interArea / minArea > 0.85
        }

        let seedInfos = seeds.map { seed in
            (
                element: seed,
                classes: terminalSelectorClasses(from: seed.cssSelector),
                suffix2: Array(seed.hierarchyPath.suffix(2)),
                area: max(1.0, seed.screenRect.width * seed.screenRect.height)
            )
        }

        var scored: [(element: TargetElementMeta, areaDiff: Double)] = []
        for cand in candidates {
            guard let candRole = cand.role, !AXInspector.rootContainerRoles.contains(candRole) else {
                continue
            }
            let cr = cand.screenRect
            guard cr.width >= 6.0, cr.height >= 6.0 else { continue }
            guard AXInspector.isFrameVisibleInViewport(cr, viewport: viewport, minWidth: 6.0, minHeight: 6.0) else {
                continue
            }
            if seeds.contains(where: { rectsOverlapStrongly(cr, $0.screenRect) }) {
                continue
            }

            let candClasses = terminalSelectorClasses(from: cand.cssSelector)
            let candSuffix2 = Array(cand.hierarchyPath.suffix(2))
            let candArea = max(1.0, cr.width * cr.height)
            var bestAreaDiff: Double? = nil

            for info in seedInfos {
                let seed = info.element
                guard seed.role == candRole else { continue }
                let sr = seed.screenRect

                let widthTolClass = max(48.0, sr.width * 0.35)
                let heightTolClass = max(28.0, sr.height * 0.35)
                let classMatch = !info.classes.isEmpty &&
                    !info.classes.isDisjoint(with: candClasses) &&
                    abs(cr.width - sr.width) <= widthTolClass &&
                    abs(cr.height - sr.height) <= heightTolClass

                let sameRow = abs(cr.y - sr.y) <= 14.0
                let sameCol = abs(cr.x - sr.x) <= 14.0
                let hierarchyMatch = info.suffix2.count >= 2 &&
                    candSuffix2 == info.suffix2 &&
                    abs(cr.width - sr.width) <= max(28.0, sr.width * 0.28) &&
                    abs(cr.height - sr.height) <= max(20.0, sr.height * 0.28) &&
                    (sameRow || sameCol)

                if classMatch || hierarchyMatch {
                    let diff = abs(candArea - info.area)
                    if bestAreaDiff == nil || diff < bestAreaDiff! {
                        bestAreaDiff = diff
                    }
                }
            }

            if let bestAreaDiff {
                scored.append((cand, bestAreaDiff))
            }
        }

        // Deduplicate overlapping hits keeping the closest match to seed area.
        scored.sort { $0.areaDiff < $1.areaDiff }
        var unique: [TargetElementMeta] = []
        for item in scored {
            if !unique.contains(where: { rectsOverlapStrongly($0.screenRect, item.element.screenRect) }) {
                unique.append(item.element)
            }
        }

        // Sort in reading order (12pt row buckets, then left-to-right).
        unique.sort { lhs, rhs in
            if abs(lhs.screenRect.y - rhs.screenRect.y) > 12.0 {
                return lhs.screenRect.y < rhs.screenRect.y
            }
            return lhs.screenRect.x < rhs.screenRect.x
        }
        return unique
    }

    // MARK: - Text Extraction (AXSelectedText -> Vision OCR)

    public func extractText(
        in rect: RectF,
        frozenImage: SendableCGImage?,
        imageOriginPoints: CGPoint = .zero,
        displayScale: Double = 1.0,
        hitMeta: TargetElementMeta? = nil,
        targetPID: Int32? = nil
    ) async -> TextExtractionResult {
        await TextExtractor.extract(
            in: rect,
            frozenImage: frozenImage,
            imageOriginPoints: imageOriginPoints,
            displayScale: displayScale,
            hitMeta: hitMeta,
            targetPID: targetPID
        )
    }

    public static func filterAndRankOCRLines(
        _ items: [(text: String, rect: RectF)],
        relativeTo target: RectF,
        cropRect: CGRect,
        clampBounds: CGRect?,
        excludedNormalized: Set<String>,
        preferAboveOrLeft: Bool = false,
        edgeTolerance: CGFloat = 6.0
    ) -> [String] {
        func normalizeText(_ raw: String) -> String {
            raw.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let cutLeft = clampBounds.map { cropRect.minX > $0.minX + 1.0 } ?? true
        let cutRight = clampBounds.map { cropRect.maxX < $0.maxX - 1.0 } ?? true
        let cutTop = clampBounds.map { cropRect.minY > $0.minY + 1.0 } ?? true
        let cutBottom = clampBounds.map { cropRect.maxY < $0.maxY - 1.0 } ?? true

        let targetCG = target.cgRect
        let targetCenter = CGPoint(x: targetCG.midX, y: targetCG.midY)

        var candidates: [(text: String, score: Double)] = []
        for item in items {
            let clean = normalizeText(item.text)
            guard clean.count >= 2 && clean.count <= 90 else { continue }
            let lower = clean.lowercased()
            guard !excludedNormalized.contains(lower),
                  lower != ReticleConstants.redactedSecureFieldValue.lowercased() else {
                continue
            }

            let r = item.rect.cgRect
            let insideTarget = !targetCG.isEmpty && r.insetBy(dx: -2, dy: -2).contains(targetCenter)
            if !insideTarget {
                if (cutLeft && r.minX <= cropRect.minX + edgeTolerance) ||
                    (cutRight && r.maxX >= cropRect.maxX - edgeTolerance) ||
                    (cutTop && r.minY <= cropRect.minY + 2.0) ||
                    (cutBottom && r.maxY >= cropRect.maxY - 2.0) {
                    continue
                }
            }

            var score = rectEdgeDistanceSq(r, targetCG)
            if preferAboveOrLeft {
                if r.maxY <= targetCG.minY + 8.0 {
                    score *= 0.55
                } else if r.minY > targetCG.maxY && r.minX > targetCG.maxX {
                    score *= 2.25
                }
            }
            candidates.append((clean, score))
        }

        candidates.sort { $0.score < $1.score }
        var localSeen = Set<String>()
        var output: [String] = []
        for candidate in candidates {
            let lower = candidate.text.lowercased()
            guard !localSeen.contains(lower) else { continue }
            localSeen.insert(lower)
            output.append(candidate.text)
        }
        return output
    }

    private static func rectEdgeDistanceSq(_ a: CGRect, _ b: CGRect) -> Double {
        let dx = Double(max(0, max(b.minX - a.maxX, a.minX - b.maxX)))
        let dy = Double(max(0, max(b.minY - a.maxY, a.minY - b.maxY)))
        return dx * dx + dy * dy
    }

    public func collectNearbyText(
        around rect: RectF,
        excluding excludedTexts: [String] = [],
        isSecure: Bool = false,
        in context: CaptureSessionBootstrap,
        maxItems: Int = 4
    ) async -> [String] {
        guard !isSecure, maxItems > 0 else { return [] }

        func normalize(_ raw: String) -> String {
            raw.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var seenNormalized = Set<String>([
            ReticleConstants.redactedSecureFieldValue.lowercased(),
        ])
        for item in excludedTexts {
            let norm = normalize(item).lowercased()
            if !norm.isEmpty {
                seenNormalized.insert(norm)
            }
        }
        for contextText in [context.surface.windowTitle, context.surface.web?.pageTitle, context.surface.web?.url] {
            guard let contextText else { continue }
            let norm = normalize(contextText).lowercased()
            if !norm.isEmpty {
                seenNormalized.insert(norm)
            }
        }
        if let rawURL = context.surface.web?.url {
            var trimmedURL = normalize(rawURL).lowercased()
            while trimmedURL.hasSuffix("/") {
                trimmedURL.removeLast()
            }
            if !trimmedURL.isEmpty {
                seenNormalized.insert(trimmedURL)
            }
        }

        var collected: [String] = []
        let targetCG = rect.cgRect
        let activeWebAreaCG: CGRect? = {
            guard let webFrame = context.warmUp?.webArea?.frame, !webFrame.isEmpty else {
                return nil
            }
            let webCG = webFrame.cgRect
            return webCG.intersects(targetCG) ? webCG : nil
        }()

        let clampBounds: CGRect? = {
            let winCG = context.surface.windowBounds.flatMap { $0.isEmpty ? nil : $0.cgRect }
            let dispCG = context.displayBounds.isEmpty ? nil : context.displayBounds.cgRect
            var base: CGRect?
            switch (winCG, dispCG) {
            case (let w?, let d?):
                let inter = w.intersection(d)
                base = (!inter.isNull && !inter.isEmpty) ? inter : w
            case (let w?, nil):
                base = w
            case (nil, let d?):
                base = d
            case (nil, nil):
                base = nil
            }
            if let webCG = activeWebAreaCG {
                if let current = base {
                    let inter = current.intersection(webCG)
                    return (!inter.isNull && !inter.isEmpty) ? inter : webCG
                }
                return webCG
            }
            return base
        }()

        let excludedContainerRoles: Set<String> = [
            "AXWebArea",
            "AXWindow",
            "AXApplication",
            "AXScrollArea",
            "AXSplitGroup",
            "AXLandmarkMain",
            "AXLandmarkNavigation",
            "AXLandmarkBanner",
            "AXLandmarkContentInfo",
            "AXLandmarkSearch",
        ]
        let primaryTextRoles: Set<String> = [
            "AXStaticText",
            "AXHeading",
            "AXLink",
            "AXButton",
            "AXTextField",
            "AXTextArea",
        ]

        func appendFromAX(searchRect: CGRect, preferHeadingsAndAbove: Bool) {
            guard let cached = context.warmUp?.cachedElements, !cached.isEmpty else { return }
            let clampArea = clampBounds.map { Double($0.width * $0.height) } ?? 0.0
            var candidates: [(text: String, score: Double)] = []
            for element in cached {
                let isElemSecure = element.role == "AXSecureTextField" ||
                    element.subrole == "AXSecureTextField" ||
                    element.valuePreview == ReticleConstants.redactedSecureFieldValue
                if isElemSecure { continue }
                if let role = element.role, excludedContainerRoles.contains(role) { continue }
                if let subrole = element.subrole, excludedContainerRoles.contains(subrole) { continue }

                let elCG = element.screenRect.cgRect
                guard elCG.width >= 4.0, elCG.height >= 4.0 else { continue }
                if clampArea > 0.0,
                   !primaryTextRoles.contains(element.role ?? ""),
                   Double(elCG.width * elCG.height) > clampArea * 0.45 {
                    continue
                }
                guard elCG.intersects(searchRect) else { continue }

                let rawText = element.label ?? element.title ?? element.valuePreview
                guard let rawText else { continue }
                let clean = normalize(rawText)
                guard clean.count >= 2 else { continue }
                let clipped = clean.count > 80 ? String(clean.prefix(77)) + "..." : clean
                let lower = clipped.lowercased()
                guard !seenNormalized.contains(lower) else { continue }

                var score = Self.rectEdgeDistanceSq(elCG, targetCG)
                if preferHeadingsAndAbove {
                    let isTitleStaticText = element.role == "AXStaticText" &&
                        elCG.height >= 18.0 &&
                        AXInspector.isTitleLikeStaticText(clipped)
                    if element.role == "AXHeading" || isTitleStaticText {
                        score *= 0.45
                    } else if elCG.maxY <= targetCG.minY + 8.0 {
                        score *= 0.6
                    } else if elCG.minY > targetCG.maxY && elCG.minX > targetCG.maxX {
                        score *= 2.0
                    }
                }
                candidates.append((clipped, score))
            }

            candidates.sort { $0.score < $1.score }
            for item in candidates {
                let lower = item.text.lowercased()
                guard !seenNormalized.contains(lower) else { continue }
                seenNormalized.insert(lower)
                collected.append(item.text)
                if collected.count >= maxItems {
                    break
                }
            }
        }

        // Pass 1: Tight AX radius
        var tightAXRect = targetCG.insetBy(dx: -180, dy: -72)
        if let winBounds = context.surface.windowBounds, !winBounds.isEmpty {
            let inter = tightAXRect.intersection(winBounds.cgRect)
            if !inter.isNull && !inter.isEmpty {
                tightAXRect = inter
            }
        }
        if let webCG = activeWebAreaCG {
            let inter = tightAXRect.intersection(webCG)
            if !inter.isNull && !inter.isEmpty {
                tightAXRect = inter
            }
        }
        appendFromAX(searchRect: tightAXRect, preferHeadingsAndAbove: false)
        if collected.count >= 2 {
            return collected
        }

        // Pass 2: Expanded AX fallback biased toward enclosing headings above-left
        var expandedAXRect = CGRect(
            x: rect.x - 560,
            y: rect.y - 440,
            width: rect.width + 720,
            height: rect.height + 560
        )
        if let winBounds = context.surface.windowBounds, !winBounds.isEmpty {
            let inter = expandedAXRect.intersection(winBounds.cgRect)
            if !inter.isNull && !inter.isEmpty {
                expandedAXRect = inter
            }
        }
        if let webCG = activeWebAreaCG {
            let inter = expandedAXRect.intersection(webCG)
            if !inter.isNull && !inter.isEmpty {
                expandedAXRect = inter
            }
        }
        appendFromAX(searchRect: expandedAXRect, preferHeadingsAndAbove: true)
        if collected.count >= 2 {
            return collected
        }

        guard let frozen = context.frozenImage else {
            return collected
        }

        func runOCRPass(rawRect: CGRect, preferAboveOrLeft: Bool, limit: Int) async {
            var ocrCGRect = rawRect
            if let clampBounds {
                let inter = ocrCGRect.intersection(clampBounds)
                if !inter.isNull && !inter.isEmpty {
                    ocrCGRect = inter
                }
            }
            let ocrResult = await TextExtractor.extract(
                in: RectF(cgRect: ocrCGRect),
                frozenImage: frozen,
                imageOriginPoints: context.imageOriginPoints,
                displayScale: context.displayScale
            )
            guard let text = ocrResult.quotedText, !text.isEmpty else { return }
            let rawLines = text.components(separatedBy: .newlines)
            guard rawLines.count == ocrResult.lineBounds.count else { return }
            let paired = zip(rawLines, ocrResult.lineBounds).map { (text: $0.0, rect: $0.1) }
            let ranked = Self.filterAndRankOCRLines(
                paired,
                relativeTo: rect,
                cropRect: ocrCGRect,
                clampBounds: clampBounds,
                excludedNormalized: seenNormalized,
                preferAboveOrLeft: preferAboveOrLeft
            )
            for item in ranked {
                let lower = item.lowercased()
                guard !seenNormalized.contains(lower) else { continue }
                seenNormalized.insert(lower)
                collected.append(item)
                if collected.count >= limit {
                    break
                }
            }
        }

        // Pass 3a: Wide local Vision OCR pass (avoids word clipping)
        await runOCRPass(
            rawRect: targetCG.insetBy(dx: -200, dy: -96),
            preferAboveOrLeft: false,
            limit: maxItems
        )

        // Pass 3b: Sparse-region expanded heading fallback
        if collected.isEmpty {
            let sparseLimit = min(maxItems, 3)
            let sparseRect = CGRect(
                x: rect.x - 560,
                y: rect.y - 440,
                width: rect.width + 720,
                height: rect.height + 560
            )
            await runOCRPass(
                rawRect: sparseRect,
                preferAboveOrLeft: true,
                limit: sparseLimit
            )
        }

        if collected.isEmpty,
           let rawVC = context.warmUp?.viewContext ?? context.surface.viewContext {
            for segment in rawVC.components(separatedBy: " / ") {
                let clean = normalize(segment)
                guard clean.count >= 2 else { continue }
                let lower = clean.lowercased()
                guard !seenNormalized.contains(lower) else { continue }
                seenNormalized.insert(lower)
                collected.append(clean)
                if collected.count >= maxItems {
                    break
                }
            }
        }

        return collected
    }

    // MARK: - Headless Snapshot (CLI & Benchmarks)

    public func captureHeadless(
        targetAppName: String? = nil,
        at cgPoint: CGPoint? = nil,
        enableCDP: Bool = false,
        excludePID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) async -> HeadlessCaptureResult {
        let bootstrap = await activateCaptureSession(
            excludePID: excludePID,
            targetAppName: targetAppName,
            cursorLocationCG: cgPoint,
            captureScreen: true
        )

        let targetPoint: CGPoint
        if let cgPoint {
            targetPoint = cgPoint
        } else if let wb = bootstrap.surface.windowBounds, !wb.isEmpty {
            targetPoint = CGPoint(x: wb.x + wb.width / 2.0, y: wb.y + wb.height / 2.0)
        } else {
            targetPoint = CGPoint(
                x: bootstrap.displayBounds.x + bootstrap.displayBounds.width / 2.0,
                y: bootstrap.displayBounds.y + bootstrap.displayBounds.height / 2.0
            )
        }

        let hasExplicitTarget = !(targetAppName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let selection = await inspectSelection(
            at: targetPoint,
            in: bootstrap,
            enableCDP: enableCDP,
            lockToContextSurface: hasExplicitTarget
        )
        return HeadlessCaptureResult(bootstrap: bootstrap, selection: selection)
    }

    // MARK: - Private Helpers

    private static func runAXWarmUpWithTimeout(
        pid: Int32,
        bundleIdentifier: String?,
        windowBoundsHint: RectF?,
        timeoutSeconds: TimeInterval
    ) async -> AXWarmUpSnapshot {
        let snapshot = await axWarmUp.run(timeoutSeconds: timeoutSeconds) { finish in
            finish(AXInspector.warmUpSnapshot(
                pid: pid,
                bundleIdentifier: bundleIdentifier,
                windowBoundsHint: windowBoundsHint,
                timeoutSeconds: timeoutSeconds
            ))
        }
        return snapshot ?? AXWarmUpSnapshot(pid: pid, windowBounds: windowBoundsHint, timedOut: true)
    }

    private static func resolveSurfaceKind(
        frontmost: FrontmostWindowInfo?,
        warmUp: AXWarmUpSnapshot?,
        simulatorMeta: SimulatorMeta?,
        permissions: PermissionStatus,
        resolvedWindowBounds: RectF? = nil
    ) -> SurfaceKind {
        guard let frontmost else {
            return .regionOnly
        }
        if simulatorMeta != nil || SimulatorInspector.isSimulatorApp(bundleIdentifier: frontmost.bundleIdentifier) {
            return .iosSimulator
        }
        if WebInspector.isWebSurface(bundleIdentifier: frontmost.bundleIdentifier, webArea: warmUp?.webArea) {
            return .webBrowser
        }
        if !permissions.accessibility && (resolvedWindowBounds ?? frontmost.windowBounds) == nil {
            return .regionOnly
        }
        return .nativeMacOS
    }

    private static func bestCachedElement(
        at cgPoint: CGPoint,
        in elements: [TargetElementMeta],
        windowBounds: RectF? = nil
    ) -> TargetElementMeta? {
        let hits = elements.filter { el in
            if AXInspector.isRootOrFullWindowContainer(
                role: el.role,
                subrole: el.subrole,
                frame: el.screenRect,
                windowBounds: windowBounds
            ) {
                return false
            }
            let r = el.screenRect.cgRect
            return r.width >= 3.0 && r.height >= 3.0 && r.contains(cgPoint)
        }
        return hits.min { lhs, rhs in
            (lhs.screenRect.width * lhs.screenRect.height) < (rhs.screenRect.width * rhs.screenRect.height)
        }
    }
}
