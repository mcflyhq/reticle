import CoreGraphics
import CryptoKit
import Foundation
import os

// MARK: - Constants & JSON Helpers

public enum ReticleConstants {
    public static let darwinStoreChangedNotification = "dev.reticle.development.store.changed"
    public static let redactedSecureFieldValue = "[REDACTED: secure field]"
    public static let defaultRetentionDays: Double = 14.0
    public static let defaultClipTTLHours: Double = 24.0
    public static let defaultClipDir = "/tmp/reticle-dev-clips"
    public static let storeSchemaVersion = 1
}

public enum ReticleJSON {
    // Keep the store's original millisecond rounding. ISO8601FormatStyle.format
    // truncates and can turn a previously persisted .123 into .122.
    private static let fractional = OSAllocatedUnfairLock(uncheckedState: {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }())
    private static let standard = OSAllocatedUnfairLock(uncheckedState: {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }())
    private static let timestampReader = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    /// Preserve the persisted value when the only difference is the precision
    /// lost on the wire. Only close, unequal timestamps need formatting.
    static func matchingTimestamp(_ value: Date, stored: Date) -> Date {
        guard value != stored, abs(value.timeIntervalSince(stored)) < 0.001 else { return value }
        return fractional.withLock {
            $0.string(from: value) == $0.string(from: stored) ? stored : value
        }
    }

    public static func makeEncoder(prettyPrinted: Bool = true) -> JSONEncoder {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys]
        if prettyPrinted {
            formatting.insert(.prettyPrinted)
        }
        encoder.outputFormatting = formatting
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(fractional.withLock { $0.string(from: date) })
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                // Fast path for our own YYYY-MM-DDTHH:MM:SS.sssZ records. Normalize
                // to the same Date as the legacy parser for equality across clients.
                if str.utf8.count == 24, str.hasSuffix("Z"),
                   let date = try? timestampReader.parse(str),
                   fractional.withLock({ $0.string(from: date) }) == str {
                    return Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
                }
                if let date = fractional.withLock({ $0.date(from: str) }) ?? standard.withLock({ $0.date(from: str) }) {
                    return date
                }
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO8601 date string: \(str)"
                )
            }
            if let epoch = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: epoch)
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO8601 string or numeric timestamp"
            )
        }
        return decoder
    }
}

// MARK: - Core Enums

public enum SurfaceKind: String, Codable, Sendable, Equatable, CaseIterable {
    case nativeMacOS = "native_macos"
    case iosSimulator = "ios_simulator"
    case webBrowser = "web_browser"
    case regionOnly = "region_only"
}

public enum AnnotationKind: String, Codable, Sendable, Equatable, CaseIterable {
    case element       // Single targeted AX/DOM element
    case multiElement  // Cmd+Click or marquee multi-select
    case region        // Arbitrary bounding rect / placement / rearrange
    case textSelection // Highlighted or OCR-extracted text quote
}

public enum LayoutIntent: String, Codable, Sendable, Equatable, CaseIterable {
    case feedback      // General visual/functional note (default)
    case placement     // Propose placing/adding element in region
    case rearrange     // Spatial layout/alignment change
}

public enum AnnotationIntent: String, Codable, Sendable, Equatable, CaseIterable {
    case bug
    case change
    case question
    case layout
    case copy
}

public enum AnnotationSeverity: String, Codable, Sendable, Equatable, CaseIterable {
    case blocking
    case important
    case minor
}

public enum AnnotationStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case pending
    case acknowledged
    case resolved
    case dismissed
}

public enum OutputVerbosity: String, Codable, Sendable, Equatable, CaseIterable {
    case compact
    case standard
    case detailed
    case forensic
}

public enum MarkerColor: String, Codable, Sendable, Equatable, CaseIterable {
    case blue
    case crimson
    case violet
    case amber
    case obsidian

    public var displayName: String {
        switch self {
        case .blue: return "Signal Blue"
        case .crimson: return "Crimson"
        case .violet: return "Violet"
        case .amber: return "Amber"
        case .obsidian: return "Obsidian"
        }
    }

    /// High-contrast solid sRGB fill for numbered pin badges (all presets >= 4.5:1 against white text).
    public var badgeRGB: (r: Double, g: Double, b: Double) {
        switch self {
        case .blue: return (11.0 / 255.0, 99.0 / 255.0, 220.0 / 255.0)
        case .crimson: return (212.0 / 255.0, 46.0 / 255.0, 66.0 / 255.0)
        case .violet: return (109.0 / 255.0, 40.0 / 255.0, 217.0 / 255.0)
        case .amber: return (180.0 / 255.0, 83.0 / 255.0, 9.0 / 255.0)
        case .obsidian: return (24.0 / 255.0, 24.0 / 255.0, 27.0 / 255.0)
        }
    }

