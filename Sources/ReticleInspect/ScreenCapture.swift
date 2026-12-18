import AppKit
import CoreGraphics
import Foundation
import ReticleCore
import ScreenCaptureKit

public struct SendableCGImage: @unchecked Sendable {
    public let cgImage: CGImage

    public var width: Int { cgImage.width }
    public var height: Int { cgImage.height }

    public init(_ cgImage: CGImage) {
        self.cgImage = cgImage
    }
}

public enum ScreenCaptureError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied
    case userDeclined
    case userStopped
    case displayNotFound
    case captureFailed(String)

    static func classify(_ error: Error, preflightGranted: Bool) -> Self {
        // ScreenCaptureKit can have a more recent answer than Core Graphics.
        // Preserve a mismatch separately from a negative preflight so setup
        // can distinguish a rejected capture from a first-time user.
        guard preflightGranted else { return .permissionDenied }
        if let streamError = error as? SCStreamError {
            switch streamError.code {
            case .userDeclined: return .userDeclined
            case .userStopped: return .userStopped
            default: break
            }
        }
        return .captureFailed(error.localizedDescription)
    }

    public var suspendsCapture: Bool {
        switch self {
        case .permissionDenied, .userDeclined, .userStopped: return true
        case .displayNotFound, .captureFailed: return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .permissionDenied, .userDeclined:
            return "Screen Recording access is unavailable."
        case .userStopped:
            return "Screen capture was stopped."
        case .displayNotFound:
            return "No active display found to capture."
        case .captureFailed(let message):
            return "Screen capture failed: \(message)"
        }
    }
}

public struct FrontmostWindowInfo: Codable, Sendable, Equatable {
    public var appName: String
    public var bundleIdentifier: String?
    public var pid: Int32
    public var windowTitle: String?
    public var windowID: UInt32?
    public var windowBounds: RectF?

    public init(
        appName: String,
        bundleIdentifier: String? = nil,
        pid: Int32,
        windowTitle: String? = nil,
        windowID: UInt32? = nil,
        windowBounds: RectF? = nil
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.pid = pid
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.windowBounds = windowBounds
    }
}

public struct ScreenCaptureResult: Sendable {
    public let image: SendableCGImage
    public let displayID: CGDirectDisplayID
    public let displayBounds: RectF
    public let displayScale: Double
    public let frontmostWindow: FrontmostWindowInfo?

    public var imageOriginPoints: CGPoint {
        CGPoint(x: displayBounds.x, y: displayBounds.y)
    }

    public init(
        image: SendableCGImage,
        displayID: CGDirectDisplayID,
        displayBounds: RectF,
        displayScale: Double,
        frontmostWindow: FrontmostWindowInfo?
    ) {
        self.image = image
        self.displayID = displayID
        self.displayBounds = displayBounds
        self.displayScale = displayScale
        self.frontmostWindow = frontmostWindow
    }
}

public enum ScreenCapture {
    private static let ignoredOwnerNames: Set<String> = [
        "Window Server",
        "Dock",
        "Control Center",
        "Notification Center",
        "SystemUIServer",
        "LookAway",
        "ScreenSaverEngine",
        "loginwindow",
        "Spotlight",
    ]

    private static let transientOverlayBundleFragments: [String] = [
        "lookaway",
        "com.apple.screensaver",
        "com.apple.loginwindow",
        "com.apple.usernotificationcenter",
        "com.apple.controlcenter",
        "com.apple.spotlight",
        "com.apple.systemuiserver",
        "com.apple.screencaptureui",
        "com.apple.dock",
    ]

    private static let transientOverlayAppNames: Set<String> = [
        "lookaway",
        "screensaverengine",
        "loginwindow",
        "control center",
        "notification center",
        "spotlight",
        "systemuiserver",
        "dock",
    ]

    /// Returns `true` when an activated process is a break/saver overlay (e.g. LookAway),
    /// a menu-bar `.accessory`/`.prohibited` utility, or an app with no targetable layer-0 window,
    /// so Reticle keeps its current target session anchored instead of hijacking onto an empty session.
    public static func isTransientOverlayOrNonRegularApp(
        pid: Int32,
        activationPolicy: NSApplication.ActivationPolicy?,
        bundleIdentifier: String?,
        appName: String?,
        onScreenLayerZeroWindows: [FrontmostWindowInfo]
    ) -> Bool {
        if let policy = activationPolicy, policy != .regular {
            return true
        }
        if let bundle = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !bundle.isEmpty,
           transientOverlayBundleFragments.contains(where: { bundle.contains($0) }) {
            return true
        }
        if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !name.isEmpty,
           transientOverlayAppNames.contains(name) {
            return true
        }
        let hasTargetableWindow = onScreenLayerZeroWindows.contains { win in
            guard win.pid == pid, let bounds = win.windowBounds else { return false }
            return bounds.width >= 80 && bounds.height >= 60
        }
        return !hasTargetableWindow
    }

