import ApplicationServices
import CoreGraphics
import Foundation
import os
import ReticleCore

public protocol SimulatorCommandProviding: Sendable {
    func listBootedDevicesJSON() async throws -> Data
}

public protocol SimulatorAXProviding: Sendable {
    func detectViewportScreenRect(pid: Int32, windowBounds: RectF?) -> RectF?
}

public enum SimulatorInspectorError: Error, LocalizedError, Sendable, Equatable {
    case simctlUnavailable(String)
    case timedOut
    case invalidOutput

    public var errorDescription: String? {
        switch self {
        case .simctlUnavailable(let msg):
            return "simctl unavailable: \(msg)"
        case .timedOut:
            return "simctl command timed out."
        case .invalidOutput:
            return "Failed to decode simctl JSON output."
        }
    }
}

public struct SimctlBootedDevice: Codable, Sendable, Equatable {
    public let udid: String
    public let name: String
    public let runtime: String
    public let state: String

    public init(udid: String, name: String, runtime: String, state: String = "Booted") {
        self.udid = udid
        self.name = name
        self.runtime = runtime
        self.state = state
    }
}

public struct SimulatorEdgeInsets: Sendable, Equatable {
    public var top: Double
    public var left: Double
    public var bottom: Double
    public var right: Double

    public init(top: Double, left: Double, bottom: Double, right: Double) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }
}

public enum SimulatorLayoutMode: Sendable, Equatable {
    case bezelOff(titleBarHeight: Double)
    case bezelOn(insets: SimulatorEdgeInsets)
    case explicitViewportInWindow(RectF)
}

public final class ProcessSimulatorCommandProvider: SimulatorCommandProviding, Sendable {
    public static let defaultTimeoutSeconds: TimeInterval = 0.250
    public static let defaultCacheTTL: TimeInterval = 5.0

    private struct CacheState: Sendable {
        var data: Data?
        var cachedAt: Date?
    }

    private let timeoutSeconds: TimeInterval
    private let cacheTTL: TimeInterval
    private let cacheLock = OSAllocatedUnfairLock(initialState: CacheState())

    public init(
        timeoutSeconds: TimeInterval = ProcessSimulatorCommandProvider.defaultTimeoutSeconds,
        cacheTTL: TimeInterval = ProcessSimulatorCommandProvider.defaultCacheTTL
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.cacheTTL = cacheTTL
    }

    public func listBootedDevicesJSON() async throws -> Data {
        if let hit = cacheLock.withLock({ state -> Data? in
            guard let data = state.data,
                  let cachedAt = state.cachedAt,
                  Date().timeIntervalSince(cachedAt) < cacheTTL else {
                return nil
            }
            return data
        }) {
            return hit
        }

        let data = try await runSimctl(timeoutSeconds: timeoutSeconds)
        cacheLock.withLock { state in
            state.data = data
            state.cachedAt = Date()
        }
        return data
    }

    private func runSimctl(timeoutSeconds: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                process.arguments = ["simctl", "list", "devices", "booted", "-j"]

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let completionLock = NSLock()
                var resumed = false

                func finish(_ result: Result<Data, Error>) {
                    completionLock.lock()
                    defer { completionLock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }

                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    if process.isRunning {
                        process.terminate()
                    }
                    finish(.failure(SimulatorInspectorError.timedOut))
                }
                timer.resume()

                do {
                    try process.run()
                } catch {
                    timer.cancel()
                    finish(.failure(SimulatorInspectorError.simctlUnavailable(error.localizedDescription)))
                    return
                }

                process.waitUntilExit()
                timer.cancel()

                if process.terminationStatus != 0 {
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let errMsg = String(data: errData, encoding: .utf8) ?? "exit \(process.terminationStatus)"
                    finish(.failure(SimulatorInspectorError.simctlUnavailable(errMsg.trimmingCharacters(in: .whitespacesAndNewlines))))
                    return
                }

                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                finish(.success(outData))
            }
        }
    }
}

public struct DefaultSimulatorAXProvider: SimulatorAXProviding {
    public init() {}

