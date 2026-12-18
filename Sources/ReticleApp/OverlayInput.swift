import ApplicationServices
import CoreGraphics
import Foundation
import ReticleInspect

public enum OverlayMode: String, CaseIterable, Sendable {
    case cursor
    case element
    case multiSelect
    case region
    case text
    case layout
}

/// The "Accessibility" switch can represent more than one macOS grant.
/// Inspecting controls, filtering pointer events and observing keys are
/// independent. A missing grant must never suppress a permitted wheel route.
struct OverlayInputAccess: Equatable, Sendable {
    let accessibility: Bool
    let canFilterEvents: Bool
    let canMonitorKeys: Bool

    init(
        accessibility: Bool = AXIsProcessTrusted(),
        canPost: () -> Bool = CGPreflightPostEventAccess,
        canListen: () -> Bool = CGPreflightListenEventAccess
    ) {
        self.accessibility = accessibility
        canFilterEvents = canPost()
        canMonitorKeys = accessibility && canListen()
    }

    private var pointerMask: CGEventMask {
        guard canFilterEvents else { return 0 }
        let pointerEvents: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged,
                                            .leftMouseUp, .rightMouseDown, .rightMouseUp, .scrollWheel]
        return pointerEvents.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    }

    var eventMask: CGEventMask {
        guard canFilterEvents && canMonitorKeys else { return pointerMask }
        return pointerMask | (1 << CGEventType.keyDown.rawValue)
    }

    // Permission to observe keys is independent from click filtering. A
    // rejected combined tap must not block native scrolling in every tool.
    func openTap<Port>(_ create: (CGEventMask) -> Port?) -> (port: Port, includesKeys: Bool)? {
        guard canFilterEvents else { return nil }
        if let combined = create(eventMask) { return (combined, canMonitorKeys) }
        guard canMonitorKeys, let pointer = create(pointerMask) else { return nil }
        return (pointer, false)
    }

    func needsNewTap(after previous: Self, missing: Bool) -> Bool {
        eventMask != previous.eventMask ||
            (missing && canFilterEvents && accessibility && !previous.accessibility)
    }

    func updating(_ status: PermissionStatus) -> PermissionStatus {
        // A live capture refusal is authoritative until this overlay ends.
        PermissionStatus(screenRecording: status.screenRecording, accessibility: accessibility)
    }
}

/// Keep only the newest pointer position while macOS identifies a control.
/// A lookup can outlive the mode, document or scroll position that started it.
struct HoverInspectionQueue {
    struct Request: Equatable {
        let point: CGPoint
        fileprivate let generation: UInt64
    }

    private var generation: UInt64 = 0
    private var lastPoint: CGPoint?
    private var inFlight: Request?
    private var pending: CGPoint?

    mutating func invalidate() {
        generation &+= 1
        lastPoint = nil
        pending = nil
    }

    mutating func move(to point: CGPoint) {
        if let lastPoint, Self.isClose(lastPoint, point) { return }
        lastPoint = point
        if let inFlight, inFlight.generation == generation, Self.isClose(inFlight.point, point) {
            // The pointer left and came back before the first result arrived.
            pending = nil
        } else {
            pending = point
        }
    }

    mutating func takeNext() -> Request? {
        guard inFlight == nil, let point = pending else { return nil }
        pending = nil
        let request = Request(point: point, generation: generation)
        inFlight = request
        return request
    }

    /// Only show results for the current surface and latest pointer position.
    mutating func complete(_ request: Request) -> Bool {
        guard request == inFlight else { return false }
        inFlight = nil
        return request.generation == generation && pending == nil
    }

    private static func isClose(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
        hypot(lhs.x - rhs.x, lhs.y - rhs.y) < 1.5
    }
}