    /// Returns layer-0 application windows in front-to-back z-order
    /// (CG top-left coordinates), excluding `excludingPID` (Reticle itself) and system chrome.
    public static func onScreenWindows(
        excludingPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        onScreenOnly: Bool = true
    ) -> [FrontmostWindowInfo] {
        windows(from: windowList(onScreenOnly: onScreenOnly), excludingPID: excludingPID)
    }

    static func windowList(onScreenOnly: Bool = true) -> [[String: Any]] {
        let options: CGWindowListOption = onScreenOnly
            ? [.optionOnScreenOnly, .excludeDesktopElements]
            : [.excludeDesktopElements]
        return CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    }

    static func activationSnapshot(excludingPID: Int32) -> ([FrontmostWindowInfo], PermissionStatus) {
        (windows(from: windowList(), excludingPID: excludingPID), PermissionManager.currentStatus())
    }

    private static func windows(from rawList: [[String: Any]], excludingPID: Int32) -> [FrontmostWindowInfo] {
        var candidates: [FrontmostWindowInfo] = []
        for entry in rawList {
            guard let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pidNum.int32Value
            if pid == excludingPID { continue }

            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }

            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            if ignoredOwnerNames.contains(ownerName) { continue }

            var bounds: RectF? = nil
            if let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               rect.width >= 20, rect.height >= 20 {
                bounds = RectF(cgRect: rect)
            } else {
                continue
            }

            let runningApp = NSRunningApplication(processIdentifier: pid)
            let appName = runningApp?.localizedName ?? (ownerName.isEmpty ? "Unknown" : ownerName)
            let bundleID = runningApp?.bundleIdentifier
            if transientOverlayAppNames.contains(ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ||
                transientOverlayAppNames.contains(appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                continue
            }
            if let lowerBundle = bundleID?.lowercased(),
               transientOverlayBundleFragments.contains(where: { lowerBundle.contains($0) }) {
                continue
            }
            let windowID = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            let windowTitle = entry[kCGWindowName as String] as? String

            let info = FrontmostWindowInfo(
                appName: appName,
                bundleIdentifier: bundleID,
                pid: pid,
                windowTitle: windowTitle,
                windowID: windowID,
                windowBounds: bounds
            )
            candidates.append(info)
        }
        return candidates
    }

    /// Queries on-screen windows via CoreGraphics (CG top-left coordinates),
    /// excluding `excludingPID` (Reticle itself) and system chrome.
    public static func frontmostWindowInfo(
        excludingPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        targetAppName: String? = nil,
        preferredPointCG: CGPoint? = nil
    ) -> FrontmostWindowInfo? {
        frontmostWindowInfo(
            in: onScreenWindows(excludingPID: excludingPID),
            excludingPID: excludingPID,
            targetAppName: targetAppName,
            preferredPointCG: preferredPointCG
        )
    }

    static func frontmostWindowInfo(
        in candidates: [FrontmostWindowInfo],
        excludingPID: Int32,
        targetAppName: String?,
        preferredPointCG: CGPoint?
    ) -> FrontmostWindowInfo? {
        if candidates.isEmpty {
            return fallbackFrontmostApp(excludingPID: excludingPID, targetAppName: targetAppName)
        }

        let normalizedTarget = targetAppName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let target = normalizedTarget, !target.isEmpty {
            if let onScreenMatch = findMatchingTargetWindow(in: candidates, normalizedTarget: target) {
                return onScreenMatch
            }
            let allSpaceWindows = onScreenWindows(excludingPID: excludingPID, onScreenOnly: false)
            if let crossSpaceMatch = findMatchingTargetWindow(in: allSpaceWindows, normalizedTarget: target) {
                return crossSpaceMatch
            }
            if let runningMatch = matchingRunningApp(excludingPID: excludingPID, normalizedTarget: target) {
                return runningMatch
            }
        }

        // 1. Topmost visible window directly under the cursor.
        if let preferredPointCG,
           let underCursor = candidates.first(where: {
               guard let bounds = $0.windowBounds, !bounds.isEmpty else { return false }
               return bounds.cgRect.contains(preferredPointCG)
           }) {
            return underCursor
        }

        // 2. Frontmost non-Reticle app window (preferring a window on the cursor's display).
        let cursorDisplayBounds = preferredPointCG.map { displayBounds(forCGPoint: $0).bounds }
        if let frontApp = NSWorkspace.shared.frontmostApplication,
           frontApp.processIdentifier != excludingPID {
            let frontCandidates = candidates.filter { $0.pid == frontApp.processIdentifier }
            if let cursorDisplayBounds,
               let onCursorDisplay = frontCandidates.first(where: {
                   guard let wb = $0.windowBounds, !wb.isEmpty else { return false }
                   return !wb.cgRect.intersection(cursorDisplayBounds.cgRect).isNull
               }) {
                return onCursorDisplay
            }
            if let anyFront = frontCandidates.first {
                return anyFront
            }
        }

        // 3. Any topmost candidate intersecting the cursor's display, then fallback.
        if let cursorDisplayBounds,
           let onCursorDisplay = candidates.first(where: {
               guard let wb = $0.windowBounds, !wb.isEmpty else { return false }
               return !wb.cgRect.intersection(cursorDisplayBounds.cgRect).isNull
           }) {
            return onCursorDisplay
        }

        return candidates.first ?? fallbackFrontmostApp(excludingPID: excludingPID, targetAppName: targetAppName)
    }