    /// Crisp sRGB stroke color for highlight outlines and rearrange arrows.
    public var strokeRGB: (r: Double, g: Double, b: Double) {
        switch self {
        case .blue: return (14.0 / 255.0, 143.0 / 255.0, 255.0 / 255.0)
        case .crimson: return (235.0 / 255.0, 64.0 / 255.0, 84.0 / 255.0)
        case .violet: return (139.0 / 255.0, 92.0 / 255.0, 246.0 / 255.0)
        case .amber: return (217.0 / 255.0, 119.0 / 255.0, 6.0 / 255.0)
        case .obsidian: return (228.0 / 255.0, 230.0 / 255.0, 235.0 / 255.0)
        }
    }

    /// sRGB tint used for text-selection highlighter bands (falls back to Signal Blue for Obsidian so bands remain visible on dark and light text).
    public var textHighlightRGB: (r: Double, g: Double, b: Double) {
        self == .obsidian ? Self.blue.strokeRGB : strokeRGB
    }

    /// WCAG 2.1 relative luminance of `badgeRGB`.
    public var relativeLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? (channel / 12.92) : pow((channel + 0.055) / 1.055, 2.4)
        }
        let rgb = badgeRGB
        return 0.2126 * linearize(rgb.r) + 0.7152 * linearize(rgb.g) + 0.0722 * linearize(rgb.b)
    }

    /// WCAG 2.1 contrast ratio of pure white (`#FFFFFF`) text over `badgeRGB`.
    public var contrastRatioWithWhite: Double {
        (1.0 + 0.05) / (relativeLuminance + 0.05)
    }
}

// MARK: - Geometry & Target Context

