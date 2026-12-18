import CoreGraphics
import Foundation
import ReticleCore

/// Reconcile wheel movement with the positions reported by Accessibility.
/// These decisions use sampled geometry only, so they can be replayed without a live window.
extension TargetPipeline {
    public enum ProjectedPinVisibility: Sendable, Equatable {
        case visible
        case scrolledAbove(distance: Double)
        case scrolledBelow(distance: Double)
    }

    public static func offsetRect(_ rect: RectF, dx: Double, dy: Double) -> RectF {
        RectF(x: rect.x + dx, y: rect.y + dy, width: rect.width, height: rect.height)
    }

    /// Classifies whether an annotation's direct AX anchor is sticky (`true`), scrolls with the document (`false`),
    /// or lacks sufficient scroll travel to classify (`nil`).
    public static func classifyAnchorStationarity(directDelta: CGPoint, expectedShift: CGPoint) -> Bool? {
        guard hypot(expectedShift.x, expectedShift.y) >= 14.0 else {
            return nil
        }
        if hypot(directDelta.x - expectedShift.x, directDelta.y - expectedShift.y) <= 8.0 {
            return false
        }
        if hypot(directDelta.x, directDelta.y) <= 3.0 {
            return true
        }
        return nil
    }

    public enum DirectAnchorObservation: Sendable, Equatable {
        case unclampedInViewport(RectF)
        case topClipped(rawFrame: RectF)
        case bottomClipped(rawFrame: RectF)
        case exitedAboveViewport(viewportTop: Double)
        case exitedBelowViewport(viewportBottom: Double)
        case detachedOrIndeterminate
    }

    public struct DirectAnchorTrackingState: Sendable, Equatable {
        public var isOccludedHeaderChrome: Bool
        public var isConfirmedDocumentScrolling: Bool
        public var isCurrentlyStationary: Bool
        public var isDirectAnchorDetached: Bool
        public var lastDirectDelta: CGPoint?
        public var lastDirectObservationShift: CGPoint?

        public init(
            isOccludedHeaderChrome: Bool = false,
            isConfirmedDocumentScrolling: Bool = false,
            isCurrentlyStationary: Bool = false,
            isDirectAnchorDetached: Bool = false,
            lastDirectDelta: CGPoint? = nil,
            lastDirectObservationShift: CGPoint? = nil
        ) {
            self.isOccludedHeaderChrome = isOccludedHeaderChrome
            self.isConfirmedDocumentScrolling = isConfirmedDocumentScrolling
            self.isCurrentlyStationary = isCurrentlyStationary
            self.isDirectAnchorDetached = isDirectAnchorDetached
            self.lastDirectDelta = lastDirectDelta
            self.lastDirectObservationShift = lastDirectObservationShift
        }

        /// Advance the prediction at wheel speed between Accessibility samples.
        /// Once a stationary element disappears, retain its last position so
        /// subsequent travel can release the pin from the fixed header.
        public mutating func advanceForWheel(dx: CGFloat, dy: CGFloat) {
            guard !isOccludedHeaderChrome, let origin = lastDirectObservationShift else { return }
            if isCurrentlyStationary {
                guard !isDirectAnchorDetached else { return }
            } else {
                guard let delta = lastDirectDelta else { return }
                lastDirectDelta = CGPoint(x: delta.x + dx, y: delta.y + dy)
            }
            lastDirectObservationShift = CGPoint(x: origin.x + dx, y: origin.y + dy)
        }
    }