    public static func displayScale(for displayID: CGDirectDisplayID) -> Double {
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 {
            let scale = Double(mode.pixelWidth) / Double(mode.width)
            if scale >= 1.0 && scale.isFinite {
                return scale
            }
        }
        return 1.0
    }

    public static func displayBounds(forCGPoint point: CGPoint?) -> (id: CGDirectDisplayID, bounds: RectF, scale: Double) {
        let mainID = CGMainDisplayID()
        var displayID = mainID
        if let point {
            var matching = [CGDirectDisplayID](repeating: 0, count: 4)
            var count: UInt32 = 0
            if CGGetDisplaysWithPoint(point, 4, &matching, &count) == .success, count > 0 {
                displayID = matching[0]
            }
        }
        let rect = CGDisplayBounds(displayID)
        let scale = displayScale(for: displayID)
        return (displayID, RectF(cgRect: rect), scale)
    }

    public static func selectDisplayIndex(
        frames: [RectF],
        displayIDs: [CGDirectDisplayID],
        mainDisplayID: CGDirectDisplayID,
        cgPoint: CGPoint?,
        targetWindowBounds: RectF?,
        preferCursorDisplay: Bool
    ) -> Int? {
        guard !frames.isEmpty else { return nil }

        func indexForCursor() -> Int? {
            guard let cgPoint else { return nil }
            return frames.firstIndex { $0.cgRect.contains(cgPoint) }
        }

        func indexForWindow() -> Int? {
            guard let winBounds = targetWindowBounds, !winBounds.isEmpty else { return nil }
            let center = CGPoint(x: winBounds.x + winBounds.width / 2.0, y: winBounds.y + winBounds.height / 2.0)
            return frames.firstIndex { $0.cgRect.contains(center) }
        }

        if preferCursorDisplay {
            if let idx = indexForCursor() { return idx }
            if let idx = indexForWindow() { return idx }
        } else {
            if let idx = indexForWindow() { return idx }
            if let idx = indexForCursor() { return idx }
        }

        if let mainIdx = displayIDs.firstIndex(of: mainDisplayID), mainIdx < frames.count {
            return mainIdx
        }
        return 0
    }

    /// Keep source compatibility for clients that passed the old flag explicitly.
    /// A caller's cached permission snapshot cannot authorize a screen capture.
    @available(*, deprecated, message: "Omit checkPermission. Reticle always checks access before capture.")
    public static func captureDisplay(
        containingCGPoint cgPoint: CGPoint? = nil,
        targetWindow: FrontmostWindowInfo? = nil,
        excludingPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        checkPermission _: Bool,
        preferCursorDisplay: Bool = false
    ) async throws -> ScreenCaptureResult {
        try await captureDisplay(
            containingCGPoint: cgPoint, targetWindow: targetWindow,
            excludingPID: excludingPID, preferCursorDisplay: preferCursorDisplay
        )
    }