public struct PointF: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double

    public static let zero = PointF(x: 0, y: 0)

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(cgPoint: CGPoint) {
        self.x = Double(cgPoint.x)
        self.y = Double(cgPoint.y)
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public struct RectF: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public static let zero = RectF(x: 0, y: 0, width: 0, height: 0)

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(cgRect: CGRect) {
        self.x = Double(cgRect.origin.x)
        self.y = Double(cgRect.origin.y)
        self.width = Double(cgRect.size.width)
        self.height = Double(cgRect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var isEmpty: Bool {
        width <= 0 || height <= 0
    }

    public func union(_ other: RectF) -> RectF {
        if isEmpty { return other }
        if other.isEmpty { return self }
        let minX = min(x, other.x)
        let minY = min(y, other.y)
        let maxX = max(x + width, other.x + other.width)
        let maxY = max(y + height, other.y + other.height)
        return RectF(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

public struct TargetElementMeta: Codable, Sendable, Equatable {
    public var role: String?                 // e.g. "AXButton", "button"
    public var subrole: String?
    public var identifier: String?           // AXIdentifier or DOM id / testID
    public var title: String?
    public var label: String?                // AXDescription / aria-label
    public var valuePreview: String?         // Truncated <= 200 chars; "[REDACTED: secure field]" for AXSecureTextField
    public var cssSelector: String?          // From AXDOMIdentifier/AXDOMClassList or CDP
    public var domClasses: [String]?
    public var componentStack: [String]?     // e.g. ["App", "Header", "RefreshButton"] (when web bridge active)
    public var sourceLocation: String?       // e.g. "src/Header.tsx:42" (when web bridge active)
    public var computedStyles: [String: String]? // Populated when available / forensic mode
    public var hierarchyPath: [String]       // Up to 8 ancestor labels
    public var screenRect: RectF             // Global macOS screen points (top-left origin normalized)
    public var windowRelativeRect: RectF?    // Relative to target window top-left
    public var deviceNormalizedRect: RectF?  // Relative to iOS Simulator device screen (0..1 or device pts)

    public init(
        role: String? = nil,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        label: String? = nil,
        valuePreview: String? = nil,
        cssSelector: String? = nil,
        domClasses: [String]? = nil,
        componentStack: [String]? = nil,
        sourceLocation: String? = nil,
        computedStyles: [String: String]? = nil,
        hierarchyPath: [String] = [],
        screenRect: RectF = .zero,
        windowRelativeRect: RectF? = nil,
        deviceNormalizedRect: RectF? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.label = label
        self.valuePreview = valuePreview
        self.cssSelector = cssSelector
        self.domClasses = domClasses
        self.componentStack = componentStack
        self.sourceLocation = sourceLocation
        self.computedStyles = computedStyles
        self.hierarchyPath = hierarchyPath
        self.screenRect = screenRect
        self.windowRelativeRect = windowRelativeRect
        self.deviceNormalizedRect = deviceNormalizedRect
    }
}

public struct SimulatorMeta: Codable, Sendable, Equatable {
    public var udid: String
    public var deviceName: String            // e.g. "iPhone 16 Pro"
    public var runtime: String               // e.g. "iOS 18.2"
    public var screenBoundsInWindow: RectF?

    public init(
        udid: String,
        deviceName: String,
        runtime: String,
        screenBoundsInWindow: RectF? = nil
    ) {
        self.udid = udid
        self.deviceName = deviceName
        self.runtime = runtime
        self.screenBoundsInWindow = screenBoundsInWindow
    }
}

public struct WebPageMeta: Codable, Sendable, Equatable {
    public var url: String?                  // e.g. "http://localhost:3000/dashboard" or "https://example.com"
    public var pageTitle: String?
    public var browserBundleID: String?
    public var cdpConnected: Bool

    public init(
        url: String? = nil,
        pageTitle: String? = nil,
        browserBundleID: String? = nil,
        cdpConnected: Bool = false
    ) {
        self.url = url
        self.pageTitle = pageTitle
        self.browserBundleID = browserBundleID
        self.cdpConnected = cdpConnected
    }
}

public struct CaptureFrame: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var rawImagePath: String?
    public var compositeImagePath: String?
    public var compositeClipId: Int? = nil
    public var compositeFingerprint: String? = nil
    public var imageOriginPoints: PointF
    public var displayScale: Double
    public var windowBounds: RectF?
    public var webAreaFrame: RectF?
    public var compositeCropBounds: RectF? = nil
    public var url: String?
    public var pageTitle: String?
    public var windowTitle: String?
    public var viewContext: String?
    public var contentHash: String?
    public var capturedAt: Date

    public init(
        id: String,
        rawImagePath: String? = nil,
        compositeImagePath: String? = nil,
        compositeClipId: Int? = nil,
        compositeFingerprint: String? = nil,
        imageOriginPoints: PointF = .zero,
        displayScale: Double = 2.0,
        windowBounds: RectF? = nil,
        webAreaFrame: RectF? = nil,
        compositeCropBounds: RectF? = nil,
        url: String? = nil,
        pageTitle: String? = nil,
        windowTitle: String? = nil,
        viewContext: String? = nil,
        contentHash: String? = nil,
        capturedAt: Date = Date()
    ) {
        self.id = id
        self.rawImagePath = rawImagePath
        self.compositeImagePath = compositeImagePath
        self.compositeClipId = compositeClipId
        self.compositeFingerprint = compositeFingerprint
        self.imageOriginPoints = imageOriginPoints
        self.displayScale = displayScale
        self.windowBounds = windowBounds
        self.webAreaFrame = webAreaFrame
        self.compositeCropBounds = compositeCropBounds
        self.url = url
        self.pageTitle = pageTitle
        self.windowTitle = windowTitle
        self.viewContext = viewContext
        self.contentHash = contentHash
        self.capturedAt = capturedAt
    }

    public static func makeCompositeFingerprint(
        annotations: [Annotation],
        markerColor: MarkerColor,
        windowBounds: RectF?,
        webAreaFrame: RectF?
    ) -> String {
        func fmtRect(_ rect: RectF?) -> String {
            guard let r = rect else { return "-" }
            return "\(Int((r.x * 10).rounded())),\(Int((r.y * 10).rounded())),\(Int((r.width * 10).rounded())),\(Int((r.height * 10).rounded()))"
        }

        let sorted = annotations.sorted { lhs, rhs in
            if lhs.pinNumber != rhs.pinNumber {
                return lhs.pinNumber < rhs.pinNumber
            }
            return lhs.id < rhs.id
        }

        var parts: [String] = [
            "v1",
            markerColor.rawValue,
            fmtRect(windowBounds),
            fmtRect(webAreaFrame),
        ]
        parts.reserveCapacity(4 + sorted.count)
        for ann in sorted {
            let needsClar = ann.status == .acknowledged && ann.thread.last?.needsClarification == true
            let lines = (ann.textLineBounds ?? []).map { fmtRect($0) }.joined(separator: ";")
            let targets = ann.targets.map { fmtRect($0.screenRect) }.joined(separator: ";")
            parts.append(
                "\(ann.id)|\(ann.pinNumber)|\(ann.kind.rawValue)|\(ann.layoutIntent.rawValue)|\(ann.status.rawValue)|\(needsClar ? 1 : 0)|\(fmtRect(ann.bounds))|\(fmtRect(ann.proposedBounds))|\(lines)|\(targets)"
            )
        }
        let payload = parts.joined(separator: "\n")
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct TargetSurfaceContext: Codable, Sendable, Equatable {
    public var surfaceKind: SurfaceKind
    public var appName: String
    public var bundleIdentifier: String?
    public var pid: Int32?
    public var windowTitle: String?
    public var viewContext: String?
    public var windowID: UInt32?
    public var windowBounds: RectF?
    public var displayScale: Double          // Backing scale factor (e.g. 2.0)
    public var simulator: SimulatorMeta?
    public var web: WebPageMeta?

    public init(
        surfaceKind: SurfaceKind,
        appName: String,
        bundleIdentifier: String? = nil,
        pid: Int32? = nil,
        windowTitle: String? = nil,
        viewContext: String? = nil,
        windowID: UInt32? = nil,
        windowBounds: RectF? = nil,
        displayScale: Double = 2.0,
        simulator: SimulatorMeta? = nil,
        web: WebPageMeta? = nil
    ) {
        self.surfaceKind = surfaceKind
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.pid = pid
        self.windowTitle = windowTitle
        self.viewContext = viewContext
        self.windowID = windowID
        self.windowBounds = windowBounds
        self.displayScale = displayScale
        self.simulator = simulator
        self.web = web
    }
}

// MARK: - Annotation, Thread & Session Models

public struct ThreadMessage: Codable, Sendable, Equatable, Identifiable {
    public var id: String                    // UUID
    public var author: String                // "user" | "agent"
    public var body: String
    public var createdAt: Date
    public var needsClarification: Bool

    public init(
        id: String = UUID().uuidString,
        author: String,
        body: String,
        createdAt: Date = Date(),
        needsClarification: Bool = false
    ) {
        self.id = id
        self.author = author
        self.body = body
        self.createdAt = createdAt
        self.needsClarification = needsClarification
    }
}

public struct Annotation: Codable, Sendable, Equatable, Identifiable {
    public var id: String                    // Short stable ID, e.g. "ann_..." or UUID
    public var pinNumber: Int                // 1-based display pin in session
    public var sessionId: String
    public var kind: AnnotationKind
    public var layoutIntent: LayoutIntent
    public var intent: AnnotationIntent
    public var severity: AnnotationSeverity
    public var status: AnnotationStatus
    public var comment: String
    public var quotedText: String?           // From AXSelectedText or Vision OCR
    public var nearbyText: [String]?         // Surrounding labels / nearby OCR context
    public var bounds: RectF                 // Global screen bounds of union/region
    public var targets: [TargetElementMeta]  // >= 1 for element/multiElement; 0..N for region/textSelection
    public var cropImagePath: String?        // 0600 PNG path inside secure store/exports
    public var clipId: Int?                  // Optional ClipCache ID when registered for [reticle#N WxH] token mode
    public var frameId: String?              // Optional CaptureFrame ID identifying the snapshot frame
    public var textLineBounds: [RectF]?      // Optional per-line screen bounds for textSelection highlights
    public var proposedBounds: RectF?        // Optional destination screen bounds for layout rearrange annotations
    public var thread: [ThreadMessage]
    public var resolutionSummary: String?
    public var dismissalReason: String?
    public var eventSeq: UInt64?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = Annotation.makeID(),
        pinNumber: Int,
        sessionId: String,
        kind: AnnotationKind,
        layoutIntent: LayoutIntent = .feedback,
        intent: AnnotationIntent = .change,
        severity: AnnotationSeverity = .important,
        status: AnnotationStatus = .pending,
        comment: String,
        quotedText: String? = nil,
        nearbyText: [String]? = nil,
        bounds: RectF,
        targets: [TargetElementMeta] = [],
        cropImagePath: String? = nil,
        clipId: Int? = nil,
        frameId: String? = nil,
        thread: [ThreadMessage] = [],
        resolutionSummary: String? = nil,
        dismissalReason: String? = nil,
        eventSeq: UInt64? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        textLineBounds: [RectF]? = nil,
        proposedBounds: RectF? = nil
    ) {
        self.id = id
        self.pinNumber = pinNumber
        self.sessionId = sessionId
        self.kind = kind
        self.layoutIntent = layoutIntent
        self.intent = intent
        self.severity = severity
        self.status = status
        self.comment = comment
        self.quotedText = quotedText
        self.nearbyText = nearbyText
        self.bounds = bounds
        self.targets = targets
        self.cropImagePath = cropImagePath
        self.clipId = clipId
        self.frameId = frameId
        self.thread = thread
        self.resolutionSummary = resolutionSummary
        self.dismissalReason = dismissalReason
        self.eventSeq = eventSeq
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.textLineBounds = textLineBounds
        self.proposedBounds = proposedBounds
    }

    public static func makeID() -> String {
        let shortHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        return "ann_\(shortHex)"
    }
}

public struct AnnotationSession: Codable, Sendable, Equatable, Identifiable {
    public var id: String                    // e.g. "ses_<timestamp>_<shorthex>"
    public var title: String                 // Auto-derived from appName + windowTitle/URL host
    public var surface: TargetSurfaceContext
    public var compositeImagePath: String?   // Annotated composite PNG
    public var rawFreezeImagePath: String?   // Clean frozen snapshot PNG (0600)
    public var imageOriginPoints: PointF?    // Display/image top-left origin in global screen points
    public var frames: [CaptureFrame]?       // Sequential snapshots captured in this session
    /// Secure points survive hiding or deleting the pin that identified them.
    /// The empty key applies to unframed captures and ambiguous legacy pins.
    var imageMaskBounds: [String: [RectF]]? = nil
    public var annotations: [Annotation]
    public var frozen: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = AnnotationSession.makeID(),
        title: String,
        surface: TargetSurfaceContext,
        compositeImagePath: String? = nil,
        rawFreezeImagePath: String? = nil,
        imageOriginPoints: PointF? = nil,
        frames: [CaptureFrame]? = nil,
        annotations: [Annotation] = [],
        frozen: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.surface = surface
        self.compositeImagePath = compositeImagePath
        self.rawFreezeImagePath = rawFreezeImagePath
        self.imageOriginPoints = imageOriginPoints
        self.frames = frames
        self.annotations = annotations
        self.frozen = frozen
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public static func makeID(now: Date = Date()) -> String {
        let ts = Int(now.timeIntervalSince1970)
        let shortHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        return "ses_\(ts)_\(shortHex)"
    }

    public static func deriveTitle(from surface: TargetSurfaceContext) -> String {
        if let urlStr = surface.web?.url,
           let url = URL(string: urlStr),
           let host = url.host {
            let portSuffix = url.port.map { ":\($0)" } ?? ""
            return "\(surface.appName) · \(host)\(portSuffix)"
        }
        if let sim = surface.simulator {
            return "\(sim.deviceName) (\(sim.runtime))"
        }
        if let windowTitle = surface.windowTitle {
            let trimmedWindow = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedApp = surface.appName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedWindow.isEmpty && trimmedWindow.caseInsensitiveCompare(trimmedApp) != .orderedSame {
                return "\(surface.appName) · \(trimmedWindow)"
            }
        }
        return surface.appName
    }
}

public struct StoreSnapshot: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var sessions: [AnnotationSession]
    public var lastEventSeq: UInt64
    public var updatedAt: Date

    public init(
        schemaVersion: Int = ReticleConstants.storeSchemaVersion,
        sessions: [AnnotationSession] = [],
        lastEventSeq: UInt64 = 0,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.sessions = sessions
        self.lastEventSeq = lastEventSeq
        self.updatedAt = updatedAt
    }
}

// MARK: - ClipCache Models

public enum ClipOutputMode: String, Codable, Sendable, Equatable, CaseIterable {
    case token
    case path
}

public struct ClipEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: Int
    public var path: String
    public var width: Int
    public var height: Int
    public var sha256: String
    public var createdAt: Double
    public var byteCount: Int

    public init(
        id: Int,
        path: String,
        width: Int,
        height: Int,
        sha256: String,
        createdAt: Double,
        byteCount: Int
    ) {
        self.id = id
        self.path = path
        self.width = width
        self.height = height
        self.sha256 = sha256
        self.createdAt = createdAt
        self.byteCount = byteCount
    }
}

public struct ClipManifest: Codable, Sendable, Equatable {
    public var nextId: Int
    public var entries: [ClipEntry]

    public init(nextId: Int = 1, entries: [ClipEntry] = []) {
        self.nextId = nextId
        self.entries = entries
    }
}

// MARK: - Session Sync Policy

/// A reversible edit to one session. No pixel buffers or complete store snapshots
/// are retained. The caller decides how long these references stay undoable.
public struct RemovedPins: Sendable {
    public let sessionID: String
    public let annotations: [Annotation]
    fileprivate let frames: [CaptureFrame]
}

extension AnnotationSession {
    /// Remove only pins that were visible to the caller, never a concurrent addition.
    public mutating func removePins(ids: Set<String>, keepingFrame activeID: String?) -> RemovedPins {
        prepareImagePrivacy()
        let removed = annotations.filter { ids.contains($0.id) }
        guard !removed.isEmpty else {
            return RemovedPins(sessionID: id, annotations: [], frames: [])
        }
        annotations.removeAll { ids.contains($0.id) }
        invalidateComposites(affectedBy: removed)
        let used = Set(annotations.compactMap(\.frameId))
        let knownFrameIDs = Set((frames ?? []).map(\.id))
        let hasLegacyPins = annotations.contains { pin in
            guard let id = pin.frameId else { return true }
            return !knownFrameIDs.contains(id)
        }
        let detached = (frames ?? []).filter { frame in
            !hasLegacyPins && frame.id != activeID && !used.contains(frame.id)
        }
        let detachedIDs = Set(detached.map(\.id))
        frames?.removeAll { detachedIDs.contains($0.id) }
        if frames?.isEmpty == true { frames = nil }
        if detached.contains(where: { $0.rawImagePath == rawFreezeImagePath }) {
            rawFreezeImagePath = frames?.first(where: { $0.id == activeID })?.rawImagePath ?? frames?.last?.rawImagePath
        }
        return RemovedPins(sessionID: id, annotations: removed, frames: detached)
    }

    /// Restore by stable ID, preserving other people's replies and any newer pins.
    @discardableResult
    public mutating func restorePins(_ removal: RemovedPins) -> [Annotation] {
        guard id == removal.sessionID else { return [] }
        var ids = Set(annotations.map(\.id))
        var numbers = Set(annotations.map(\.pinNumber))
        var next = max(numbers.max() ?? 0, removal.annotations.map(\.pinNumber).max() ?? 0)
        var restored: [Annotation] = []
        for var pin in removal.annotations where ids.insert(pin.id).inserted {
            if !numbers.insert(pin.pinNumber).inserted {
                repeat { next = next == Int.max ? 1 : next + 1 } while !numbers.insert(next).inserted
                pin.pinNumber = next
                // The PNG badge must be redrawn with the new number.
                pin.cropImagePath = nil
                pin.clipId = nil
            }
            restored.append(pin)
        }
        guard !restored.isEmpty else { return [] }
        annotations.append(contentsOf: restored)
        annotations.sort { $0.pinNumber < $1.pinNumber }
        let needed = Set(restored.compactMap(\.frameId))
        var known = Set((frames ?? []).map(\.id))
        let needsLegacyFrames = restored.contains { $0.frameId == nil }
        let missing = removal.frames.filter {
            (needsLegacyFrames || needed.contains($0.id)) && known.insert($0.id).inserted
        }
        if !missing.isEmpty {
            frames = ((frames ?? []) + missing).sorted { $0.capturedAt < $1.capturedAt }
            if rawFreezeImagePath == nil { rawFreezeImagePath = frames?.last?.rawImagePath }
        }
        invalidateComposites(affectedBy: restored)
        prepareImagePrivacy()
        let sanitized = Dictionary(annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return restored.compactMap { sanitized[$0.id] }
    }

    public mutating func invalidateComposites(affectedBy pins: [Annotation]) {
        compositeImagePath = nil
        guard var updated = frames else { return }
        let changed = Set(pins.map(\.frameId))
        for index in updated.indices where changed.contains(nil) || changed.contains(updated[index].id) {
            updated[index].compositeImagePath = nil
            updated[index].compositeClipId = nil
            updated[index].compositeFingerprint = nil
            updated[index].compositeCropBounds = nil
        }
        frames = updated
    }
}

public enum SessionSyncPolicy {
    /// Copy the requested pins, even if the user added more while images
    /// were being prepared. Dismissed pins must also stay out of composites.
    public static func exportSelection(
        from session: AnnotationSession,
        ids: Set<String>
    ) -> AnnotationSession {
        var copy = session
        copy.prepareImagePrivacy()
        let excluded = Set(copy.annotations.compactMap { pin in
            !ids.contains(pin.id) || pin.status == .dismissed ? pin.id : nil
        })
        if !excluded.isEmpty { _ = copy.removePins(ids: excluded, keepingFrame: nil) }
        return copy
    }

    /// A note edited or answered after Copy started must survive Clear After Copy.
    public static func unchangedPinIDs(from copied: AnnotationSession, in current: AnnotationSession) -> Set<String> {
        guard copied.id == current.id else { return [] }
        let original = Dictionary(copied.annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(current.annotations.compactMap { pin in
            guard let old = original[pin.id], pin.comment == old.comment,
                  pin.status == old.status, pin.thread == old.thread,
                  pin.intent == old.intent, pin.severity == old.severity, pin.kind == old.kind,
                  pin.pinNumber == old.pinNumber, pin.layoutIntent == old.layoutIntent,
                  pin.resolutionSummary == old.resolutionSummary, pin.dismissalReason == old.dismissalReason,
                  pin.bounds == old.bounds, pin.proposedBounds == old.proposedBounds,
                  pin.quotedText == old.quotedText, pin.targets == old.targets else { return nil }
            return pin.id
        })
    }

    /// Merges authoritative persisted session state (`status`, `thread`, `resolutionSummary`,
    /// `dismissalReason`, `eventSeq`) from `AnnotationStore` into an active/cached UI session
    /// while preserving live window surface geometry and any not-yet-persisted local pins.
    public static func mergeStoreSession(
        _ stored: AnnotationSession,
        into local: AnnotationSession,
        preserveUnsavedLocalAnnotations: Bool
    ) -> AnnotationSession {
        var merged = stored
        merged.surface = local.surface
        merged.frozen = local.frozen
        if let localOrigin = local.imageOriginPoints {
            merged.imageOriginPoints = localOrigin
        }
        if let localFrames = local.frames, !localFrames.isEmpty {
            var combinedFrames = stored.frames ?? []
            for frame in localFrames {
                if let idx = combinedFrames.firstIndex(where: { $0.id == frame.id }) {
                    if combinedFrames[idx].compositeImagePath == nil, let comp = frame.compositeImagePath {
                        combinedFrames[idx].compositeImagePath = comp
                        combinedFrames[idx].compositeClipId = frame.compositeClipId
                        combinedFrames[idx].compositeFingerprint = frame.compositeFingerprint
                        if combinedFrames[idx].compositeCropBounds == nil {
                            combinedFrames[idx].compositeCropBounds = frame.compositeCropBounds
                        }
                    } else if combinedFrames[idx].compositeImagePath == frame.compositeImagePath,
                              combinedFrames[idx].compositeFingerprint == nil, let fp = frame.compositeFingerprint {
                        combinedFrames[idx].compositeFingerprint = fp
                        if combinedFrames[idx].compositeClipId == nil {
                            combinedFrames[idx].compositeClipId = frame.compositeClipId
                        }
                    }
                    if combinedFrames[idx].rawImagePath == nil, let raw = frame.rawImagePath {
                        combinedFrames[idx].rawImagePath = raw
                    }
                } else {
                    combinedFrames.append(frame)
                }
            }
            merged.frames = combinedFrames
        }
        if preserveUnsavedLocalAnnotations {
            let storedIDs = Set(stored.annotations.map(\.id))
            for localAnn in local.annotations where !storedIDs.contains(localAnn.id) && localAnn.eventSeq == nil {
                merged.annotations.append(localAnn)
            }
        }
        merged.annotations.sort { $0.pinNumber < $1.pinNumber }
        var captured = local
        captured.prepareImagePrivacy()
        merged.mergeImagePrivacy(from: captured)
        merged.prepareImagePrivacy()
        return merged
    }

    /// Finds the most recent non-empty session in `sessions` matching `surface` that still has
    /// pending/acknowledged work (within 24h) or was recently active/resolved (within `recentWindowSeconds`, default 30m).
    public static func findResumableSession(
        in sessions: [AnnotationSession],
        matching surface: TargetSurfaceContext,
        now: Date = Date(),
        recentWindowSeconds: TimeInterval = 1800,
        pendingWindowSeconds: TimeInterval = 86400
    ) -> AnnotationSession? {
        guard surface.pid != nil || (surface.bundleIdentifier?.isEmpty == false) else {
            return nil
        }
        let candidates = sessions.filter { session in
            guard !session.annotations.isEmpty else { return false }
            let age = now.timeIntervalSince(session.updatedAt)
            let hasOpenWork = session.annotations.contains { $0.status == .pending || $0.status == .acknowledged }
            let withinTimeWindow = (hasOpenWork && age <= pendingWindowSeconds) || age <= recentWindowSeconds
            guard withinTimeWindow else { return false }
            return surfacesMatchForResume(sessionSurface: session.surface, targetSurface: surface)
        }
        return candidates.max(by: { $0.updatedAt < $1.updatedAt })
    }

    public static func normalizedWebDocumentKey(
        url: String?,
        pageTitle: String?,
        windowTitle: String?
    ) -> String? {
        if let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            if var comps = URLComponents(string: rawURL) {
                comps.fragment = nil
                comps.scheme = comps.scheme?.lowercased()
                comps.host = comps.host?.lowercased()
                if comps.path.isEmpty {
                    comps.path = "/"
                } else if comps.path.count > 1 && comps.path.hasSuffix("/") {
                    comps.path.removeLast()
                }
                if let normalized = comps.string, !normalized.isEmpty {
                    return "url:\(normalized)"
                }
            }
            let withoutFragment = rawURL.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawURL
            let trimmed = withoutFragment.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : "url:\(trimmed)"
        }

        let rawTitle = (pageTitle ?? windowTitle)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawTitle.isEmpty else { return nil }
        var cleaned = rawTitle
        // Strip leading unread-count badges like "(2) Home / X"
        if cleaned.hasPrefix("("),
           let closeIdx = cleaned.firstIndex(of: ")"),
           closeIdx > cleaned.index(after: cleaned.startIndex) {
            let inside = cleaned[cleaned.index(after: cleaned.startIndex)..<closeIdx]
            if inside.allSatisfy(\.isNumber) {
                cleaned = String(cleaned[cleaned.index(after: closeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let suffixes = [
            " - Arc",
            " — Arc",
            " - Google Chrome",
            " — Google Chrome",
            " — Mozilla Firefox",
            " - Mozilla Firefox",
            " - Safari",
            " — Safari",
            " - Brave",
            " — Brave",
            " - Microsoft Edge",
        ]
        for suffix in suffixes where cleaned.hasSuffix(suffix) {
            cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        cleaned = cleaned.lowercased()
        return cleaned.isEmpty ? nil : "title:\(cleaned)"
    }

    public static func didSwitchWebTab(
        from current: TargetSurfaceContext,
        probedURL: String?,
        probedPageTitle: String?,
        probedWindowTitle: String?,
        probedHasWebArea: Bool
    ) -> Bool {
        guard current.surfaceKind == .webBrowser, probedHasWebArea else {
            return false
        }
        let u1 = current.web?.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let u2 = probedURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !u1.isEmpty && !u2.isEmpty {
            return normalizedWebDocumentKey(url: u1, pageTitle: nil, windowTitle: nil)
                != normalizedWebDocumentKey(url: u2, pageTitle: nil, windowTitle: nil)
        }
        let t1 = normalizedWebDocumentKey(url: nil, pageTitle: current.web?.pageTitle, windowTitle: current.windowTitle)
        let t2 = normalizedWebDocumentKey(url: nil, pageTitle: probedPageTitle, windowTitle: probedWindowTitle)
        if let t1, let t2 {
            return t1 != t2
        }
        return false
    }

    public static func surfacesMatchForResume(
        sessionSurface: TargetSurfaceContext,
        targetSurface: TargetSurfaceContext
    ) -> Bool {
        let sameApp: Bool = {
            if let b1 = sessionSurface.bundleIdentifier?.lowercased(), !b1.isEmpty,
               let b2 = targetSurface.bundleIdentifier?.lowercased(), !b2.isEmpty {
                return b1 == b2
            }
            if let p1 = sessionSurface.pid, let p2 = targetSurface.pid, p1 > 0, p2 > 0 {
                return p1 == p2
            }
            return sessionSurface.appName.caseInsensitiveCompare(targetSurface.appName) == .orderedSame
        }()
        guard sameApp else { return false }

        if sessionSurface.surfaceKind == .webBrowser || targetSurface.surfaceKind == .webBrowser {
            if let w1 = sessionSurface.windowID, let w2 = targetSurface.windowID, w1 > 0, w2 > 0, w1 != w2,
               let p1 = sessionSurface.pid, let p2 = targetSurface.pid, p1 == p2 {
                return false
            }
            let u1 = sessionSurface.web?.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let u2 = targetSurface.web?.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !u1.isEmpty && !u2.isEmpty {
                return normalizedWebDocumentKey(url: u1, pageTitle: nil, windowTitle: nil)
                    == normalizedWebDocumentKey(url: u2, pageTitle: nil, windowTitle: nil)
            }
            let t1 = normalizedWebDocumentKey(url: nil, pageTitle: sessionSurface.web?.pageTitle, windowTitle: sessionSurface.windowTitle)
            let t2 = normalizedWebDocumentKey(url: nil, pageTitle: targetSurface.web?.pageTitle, windowTitle: targetSurface.windowTitle)
            if let t1, let t2 {
                return t1 == t2
            }
            if let w1 = sessionSurface.windowID, let w2 = targetSurface.windowID, w1 > 0, w2 > 0 {
                return w1 == w2
            }
            return true
        }

        if let w1 = sessionSurface.windowID, let w2 = targetSurface.windowID, w1 > 0, w2 > 0 {
            if w1 == w2 { return true }
            if let p1 = sessionSurface.pid, let p2 = targetSurface.pid, p1 == p2 {
                return false
            }
        }

        if let u1 = sessionSurface.web?.url, !u1.isEmpty,
           let u2 = targetSurface.web?.url, !u2.isEmpty {
            return u1 == u2
        }

        let t1 = (sessionSurface.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let t2 = (targetSurface.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !t1.isEmpty && !t2.isEmpty {
            return t1 == t2
        }
        return true
    }
}