    /// Classifies a live AX rect for a direct annotation anchor, preserving exact unclamped
    /// edge geometry across tall elements, partial viewport clipping, and scrolled-past ghosts.
    public static func classifyDirectAnchorFrame(
        rawFrame: RectF,
        captureFrame: RectF,
        role: String?,
        subrole: String? = nil,
        viewport: RectF?
    ) -> DirectAnchorObservation {
        if let role,
           AXInspector.rootContainerRoles.contains(role)
            || AXInspector.nonScrollableChromeRoles.contains(role)
            || AXInspector.mainLandmarkIdentifiers.contains(role) {
            return .detachedOrIndeterminate
        }
        if let subrole, AXInspector.mainLandmarkIdentifiers.contains(subrole) {
            return .detachedOrIndeterminate
        }
        guard rawFrame.x.isFinite, rawFrame.y.isFinite, rawFrame.width.isFinite, rawFrame.height.isFinite,
              rawFrame.width >= 3.0, rawFrame.height >= 0.0 else {
            return .detachedOrIndeterminate
        }
        guard let vp = viewport, !vp.isEmpty else {
            guard rawFrame.height >= 6.0,
                  abs(rawFrame.width - captureFrame.width) <= 6.0,
                  abs(rawFrame.height - captureFrame.height) <= 4.0 else {
                return .detachedOrIndeterminate
            }
            return .unclampedInViewport(rawFrame)
        }
        guard abs(rawFrame.width - captureFrame.width) <= 6.0 else {
            return .detachedOrIndeterminate
        }
        let rawBottom = rawFrame.y + rawFrame.height
        let vpBottom = vp.y + vp.height
        if (rawFrame.height <= 2.5 && abs(rawFrame.y - vp.y) <= 14.0) || rawBottom <= vp.y + 2.5 {
            return .exitedAboveViewport(viewportTop: vp.y)
        }
        if (rawFrame.height <= 2.5 && abs(rawBottom - vpBottom) <= 14.0) || rawFrame.y >= vpBottom - 2.5 {
            return .exitedBelowViewport(viewportBottom: vpBottom)
        }
        if rawFrame.height >= 6.0,
           abs(rawFrame.height - captureFrame.height) <= 3.0,
           rawFrame.y >= vp.y + 4.0,
           rawBottom <= vpBottom - 4.0 {
            return .unclampedInViewport(rawFrame)
        }
        let capBottom = captureFrame.y + captureFrame.height
        let capTopUnclamped = captureFrame.y >= vp.y + 4.0
        let capBottomUnclamped = capBottom <= vpBottom - 4.0
        let liveTopUnclamped = rawFrame.y > vp.y + 4.0 && rawFrame.y < vpBottom - 4.0
        let liveBottomUnclamped = rawBottom < vpBottom - 4.0 && rawBottom > vp.y + 4.0
        if rawFrame.height > 2.5 {
            if liveBottomUnclamped && capBottomUnclamped && !liveTopUnclamped {
                return .topClipped(rawFrame: rawFrame)
            }
            if liveTopUnclamped && capTopUnclamped && !liveBottomUnclamped {
                return .bottomClipped(rawFrame: rawFrame)
            }
            if liveTopUnclamped && liveBottomUnclamped {
                if capTopUnclamped {
                    return .bottomClipped(rawFrame: rawFrame)
                }
                if capBottomUnclamped {
                    return .topClipped(rawFrame: rawFrame)
                }
            }
        }
        return .detachedOrIndeterminate
    }