    public func detectViewportScreenRect(pid: Int32, windowBounds: RectF?) -> RectF? {
        guard AXIsProcessTrusted() else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXInspector.configureMessagingTimeout(appElement)
        var focusedWindowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
              let winCF = focusedWindowRef,
              CFGetTypeID(winCF) == AXUIElementGetTypeID() else {
            return nil
        }
        let windowEl = unsafeDowncast(winCF, to: AXUIElement.self)
        let windowSnap = AXInspector.snapshotNode(windowEl)
        let resolvedWinBounds = (!windowSnap.frame.isEmpty ? windowSnap.frame : nil) ?? windowBounds
        guard let resolvedWinBounds, !resolvedWinBounds.isEmpty else {
            return nil
        }

        // Look for the simulated iOS screen container inside the Simulator AXWindow.
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(windowEl, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let rawChildren = childrenRef as? [AnyObject] else {
            return nil
        }

        var bestCandidate: RectF?
        for item in rawChildren {
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { continue }
            let child = unsafeDowncast(item, to: AXUIElement.self)
            let snap = AXInspector.snapshotNode(child)
            guard !snap.frame.isEmpty else { continue }
            // Skip toolbar/titlebar buttons; look for large content group / scroll area inside window.
            let isLargeCanvas = snap.frame.width > resolvedWinBounds.width * 0.5 &&
                snap.frame.height > resolvedWinBounds.height * 0.5
            if isLargeCanvas && (snap.role == "AXGroup" || snap.role == "AXScrollArea" || snap.role == "AXLayoutArea") {
                if let existing = bestCandidate {
                    if snap.frame.width * snap.frame.height < existing.width * existing.height {
                        bestCandidate = snap.frame
                    }
                } else {
                    bestCandidate = snap.frame
                }
            }
        }
        return bestCandidate
    }
}

public final class SimulatorInspector: Sendable {
    public static let simulatorBundleID = "com.apple.iphonesimulator"
    public static let defaultTitleBarHeight: Double = 28.0
    public static let defaultBezelInsets = SimulatorEdgeInsets(top: 52.0, left: 22.0, bottom: 24.0, right: 22.0)

    private let commandProvider: any SimulatorCommandProviding
    private let axProvider: any SimulatorAXProviding

    public init(
        commandProvider: any SimulatorCommandProviding = ProcessSimulatorCommandProvider(),
        axProvider: any SimulatorAXProviding = DefaultSimulatorAXProvider()
    ) {
        self.commandProvider = commandProvider
        self.axProvider = axProvider
    }

    public static func isSimulatorApp(bundleIdentifier: String?) -> Bool {
        bundleIdentifier?.lowercased() == simulatorBundleID
    }

    public func inspectContext(
        windowTitle: String?,
        windowBounds: RectF?,
        pid: Int32?,
        layoutMode: SimulatorLayoutMode? = nil
    ) async -> SimulatorMeta? {
        let parsedTitle = Self.parseWindowTitle(windowTitle)
        let bootedDevices = await fetchBootedDevicesSafe()

        let matched = Self.matchBootedDevice(
            parsedTitle: parsedTitle,
            bootedDevices: bootedDevices
        )

        let udid = matched?.udid ?? "unknown"
        let deviceName = matched?.name ?? parsedTitle?.deviceName ?? "iOS Simulator"
        let runtime = matched?.runtime ?? parsedTitle?.runtime ?? "iOS"

        let detectedViewport = pid.flatMap { axProvider.detectViewportScreenRect(pid: $0, windowBounds: windowBounds) }
        let screenBoundsInWindow = Self.computeScreenBoundsInWindow(
            windowBounds: windowBounds,
            detectedViewportScreenRect: detectedViewport,
            layoutMode: layoutMode
        )

        return SimulatorMeta(
            udid: udid,
            deviceName: deviceName,
            runtime: runtime,
            screenBoundsInWindow: screenBoundsInWindow
        )
    }

    public func normalizeElement(
        _ element: TargetElementMeta,
        windowBounds: RectF?,
        simulatorMeta: SimulatorMeta?
    ) -> TargetElementMeta {
        var copy = element
        let winRel = copy.windowRelativeRect ?? AXInspector.relativeRect(copy.screenRect, in: windowBounds)
        copy.windowRelativeRect = winRel
        if let winRel,
           let screenBounds = simulatorMeta?.screenBoundsInWindow {
            copy.deviceNormalizedRect = Self.deviceNormalizedRect(
                windowRelativeElementRect: winRel,
                screenBoundsInWindow: screenBounds
            )
        }
        return copy
    }

    // MARK: - Pure Parsing & Geometry Math

    public static func parseWindowTitle(_ title: String?) -> (deviceName: String, runtime: String?)? {
        guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }

        // Standard Simulator title: "iPhone 16 Pro — iOS 18.2" or "iPhone 16 Pro - iOS 18.2"
        for separator in [" — ", " – ", " - "] {
            if let range = raw.range(of: separator) {
                let name = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rt = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    return (name, rt.isEmpty ? nil : rt)
                }
            }
        }

        // Fallback format: "iPhone 16 Pro (iOS 18.2)"
        if let openParen = raw.lastIndex(of: "("),
           let closeParen = raw.lastIndex(of: ")"),
           openParen < closeParen {
            let name = String(raw[..<openParen]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rt = String(raw[raw.index(after: openParen)..<closeParen]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return (name, rt.isEmpty ? nil : rt)
            }
        }

        return (raw, nil)
    }

