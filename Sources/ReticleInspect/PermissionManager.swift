import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import Security

/// Limit each optional system probe to one outstanding request, even after a timeout.
/// A task group would wait for an uncooperative callback before leaving its scope.
struct BoundedProbe<Value: Sendable>: Sendable {
    private let running = OSAllocatedUnfairLock(initialState: false)

    func run(
        timeoutSeconds: TimeInterval,
        start: @escaping @Sendable (@escaping @Sendable (Value) -> Void) -> Void
    ) async -> Value? {
        guard !Task.isCancelled, timeoutSeconds > 0, timeoutSeconds.isFinite,
              running.withLock({ busy in
                  guard !busy else { return false }
                  busy = true
                  return true
              }) else { return nil }

        let deadline = DispatchTime.now() + timeoutSeconds
        let (stream, reply) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let queue = DispatchQueue.global(qos: .userInitiated)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: deadline)
        timer.setEventHandler { reply.finish() }
        timer.resume()
        defer {
            timer.cancel()
            reply.finish()
        }

        queue.async {
            start { value in
                // Only the system callback releases the slot. Late replies belong to this
                // invocation's stream and can never supply a subsequent request's result.
                running.withLock { $0 = false }
                if DispatchTime.now() < deadline {
                    reply.yield(value)
                }
                reply.finish()
            }
        }
        var iterator = stream.makeAsyncIterator()
        let value = await iterator.next()
        return Task.isCancelled ? nil : value
    }
}

public enum PermissionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case screenRecording
    case accessibility
}

public struct PermissionStatus: Codable, Sendable, Equatable {
    public let screenRecording: Bool
    public let accessibility: Bool

    public var canInspectAX: Bool { accessibility }
    public var canCaptureScreen: Bool { screenRecording }
    public var allGranted: Bool { screenRecording && accessibility }
    public var hasAnyCapability: Bool { screenRecording || accessibility }

    public init(screenRecording: Bool, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }
}

public struct CodeSigningInfo: Codable, Sendable, Equatable {
    public let bundlePath: String
    public let bundleIdentifier: String
    public let teamIdentifier: String?
    public let signingAuthority: String?
    public let cdHashShort: String?
    public let isAdHoc: Bool

    public init(
        bundlePath: String,
        bundleIdentifier: String,
        teamIdentifier: String? = nil,
        signingAuthority: String? = nil,
        cdHashShort: String? = nil,
        isAdHoc: Bool
    ) {
        self.bundlePath = bundlePath
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.signingAuthority = signingAuthority
        self.cdHashShort = cdHashShort
        self.isAdHoc = isAdHoc
    }

    public var summaryLabel: String {
        if !isAdHoc {
            if let signingAuthority { return signingAuthority }
            return teamIdentifier.map { "Signed · \($0)" } ?? "Signed"
        }
        return "Ad-hoc · resets on rebuild"
    }
}

public enum PermissionManager {
    public static let defaultBundleIdentifier = "dev.reticle.Reticle.development"

    public static let screenCaptureSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    )!
    public static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    /// Checking setup must never request consent or start a capture. Window
    /// titles can be visible without screen access, and cached grants can expire.
    public static func currentStatus() -> PermissionStatus {
        PermissionStatus(
            screenRecording: CGPreflightScreenCaptureAccess(),
            accessibility: AXIsProcessTrusted()
        )
    }

    public static func settingsURL(for kind: PermissionKind) -> URL {
        switch kind {
        case .screenRecording:
            return screenCaptureSettingsURL
        case .accessibility:
            return accessibilitySettingsURL
        }
    }

    @MainActor
    @discardableResult
    public static func openSystemSettings(for kind: PermissionKind) -> Bool {
        NSWorkspace.shared.open(settingsURL(for: kind))
    }

    public static func sanitizeBundleIdentifier(_ raw: String?) -> String {
        guard let raw else { return defaultBundleIdentifier }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultBundleIdentifier }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return defaultBundleIdentifier
        }
        return trimmed
    }

    public static func tccResetCommand(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        let id = sanitizeBundleIdentifier(bundleIdentifier)
        return "tccutil reset ScreenCapture \(id) && tccutil reset Accessibility \(id)"
    }

    public static func currentCodeSigningInfo() -> CodeSigningInfo {
        let bundlePath = Bundle.main.bundlePath
        let bundleID = sanitizeBundleIdentifier(Bundle.main.bundleIdentifier)

        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode else {
            return CodeSigningInfo(bundlePath: bundlePath, bundleIdentifier: bundleID, isAdHoc: true)
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            return CodeSigningInfo(bundlePath: bundlePath, bundleIdentifier: bundleID, isAdHoc: true)
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
        guard SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return CodeSigningInfo(bundlePath: bundlePath, bundleIdentifier: bundleID, isAdHoc: true)
        }

        let resolvedID = sanitizeBundleIdentifier((info[kSecCodeInfoIdentifier as String] as? String) ?? bundleID)
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let csFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let adHocBit: UInt32 = 0x0002

        var authority: String?
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certs.first,
           let summary = SecCertificateCopySubjectSummary(leaf) as String? {
            authority = summary
        }

        var cdHashShort: String?
        if let uniqueData = info[kSecCodeInfoUnique as String] as? Data, !uniqueData.isEmpty {
            cdHashShort = uniqueData.prefix(8).map { String(format: "%02x", $0) }.joined()
        }

        let isAdHoc = ((csFlags & adHocBit) != 0) || (teamID?.isEmpty ?? true)
        return CodeSigningInfo(
            bundlePath: bundlePath,
            bundleIdentifier: resolvedID,
            teamIdentifier: teamID,
            signingAuthority: authority,
            cdHashShort: cdHashShort,
            isAdHoc: isAdHoc
        )
    }

    @MainActor
    public static func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}