    /// Advances direct-anchor tracking state from a live AX observation without permanently
    /// welding temporarily sticky (`position: sticky`) sections or discarding live ground truth.
    public static func stepDirectAnchorTracking(
        state: DirectAnchorTrackingState,
        observation: DirectAnchorObservation,
        captureFrame: RectF,
        currentShift: CGPoint,
        expectedShift: CGPoint,
        inFlightDelta: CGPoint,
        usesContainerOffset: Bool,
        observationShift: CGPoint? = nil,
        captureContentShift: CGPoint? = nil
    ) -> DirectAnchorTrackingState {
        var next = state
        if next.isOccludedHeaderChrome {
            return next
        }
        let snapShift = observationShift ?? currentShift
        func applyInFlight(_ raw: CGPoint) -> CGPoint {
            usesContainerOffset
                ? raw
                : CGPoint(x: raw.x + inFlightDelta.x, y: raw.y + inFlightDelta.y)
        }

        switch observation {
        case .unclampedInViewport(let live):
            next.isDirectAnchorDetached = false
            let raw = CGPoint(
                x: CGFloat(live.x - captureFrame.x),
                y: CGFloat(live.y - captureFrame.y)
            )
            let expectedTravel = hypot(expectedShift.x, expectedShift.y)
            if expectedTravel >= 18.0 && hypot(raw.x, raw.y) <= 3.0 {
                next.isCurrentlyStationary = true
                next.isConfirmedDocumentScrolling = false
                next.lastDirectDelta = .zero
                next.lastDirectObservationShift = currentShift
            } else {
                if expectedTravel >= 18.0 && hypot(raw.x - expectedShift.x, raw.y - expectedShift.y) <= 12.0 {
                    next.isConfirmedDocumentScrolling = true
                }
                next.isCurrentlyStationary = false
                next.lastDirectDelta = applyInFlight(raw)
                next.lastDirectObservationShift = snapShift
            }

        case .topClipped(let rawFrame):
            next.isDirectAnchorDetached = false
            let raw = CGPoint(
                x: CGFloat(rawFrame.x - captureFrame.x),
                y: CGFloat((rawFrame.y + rawFrame.height) - (captureFrame.y + captureFrame.height))
            )
            next.isCurrentlyStationary = false
            next.lastDirectDelta = applyInFlight(raw)
            next.lastDirectObservationShift = snapShift

        case .bottomClipped(let rawFrame):
            next.isDirectAnchorDetached = false
            let raw = CGPoint(
                x: CGFloat(rawFrame.x - captureFrame.x),
                y: CGFloat(rawFrame.y - captureFrame.y)
            )
            next.isCurrentlyStationary = false
            next.lastDirectDelta = applyInFlight(raw)
            next.lastDirectObservationShift = snapShift

        case .exitedAboveViewport(let edge), .exitedBelowViewport(let edge):
            next.isDirectAnchorDetached = false
            next.isCurrentlyStationary = false
            var delta: CGPoint
            if let last = state.lastDirectDelta, let observed = state.lastDirectObservationShift {
                delta = CGPoint(
                    x: last.x + (snapShift.x - observed.x),
                    y: last.y + (snapShift.y - observed.y)
                )
            } else if !usesContainerOffset, let captureContentShift {
                // A flick can take the anchor offscreen before the first AX sample.
                // The observation shift already includes any in-flight wheel motion.
                delta = CGPoint(
                    x: snapShift.x - captureContentShift.x,
                    y: snapShift.y - captureContentShift.y
                )
            } else {
                delta = expectedShift
            }
            if case .exitedAboveViewport = observation {
                delta.y = min(delta.y, CGFloat(edge - (captureFrame.y + captureFrame.height) - 8.0))
            } else {
                delta.y = max(delta.y, CGFloat(edge - captureFrame.y + 8.0))
            }
            next.lastDirectDelta = delta
            next.lastDirectObservationShift = snapShift

        case .detachedOrIndeterminate:
            next.isDirectAnchorDetached = true
            if next.isCurrentlyStationary,
               let obs = next.lastDirectObservationShift,
               hypot(currentShift.x - obs.x, currentShift.y - obs.y) >= 24.0 {
                next.isCurrentlyStationary = false
            }
        }
        return next
    }

    public static func classifyProjectedVisibility(
        projectedBounds: RectF,
        viewport: RectF?
    ) -> ProjectedPinVisibility {
        guard let viewport, !viewport.isEmpty else {
            return .visible
        }
        let bottomEdge = projectedBounds.y + projectedBounds.height
        let vpBottom = viewport.y + viewport.height
        if bottomEdge <= viewport.y + 6.0 {
            return .scrolledAbove(distance: max(0.0, viewport.y - bottomEdge))
        }
        if projectedBounds.y >= vpBottom - 6.0 {
            return .scrolledBelow(distance: max(0.0, projectedBounds.y - vpBottom))
        }
        let horizOverlap = min(projectedBounds.x + projectedBounds.width, viewport.x + viewport.width)
            - max(projectedBounds.x, viewport.x)
        if horizOverlap < 4.0 {
            let distAbove = max(0.0, viewport.y - bottomEdge)
            let distBelow = max(0.0, projectedBounds.y - vpBottom)
            return distBelow > distAbove ? .scrolledBelow(distance: distBelow) : .scrolledAbove(distance: distAbove)
        }
        return .visible
    }