    public static func parseBootedDevices(from jsonData: Data) throws -> [SimctlBootedDevice] {
        struct RawSimctlPayload: Decodable {
            struct RawDevice: Decodable {
                let udid: String
                let name: String
                let state: String?
                let isAvailable: Bool?
            }
            let devices: [String: [RawDevice]]
        }

        let payload: RawSimctlPayload
        do {
            payload = try JSONDecoder().decode(RawSimctlPayload.self, from: jsonData)
        } catch {
            throw SimulatorInspectorError.invalidOutput
        }

        var results: [SimctlBootedDevice] = []
        for (runtimeKey, devices) in payload.devices {
            let humanRuntime = formatRuntimeIdentifier(runtimeKey)
            for dev in devices {
                let state = dev.state ?? "Booted"
                if state.lowercased() == "booted" {
                    results.append(SimctlBootedDevice(
                        udid: dev.udid,
                        name: dev.name,
                        runtime: humanRuntime,
                        state: state
                    ))
                }
            }
        }
        return results.sorted { $0.name < $1.name }
    }

    public static func formatRuntimeIdentifier(_ raw: String) -> String {
        // Example: "com.apple.CoreSimulator.SimRuntime.iOS-18-2" -> "iOS 18.2"
        let suffix = raw.components(separatedBy: ".SimRuntime.").last ?? raw
        let parts = suffix.split(separator: "-").map(String.init)
        guard let os = parts.first, parts.count >= 2 else {
            return suffix
        }
        let version = parts.dropFirst().joined(separator: ".")
        return "\(os) \(version)"
    }

    public static func matchBootedDevice(
        parsedTitle: (deviceName: String, runtime: String?)?,
        bootedDevices: [SimctlBootedDevice]
    ) -> SimctlBootedDevice? {
        guard !bootedDevices.isEmpty else { return nil }
        if let parsedTitle {
            let targetName = parsedTitle.deviceName.lowercased()
            let targetRuntime = parsedTitle.runtime?.lowercased()

            if let exactBoth = bootedDevices.first(where: {
                $0.name.lowercased() == targetName &&
                (targetRuntime == nil || $0.runtime.lowercased() == targetRuntime)
            }) {
                return exactBoth
            }
            if let exactName = bootedDevices.first(where: { $0.name.lowercased() == targetName }) {
                return exactName
            }
            if let partial = bootedDevices.first(where: { $0.name.lowercased().contains(targetName) }) {
                return partial
            }
        }
        return bootedDevices.count == 1 ? bootedDevices.first : nil
    }

    public static func computeScreenBoundsInWindow(
        windowBounds: RectF?,
        detectedViewportScreenRect: RectF? = nil,
        layoutMode: SimulatorLayoutMode? = nil
    ) -> RectF? {
        guard let windowBounds, windowBounds.width > 0, windowBounds.height > 0 else {
            return nil
        }

        if case .explicitViewportInWindow(let explicit) = layoutMode, !explicit.isEmpty {
            return explicit
        }

        if let detectedViewportScreenRect,
           !detectedViewportScreenRect.isEmpty,
           let rel = AXInspector.relativeRect(detectedViewportScreenRect, in: windowBounds),
           rel.width > 0, rel.height > 0 {
            return rel
        }

        switch layoutMode {
        case .bezelOff(let titleBarHeight):
            let clampedTop = min(max(0, titleBarHeight), max(0, windowBounds.height - 1))
            return RectF(
                x: 0,
                y: clampedTop,
                width: windowBounds.width,
                height: max(1, windowBounds.height - clampedTop)
            )
        case .bezelOn(let insets):
            let x = max(0, insets.left)
            let y = max(0, insets.top)
            let w = max(1, windowBounds.width - insets.left - insets.right)
            let h = max(1, windowBounds.height - insets.top - insets.bottom)
            return RectF(x: x, y: y, width: w, height: h)
        case .explicitViewportInWindow(let explicit):
            return explicit
        case nil:
            // Default to bezel-off title bar subtraction if no AX canvas was detected.
            let titleH = min(defaultTitleBarHeight, max(0, windowBounds.height - 1))
            return RectF(
                x: 0,
                y: titleH,
                width: windowBounds.width,
                height: max(1, windowBounds.height - titleH)
            )
        }
    }

    public static func deviceNormalizedRect(
        windowRelativeElementRect winRel: RectF,
        screenBoundsInWindow: RectF
    ) -> RectF? {
        guard screenBoundsInWindow.width > 0, screenBoundsInWindow.height > 0 else {
            return nil
        }
        return RectF(
            x: (winRel.x - screenBoundsInWindow.x) / screenBoundsInWindow.width,
            y: (winRel.y - screenBoundsInWindow.y) / screenBoundsInWindow.height,
            width: winRel.width / screenBoundsInWindow.width,
            height: winRel.height / screenBoundsInWindow.height
        )
    }

    private func fetchBootedDevicesSafe() async -> [SimctlBootedDevice] {
        do {
            let data = try await commandProvider.listBootedDevicesJSON()
            return try Self.parseBootedDevices(from: data)
        } catch {
            return []
        }
    }
}