    /// Captures the display containing `targetWindow` or `cgPoint` using ScreenCaptureKit,
    /// explicitly excluding all windows owned by `excludingPID` (Reticle.app).
    public static func captureDisplay(
        containingCGPoint cgPoint: CGPoint? = nil,
        targetWindow: FrontmostWindowInfo? = nil,
        excludingPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        preferCursorDisplay: Bool = false
    ) async throws -> ScreenCaptureResult {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.permissionDenied }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        } catch {
            throw ScreenCaptureError.classify(error, preflightGranted: CGPreflightScreenCaptureAccess())
        }

        guard let display = selectDisplay(
            from: content.displays,
            cgPoint: cgPoint,
            targetWindow: targetWindow,
            preferCursorDisplay: preferCursorDisplay
        ) else {
            throw ScreenCaptureError.displayNotFound
        }

        let targetPID = targetWindow?.pid
        let excludedWindows = content.windows.filter { win in
            let ownerPID = win.owningApplication?.processID
            if ownerPID == excludingPID {
                return true
            }
            if let targetPID, ownerPID == targetPID {
                return false
            }
            return win.windowLayer > 0
        }
        let filter = SCContentFilter(
            display: display,
            excludingWindows: excludedWindows
        )
        if #available(macOS 14.2, *) {
            filter.includeMenuBar = false
        }

        let scale = displayScale(for: display.displayID)
        let config = SCStreamConfiguration()
        config.width = max(1, Int((Double(display.width) * scale).rounded()))
        config.height = max(1, Int((Double(display.height) * scale).rounded()))
        config.scalesToFit = false
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA

        // Enumerating windows suspended this task. Access may have changed.
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.permissionDenied }
        let cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            throw ScreenCaptureError.classify(error, preflightGranted: CGPreflightScreenCaptureAccess())
        }
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.permissionDenied }
        return ScreenCaptureResult(
            image: SendableCGImage(cgImage),
            displayID: display.displayID,
            displayBounds: RectF(cgRect: display.frame),
            displayScale: scale,
            frontmostWindow: targetWindow
        )
    }

    private static func selectDisplay(
        from displays: [SCDisplay],
        cgPoint: CGPoint?,
        targetWindow: FrontmostWindowInfo?,
        preferCursorDisplay: Bool
    ) -> SCDisplay? {
        let frames = displays.map { RectF(cgRect: $0.frame) }
        let ids = displays.map(\.displayID)
        guard let idx = selectDisplayIndex(
            frames: frames,
            displayIDs: ids,
            mainDisplayID: CGMainDisplayID(),
            cgPoint: cgPoint,
            targetWindowBounds: targetWindow?.windowBounds,
            preferCursorDisplay: preferCursorDisplay
        ) else {
            return nil
        }
        return displays[idx]
    }

    private static func findMatchingTargetWindow(
        in candidates: [FrontmostWindowInfo],
        normalizedTarget: String
    ) -> FrontmostWindowInfo? {
        if let exact = candidates.first(where: {
            $0.appName.lowercased() == normalizedTarget ||
            ($0.bundleIdentifier?.lowercased() == normalizedTarget)
        }) {
            return exact
        }
        return candidates.first(where: {
            $0.appName.lowercased().contains(normalizedTarget) ||
            ($0.bundleIdentifier?.lowercased().contains(normalizedTarget) ?? false) ||
            ($0.windowTitle?.lowercased().contains(normalizedTarget) ?? false)
        })
    }

    private static func matchingRunningApp(
        excludingPID: Int32,
        normalizedTarget: String
    ) -> FrontmostWindowInfo? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != excludingPID }
        if let exact = apps.first(where: {
            ($0.localizedName?.lowercased() == normalizedTarget) ||
            ($0.bundleIdentifier?.lowercased() == normalizedTarget)
        }) {
            let name = exact.localizedName ?? ""
            return FrontmostWindowInfo(
                appName: name.isEmpty ? "Unknown" : name,
                bundleIdentifier: exact.bundleIdentifier,
                pid: exact.processIdentifier
            )
        }
        if let partial = apps.first(where: {
            ($0.localizedName?.lowercased().contains(normalizedTarget) ?? false) ||
            ($0.bundleIdentifier?.lowercased().contains(normalizedTarget) ?? false)
        }) {
            let name = partial.localizedName ?? ""
            return FrontmostWindowInfo(
                appName: name.isEmpty ? "Unknown" : name,
                bundleIdentifier: partial.bundleIdentifier,
                pid: partial.processIdentifier
            )
        }
        return nil
    }

    private static func fallbackFrontmostApp(
        excludingPID: Int32,
        targetAppName: String?
    ) -> FrontmostWindowInfo? {
        if let targetAppName, !targetAppName.isEmpty {
            let lowered = targetAppName.lowercased()
            for app in NSWorkspace.shared.runningApplications {
                guard app.processIdentifier != excludingPID else { continue }
                let name = app.localizedName ?? ""
                let bundle = app.bundleIdentifier ?? ""
                if name.lowercased().contains(lowered) || bundle.lowercased().contains(lowered) {
                    return FrontmostWindowInfo(
                        appName: name.isEmpty ? "Unknown" : name,
                        bundleIdentifier: app.bundleIdentifier,
                        pid: app.processIdentifier
                    )
                }
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != excludingPID {
            return FrontmostWindowInfo(
                appName: front.localizedName ?? "Unknown",
                bundleIdentifier: front.bundleIdentifier,
                pid: front.processIdentifier
            )
        }
        return nil
    }
}