    public struct RelayShiftSample: Sendable, Equatable {
        public let baseShift: CGPoint
        public let captureFrame: RectF
        public let liveFrame: RectF
        public let previousLiveFrame: RectF?

        public init(
            baseShift: CGPoint,
            captureFrame: RectF,
            liveFrame: RectF,
            previousLiveFrame: RectF? = nil
        ) {
            self.baseShift = baseShift
            self.captureFrame = captureFrame
            self.liveFrame = liveFrame
            self.previousLiveFrame = previousLiveFrame
        }
    }

    /// Computes consensus document content shift from unclamped relay leaf observations,
    /// discarding stationary and delayed-sticky-threshold outliers when active scrolling leaves exist.
    public static func solveConsensusContentShift(
        samples: [RelayShiftSample],
        previousShift: CGPoint
    ) -> CGPoint? {
        guard !samples.isEmpty else { return nil }

        var moved: [CGPoint] = []
        var stationary: [CGPoint] = []
        var all: [CGPoint] = []
        all.reserveCapacity(samples.count)

        for sample in samples {
            let stepX = sample.liveFrame.x - sample.captureFrame.x
            let stepY = sample.liveFrame.y - sample.captureFrame.y
            let implied = CGPoint(
                x: sample.baseShift.x + CGFloat(stepX),
                y: sample.baseShift.y + CGFloat(stepY)
            )
            let frozeAtStickyThreshold: Bool = {
                guard let prevLive = sample.previousLiveFrame else { return false }
                let incStep = hypot(sample.liveFrame.x - prevLive.x, sample.liveFrame.y - prevLive.y)
                let driftFromPrevShift = hypot(implied.x - previousShift.x, implied.y - previousShift.y)
                let isTopRubberBand = previousShift.y > 0.5 && implied.y <= 0.5 && abs(implied.x - previousShift.x) <= 24.0
                return incStep <= 2.0 && driftFromPrevShift > 20.0 && !isTopRubberBand
            }()
            all.append(implied)
            if hypot(stepX, stepY) > 2.0 && !frozeAtStickyThreshold {
                moved.append(implied)
            } else {
                stationary.append(implied)
            }
        }

        func median(_ values: [CGFloat]) -> CGFloat {
            let sorted = values.sorted()
            let mid = sorted.count / 2
            if sorted.count % 2 == 1 {
                return sorted[mid]
            }
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }

        if moved.count >= 2 {
            let clusterRadius = max(42.0, hypot(previousShift.x, previousShift.y) * 0.22)
            let nearPrev = moved.filter { hypot($0.x - previousShift.x, $0.y - previousShift.y) <= clusterRadius }
            let consensusSet = (!nearPrev.isEmpty && nearPrev.count < moved.count) ? nearPrev : moved
            return CGPoint(x: median(consensusSet.map(\.x)), y: median(consensusSet.map(\.y)))
        }
        if moved.count == 1 {
            if stationary.isEmpty {
                return moved[0]
            }
            let statMed = CGPoint(x: median(stationary.map(\.x)), y: median(stationary.map(\.y)))
            let distMoved = hypot(moved[0].x - previousShift.x, moved[0].y - previousShift.y)
            let distStat = hypot(statMed.x - previousShift.x, statMed.y - previousShift.y)
            if distMoved + 12.0 < distStat {
                return moved[0]
            }
            if distStat <= 6.0 && hypot(moved[0].x - statMed.x, moved[0].y - statMed.y) >= 12.0 {
                return moved[0]
            }
            return nil
        }

        let med = CGPoint(x: median(all.map(\.x)), y: median(all.map(\.y)))
        // Top-of-document rubber-band stop (overscroll where previousShift.y > 0 settles back to 0).
        if previousShift.y > 0.5 && med.y <= 0.5 && abs(med.x - previousShift.x) <= 24.0 {
            return med
        }
        // Tiny settle micro-drift (<= 14pt).
        if hypot(med.x - previousShift.x, med.y - previousShift.y) <= 14.0 {
            return med
        }
        // Never let a zero-movement set of stationary sidebar or sticky-runway leaves snap
        // accumulated downward/horizontal scroll shift back toward an older baseShift.
        return nil
    }
}
