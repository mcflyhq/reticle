import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ReticleCore

public final class LiveAXAnchor: @unchecked Sendable {
    fileprivate let element: AXUIElement
    public let captureFrame: RectF
    public let pid: Int32
    public let role: String?
    public let subrole: String?

    fileprivate init(
        element: AXUIElement,
        captureFrame: RectF,
        pid: Int32,
        role: String? = nil,
        subrole: String? = nil
    ) {
        self.element = element
        self.captureFrame = captureFrame
        self.pid = pid
        self.role = role
        self.subrole = subrole
        AXUIElementSetMessagingTimeout(element, 0.03)
    }
}

public struct AXNodeSnapshot: Sendable, Equatable {
    public var role: String?
    public var subrole: String?
    public var identifier: String?
    public var title: String?
    public var label: String?
    public var valuePreview: String?
    public var selectedText: String?
    public var domIdentifier: String?
    public var domClasses: [String]?
    public var documentURL: String?
    public var frame: RectF

    public init(
        role: String? = nil,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        label: String? = nil,
        valuePreview: String? = nil,
        selectedText: String? = nil,
        domIdentifier: String? = nil,
        domClasses: [String]? = nil,
        documentURL: String? = nil,
        frame: RectF = .zero
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.label = label
        self.valuePreview = valuePreview
        self.selectedText = selectedText
        self.domIdentifier = domIdentifier
        self.domClasses = domClasses
        self.documentURL = documentURL
        self.frame = frame
    }

    public var isSecureField: Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        return false
    }
}

public struct WebAreaAXContext: Sendable, Equatable {
    public var url: String?
    public var pageTitle: String?
    public var hasWebArea: Bool
    public var frame: RectF?

    public init(
        url: String? = nil,
        pageTitle: String? = nil,
        hasWebArea: Bool = false,
        frame: RectF? = nil
    ) {
        self.url = url
        self.pageTitle = pageTitle
        self.hasWebArea = hasWebArea
        self.frame = frame
    }
}

public struct AXHitResult: Sendable, Equatable {
    public var element: TargetElementMeta
    public var selectedText: String?
    public var isSecureField: Bool
    public var webArea: WebAreaAXContext?
    public var windowTitle: String?
    public var windowBounds: RectF?

    public init(
        element: TargetElementMeta,
        selectedText: String? = nil,
        isSecureField: Bool = false,
        webArea: WebAreaAXContext? = nil,
        windowTitle: String? = nil,
        windowBounds: RectF? = nil
    ) {
        self.element = element
        self.selectedText = selectedText
        self.isSecureField = isSecureField
        self.webArea = webArea
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
    }
}

public struct AXWarmUpSnapshot: Sendable, Equatable {
    public var pid: Int32
    public var windowTitle: String?
    public var windowBounds: RectF?
    public var viewContext: String?
    public var webArea: WebAreaAXContext?
    public var focusedElement: TargetElementMeta?
    public var cachedElements: [TargetElementMeta]
    public var timedOut: Bool

    public init(
        pid: Int32,
        windowTitle: String? = nil,
        windowBounds: RectF? = nil,
        viewContext: String? = nil,
        webArea: WebAreaAXContext? = nil,
        focusedElement: TargetElementMeta? = nil,
        cachedElements: [TargetElementMeta] = [],
        timedOut: Bool = false
    ) {
        self.pid = pid
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.viewContext = viewContext
        self.webArea = webArea
        self.focusedElement = focusedElement
        self.cachedElements = cachedElements
        self.timedOut = timedOut
    }
}

public enum AXInspector {
    public static let maxParentDepth = 24
    public static let maxHierarchyLabels = 8
    public static let maxMarqueeNodes = 2500
    public static let marqueeTimeoutSeconds: TimeInterval = 0.150
    public static let warmUpTimeoutSeconds: TimeInterval = 0.200
    public static let axMessagingTimeoutSeconds: Float = 0.150
    public static let maxValuePreviewLength = 200
    public static let rootContainerRoles: Set<String> = [
        "AXWebArea",
        "AXWindow",
        "AXApplication",
        "AXScrollArea",
    ]
    public static let rootContainerSubroles: Set<String> = [
        "AXHostingView",
    ]

    private static let concreteTreeHitRoles: Set<String> = [
        "AXButton",
        "AXTextField",
        "AXSecureTextField",
        "AXPopUpButton",
        "AXMenuButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXLink",
        "AXStaticText",
        "AXHeading",
        "AXImage",
        "AXCell",
        "AXRow",
    ]

    public static func isRootOrFullWindowContainer(
        role: String?,
        subrole: String?,
        frame: RectF,
        windowBounds: RectF?
    ) -> Bool {
        if let role, rootContainerRoles.contains(role) {
            return true
        }
        if let subrole, rootContainerSubroles.contains(subrole) {
            return true
        }
        if let role,
           (role == "AXGroup" || role == "AXSplitGroup" || role == "AXUnknown"),
           let wb = windowBounds,
           !wb.isEmpty,
           !frame.isEmpty,
           frame.width >= wb.width * 0.90,
           frame.height >= wb.height * 0.90 {
            return true
        }
        return false
    }

    public static func selectGeometricallyValidHitChain(
        _ snapshots: [AXNodeSnapshot],
        at cgPoint: CGPoint,
        tolerance: CGFloat = 6.0,
        windowBounds: RectF? = nil
    ) -> (target: AXNodeSnapshot, ancestors: [AXNodeSnapshot])? {
        guard !snapshots.isEmpty else {
            return nil
        }

        func containsPointWithValidSize(_ frame: RectF) -> Bool {
            guard frame.width >= 3.0, frame.height >= 3.0 else {
                return false
            }
            return frame.cgRect.insetBy(dx: -tolerance, dy: -tolerance).contains(cgPoint)
        }

        for (index, snap) in snapshots.enumerated() {
            if isRootOrFullWindowContainer(
                role: snap.role,
                subrole: snap.subrole,
                frame: snap.frame,
                windowBounds: windowBounds
            ) {
                return nil
            }
            if index == 0, snap.frame.isEmpty {
                let nonRootAncestors = snapshots.dropFirst().prefix(while: { anc in
                    !isRootOrFullWindowContainer(
                        role: anc.role,
                        subrole: anc.subrole,
                        frame: anc.frame,
                        windowBounds: windowBounds
                    )
                })
                if let nearestFramed = nonRootAncestors.first(where: { !$0.frame.isEmpty }),
                   containsPointWithValidSize(nearestFramed.frame) {
                    return (snap, Array(snapshots.dropFirst()))
                }
                return nil
            }
            if containsPointWithValidSize(snap.frame) {
                return (snap, Array(snapshots.dropFirst(index + 1)))
            }
        }
        return nil
    }

    /// Selects the tightest, most specific non-root element containing `cgPoint`
    /// from candidates gathered via bounded AX tree traversal when `AXUIElementCopyElementAtPosition`
    /// stops on a root wrapper (such as SwiftUI's `AXHostingView` under a `.mask` modifier).
    public static func selectBestTreeHitCandidate(
        _ candidates: [(target: AXNodeSnapshot, ancestors: [AXNodeSnapshot], depth: Int)],
        at cgPoint: CGPoint,
        windowBounds: RectF?
    ) -> (target: AXNodeSnapshot, ancestors: [AXNodeSnapshot])? {
        var best: (target: AXNodeSnapshot, ancestors: [AXNodeSnapshot], score: Double, depth: Int)? = nil
        for item in candidates {
            let snap = item.target
            guard !isRootOrFullWindowContainer(
                role: snap.role,
                subrole: snap.subrole,
                frame: snap.frame,
                windowBounds: windowBounds
            ) else {
                continue
            }
            guard snap.frame.width >= 3.0,
                  snap.frame.height >= 3.0,
                  snap.frame.cgRect.insetBy(dx: -3.0, dy: -3.0).contains(cgPoint) else {
                continue
            }
            if let scrollAnc = item.ancestors.first(where: {
                ($0.role == "AXScrollArea" || $0.role == "AXWebArea") && !$0.frame.isEmpty
            }) {
                guard scrollAnc.frame.cgRect.insetBy(dx: -2.0, dy: -2.0).contains(cgPoint),
                      !snap.frame.cgRect.intersection(scrollAnc.frame.cgRect).isEmpty else {
                    continue
                }
            }
            let area = snap.frame.width * snap.frame.height
            let isConcrete = snap.role.map(concreteTreeHitRoles.contains) == true
            // Give concrete interactive/text leaves a slight preference over a same-sized AXGroup wrapper.
            let score = isConcrete ? area * 0.85 : area
            if let current = best {
                if score < current.score - 1.0 || (abs(score - current.score) <= 1.0 && item.depth > current.depth) {
                    best = (snap, item.ancestors, score, item.depth)
                }
            } else {
                best = (snap, item.ancestors, score, item.depth)
            }
        }
        return best.map { ($0.target, $0.ancestors) }
    }

    public static func isFrameVisibleInViewport(
        _ frame: RectF,
        viewport: RectF?,
        minWidth: Double = 12.0,
        minHeight: Double = 8.0
    ) -> Bool {
        guard frame.width >= minWidth, frame.height >= minHeight else {
            return false
        }
        guard let vp = viewport, !vp.isEmpty else {
            return true
        }
        guard frame.y >= vp.y - 6.0 else {
            return false
        }
        let inter = frame.cgRect.intersection(vp.cgRect)
        guard !inter.isNull, !inter.isEmpty else {
            return false
        }
        return Double(inter.width) >= minWidth && Double(inter.height) >= min(minHeight, frame.height * 0.5)
    }

    // MARK: - Canonical Coordinate Conversions (AppKit Bottom-Left <-> CG/AX Top-Left)

    /// Returns the primary display height in global points (CG main display height).
    public static func primaryDisplayHeight() -> Double {
        let cgHeight = Double(CGDisplayBounds(CGMainDisplayID()).height)
        if cgHeight > 0 {
            return cgHeight
        }
        return Double(NSScreen.screens.first?.frame.height ?? 900.0)
    }

    /// Converts a point from AppKit global coordinates (bottom-left origin on primary display)
    /// to CoreGraphics / Accessibility global coordinates (top-left origin on primary display).
    public static func appKitToCG(
        point: CGPoint,
        primaryDisplayHeight: Double? = nil
    ) -> CGPoint {
        let h = primaryDisplayHeight ?? Self.primaryDisplayHeight()
        return CGPoint(x: point.x, y: CGFloat(h) - point.y)
    }

    /// Converts a point from CoreGraphics / Accessibility global coordinates (top-left origin)
    /// to AppKit global coordinates (bottom-left origin).
    public static func cgToAppKit(
        point: CGPoint,
        primaryDisplayHeight: Double? = nil
    ) -> CGPoint {
        let h = primaryDisplayHeight ?? Self.primaryDisplayHeight()
        return CGPoint(x: point.x, y: CGFloat(h) - point.y)
    }

    /// Converts a rect from AppKit global coordinates (bottom-left origin on primary display)
    /// to CoreGraphics / Accessibility global coordinates (top-left origin on primary display).
    public static func appKitToCG(
        rect: CGRect,
        primaryDisplayHeight: Double? = nil
    ) -> RectF {
        let h = primaryDisplayHeight ?? Self.primaryDisplayHeight()
        return RectF(
            x: Double(rect.origin.x),
            y: h - (Double(rect.origin.y) + Double(rect.size.height)),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    /// Converts a rect from CoreGraphics / Accessibility global coordinates (top-left origin)
    /// to AppKit global coordinates (bottom-left origin).
    public static func cgToAppKit(
        rect: RectF,
        primaryDisplayHeight: Double? = nil
    ) -> CGRect {
        let h = primaryDisplayHeight ?? Self.primaryDisplayHeight()
        return CGRect(
            x: rect.x,
            y: h - (rect.y + rect.height),
            width: rect.width,
            height: rect.height
        )
    }

    /// Computes a rect relative to `containerBounds`'s top-left corner.
    public static func relativeRect(_ rect: RectF, in containerBounds: RectF?) -> RectF? {
        guard let containerBounds, !containerBounds.isEmpty, !rect.isEmpty else {
            return nil
        }
        return RectF(
            x: rect.x - containerBounds.x,
            y: rect.y - containerBounds.y,
            width: rect.width,
            height: rect.height
        )
    }

    // MARK: - Synchronous AX Queries (Non-Sendable AXUIElement stays inside sync scope)

    // Links, images and browser controls can expose their own AXURL. Only
    // the web area identifies the page as different content scrolls under a probe.
    static func webDocumentURL(role: String?, read: (String) -> String?) -> String? {
        guard role == "AXWebArea" else { return nil }
        return read("AXDocument") ?? read("AXURL")
    }

    private static func copyWebArea(_ element: AXUIElement, role: String?) -> WebAreaAXContext? {
        guard role == "AXWebArea" else { return nil }
        let frame = copyRectAttribute(element)
        return WebAreaAXContext(
            url: webDocumentURL(role: role) { copyURLStringAttribute(element, attribute: $0) },
            pageTitle: copyStringAttribute(element, attribute: kAXTitleAttribute),
            hasWebArea: true,
            frame: frame.isEmpty ? nil : frame
        )
    }

    public static func probeActiveWebTab(
        pid: Int32,
        bundleIdentifier: String? = nil,
        windowBoundsHint: RectF? = nil
    ) -> (windowTitle: String?, windowBounds: RectF?, webArea: WebAreaAXContext?) {
        guard AXIsProcessTrusted() else {
            return (nil, nil, nil)
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.035)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)

        guard let winEl = focusedOrMainWindow(of: appElement) else {
            return (nil, nil, nil)
        }
        let winTitle = copyStringAttribute(winEl, attribute: kAXTitleAttribute)
        let rawWinFrame = copyRectAttribute(winEl)
        let winBounds = rawWinFrame.isEmpty ? windowBoundsHint : rawWinFrame

        if let bounds = winBounds, bounds.width >= 40.0, bounds.height >= 40.0 {
            let probes = [
                CGPoint(x: bounds.x + bounds.width * 0.50, y: bounds.y + bounds.height * 0.50),
                CGPoint(x: bounds.x + bounds.width * 0.50, y: bounds.y + bounds.height * 0.35),
            ]
            for pt in probes {
                var hitRef: AXUIElement?
                guard AXUIElementCopyElementAtPosition(appElement, Float(pt.x), Float(pt.y), &hitRef) == .success,
                      let hitEl = hitRef else {
                    continue
                }
                let chain = collectAncestorChain(startingAt: hitEl, maxDepth: 18)
                for node in chain {
                    let role = copyStringAttribute(node, attribute: kAXRoleAttribute)
                    if let webArea = copyWebArea(node, role: role) {
                        return (winTitle, winBounds, webArea)
                    }
                }
            }
        }

        // Shallow BFS fallback skipping sticky chrome when positional hit missed AXWebArea.
        let deadline = Date().addingTimeInterval(0.015)
        let maxNodes = 45
        var queue: [(element: AXUIElement, depth: Int)] = [(winEl, 0)]
        var seen = Set<AXUIElement>([winEl])
        var idx = 0
        var visited = 0
        while idx < queue.count, visited < maxNodes, Date() < deadline {
            let (el, depth) = queue[idx]
            idx += 1
            visited += 1
            if depth > 0 {
                let role = copyStringAttribute(el, attribute: kAXRoleAttribute)
                let subrole = copyStringAttribute(el, attribute: kAXSubroleAttribute)
                if (role.map { stickyChromeAncestorIdentifiers.contains($0) } ?? false)
                    || (subrole.map { stickyChromeAncestorIdentifiers.contains($0) } ?? false) {
                    continue
                }
                if let webArea = copyWebArea(el, role: role) {
                    return (winTitle, winBounds, webArea)
                }
            }
            if visited < maxNodes, depth < 12 {
                let kids = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                for child in kids where !seen.contains(child) {
                    seen.insert(child)
                    queue.append((child, depth + 1))
                }
            }
        }
        return (winTitle, winBounds, nil)
    }

    public static func hitTest(
        at cgPoint: CGPoint,
        pid: Int32,
        bundleIdentifier: String? = nil,
        windowBoundsHint: RectF? = nil,
        forHover: Bool = false
    ) -> AXHitResult? {
        guard AXIsProcessTrusted() else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        configureMessagingTimeout(appElement, seconds: forHover ? 0.04 : axMessagingTimeoutSeconds)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)

        var hitRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(appElement, Float(cgPoint.x), Float(cgPoint.y), &hitRef)
        var chainWindow: AXUIElement? = nil
        var fallbackWindowTitle: String? = nil
        var fallbackWindowBounds: RectF? = windowBoundsHint
        var hitContainsWebArea = false

        if err == .success, let hitElement = hitRef {
            let chain = collectAncestorChain(startingAt: hitElement, maxDepth: maxParentDepth)
            let snapshots = forHover ? chain.map(snapshotHoverNode) : chain.map(snapshotNode)
            hitContainsWebArea = snapshots.contains(where: { $0.role == "AXWebArea" })
            if let winIdx = snapshots.firstIndex(where: { $0.role == "AXWindow" }) {
                chainWindow = chain[winIdx]
                fallbackWindowTitle = snapshots[winIdx].title
                fallbackWindowBounds = snapshots[winIdx].frame.isEmpty ? windowBoundsHint : snapshots[winIdx].frame
            } else {
                let windowInfo = extractWindowInfo(from: chain, appElement: appElement)
                fallbackWindowTitle = windowInfo.title
                fallbackWindowBounds = windowInfo.bounds ?? windowBoundsHint
            }
            let resolvedWindowBounds = fallbackWindowBounds

            if let validChain = selectGeometricallyValidHitChain(
                snapshots,
                at: cgPoint,
                windowBounds: resolvedWindowBounds
            ) {
                let targetSnapshot = validChain.target
                let ancestorSnapshots = validChain.ancestors
                let webArea = extractWebAreaContext(from: snapshots)
                let meta = buildElementMeta(
                    from: targetSnapshot,
                    ancestors: ancestorSnapshots,
                    windowBounds: resolvedWindowBounds
                )
                let secure = isSecureHierarchy(target: targetSnapshot, ancestors: ancestorSnapshots)
                let selectedText: String?
                if forHover {
                    selectedText = nil
                } else if secure {
                    selectedText = ReticleConstants.redactedSecureFieldValue
                } else {
                    selectedText = readSelectedText(from: hitElement, orFocusedIn: appElement)
                }
                return AXHitResult(
                    element: meta,
                    selectedText: selectedText,
                    isSecureField: secure,
                    webArea: webArea,
                    windowTitle: fallbackWindowTitle,
                    windowBounds: resolvedWindowBounds
                )
            }
        }

        // In browsers, positional hit-testing already reaches the deepest DOM leaf; if it landed on
        // AXWebArea background/margins during hover, avoid walking hundreds of DOM nodes.
        if forHover && (WebInspector.isKnownBrowser(bundleIdentifier: bundleIdentifier) || hitContainsWebArea) {
            return nil
        }

        // Fall back to bounded descendant traversal when macOS stops positional hit-testing
        // on a full-window root wrapper (e.g. SwiftUI AXHostingView behind `.mask`).
        guard let rootWindow = chainWindow ?? focusedOrMainWindow(of: appElement) else {
            return nil
        }
        return hitTestDescendantInTree(
            at: cgPoint,
            appElement: appElement,
            rootWindow: rootWindow,
            windowTitleHint: fallbackWindowTitle,
            windowBoundsHint: fallbackWindowBounds
        )
    }

    private static func hitTestDescendantInTree(
        at cgPoint: CGPoint,
        appElement: AXUIElement,
        rootWindow: AXUIElement,
        windowTitleHint: String?,
        windowBoundsHint: RectF?,
        maxNodes: Int = 480,
        timeoutSeconds: TimeInterval = 0.035
    ) -> AXHitResult? {
        let rootSnap = snapshotNode(rootWindow)
        let resolvedWindowBounds = (!rootSnap.frame.isEmpty ? rootSnap.frame : nil) ?? windowBoundsHint
        let resolvedWindowTitle = rootSnap.title ?? windowTitleHint
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        var queue: [(element: AXUIElement, ancestors: [AXNodeSnapshot], enclosingScrollFrame: RectF?, depth: Int)] = [
            (rootWindow, [], nil, 0),
        ]
        var seen = Set<AXUIElement>([rootWindow])
        var candidates: [(element: AXUIElement, target: AXNodeSnapshot, ancestors: [AXNodeSnapshot], depth: Int)] = []
        var index = 0
        var visited = 0

        while index < queue.count, visited < maxNodes, Date() < deadline {
            let (el, ancestors, enclosingScrollFrame, depth) = queue[index]
            index += 1
            visited += 1

            let snap = (depth == 0) ? rootSnap : snapshotNode(el)
            let isScrollContainer = (snap.role == "AXScrollArea" || snap.role == "AXWebArea") && !snap.frame.isEmpty
            if isScrollContainer && !snap.frame.cgRect.insetBy(dx: -4.0, dy: -4.0).contains(cgPoint) {
                continue
            }

            if depth > 0,
               !isRootOrFullWindowContainer(
                   role: snap.role,
                   subrole: snap.subrole,
                   frame: snap.frame,
                   windowBounds: resolvedWindowBounds
               ),
               snap.frame.width >= 3.0,
               snap.frame.height >= 3.0,
               snap.frame.cgRect.insetBy(dx: -3.0, dy: -3.0).contains(cgPoint) {
                let insideScroll: Bool
                if let sf = enclosingScrollFrame, !sf.isEmpty {
                    insideScroll = sf.cgRect.insetBy(dx: -2.0, dy: -2.0).contains(cgPoint)
                        && !snap.frame.cgRect.intersection(sf.cgRect).isEmpty
                } else {
                    insideScroll = true
                }
                if insideScroll {
                    candidates.append((el, snap, ancestors, depth))
                }
            }

            if visited < maxNodes, depth < maxParentDepth {
                let nextAncestors = Array(([snap] + ancestors).prefix(maxParentDepth - 1))
                let nextScrollFrame = isScrollContainer ? snap.frame : enclosingScrollFrame
                let kids = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                for child in kids where !seen.contains(child) {
                    seen.insert(child)
                    queue.append((child, nextAncestors, nextScrollFrame, depth + 1))
                }
            }
        }

        let tupleCandidates = candidates.map { ($0.target, $0.ancestors, $0.depth) }
        guard let picked = selectBestTreeHitCandidate(
            tupleCandidates,
            at: cgPoint,
            windowBounds: resolvedWindowBounds
        ) else {
            return nil
        }

        let pickedElement = candidates.first(where: {
            $0.target == picked.target && $0.ancestors == picked.ancestors
        })?.element
        let allSnaps = [picked.target] + picked.ancestors
        let webArea = extractWebAreaContext(from: allSnaps)
        let meta = buildElementMeta(
            from: picked.target,
            ancestors: picked.ancestors,
            windowBounds: resolvedWindowBounds
        )
        let secure = isSecureHierarchy(target: picked.target, ancestors: picked.ancestors)
        let selectedText: String? = if secure {
            ReticleConstants.redactedSecureFieldValue
        } else if let pickedElement {
            readSelectedText(from: pickedElement, orFocusedIn: appElement)
        } else {
            nil
        }

        return AXHitResult(
            element: meta,
            selectedText: selectedText,
            isSecureField: secure,
            webArea: webArea,
            windowTitle: resolvedWindowTitle,
            windowBounds: resolvedWindowBounds
        )
    }

    public static func warmUpSnapshot(
        pid: Int32,
        bundleIdentifier: String? = nil,
        windowBoundsHint: RectF? = nil,
        timeoutSeconds: TimeInterval = warmUpTimeoutSeconds
    ) -> AXWarmUpSnapshot {
        guard AXIsProcessTrusted() else {
            return AXWarmUpSnapshot(pid: pid, windowBounds: windowBoundsHint)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let appElement = AXUIElementCreateApplication(pid)
        configureMessagingTimeout(appElement)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)

        let windowElement = focusedOrMainWindow(of: appElement)
        let windowSnapshot = windowElement.map(snapshotNode)
        let resolvedBounds = (windowSnapshot?.frame.isEmpty == false ? windowSnapshot?.frame : nil) ?? windowBoundsHint

        var focusedMeta: TargetElementMeta?
        if let focusedEl = copyAXElementAttribute(appElement, attribute: kAXFocusedUIElementAttribute) {
            let chain = collectAncestorChain(startingAt: focusedEl, maxDepth: maxParentDepth)
            let snaps = chain.map(snapshotNode)
            if let first = snaps.first {
                focusedMeta = buildElementMeta(
                    from: first,
                    ancestors: Array(snaps.dropFirst()),
                    windowBounds: resolvedBounds
                )
            }
        }

        var cached: [TargetElementMeta] = []
        var webArea: WebAreaAXContext?
        var timedOut = false
        let initiallyKnownBrowser = WebInspector.isKnownBrowser(bundleIdentifier: bundleIdentifier)
        var sidebarSelection: String?
        var sidebarMinX = Double.greatestFiniteMagnitude
        var tabSelection: String?
        var headingSelection: String?
        var webSectionAnchor: String?
        var webSectionTop = Double.greatestFiniteMagnitude
        var webHeadingBest: String?
        var webHeadingTop = Double.greatestFiniteMagnitude
        let genericWebIDs: Set<String> = ["root", "app", "__next"]

        if let rootWindow = windowElement {
            let maxNodes = min(maxMarqueeNodes, 600)
            var queue: [(element: AXUIElement, ancestors: [AXNodeSnapshot], depth: Int)] = [(rootWindow, [], 0)]
            var seen = Set<AXUIElement>([rootWindow])
            var index = 0
            var visited = 0

            while index < queue.count {
                if Date() >= deadline {
                    timedOut = true
                    break
                }
                if visited >= maxNodes {
                    break
                }

                let (el, ancestors, depth) = queue[index]
                index += 1
                visited += 1

                let snap = snapshotNode(el)
                if webArea == nil && snap.role == "AXWebArea" {
                    webArea = WebAreaAXContext(
                        url: snap.documentURL,
                        pageTitle: snap.title,
                        hasWebArea: true,
                        frame: snap.frame.isEmpty ? nil : snap.frame
                    )
                }

                let isWebContext = initiallyKnownBrowser || webArea != nil
                if isWebContext {
                    if let vp = webArea?.frame ?? resolvedBounds,
                       !vp.isEmpty,
                       !rootContainerRoles.contains(snap.role ?? "") {
                        let inter = snap.frame.cgRect.intersection(vp.cgRect)
                        if !inter.isNull, !inter.isEmpty {
                            let anchorTop = max(snap.frame.y, vp.y)
                            let overlapsTop60 = Double(inter.minY) <= vp.y + vp.height * 0.60
                                && Double(inter.maxY) > vp.y + 8.0
                            if Double(inter.width) >= vp.width * 0.35
                                && Double(inter.height) >= 40.0
                                && overlapsTop60 {
                                let isBanner = snap.role == "AXLandmarkBanner" || snap.subrole == "AXLandmarkBanner"
                                let isContentInfo = snap.role == "AXLandmarkContentInfo" || snap.subrole == "AXLandmarkContentInfo"
                                let domID = (snap.domIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                let hasMeaningfulID = !domID.isEmpty && !genericWebIDs.contains(domID.lowercased())
                                var labelCandidate: String? = nil
                                if isBanner {
                                    if Double(inter.height) >= 120.0 {
                                        labelCandidate = hasMeaningfulID ? "#\(truncatePreview(domID, maxLength: 56))" : "header"
                                    }
                                } else if isContentInfo {
                                    labelCandidate = hasMeaningfulID ? "#\(truncatePreview(domID, maxLength: 56))" : "footer"
                                } else if hasMeaningfulID {
                                    labelCandidate = "#\(truncatePreview(domID, maxLength: 56))"
                                }
                                if let labelCandidate, anchorTop < webSectionTop {
                                    webSectionAnchor = labelCandidate
                                    webSectionTop = anchorTop
                                }
                            }
                        }

                        if snap.role == "AXHeading",
                           !snap.isSecureField,
                           isFrameVisibleInViewport(snap.frame, viewport: vp),
                           snap.frame.y < webHeadingTop,
                           let text = (snap.title ?? snap.label ?? snap.valuePreview)?
                               .trimmingCharacters(in: .whitespacesAndNewlines),
                           !text.isEmpty,
                           text != ReticleConstants.redactedSecureFieldValue {
                            webHeadingBest = truncatePreview(text, maxLength: 60)
                            webHeadingTop = snap.frame.y
                        }
                    }
                } else {
                    let role = snap.role ?? ""
                    if (role == "AXOutline" || role == "AXTable" || role == "AXList"),
                       isFrameVisibleInViewport(snap.frame, viewport: resolvedBounds) {
                        let isLeftSidebar = resolvedBounds.map {
                            snap.frame.x <= $0.x + $0.width * 0.35
                        } ?? true
                        let candidateX = snap.frame.x
                        if isLeftSidebar && (sidebarSelection == nil || candidateX < sidebarMinX) {
                            let selectedItem = copyAXElementArrayAttribute(el, attribute: kAXSelectedRowsAttribute).first
                                ?? copyAXElementArrayAttribute(el, attribute: kAXSelectedChildrenAttribute).first
                            if let selectedItem,
                               let rowText = readableText(in: selectedItem) {
                                sidebarSelection = rowText
                                sidebarMinX = candidateX
                            }
                        }
                    } else if sidebarSelection == nil,
                              (role == "AXRow" || role == "AXCell" || role == "AXButton" || role == "AXRadioButton"),
                              isFrameVisibleInViewport(snap.frame, viewport: resolvedBounds) {
                        let isLeftSidebar = resolvedBounds.map {
                            snap.frame.x <= $0.x + $0.width * 0.35
                        } ?? true
                        if isLeftSidebar,
                           copySelectedAttribute(el),
                           let rowText = readableText(in: el) {
                            sidebarSelection = rowText
                            sidebarMinX = snap.frame.x
                        }
                    }

                    if tabSelection == nil,
                       role == "AXTabGroup" || role == "AXRadioGroup",
                       isFrameVisibleInViewport(snap.frame, viewport: resolvedBounds) {
                        let isNearTop = resolvedBounds.map {
                            snap.frame.y <= $0.y + $0.height * 0.35
                        } ?? true
                        if isNearTop {
                            let tabCandidates = copyAXElementArrayAttribute(el, attribute: kAXTabsAttribute)
                                + copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                            for child in tabCandidates {
                                guard copySelectedAttribute(child) else { continue }
                                let childSnap = snapshotNode(child)
                                guard !childSnap.isSecureField else { continue }
                                if !childSnap.frame.isEmpty,
                                   !isFrameVisibleInViewport(childSnap.frame, viewport: resolvedBounds) {
                                    continue
                                }
                                if let label = (childSnap.title ?? childSnap.label)?
                                    .trimmingCharacters(in: .whitespacesAndNewlines),
                                   !label.isEmpty,
                                   label != ReticleConstants.redactedSecureFieldValue {
                                    tabSelection = truncatePreview(label, maxLength: 60)
                                    break
                                }
                            }
                        }
                    } else if tabSelection == nil,
                              (role == "AXRadioButton" || role == "AXTab"),
                              !snap.isSecureField,
                              isFrameVisibleInViewport(snap.frame, viewport: resolvedBounds) {
                        let isNearTop = resolvedBounds.map {
                            snap.frame.y <= $0.y + $0.height * 0.35
                        } ?? true
                        if isNearTop,
                           copySelectedAttribute(el),
                           let label = (snap.title ?? snap.label)?
                               .trimmingCharacters(in: .whitespacesAndNewlines),
                           !label.isEmpty,
                           label != ReticleConstants.redactedSecureFieldValue {
                            tabSelection = truncatePreview(label, maxLength: 60)
                        }
                    }

                    if headingSelection == nil,
                       snap.role == "AXHeading",
                       !snap.isSecureField,
                       isFrameVisibleInViewport(snap.frame, viewport: resolvedBounds) {
                        let isContentColumn = resolvedBounds.map {
                            snap.frame.x >= $0.x + $0.width * 0.16
                        } ?? true
                        let isNearTop = resolvedBounds.map {
                            snap.frame.y <= $0.y + $0.height * 0.35
                        } ?? true
                        if isContentColumn && isNearTop,
                           let text = (snap.title ?? snap.label ?? snap.valuePreview)?
                               .trimmingCharacters(in: .whitespacesAndNewlines),
                           !text.isEmpty,
                           text != ReticleConstants.redactedSecureFieldValue {
                            headingSelection = truncatePreview(text, maxLength: 60)
                        }
                    }
                }

                if depth > 0, !snap.frame.isEmpty {
                    let meta = buildElementMeta(
                        from: snap,
                        ancestors: ancestors,
                        windowBounds: resolvedBounds
                    )
                    cached.append(meta)
                }

                if visited < maxNodes, depth < maxParentDepth {
                    let nextAncestors = Array(([snap] + ancestors).prefix(maxParentDepth - 1))
                    let kids = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                    for child in kids where !seen.contains(child) {
                        seen.insert(child)
                        queue.append((child, nextAncestors, depth + 1))
                    }
                }
            }
        }

        let appTitle = copyStringAttribute(appElement, attribute: kAXTitleAttribute)
        let isWebSurface = initiallyKnownBrowser || webArea != nil
        if !isWebSurface && (sidebarSelection == nil || headingSelection == nil) {
            let fallback = inferSwiftUIViewContextFallback(from: cached, windowBounds: resolvedBounds)
            sidebarSelection = sidebarSelection ?? fallback.sidebarHeader
            headingSelection = headingSelection ?? fallback.contentHeading
        }
        let viewContext = composeViewContext(
            sidebarSelection: isWebSurface ? webSectionAnchor : sidebarSelection,
            tabSelection: isWebSurface ? nil : tabSelection,
            heading: isWebSurface ? webHeadingBest : headingSelection,
            windowTitle: windowSnapshot?.title,
            appName: appTitle
        )

        return AXWarmUpSnapshot(
            pid: pid,
            windowTitle: windowSnapshot?.title,
            windowBounds: resolvedBounds,
            viewContext: viewContext,
            webArea: webArea,
            focusedElement: focusedMeta,
            cachedElements: cached,
            timedOut: timedOut
        )
    }

    public static func collectElements(
        in marqueeRect: RectF,
        pid: Int32,
        bundleIdentifier: String? = nil,
        windowBoundsHint: RectF? = nil,
        maxNodes: Int = maxMarqueeNodes,
        timeoutSeconds: TimeInterval = marqueeTimeoutSeconds
    ) -> (elements: [TargetElementMeta], timedOut: Bool) {
        guard AXIsProcessTrusted(), !marqueeRect.isEmpty else {
            return ([], false)
        }

        let appElement = AXUIElementCreateApplication(pid)
        configureMessagingTimeout(appElement)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)

        let windowElement = focusedOrMainWindow(of: appElement)
        let allWindows = copyAXElementArrayAttribute(appElement, attribute: kAXWindowsAttribute)
        let roots: [AXUIElement]
        if let windowElement {
            roots = [windowElement]
        } else if !allWindows.isEmpty {
            roots = Array(allWindows.prefix(3))
        } else {
            roots = [appElement]
        }

        let resolvedWindowBounds = (windowElement.map(snapshotNode)?.frame).flatMap { $0.isEmpty ? nil : $0 } ?? windowBoundsHint
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var matched: [TargetElementMeta] = []

        let traversal = traverseAXTree(roots: roots, maxNodes: maxNodes, deadline: deadline) { el, depth in
            guard depth > 0 else { return }
            let snap = snapshotNode(el)
            guard !snap.frame.isEmpty else { return }
            guard rectsIntersect(snap.frame, marqueeRect) else { return }

            // Skip oversized top-level scroll/group containers that completely swallow the marquee unless leaf.
            let children = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
            let isContainer = !children.isEmpty && (
                snap.role == "AXWindow" ||
                snap.role == "AXApplication" ||
                snap.role == "AXScrollArea" ||
                snap.role == "AXWebArea"
            )
            if isContainer {
                return
            }

            let chain = collectAncestorChain(startingAt: el, maxDepth: maxParentDepth)
            let ancestorSnaps = chain.dropFirst().map(snapshotNode)
            let meta = buildElementMeta(
                from: snap,
                ancestors: Array(ancestorSnaps),
                windowBounds: resolvedWindowBounds
            )
            matched.append(meta)
        }

        return (matched, traversal.timedOut)
    }

    public static func currentSelectedText(pid: Int32) -> (text: String?, isSecure: Bool) {
        let ctx = currentSelectedTextContext(pid: pid)
        return (ctx.text, ctx.isSecure)
    }

    public static func currentSelectedTextContext(pid: Int32) -> (text: String?, isSecure: Bool, focusedFrame: RectF?) {
        guard AXIsProcessTrusted() else {
            return (nil, false, nil)
        }
        let appElement = AXUIElementCreateApplication(pid)
        configureMessagingTimeout(appElement)
        guard let focusedEl = copyAXElementAttribute(appElement, attribute: kAXFocusedUIElementAttribute) else {
            return (nil, false, nil)
        }
        let chain = collectAncestorChain(startingAt: focusedEl, maxDepth: maxParentDepth)
        let snaps = chain.map(snapshotNode)
        let focusedFrame = snaps.first.flatMap { $0.frame.isEmpty ? nil : $0.frame }
        if let first = snaps.first, isSecureHierarchy(target: first, ancestors: Array(snaps.dropFirst())) {
            return (ReticleConstants.redactedSecureFieldValue, true, focusedFrame)
        }
        return (readSelectedText(from: focusedEl, orFocusedIn: appElement), false, focusedFrame)
    }

    // MARK: - Live Scroll Anchors (Fast Off-Main-Actor Position Re-Query)

    public struct ScrollAreaMetrics: Sendable, Equatable {
        public let id: String
        public let rawFrame: RectF
        public let effectiveViewport: RectF
        public let contentSize: CGSize?
        public let scrollOffset: CGPoint?

        public init(
            id: String,
            rawFrame: RectF,
            effectiveViewport: RectF,
            contentSize: CGSize?,
            scrollOffset: CGPoint?
        ) {
            self.id = id
            self.rawFrame = rawFrame
            self.effectiveViewport = effectiveViewport
            self.contentSize = contentSize
            self.scrollOffset = scrollOffset
        }

        public static func makeColumnID(for frame: RectF) -> String {
            let qx = Int((frame.x / 8.0).rounded())
            let qy = Int((frame.y / 8.0).rounded())
            let qw = Int((frame.width / 8.0).rounded())
            let qh = Int((frame.height / 8.0).rounded())
            return "sa_\(qx)_\(qy)_\(qw)_\(qh)"
        }
    }

    public final class LiveScrollAreaHandle: @unchecked Sendable {
        fileprivate let element: AXUIElement
        public let id: String
        public let pid: Int32
        public let siblingChromeRects: [RectF]
        public let initialMetrics: ScrollAreaMetrics

        fileprivate init(
            element: AXUIElement,
            id: String,
            pid: Int32,
            siblingChromeRects: [RectF],
            initialMetrics: ScrollAreaMetrics
        ) {
            self.element = element
            self.id = id
            self.pid = pid
            self.siblingChromeRects = siblingChromeRects
            self.initialMetrics = initialMetrics
            AXUIElementSetMessagingTimeout(element, 0.03)
        }
    }

    private static let siblingHeaderChromeRoles: Set<String> = [
        "AXButton",
        "AXToolbar",
        "AXPopUpButton",
        "AXMenuButton",
        "AXTextField",
        "AXSearchField",
        "AXTabGroup",
        "AXRadioGroup",
    ]

    /// Insets the top edge of a full-height `AXScrollArea` below fixed non-descendant
    /// sibling header chrome (such as translucent unified titlebar/capsule overlays).
    public static func computeEffectiveScrollViewport(
        scrollFrame: RectF,
        siblingChromeRects: [RectF]
    ) -> RectF {
        guard !scrollFrame.isEmpty else { return scrollFrame }
        let minOverlapX = min(24.0, scrollFrame.width * 0.25)
        var topY = scrollFrame.y
        let bottomY = scrollFrame.y + scrollFrame.height

        for chrome in siblingChromeRects where !chrome.isEmpty {
            let overlapX = min(scrollFrame.x + scrollFrame.width, chrome.x + chrome.width)
                - max(scrollFrame.x, chrome.x)
            guard overlapX >= minOverlapX else { continue }
            let chromeBottom = chrome.y + chrome.height
            if chrome.height >= 16.0,
               chrome.height <= 88.0,
               chrome.y <= scrollFrame.y + 52.0,
               chromeBottom > scrollFrame.y + 16.0,
               chromeBottom <= scrollFrame.y + 92.0 {
                topY = max(topY, chromeBottom)
            }
        }

        let remainingHeight = bottomY - topY
        guard remainingHeight >= max(60.0, scrollFrame.height * 0.40) else {
            return scrollFrame
        }
        return RectF(x: scrollFrame.x, y: topY, width: scrollFrame.width, height: remainingHeight)
    }

    public static func computeScrollAreaOffset(
        frame: RectF,
        contentSize: CGSize,
        horizontalValue: Double?,
        verticalValue: Double?
    ) -> CGPoint? {
        guard contentSize.width.isFinite, contentSize.height.isFinite,
              (contentSize.width > 0.0 || contentSize.height > 0.0) else {
            return nil
        }
        let maxX = max(0.0, Double(contentSize.width) - frame.width)
        let maxY = max(0.0, Double(contentSize.height) - frame.height)
        let hasScrollableX = maxX > 0.5
        let hasScrollableY = maxY > 0.5
        guard hasScrollableX || hasScrollableY else {
            return nil
        }
        if hasScrollableY && verticalValue == nil {
            return nil
        }
        if hasScrollableX && horizontalValue == nil {
            return nil
        }
        let clampedH = hasScrollableX ? min(1.0, max(0.0, horizontalValue ?? 0.0)) : 0.0
        let clampedV = hasScrollableY ? min(1.0, max(0.0, verticalValue ?? 0.0)) : 0.0
        return CGPoint(x: clampedH * maxX, y: clampedV * maxY)
    }

    public static func readScrollAreaOffset(
        element: AXUIElement,
        frame: RectF
    ) -> (contentSize: CGSize?, scrollOffset: CGPoint?) {
        guard let contentSize = copySizeAttribute(element, attribute: "AXContentSize") else {
            return (nil, nil)
        }
        let vBar = copyAXElementAttribute(element, attribute: kAXVerticalScrollBarAttribute)
        let hBar = copyAXElementAttribute(element, attribute: kAXHorizontalScrollBarAttribute)
        let vVal = vBar.flatMap { copyDoubleAttribute($0, attribute: kAXValueAttribute) }
        let hVal = hBar.flatMap { copyDoubleAttribute($0, attribute: kAXValueAttribute) }
        guard let offset = computeScrollAreaOffset(
            frame: frame,
            contentSize: contentSize,
            horizontalValue: hVal,
            verticalValue: vVal
        ) else {
            return (nil, nil)
        }
        return (contentSize, offset)
    }

    public static func discoverScrollAreas(
        pid: Int32,
        bundleIdentifier: String? = nil,
        windowBoundsHint: RectF? = nil
    ) -> [LiveScrollAreaHandle] {
        guard AXIsProcessTrusted() else {
            return []
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)
        guard let rootWindow = focusedOrMainWindow(of: appElement) else {
            return []
        }
        _ = windowBoundsHint

        let deadline = Date().addingTimeInterval(0.035)
        let maxNodes = 260
        var queue: [(element: AXUIElement, enclosingScrollAreaID: String?, depth: Int)] = [(rootWindow, nil, 0)]
        var seen = Set<AXUIElement>([rootWindow])
        var rawAreas: [(element: AXUIElement, id: String, frame: RectF)] = []
        var siblingChrome: [RectF] = []
        var index = 0
        var visited = 0

        while index < queue.count, visited < maxNodes, Date() < deadline {
            let (el, enclosingID, depth) = queue[index]
            index += 1
            visited += 1

            var nextEnclosing = enclosingID
            if depth > 0 {
                let role = copyStringAttribute(el, attribute: kAXRoleAttribute) ?? ""
                let frame = copyRectAttribute(el)
                if role == "AXScrollArea", frame.width >= 100.0, frame.height >= 80.0 {
                    let id = ScrollAreaMetrics.makeColumnID(for: frame)
                    if !rawAreas.contains(where: { $0.id == id }) {
                        rawAreas.append((el, id, frame))
                    }
                    nextEnclosing = id
                } else if enclosingID == nil,
                          siblingHeaderChromeRoles.contains(role),
                          frame.height >= 18.0,
                          frame.height <= 84.0 {
                    siblingChrome.append(frame)
                }
            }

            if visited < maxNodes, depth < maxParentDepth {
                let kids = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                for child in kids where !seen.contains(child) {
                    seen.insert(child)
                    queue.append((child, nextEnclosing, depth + 1))
                }
            }
        }

        return rawAreas.map { area in
            let effective = computeEffectiveScrollViewport(scrollFrame: area.frame, siblingChromeRects: siblingChrome)
            let (csz, offset) = readScrollAreaOffset(element: area.element, frame: area.frame)
            let metrics = ScrollAreaMetrics(
                id: area.id,
                rawFrame: area.frame,
                effectiveViewport: effective,
                contentSize: csz,
                scrollOffset: offset
            )
            return LiveScrollAreaHandle(
                element: area.element,
                id: area.id,
                pid: pid,
                siblingChromeRects: siblingChrome,
                initialMetrics: metrics
            )
        }
    }

    public static func refreshScrollAreaMetrics(_ handle: LiveScrollAreaHandle) -> ScrollAreaMetrics? {
        let frame = copyRectAttribute(handle.element)
        guard frame.width >= 60.0, frame.height >= 60.0 else {
            return nil
        }
        let effective = computeEffectiveScrollViewport(scrollFrame: frame, siblingChromeRects: handle.siblingChromeRects)
        let (csz, offset) = readScrollAreaOffset(element: handle.element, frame: frame)
        return ScrollAreaMetrics(
            id: handle.id,
            rawFrame: frame,
            effectiveViewport: effective,
            contentSize: csz,
            scrollOffset: offset
        )
    }

    public static let nonScrollableChromeRoles: Set<String> = [
        "AXScrollBar",
        "AXMenuBar",
        "AXToolbar",
        "AXTabGroup",
    ]

    public static let mainLandmarkIdentifiers: Set<String> = [
        "AXLandmarkMain",
        "AXMain",
    ]

    public static let listWrapperRoles: Set<String> = [
        "AXList",
        "AXTable",
        "AXOutline",
        "AXBrowser",
        "AXGrid",
    ]

    public static let stickyChromeAncestorIdentifiers: Set<String> = [
        "AXBanner",
        "AXNavigation",
        "AXLandmarkBanner",
        "AXLandmarkNavigation",
        "AXLandmarkComplementary",
        "AXHeader",
        "AXToolbar",
        "AXMenuBar",
        "AXTabGroup",
    ]

    private static let stickyLandmarkIdentifiers: Set<String> = [
        "AXBanner",
        "AXNavigation",
        "AXLandmarkBanner",
        "AXLandmarkNavigation",
    ]

    /// Validates that an AX node frame represents a rigid, interior, non-viewport-clamped leaf
    /// suitable for direct or multi-leaf consensus scroll tracking (rejecting Chromium/Arc
    /// viewport-clamped wrappers and edge-shrunk off-screen ghosts).
    public static func isUnclampedRigidLeaf(
        frame: RectF,
        captureFrame: RectF? = nil,
        role: String?,
        subrole: String? = nil,
        viewport: RectF?,
        forRelayPool: Bool = false,
        allowTallNarrowColumn: Bool = false
    ) -> Bool {
        if let role {
            if rootContainerRoles.contains(role) || nonScrollableChromeRoles.contains(role) {
                return false
            }
            if forRelayPool && (stickyLandmarkIdentifiers.contains(role) || stickyChromeAncestorIdentifiers.contains(role) || listWrapperRoles.contains(role)) {
                return false
            }
        }
        if forRelayPool, let subrole, stickyLandmarkIdentifiers.contains(subrole) || stickyChromeAncestorIdentifiers.contains(subrole) {
            return false
        }
        guard frame.width.isFinite, frame.height.isFinite, frame.x.isFinite, frame.y.isFinite,
              frame.width >= 6.0, frame.height >= 6.0 else {
            return false
        }
        if let vp = viewport, !vp.isEmpty {
            let allowTall = (forRelayPool || allowTallNarrowColumn) && frame.width <= vp.width * 0.80
            let maxHeight = allowTall ? min(760.0, vp.height * 0.80) : min(420.0, vp.height * 0.55)
            guard frame.height <= maxHeight else {
                return false
            }
            guard frame.width <= vp.width * 0.94 || frame.height <= 180.0 else {
                return false
            }
            let topMargin = forRelayPool ? min(64.0, vp.height * 0.09) : 4.0
            let bottomMargin = forRelayPool ? 16.0 : 4.0
            let minAllowedY = vp.y + topMargin
            let maxAllowedY = vp.y + vp.height - bottomMargin
            guard maxAllowedY > minAllowedY,
                  frame.y >= minAllowedY,
                  (frame.y + frame.height) <= maxAllowedY else {
                return false
            }
        }
        if let cap = captureFrame {
            guard abs(frame.width - cap.width) <= 2.5,
                  abs(frame.height - cap.height) <= 2.5 else {
                return false
            }
        }
        return true
    }

    /// Validates whether an AX node can serve as a direct annotation anchor. Unlike relay-pool
    /// leaves, direct anchors may be taller than 420pt or full-bleed width as long as they are not
    /// root/main chrome containers and have at least one unclamped vertical edge inside `viewport`.
    public static func isEligibleDirectAnchorFrame(
        frame: RectF,
        role: String?,
        subrole: String? = nil,
        viewport: RectF?
    ) -> Bool {
        if let role {
            if rootContainerRoles.contains(role)
                || nonScrollableChromeRoles.contains(role)
                || mainLandmarkIdentifiers.contains(role) {
                return false
            }
        }
        if let subrole, mainLandmarkIdentifiers.contains(subrole) {
            return false
        }
        guard frame.x.isFinite, frame.y.isFinite, frame.width.isFinite, frame.height.isFinite,
              frame.width >= 6.0, frame.height >= 6.0 else {
            return false
        }
        if let vp = viewport, !vp.isEmpty {
            let horizOverlap = min(frame.x + frame.width, vp.x + vp.width) - max(frame.x, vp.x)
            guard horizOverlap >= 4.0 else {
                return false
            }
            let vpBottom = vp.y + vp.height
            let topUnclamped = frame.y >= vp.y + 5.0 && frame.y <= vpBottom - 8.0
            let bottomUnclamped = (frame.y + frame.height) <= vpBottom - 5.0 && (frame.y + frame.height) >= vp.y + 8.0
            guard topUnclamped || bottomUnclamped else {
                return false
            }
        }
        return true
    }

    /// Context-aware direct-anchor gate that additionally rejects virtualized list/column wrappers
    /// (such as `AXList` on x.com), sticky top bars, and off-column sidebar cards when anchoring
    /// freeform area (`region`) or element annotations.
    public static func isEligibleDirectAnchorCandidate(
        frame: RectF,
        role: String?,
        subrole: String? = nil,
        ancestorRolesAndSubroles: [String] = [],
        viewport: RectF?,
        targetBoundsHint: RectF? = nil,
        isRegionTarget: Bool = false
    ) -> Bool {
        guard isEligibleDirectAnchorFrame(
            frame: frame,
            role: role,
            subrole: subrole,
            viewport: viewport
        ) else {
            return false
        }
        if let role, listWrapperRoles.contains(role) {
            if isRegionTarget {
                return false
            }
            if let vp = viewport, !vp.isEmpty, frame.height >= vp.height * 0.75 {
                return false
            }
            if let hint = targetBoundsHint,
               (abs(frame.width - hint.width) > 16.0 || abs(frame.height - hint.height) > 16.0) {
                return false
            }
        }
        if let vp = viewport, !vp.isEmpty {
            let vpBottom = vp.y + vp.height
            if frame.height >= vp.height * 0.82 {
                let exactElementMatch = !isRegionTarget
                    && (targetBoundsHint.map { abs(frame.height - $0.height) <= 20.0 } ?? false)
                if !exactElementMatch {
                    return false
                }
            }
            if let hint = targetBoundsHint, !hint.isEmpty {
                let edgeClamped = frame.y <= vp.y + 5.0 || (frame.y + frame.height) >= vpBottom - 5.0
                if edgeClamped && frame.height > max(hint.height + 64.0, hint.height * 1.35) {
                    return false
                }
            }
        }
        if isRegionTarget {
            if ancestorRolesAndSubroles.contains(where: { stickyChromeAncestorIdentifiers.contains($0) }) {
                let containedInHeader = targetBoundsHint.map { hint in
                    hint.height <= 88.0 && frame.cgRect.insetBy(dx: -8.0, dy: -8.0).contains(hint.cgRect)
                } ?? false
                if !containedInHeader {
                    return false
                }
            }
            if let vp = viewport, !vp.isEmpty, (frame.y + frame.height) <= vp.y + 60.0 {
                let regionInsideTopBar = targetBoundsHint.map { ($0.y + $0.height) <= vp.y + 68.0 } ?? false
                if !regionInsideTopBar {
                    return false
                }
            }
            if let hint = targetBoundsHint, !hint.isEmpty {
                let centerInside = hint.cgRect.insetBy(dx: -12.0, dy: -12.0).contains(
                    CGPoint(x: frame.x + frame.width * 0.5, y: frame.y + frame.height * 0.5)
                )
                let inter = frame.cgRect.intersection(hint.cgRect)
                let overlapOK = !inter.isNull
                    && Double(inter.width) >= min(frame.width, hint.width) * 0.50
                    && Double(inter.height) >= min(frame.height, hint.height) * 0.35
                if !centerInside && !overlapOK {
                    return false
                }
            }
        }
        return true
    }

    public static func queryUnclampedLiveFrame(
        of anchor: LiveAXAnchor,
        viewport: RectF?
    ) -> RectF? {
        let frame = copyRectAttribute(anchor.element)
        guard isUnclampedRigidLeaf(
            frame: frame,
            captureFrame: anchor.captureFrame,
            role: anchor.role,
            subrole: anchor.subrole,
            viewport: viewport,
            forRelayPool: false,
            allowTallNarrowColumn: true
        ) else {
            return nil
        }
        return frame
    }

    public static func observeDirectAnchor(
        of anchor: LiveAXAnchor,
        viewport: RectF?
    ) -> TargetPipeline.DirectAnchorObservation {
        let frame = copyRectAttribute(anchor.element)
        return TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: frame,
            captureFrame: anchor.captureFrame,
            role: anchor.role,
            subrole: anchor.subrole,
            viewport: viewport
        )
    }

    public static func sampleViewportRelayAnchors(
        pid: Int32,
        bundleIdentifier: String? = nil,
        probePoints: [CGPoint] = [],
        windowBoundsHint: RectF? = nil,
        targetBoundsHint: RectF? = nil,
        scrollFocusX: Double? = nil,
        isRegionTarget: Bool = false,
        maxRelayAnchors: Int = 6
    ) -> (viewport: RectF?, directAnchor: LiveAXAnchor?, relayAnchors: [LiveAXAnchor]) {
        guard AXIsProcessTrusted() else {
            return (windowBoundsHint, nil, [])
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)

        let windowEl = focusedOrMainWindow(of: appElement)
        let windowFrame = windowEl.map(copyRectAttribute).flatMap { $0.isEmpty ? nil : $0 }

        var scrollContainer: (element: AXUIElement, frame: RectF)? = nil
        var hitChains: [(point: CGPoint, nodes: [AXUIElement])] = []

        for pt in probePoints {
            var hitRef: AXUIElement?
            if AXUIElementCopyElementAtPosition(appElement, Float(pt.x), Float(pt.y), &hitRef) == .success,
               let hitEl = hitRef {
                let chain = collectAncestorChain(startingAt: hitEl, maxDepth: maxParentDepth)
                hitChains.append((pt, chain))
                if scrollContainer == nil {
                    for node in chain {
                        let role = copyStringAttribute(node, attribute: kAXRoleAttribute) ?? ""
                        if role == "AXWebArea" || role == "AXScrollArea" {
                            let frame = copyRectAttribute(node)
                            if !frame.isEmpty {
                                scrollContainer = (node, frame)
                                break
                            }
                        }
                    }
                }
            }
        }

        if scrollContainer == nil, let windowEl {
            let primaryPoint = probePoints.first
            let deadline = Date().addingTimeInterval(0.025)
            var bestWeb: (element: AXUIElement, frame: RectF, area: Double)? = nil
            var bestScroll: (element: AXUIElement, frame: RectF, area: Double)? = nil
            _ = traverseAXTree(roots: [windowEl], maxNodes: 90, deadline: deadline) { el, _ in
                let role = copyStringAttribute(el, attribute: kAXRoleAttribute) ?? ""
                guard role == "AXWebArea" || role == "AXScrollArea" else { return }
                let frame = copyRectAttribute(el)
                guard !frame.isEmpty else { return }
                if let primaryPoint, !frame.cgRect.contains(primaryPoint) {
                    return
                }
                let area = frame.width * frame.height
                if role == "AXWebArea" {
                    if bestWeb == nil || area > bestWeb!.area {
                        bestWeb = (el, frame, area)
                    }
                } else {
                    if bestScroll == nil || area > bestScroll!.area {
                        bestScroll = (el, frame, area)
                    }
                }
            }
            if let best = bestWeb ?? bestScroll {
                scrollContainer = (best.element, best.frame)
            }
        }

        let viewport = scrollContainer?.frame ?? windowFrame ?? windowBoundsHint

        var directAnchor: LiveAXAnchor? = nil
        var fallbackSmallDirectAnchor: LiveAXAnchor? = nil
        let hintArea = targetBoundsHint.map { $0.width * $0.height } ?? 0.0
        let isLargeRegionHint = hintArea > 4000.0
        for entry in hitChains where directAnchor == nil {
            let metaChain: [(node: AXUIElement, role: String?, subrole: String?)] = entry.nodes.map { node in
                (
                    node,
                    copyStringAttribute(node, attribute: kAXRoleAttribute),
                    copyStringAttribute(node, attribute: kAXSubroleAttribute)
                )
            }
            for (idx, item) in metaChain.enumerated() {
                let node = item.node
                let role = item.role
                let subrole = item.subrole
                let frame = copyRectAttribute(node)
                var ancestorStrings: [String] = []
                ancestorStrings.reserveCapacity((metaChain.count - idx) * 2)
                for anc in metaChain[idx...] {
                    if let r = anc.role { ancestorStrings.append(r) }
                    if let s = anc.subrole { ancestorStrings.append(s) }
                }
                if isEligibleDirectAnchorCandidate(
                    frame: frame,
                    role: role,
                    subrole: subrole,
                    ancestorRolesAndSubroles: ancestorStrings,
                    viewport: viewport,
                    targetBoundsHint: targetBoundsHint,
                    isRegionTarget: isRegionTarget
                ), frame.cgRect.insetBy(dx: -8.0, dy: -8.0).contains(entry.point) {
                    if isLargeRegionHint, let hint = targetBoundsHint {
                        let isStickyLandmark = (role.map { stickyLandmarkIdentifiers.contains($0) } ?? false)
                            || (subrole.map { stickyLandmarkIdentifiers.contains($0) } ?? false)
                        let hintContainedInHeader = frame.cgRect.insetBy(dx: -4.0, dy: -4.0).contains(hint.cgRect) && hint.height <= 96.0
                        if isStickyLandmark && !hintContainedInHeader {
                            continue
                        }
                        let anchor = LiveAXAnchor(
                            element: node,
                            captureFrame: frame,
                            pid: pid,
                            role: role,
                            subrole: subrole
                        )
                        if (frame.width * frame.height) >= hintArea * 0.08 {
                            directAnchor = anchor
                            break
                        } else if fallbackSmallDirectAnchor == nil {
                            fallbackSmallDirectAnchor = anchor
                        }
                        continue
                    }
                    directAnchor = LiveAXAnchor(
                        element: node,
                        captureFrame: frame,
                        pid: pid,
                        role: role,
                        subrole: subrole
                    )
                    break
                }
            }
        }
        if directAnchor == nil {
            directAnchor = fallbackSmallDirectAnchor
        }

        if directAnchor == nil,
           let hint = targetBoundsHint,
           !hint.isEmpty,
           let root = scrollContainer?.element ?? windowEl {
            let deadline = Date().addingTimeInterval(0.020)
            let maxNodes = 160
            var queue: [(element: AXUIElement, depth: Int, ancestors: [String])] = [(root, 0, [])]
            var seen = Set<AXUIElement>([root])
            var idx = 0
            var visited = 0

            var bestElement: (anchor: LiveAXAnchor, dist: Double)? = nil
            var bestSubstantialRegion: (anchor: LiveAXAnchor, interArea: Double)? = nil
            var bestFallbackRegion: (anchor: LiveAXAnchor, interArea: Double)? = nil

            while idx < queue.count, visited < maxNodes, Date() < deadline {
                let (el, depth, ancestors) = queue[idx]
                idx += 1
                visited += 1

                var nextAncestors = ancestors
                if depth > 0 {
                    let role = copyStringAttribute(el, attribute: kAXRoleAttribute)
                    let subrole = copyStringAttribute(el, attribute: kAXSubroleAttribute)
                    if let role { nextAncestors.append(role) }
                    if let subrole { nextAncestors.append(subrole) }

                    let frame = copyRectAttribute(el)
                    let isStickyChromeNode = (role.map { stickyChromeAncestorIdentifiers.contains($0) } ?? false)
                        || (subrole.map { stickyChromeAncestorIdentifiers.contains($0) } ?? false)
                    if isStickyChromeNode {
                        let hintInStickyHeader = hint.height <= 88.0
                            && !frame.isEmpty
                            && frame.cgRect.insetBy(dx: -4.0, dy: -4.0).contains(hint.cgRect)
                        if !hintInStickyHeader {
                            continue
                        }
                    }

                    if !frame.isEmpty {
                        let inter = frame.cgRect.intersection(hint.cgRect)
                        if !inter.isNull, inter.width >= 4.0, inter.height >= 4.0,
                           isEligibleDirectAnchorCandidate(
                            frame: frame,
                            role: role,
                            subrole: subrole,
                            ancestorRolesAndSubroles: nextAncestors,
                            viewport: viewport,
                            targetBoundsHint: hint,
                            isRegionTarget: isRegionTarget
                           ) {
                            let anchor = LiveAXAnchor(
                                element: el,
                                captureFrame: frame,
                                pid: pid,
                                role: role,
                                subrole: subrole
                            )
                            if !isRegionTarget {
                                let dist = abs(frame.x - hint.x)
                                    + abs(frame.y - hint.y)
                                    + abs(frame.width - hint.width)
                                    + abs(frame.height - hint.height)
                                if bestElement == nil || dist < bestElement!.dist {
                                    bestElement = (anchor, dist)
                                }
                            } else {
                                let interArea = Double(inter.width * inter.height)
                                let nodeArea = frame.width * frame.height
                                let minSubstantial = min(hintArea * 0.08, 1200.0)
                                let maxSubstantial = max(hintArea * 2.5, 16000.0)
                                if nodeArea >= minSubstantial && nodeArea <= maxSubstantial {
                                    if bestSubstantialRegion == nil || interArea > bestSubstantialRegion!.interArea {
                                        bestSubstantialRegion = (anchor, interArea)
                                    }
                                } else if bestFallbackRegion == nil || interArea > bestFallbackRegion!.interArea {
                                    bestFallbackRegion = (anchor, interArea)
                                }
                            }
                        }
                    }
                }

                if visited < maxNodes, depth < maxParentDepth {
                    let kids = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                    for child in kids where !seen.contains(child) {
                        seen.insert(child)
                        queue.append((child, depth + 1, nextAncestors))
                    }
                }
            }

            if !isRegionTarget {
                directAnchor = bestElement?.anchor
            } else {
                directAnchor = bestSubstantialRegion?.anchor ?? bestFallbackRegion?.anchor
            }
        }

        var relayAnchors: [LiveAXAnchor] = []
        if maxRelayAnchors > 0 {
            var bandBuckets: [[LiveAXAnchor]] = [[], [], []]
            var seenFrames: [RectF] = []

            func appendRelayCandidate(_ anchor: LiveAXAnchor) {
                let frame = anchor.captureFrame
                let duplicate = seenFrames.contains { prev in
                    abs(prev.x - frame.x) <= 4.0 &&
                    abs(prev.y - frame.y) <= 4.0 &&
                    abs(prev.width - frame.width) <= 6.0 &&
                    abs(prev.height - frame.height) <= 6.0
                }
                guard !duplicate else { return }
                seenFrames.append(frame)

                let bandIndex: Int
                if let vp = viewport, vp.height > 1.0 {
                    let midY = frame.y + frame.height * 0.5
                    let normY = (midY - vp.y) / vp.height
                    if normY < 0.36 {
                        bandIndex = 0
                    } else if normY < 0.66 {
                        bandIndex = 1
                    } else {
                        bandIndex = 2
                    }
                } else {
                    bandIndex = seenFrames.count % 3
                }
                if bandBuckets[bandIndex].count < maxRelayAnchors {
                    bandBuckets[bandIndex].append(anchor)
                }
            }

            let primaryX = scrollFocusX
                ?? targetBoundsHint.map { $0.x + $0.width * 0.5 }
                ?? probePoints.first.map { Double($0.x) }

            // Pass A: 12-point viewport grid hit-testing centered on the active scroll column,
            // rejecting any hit whose ancestor chain includes fixed/sticky chrome landmarks.
            if let vp = viewport, vp.width >= 80.0, vp.height >= 80.0 {
                let xCols: [Double]
                if let rawFX = primaryX {
                    let cx = min(max(rawFX, vp.x + 48.0), vp.x + vp.width - 48.0)
                    let spread = min(105.0, vp.width * 0.09)
                    xCols = [
                        cx,
                        max(vp.x + 48.0, cx - spread),
                        min(vp.x + vp.width - 48.0, cx + spread),
                    ]
                } else {
                    xCols = [
                        vp.x + vp.width * 0.50,
                        vp.x + vp.width * 0.40,
                        vp.x + vp.width * 0.58,
                    ]
                }
                let yRows = [0.22, 0.42, 0.62, 0.80].map { vp.y + vp.height * $0 }

                for gy in yRows {
                    for gx in xCols {
                        var hitRef: AXUIElement?
                        guard AXUIElementCopyElementAtPosition(appElement, Float(gx), Float(gy), &hitRef) == .success,
                              let hitEl = hitRef else {
                            continue
                        }
                        let chain = collectAncestorChain(startingAt: hitEl, maxDepth: maxParentDepth)
                        var chainRoles: [(node: AXUIElement, role: String?, subrole: String?)] = []
                        chainRoles.reserveCapacity(chain.count)
                        var insideStickyChrome = false
                        for node in chain {
                            let role = copyStringAttribute(node, attribute: kAXRoleAttribute)
                            let subrole = copyStringAttribute(node, attribute: kAXSubroleAttribute)
                            if let role, stickyChromeAncestorIdentifiers.contains(role) {
                                insideStickyChrome = true
                                break
                            }
                            if let subrole, stickyChromeAncestorIdentifiers.contains(subrole) {
                                insideStickyChrome = true
                                break
                            }
                            chainRoles.append((node, role, subrole))
                        }
                        guard !insideStickyChrome else { continue }

                        for entry in chainRoles {
                            let frame = copyRectAttribute(entry.node)
                            if isUnclampedRigidLeaf(
                                frame: frame,
                                captureFrame: nil,
                                role: entry.role,
                                subrole: entry.subrole,
                                viewport: viewport,
                                forRelayPool: true
                            ) {
                                appendRelayCandidate(
                                    LiveAXAnchor(
                                        element: entry.node,
                                        captureFrame: frame,
                                        pid: pid,
                                        role: entry.role,
                                        subrole: entry.subrole
                                    )
                                )
                                break
                            }
                        }
                    }
                }
            }

            // Pass B: Landmark-pruned BFS fallback only when grid sampling yielded < 3 leaves.
            let totalGridCandidates = bandBuckets[0].count + bandBuckets[1].count + bandBuckets[2].count
            if totalGridCandidates < min(3, maxRelayAnchors), let root = scrollContainer?.element ?? windowEl {
                let deadline = Date().addingTimeInterval(0.025)
                let maxNodes = 180
                var queue: [(element: AXUIElement, depth: Int)] = [(root, 0)]
                var seen = Set<AXUIElement>([root])
                var idx = 0
                var visited = 0

                while idx < queue.count, visited < maxNodes, Date() < deadline {
                    let (el, depth) = queue[idx]
                    idx += 1
                    visited += 1

                    if depth > 0 {
                        let role = copyStringAttribute(el, attribute: kAXRoleAttribute)
                        let subrole = copyStringAttribute(el, attribute: kAXSubroleAttribute)
                        if (role.map { stickyChromeAncestorIdentifiers.contains($0) } ?? false)
                            || (subrole.map { stickyChromeAncestorIdentifiers.contains($0) } ?? false) {
                            continue
                        }
                        let frame = copyRectAttribute(el)
                        let withinFocusColumn: Bool = {
                            guard let vp = viewport, !vp.isEmpty else { return true }
                            let effectiveFocusX = primaryX ?? (vp.width >= 960.0 ? (vp.x + vp.width * 0.50) : nil)
                            guard let rawFX = effectiveFocusX else { return true }
                            let maxDist = max(260.0, vp.width * 0.24)
                            return abs((frame.x + frame.width * 0.5) - rawFX) <= maxDist
                        }()
                        if withinFocusColumn,
                           isUnclampedRigidLeaf(
                            frame: frame,
                            captureFrame: nil,
                            role: role,
                            subrole: subrole,
                            viewport: viewport,
                            forRelayPool: true
                        ) {
                            appendRelayCandidate(
                                LiveAXAnchor(
                                    element: el,
                                    captureFrame: frame,
                                    pid: pid,
                                    role: role,
                                    subrole: subrole
                                )
                            )
                        }
                    }

                    if visited < maxNodes, depth < maxParentDepth {
                        let kids = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                        for child in kids where !seen.contains(child) {
                            seen.insert(child)
                            queue.append((child, depth + 1))
                        }
                    }
                }
            }

            // Round-robin pick from middle, top, and bottom bands for strong vertical spread.
            let order = [1, 0, 2]
            var round = 0
            while relayAnchors.count < maxRelayAnchors {
                var addedAny = false
                for b in order where relayAnchors.count < maxRelayAnchors {
                    if round < bandBuckets[b].count {
                        relayAnchors.append(bandBuckets[b][round])
                        addedAny = true
                    }
                }
                if !addedAny { break }
                round += 1
            }
        }

        return (viewport, directAnchor, relayAnchors)
    }

    public static func captureLiveAnchors(
        at cgPoint: CGPoint,
        pid: Int32,
        bundleIdentifier: String? = nil
    ) -> (elementAnchor: LiveAXAnchor?, scrollAnchor: LiveAXAnchor?, viewportFrame: RectF?) {
        guard AXIsProcessTrusted() else {
            return (nil, nil, nil)
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)

        var elementAnchor: LiveAXAnchor? = nil
        var scrollContainer: (element: AXUIElement, role: String, frame: RectF)? = nil

        var hitRef: AXUIElement?
        if AXUIElementCopyElementAtPosition(appElement, Float(cgPoint.x), Float(cgPoint.y), &hitRef) == .success,
           let hitEl = hitRef {
            let chain = collectAncestorChain(startingAt: hitEl, maxDepth: maxParentDepth)
            for node in chain {
                let role = copyStringAttribute(node, attribute: kAXRoleAttribute) ?? ""
                let frame = copyRectAttribute(node)
                if elementAnchor == nil,
                   !rootContainerRoles.contains(role),
                   frame.width >= 3.0,
                   frame.height >= 3.0,
                   frame.cgRect.insetBy(dx: -8.0, dy: -8.0).contains(cgPoint) {
                    elementAnchor = LiveAXAnchor(element: node, captureFrame: frame, pid: pid)
                }
                if scrollContainer == nil, (role == "AXWebArea" || role == "AXScrollArea"), !frame.isEmpty {
                    scrollContainer = (node, role, frame)
                }
                if elementAnchor != nil && scrollContainer != nil {
                    break
                }
            }
        }

        if scrollContainer == nil, let windowEl = focusedOrMainWindow(of: appElement) {
            let deadline = Date().addingTimeInterval(0.03)
            var found: (element: AXUIElement, role: String, frame: RectF)? = nil
            _ = traverseAXTree(roots: [windowEl], maxNodes: 80, deadline: deadline) { el, _ in
                guard found == nil else { return }
                let role = copyStringAttribute(el, attribute: kAXRoleAttribute) ?? ""
                guard role == "AXWebArea" || role == "AXScrollArea" else { return }
                let frame = copyRectAttribute(el)
                if !frame.isEmpty && frame.cgRect.contains(cgPoint) {
                    found = (el, role, frame)
                }
            }
            scrollContainer = found
        }

        var scrollAnchor: LiveAXAnchor? = nil
        if let container = scrollContainer {
            let children = copyAXElementArrayAttribute(container.element, attribute: kAXChildrenAttribute)
            for child in children {
                let role = copyStringAttribute(child, attribute: kAXRoleAttribute) ?? ""
                if role == "AXScrollBar" { continue }
                let frame = copyRectAttribute(child)
                if frame.width >= 10.0 && frame.height >= 10.0 {
                    scrollAnchor = LiveAXAnchor(element: child, captureFrame: frame, pid: pid)
                    break
                }
            }
            if scrollAnchor == nil && !container.frame.isEmpty {
                scrollAnchor = LiveAXAnchor(element: container.element, captureFrame: container.frame, pid: pid)
            }
        }

        return (elementAnchor, scrollAnchor, scrollContainer?.frame)
    }

    public static func queryLiveFrame(of anchor: LiveAXAnchor) -> RectF? {
        let frame = copyRectAttribute(anchor.element)
        guard frame.width >= 2.0, frame.height >= 2.0 else {
            return nil
        }
        return frame
    }

    public static func snapshot(of anchor: LiveAXAnchor) -> AXNodeSnapshot {
        snapshotNode(anchor.element)
    }

    public static func relocateElement(
        matching target: TargetElementMeta,
        pid: Int32,
        bundleIdentifier: String? = nil,
        windowBoundsHint: RectF? = nil,
        expectedRectHint: RectF? = nil,
        maxDriftFromExpected: Double = 72.0
    ) -> LiveAXAnchor? {
        guard AXIsProcessTrusted() else {
            return nil
        }
        let targetID = target.identifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanTargetValue = (target.valuePreview == ReticleConstants.redactedSecureFieldValue) ? nil : target.valuePreview
        let targetText = (target.title ?? target.label ?? cleanTargetValue)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !targetID.isEmpty || !targetText.isEmpty else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.04)
        enableWebAccessibilityIfNeeded(appElement: appElement, bundleIdentifier: bundleIdentifier)
        guard let rootWindow = focusedOrMainWindow(of: appElement) else {
            return nil
        }

        let deadline = Date().addingTimeInterval(0.055)
        var bestAnchor: LiveAXAnchor? = nil
        var bestScore = Int.min
        let windowFrame = copyRectAttribute(rootWindow)
        let effectiveWindow = windowFrame.isEmpty ? windowBoundsHint : windowFrame

        _ = traverseAXTree(roots: [rootWindow], maxNodes: 420, deadline: deadline) { el, depth in
            guard depth > 0 else { return }
            let snap = snapshotNode(el)
            guard let role = snap.role, !rootContainerRoles.contains(role) else { return }
            if let expectedRole = target.role, expectedRole != role { return }
            guard snap.frame.width >= 3.0, snap.frame.height >= 3.0 else { return }
            if let win = effectiveWindow, !win.isEmpty {
                let expanded = win.cgRect.insetBy(dx: -40.0, dy: -2400.0)
                guard expanded.intersects(snap.frame.cgRect) else { return }
            }

            let snapID = (snap.identifier ?? snap.domIdentifier)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanSnapValue = (snap.valuePreview == ReticleConstants.redactedSecureFieldValue) ? nil : snap.valuePreview
            let snapText = (snap.title ?? snap.label ?? cleanSnapValue)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            var score = 0
            if !targetID.isEmpty {
                guard snapID == targetID else { return }
                score += 10
            }
            if !targetText.isEmpty {
                let exactMatch = (snapText == targetText)
                let prefixMatch = !exactMatch
                    && snapText.count >= 24
                    && targetText.count >= 24
                    && snapText.prefix(24) == targetText.prefix(24)
                if exactMatch {
                    score += 6
                } else if prefixMatch {
                    score += 4
                } else if targetID.isEmpty {
                    return
                }
            }
            if targetID.isEmpty, let expected = expectedRectHint {
                let drift = hypot(snap.frame.x - expected.x, snap.frame.y - expected.y)
                guard drift <= maxDriftFromExpected else { return }
                score += max(0, Int((maxDriftFromExpected - drift) / 12.0))
            }
            if abs(snap.frame.width - target.screenRect.width) <= 8.0 &&
               abs(snap.frame.height - target.screenRect.height) <= 8.0 {
                score += 4
            }
            if score > bestScore {
                bestScore = score
                bestAnchor = LiveAXAnchor(
                    element: el,
                    captureFrame: target.screenRect,
                    pid: pid,
                    role: snap.role,
                    subrole: snap.subrole
                )
            }
        }
        return bestAnchor
    }

    // MARK: - Pure Model Building & Security Redaction

    public static func isSecureHierarchy(
        target: AXNodeSnapshot,
        ancestors: [AXNodeSnapshot]
    ) -> Bool {
        if target.isSecureField {
            return true
        }
        return ancestors.contains(where: { $0.isSecureField })
    }

    public static func buildElementMeta(
        from node: AXNodeSnapshot,
        ancestors: [AXNodeSnapshot],
        windowBounds: RectF? = nil,
        deviceScreenBoundsInWindow: RectF? = nil
    ) -> TargetElementMeta {
        let secure = isSecureHierarchy(target: node, ancestors: ancestors)
        let redactedOrPreview: String?
        if secure {
            redactedOrPreview = ReticleConstants.redactedSecureFieldValue
        } else if let preview = node.valuePreview {
            redactedOrPreview = truncatePreview(preview)
        } else {
            redactedOrPreview = nil
        }

        let hierarchy = buildHierarchyPath(from: ancestors)
        let winRel = relativeRect(node.frame, in: windowBounds)

        var deviceNorm: RectF? = nil
        if let winRel, let devBounds = deviceScreenBoundsInWindow, devBounds.width > 0, devBounds.height > 0 {
            deviceNorm = RectF(
                x: (winRel.x - devBounds.x) / devBounds.width,
                y: (winRel.y - devBounds.y) / devBounds.height,
                width: winRel.width / devBounds.width,
                height: winRel.height / devBounds.height
            )
        }

        return TargetElementMeta(
            role: node.role,
            subrole: node.subrole,
            identifier: node.identifier ?? node.domIdentifier,
            title: node.title,
            label: node.label,
            valuePreview: redactedOrPreview,
            cssSelector: synthesizeCSSSelector(from: node, ancestors: ancestors),
            domClasses: node.domClasses,
            hierarchyPath: hierarchy,
            screenRect: node.frame,
            windowRelativeRect: winRel,
            deviceNormalizedRect: deviceNorm
        )
    }

    public static func synthesizeCSSSelector(from node: AXNodeSnapshot) -> String? {
        synthesizeCSSSelector(from: node, ancestors: [])
    }

    public static func synthesizeCSSSelector(
        from node: AXNodeSnapshot,
        ancestors: [AXNodeSnapshot]
    ) -> String? {
        let tag = inferTagName(role: node.role, subrole: node.subrole)
        let domID = (node.domIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !domID.isEmpty {
            return "#\(escapeCSSIdentifier(domID))"
        }

        let classes = (node.domClasses ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let leafToken: String?
        if !classes.isEmpty {
            let base = tag ?? ""
            let classSuffix = classes.prefix(4).map { ".\(escapeCSSIdentifier($0))" }.joined()
            leafToken = "\(base)\(classSuffix)"
        } else if let tag, !tag.isEmpty {
            leafToken = tag
        } else {
            leafToken = nil
        }

        let hasWebAncestor = ancestors.contains { anc in
            anc.role == "AXWebArea" ||
            anc.documentURL != nil ||
            !(anc.domIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !(anc.domClasses ?? []).isEmpty
        }
        guard !classes.isEmpty || hasWebAncestor else {
            return nil
        }
        guard !ancestors.isEmpty else {
            return !classes.isEmpty ? leafToken : nil
        }

        let semanticAnchorTags: Set<String> = [
            "header", "nav", "main", "footer", "search",
            "form", "section", "article", "aside", "a",
            "button", "ul", "ol", "table",
            "h1", "h2", "h3", "h4", "h5", "h6",
        ]

        var segments: [(selector: String, directFromParent: Bool)] = []
        if let leafToken {
            segments.append((leafToken, true))
        }

        var skippedIntermediate = false
        for anc in ancestors.prefix(8) {
            if anc.role == "AXWebArea" || anc.role == "AXWindow" || anc.role == "AXApplication" {
                break
            }
            let ancID = (anc.domIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ancClasses = (anc.domClasses ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let ancTag = inferTagName(role: anc.role, subrole: anc.subrole)

            if !ancID.isEmpty {
                if !segments.isEmpty {
                    segments[segments.count - 1].directFromParent = !skippedIntermediate
                }
                segments.append(("#\(escapeCSSIdentifier(ancID))", false))
                break
            }

            if segments.count < 4 {
                if !ancClasses.isEmpty {
                    let token = "\(ancTag ?? "")" + ancClasses.prefix(2).map { ".\(escapeCSSIdentifier($0))" }.joined()
                    if !segments.isEmpty {
                        segments[segments.count - 1].directFromParent = !skippedIntermediate
                    }
                    segments.append((token, true))
                    skippedIntermediate = false
                    continue
                }
                if let ancTag, semanticAnchorTags.contains(ancTag) {
                    if !segments.isEmpty {
                        segments[segments.count - 1].directFromParent = !skippedIntermediate
                    }
                    segments.append((ancTag, true))
                    skippedIntermediate = false
                    continue
                }
            }
            skippedIntermediate = true
        }

        guard !segments.isEmpty else {
            return nil
        }
        let ordered = Array(segments.reversed())
        var combined = ordered[0].selector
        for idx in 1..<ordered.count {
            let combinator = ordered[idx].directFromParent ? " > " : " "
            combined += combinator + ordered[idx].selector
        }

        if combined.contains("#") || combined.contains(".") || ordered.count >= 2 || !classes.isEmpty {
            return combined
        }
        return nil
    }

    public static func composeViewContext(
        sidebarSelection: String?,
        tabSelection: String?,
        heading: String?,
        windowTitle: String?,
        appName: String?
    ) -> String? {
        let ignoreSet: Set<String> = Set([windowTitle, appName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })

        var seen = Set<String>()
        var parts: [String] = []
        for raw in [sidebarSelection, tabSelection, heading] {
            guard let raw else { continue }
            let clean = raw
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean != ReticleConstants.redactedSecureFieldValue else {
                continue
            }
            let lower = clean.lowercased()
            guard !ignoreSet.contains(lower), !seen.contains(lower) else {
                continue
            }
            seen.insert(lower)
            let clipped = clean.count > 40 ? String(clean.prefix(37)) + "..." : clean
            parts.append(clipped)
            if parts.count >= 3 {
                break
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " / ")
    }

    public static func isTitleLikeStaticText(_ raw: String) -> Bool {
        let trimmed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              trimmed.count <= 44,
              trimmed != ReticleConstants.redactedSecureFieldValue else {
            return false
        }
        let lower = trimmed.lowercased()
        guard !lower.hasPrefix("http://"), !lower.hasPrefix("https://") else {
            return false
        }
        guard let firstScalar = trimmed.unicodeScalars.first else {
            return false
        }
        let disallowedLeading: Set<Unicode.Scalar> = ["$", "€", "£", "¥", "+", "-", "\u{2212}", "%", "#", "@"]
        if CharacterSet.decimalDigits.contains(firstScalar) || disallowedLeading.contains(firstScalar) {
            return false
        }
        return trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    public static func inferSwiftUIViewContextFallback(
        from elements: [TargetElementMeta],
        windowBounds: RectF?
    ) -> (sidebarHeader: String?, contentHeading: String?) {
        var bestSidebar: (text: String, y: Double, isHeading: Bool)?
        var bestHeading: (text: String, y: Double, isHeading: Bool)?

        for el in elements {
            let isSecure = el.role == "AXSecureTextField" ||
                el.subrole == "AXSecureTextField" ||
                el.valuePreview == ReticleConstants.redactedSecureFieldValue
            if isSecure { continue }
            guard el.role == "AXHeading" || el.role == "AXStaticText" else { continue }
            let frame = el.screenRect
            guard isFrameVisibleInViewport(frame, viewport: windowBounds) else { continue }
            guard let rawText = el.title ?? el.label ?? el.valuePreview,
                  isTitleLikeStaticText(rawText) else {
                continue
            }
            let clean = truncatePreview(rawText, maxLength: 60)
            let isHeading = (el.role == "AXHeading")

            let inSidebarBand = frame.height >= 18.0 && frame.height <= 44.0 && (windowBounds.map { vp in
                frame.x <= vp.x + min(260.0, vp.width * 0.32) &&
                    frame.y <= vp.y + min(150.0, vp.height * 0.22)
            } ?? true)
            if inSidebarBand {
                let isBetter: Bool
                if let current = bestSidebar {
                    if abs(frame.y - current.y) <= 0.5 {
                        isBetter = isHeading && !current.isHeading
                    } else {
                        isBetter = frame.y < current.y
                    }
                } else {
                    isBetter = true
                }
                if isBetter {
                    bestSidebar = (clean, frame.y, isHeading)
                }
            }

            let inContentBand = frame.height >= 18.0 && frame.height <= 56.0 && (windowBounds.map { vp in
                frame.x >= vp.x + vp.width * 0.16 &&
                    frame.y <= vp.y + min(220.0, vp.height * 0.28)
            } ?? true)
            if inContentBand {
                let isBetter: Bool
                if let current = bestHeading {
                    if isHeading != current.isHeading {
                        isBetter = isHeading
                    } else {
                        isBetter = frame.y < current.y
                    }
                } else {
                    isBetter = true
                }
                if isBetter {
                    bestHeading = (clean, frame.y, isHeading)
                }
            }
        }

        return (bestSidebar?.text, bestHeading?.text)
    }

    public static func buildHierarchyPath(from ancestors: [AXNodeSnapshot]) -> [String] {
        var labels: [String] = []
        for ancestor in ancestors {
            if let label = formatAncestorLabel(ancestor) {
                if label == "AXGroup", labels.last == "AXGroup" {
                    continue
                }
                labels.append(label)
            }
            if labels.count >= maxHierarchyLabels {
                break
            }
        }
        return labels.reversed()
    }

    public static func truncatePreview(_ text: String, maxLength: Int = maxValuePreviewLength) -> String {
        let normalized = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > maxLength else {
            return normalized
        }
        let prefixCount = max(0, maxLength - 3)
        return String(normalized.prefix(prefixCount)) + "..."
    }

    // MARK: - Bounded Generic & AX Tree Traversal

    public struct BoundedTraversalStats: Sendable, Equatable {
        public let visitedCount: Int
        public let timedOut: Bool
        public let hitNodeLimit: Bool
    }

    public static func traverseBoundedNodes<Node>(
        roots: [Node],
        maxNodes: Int = maxMarqueeNodes,
        deadline: Date,
        children: (Node) -> [Node],
        visit: (Node, Int) -> Void
    ) -> BoundedTraversalStats {
        var queue: [(Node, Int)] = roots.map { ($0, 0) }
        var index = 0
        var visited = 0
        var timedOut = false
        var hitNodeLimit = false

        while index < queue.count {
            if Date() >= deadline {
                timedOut = true
                break
            }
            if visited >= maxNodes {
                hitNodeLimit = true
                break
            }

            let (node, depth) = queue[index]
            index += 1
            visited += 1
            visit(node, depth)

            if visited >= maxNodes {
                hitNodeLimit = true
                break
            }
            if depth < maxParentDepth {
                let kids = children(node)
                for kid in kids {
                    queue.append((kid, depth + 1))
                }
            }
        }

        return BoundedTraversalStats(
            visitedCount: visited,
            timedOut: timedOut,
            hitNodeLimit: hitNodeLimit
        )
    }

    // MARK: - Private AX Helpers

    private static func traverseAXTree(
        roots: [AXUIElement],
        maxNodes: Int,
        deadline: Date,
        visit: (AXUIElement, Int) -> Void
    ) -> BoundedTraversalStats {
        var seen = Set<AXUIElement>()
        return traverseBoundedNodes(
            roots: roots,
            maxNodes: maxNodes,
            deadline: deadline,
            children: { el in
                let rawChildren = copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute)
                var unique: [AXUIElement] = []
                for child in rawChildren where !seen.contains(child) {
                    seen.insert(child)
                    unique.append(child)
                }
                return unique
            },
            visit: visit
        )
    }

    public static func configureMessagingTimeout(
        _ appElement: AXUIElement,
        seconds: Float = axMessagingTimeoutSeconds
    ) {
        _ = AXUIElementSetMessagingTimeout(appElement, seconds)
    }

    public static func enableWebAccessibilityIfNeeded(appElement: AXUIElement, bundleIdentifier: String?) {
        let enhanced = "AXEnhancedUserInterface" as CFString
        let manual = "AXManualAccessibility" as CFString

        if let bundleID = bundleIdentifier?.lowercased() {
            if bundleID.contains("firefox") {
                _ = AXUIElementSetAttributeValue(appElement, manual, kCFBooleanTrue)
                return
            }
            if bundleID.contains("chrome") ||
                bundleID.contains("safari") ||
                bundleID.contains("browser") ||
                bundleID.contains("dia") ||
                bundleID.contains("brave") ||
                bundleID.contains("edge") ||
                bundleID.contains("electron") {
                _ = AXUIElementSetAttributeValue(appElement, enhanced, kCFBooleanTrue)
                _ = AXUIElementSetAttributeValue(appElement, manual, kCFBooleanTrue)
                return
            }
        }
        // Embedded WKWebView or Chromium apps can also expose AXWebArea once enhanced AX is enabled.
        _ = AXUIElementSetAttributeValue(appElement, enhanced, kCFBooleanTrue)
    }

    public static func collectAncestorChain(
        startingAt element: AXUIElement,
        maxDepth: Int = maxParentDepth
    ) -> [AXUIElement] {
        var chain: [AXUIElement] = [element]
        var seen = Set<AXUIElement>([element])
        var current = element

        for _ in 0..<maxDepth {
            guard let parent = copyAXElementAttribute(current, attribute: kAXParentAttribute) else {
                break
            }
            if seen.contains(parent) {
                break
            }
            seen.insert(parent)
            chain.append(parent)
            current = parent
        }
        return chain
    }

    private static func snapshotHoverNode(_ element: AXUIElement) -> AXNodeSnapshot {
        let role = copyStringAttribute(element, attribute: kAXRoleAttribute)
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute)
        let identifier = copyStringAttribute(element, attribute: kAXIdentifierAttribute)
        let title = copyStringAttribute(element, attribute: kAXTitleAttribute)
        let description = copyStringAttribute(element, attribute: kAXDescriptionAttribute)
        let domID = copyStringAttribute(element, attribute: "AXDOMIdentifier")
        let domClasses = copyStringArrayAttribute(element, attribute: "AXDOMClassList")
        let docURL = webDocumentURL(role: role) { copyURLStringAttribute(element, attribute: $0) }
        let frame = copyRectAttribute(element)

        let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let resolvedLabel: String? = {
            if let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return description
            }
            return nil
        }()

        return AXNodeSnapshot(
            role: role,
            subrole: subrole,
            identifier: identifier,
            title: title,
            label: resolvedLabel,
            valuePreview: isSecure ? ReticleConstants.redactedSecureFieldValue : nil,
            selectedText: nil,
            domIdentifier: domID,
            domClasses: domClasses,
            documentURL: docURL,
            frame: frame
        )
    }

    public static func snapshotNode(_ element: AXUIElement) -> AXNodeSnapshot {
        let role = copyStringAttribute(element, attribute: kAXRoleAttribute)
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute)
        let identifier = copyStringAttribute(element, attribute: kAXIdentifierAttribute)
        let title = copyStringAttribute(element, attribute: kAXTitleAttribute)
        let description = copyStringAttribute(element, attribute: kAXDescriptionAttribute)
        let placeholder = copyStringAttribute(element, attribute: kAXPlaceholderValueAttribute)
        let domID = copyStringAttribute(element, attribute: "AXDOMIdentifier")
        let domClasses = copyStringArrayAttribute(element, attribute: "AXDOMClassList")
        let docURL = webDocumentURL(role: role) { copyURLStringAttribute(element, attribute: $0) }
        let frame = copyRectAttribute(element)

        let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let valuePreview: String?
        if isSecure {
            valuePreview = ReticleConstants.redactedSecureFieldValue
        } else {
            valuePreview = copyValuePreview(element)
        }

        let resolvedLabel: String?
        if let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedLabel = description
        } else if !isSecure, let placeholder, !placeholder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedLabel = truncatePreview(placeholder)
        } else {
            resolvedLabel = nil
        }

        return AXNodeSnapshot(
            role: role,
            subrole: subrole,
            identifier: identifier,
            title: title,
            label: resolvedLabel,
            valuePreview: valuePreview,
            selectedText: nil,
            domIdentifier: domID,
            domClasses: domClasses,
            documentURL: docURL,
            frame: frame
        )
    }

    private static func extractWindowInfo(
        from chain: [AXUIElement],
        appElement: AXUIElement
    ) -> (title: String?, bounds: RectF?) {
        if let windowEl = chain.first(where: { copyStringAttribute($0, attribute: kAXRoleAttribute) == "AXWindow" }) {
            let snap = snapshotNode(windowEl)
            return (snap.title, snap.frame.isEmpty ? nil : snap.frame)
        }
        if let focusedWin = focusedOrMainWindow(of: appElement) {
            let snap = snapshotNode(focusedWin)
            return (snap.title, snap.frame.isEmpty ? nil : snap.frame)
        }
        return (nil, nil)
    }

    static func extractWebAreaContext(from snapshots: [AXNodeSnapshot]) -> WebAreaAXContext? {
        guard let webArea = snapshots.first(where: { $0.role == "AXWebArea" }) else { return nil }
        return WebAreaAXContext(
            url: webArea.documentURL,
            pageTitle: webArea.title,
            hasWebArea: true,
            frame: webArea.frame.isEmpty ? nil : webArea.frame
        )
    }

    private static func focusedOrMainWindow(of appElement: AXUIElement) -> AXUIElement? {
        copyAXElementAttribute(appElement, attribute: kAXFocusedWindowAttribute)
            ?? copyAXElementAttribute(appElement, attribute: kAXMainWindowAttribute)
            ?? copyAXElementArrayAttribute(appElement, attribute: kAXWindowsAttribute).first
    }

    private static func readSelectedText(from element: AXUIElement, orFocusedIn appElement: AXUIElement) -> String? {
        if let direct = copyStringAttribute(element, attribute: kAXSelectedTextAttribute),
           !direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return direct
        }
        if let focused = copyAXElementAttribute(appElement, attribute: kAXFocusedUIElementAttribute) {
            let focusedSnap = snapshotNode(focused)
            if focusedSnap.isSecureField {
                return ReticleConstants.redactedSecureFieldValue
            }
            if let text = copyStringAttribute(focused, attribute: kAXSelectedTextAttribute),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        return nil
    }

    private static func copyAXElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let cfValue = value,
              CFGetTypeID(cfValue) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(cfValue, to: AXUIElement.self)
    }

    private static func copyAXElementArrayAttribute(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let array = value as? [AnyObject] else {
            return []
        }
        return array.compactMap { item in
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
            return unsafeDowncast(item, to: AXUIElement.self)
        }
    }

    private static func copyStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let cfValue = value else {
            return nil
        }
        if let str = cfValue as? String {
            return str.isEmpty ? nil : str
        }
        if let attrStr = cfValue as? NSAttributedString {
            let str = attrStr.string
            return str.isEmpty ? nil : str
        }
        return nil
    }

    private static func copyURLStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let cfValue = value else {
            return nil
        }
        if let url = cfValue as? URL {
            return url.absoluteString
        }
        if let str = cfValue as? String, !str.isEmpty {
            return str
        }
        return nil
    }

    private static func copyStringArrayAttribute(_ element: AXUIElement, attribute: String) -> [String]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let cfValue = value else {
            return nil
        }
        if let arr = cfValue as? [String] {
            let cleaned = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return cleaned.isEmpty ? nil : cleaned
        }
        if let str = cfValue as? String {
            let cleaned = str.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            return cleaned.isEmpty ? nil : cleaned
        }
        return nil
    }

    private static func copyValuePreview(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let cfValue = value else {
            return nil
        }
        if let str = cfValue as? String {
            return str.isEmpty ? nil : truncatePreview(str)
        }
        if let attr = cfValue as? NSAttributedString {
            return attr.string.isEmpty ? nil : truncatePreview(attr.string)
        }
        if let num = cfValue as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    private static func copyRectAttribute(_ element: AXUIElement) -> RectF {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posCF = posRef,
              let sizeCF = sizeRef,
              CFGetTypeID(posCF) == AXValueGetTypeID(),
              CFGetTypeID(sizeCF) == AXValueGetTypeID() else {
            return .zero
        }

        let posAX = unsafeDowncast(posCF, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeCF, to: AXValue.self)
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX, .cgPoint, &point),
              AXValueGetValue(sizeAX, .cgSize, &size) else {
            return .zero
        }
        return RectF(x: Double(point.x), y: Double(point.y), width: Double(size.width), height: Double(size.height))
    }

    private static func copySizeAttribute(_ element: AXUIElement, attribute: String) -> CGSize? {
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &sizeRef) == .success,
              let sizeCF = sizeRef,
              CFGetTypeID(sizeCF) == AXValueGetTypeID() else {
            return nil
        }
        let sizeAX = unsafeDowncast(sizeCF, to: AXValue.self)
        var size = CGSize.zero
        guard AXValueGetValue(sizeAX, .cgSize, &size) else {
            return nil
        }
        return size
    }

    private static func copyDoubleAttribute(_ element: AXUIElement, attribute: String) -> Double? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success,
              let num = valueRef as? NSNumber else {
            return nil
        }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    public static func sanitizeHierarchyIdentifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        var candidate = trimmed
        if let openIdx = trimmed.firstIndex(of: "<"),
           let closeIdx = trimmed.lastIndex(of: ">"),
           openIdx < closeIdx {
            let rawSuffix = String(trimmed[trimmed.index(after: closeIdx)...])
            let suffixParts = rawSuffix.split(separator: "-", omittingEmptySubsequences: true)
            let meaningfulSuffix = suffixParts.drop(while: { part in
                part.allSatisfy(\.isNumber)
            })
            if !meaningfulSuffix.isEmpty {
                candidate = meaningfulSuffix.joined(separator: "-")
            } else {
                let prefix = String(trimmed[..<openIdx])
                if let lastComponent = prefix.split(separator: ".").last, !lastComponent.isEmpty {
                    candidate = String(lastComponent)
                }
            }
        }

        if let uuidRange = candidate.range(
            of: "-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$",
            options: .regularExpression
        ), candidate.distance(from: candidate.startIndex, to: uuidRange.lowerBound) >= 2 {
            candidate = String(candidate[..<uuidRange.lowerBound])
        }

        return truncatePreview(candidate, maxLength: 80)
    }

    private static func copySelectedAttribute(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedAttribute as CFString, &value) == .success,
           let cfValue = value {
            if let num = cfValue as? NSNumber {
                return num.boolValue
            }
            if let b = cfValue as? Bool {
                return b
            }
        }
        if copyStringAttribute(element, attribute: kAXRoleAttribute) == "AXRadioButton" {
            var radioVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &radioVal) == .success,
               let num = radioVal as? NSNumber {
                return num.intValue == 1
            }
        }
        return false
    }

    private static func readableText(in root: AXUIElement, maxNodes: Int = 24) -> String? {
        var queue: [AXUIElement] = [root]
        var seen = Set<AXUIElement>([root])
        var idx = 0
        while idx < queue.count, idx < maxNodes {
            let el = queue[idx]
            idx += 1
            let snap = snapshotNode(el)
            if snap.isSecureField {
                continue
            }
            if let candidate = (snap.title ?? snap.label ?? snap.valuePreview)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !candidate.isEmpty,
               candidate != ReticleConstants.redactedSecureFieldValue {
                return truncatePreview(candidate, maxLength: 60)
            }
            for child in copyAXElementArrayAttribute(el, attribute: kAXChildrenAttribute) where !seen.contains(child) {
                seen.insert(child)
                queue.append(child)
            }
        }
        return nil
    }

    private static let informativeSubroles: Set<String> = [
        "AXSheet",
        "AXPopover",
        "AXDialog",
        "AXOutlineRow",
        "AXSectionList",
        "AXLandmarkBanner",
        "AXLandmarkNavigation",
        "AXLandmarkMain",
        "AXLandmarkContentInfo",
    ]

    private static func formatAncestorLabel(_ node: AXNodeSnapshot) -> String? {
        guard let role = node.role, !role.isEmpty else {
            return nil
        }
        if let rawID = node.identifier ?? node.domIdentifier {
            let id = sanitizeHierarchyIdentifier(rawID)
            if !id.isEmpty {
                if let text = (node.title ?? node.label)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty,
                   text != id {
                    let short = text.count > 28 ? String(text.prefix(25)) + "..." : text
                    return "\(role)#\(id)(\"\(short)\")"
                }
                return "\(role)#\(id)"
            }
        }
        if let title = node.title, !title.isEmpty {
            let short = title.count > 32 ? String(title.prefix(29)) + "..." : title
            return "\(role)(\"\(short)\")"
        }
        if let label = node.label, !label.isEmpty {
            let short = label.count > 32 ? String(label.prefix(29)) + "..." : label
            return "\(role)(\"\(short)\")"
        }
        if let sub = node.subrole, informativeSubroles.contains(sub) {
            return "\(role)#\(sub)"
        }
        return role
    }

    private static func inferTagName(role: String?, subrole: String?) -> String? {
        switch role {
        case "AXButton": return "button"
        case "AXLink": return "a"
        case "AXTextField", "AXSecureTextField": return "input"
        case "AXTextArea": return "textarea"
        case "AXCheckBox": return "input"
        case "AXRadioButton": return "input"
        case "AXPopUpButton", "AXComboBox": return "select"
        case "AXImage": return "img"
        case "AXHeading":
            if let subrole {
                let digits = subrole.unicodeScalars.filter { ("1"..."6").contains($0) }
                if let level = String(digits).last {
                    return "h\(level)"
                }
            }
            return "h1"
        case "AXLandmarkBanner", "AXBanner": return "header"
        case "AXLandmarkNavigation", "AXNavigation": return "nav"
        case "AXLandmarkMain", "AXMain": return "main"
        case "AXLandmarkContentInfo": return "footer"
        case "AXLandmarkSearch": return "search"
        case "AXGroup", "AXGenericElement": return "div"
        case "AXStaticText": return "span"
        case "AXList": return "ul"
        case "AXTable": return "table"
        default: return nil
        }
    }

    private static func escapeCSSIdentifier(_ raw: String) -> String {
        raw.replacingOccurrences(of: " ", with: "-")
    }

    public static func raiseWindow(
        pid: Int32,
        windowID: UInt32?,
        windowTitle: String?,
        windowBounds: RectF?
    ) {
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [])
        }
        guard AXIsProcessTrusted() else { return }

        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement],
              !axWindows.isEmpty else {
            return
        }

        let trimmedTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var bestWindow: AXUIElement?
        var bestScore = Double.greatestFiniteMagnitude

        for candidate in axWindows {
            let candidateTitle = copyStringAttribute(candidate, attribute: kAXTitleAttribute)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let candidateBounds = copyRectAttribute(candidate)

            var boundsDelta = 1000.0
            if let windowBounds, !candidateBounds.isEmpty {
                boundsDelta = abs(candidateBounds.x - windowBounds.x)
                    + abs(candidateBounds.y - windowBounds.y)
                    + abs(candidateBounds.width - windowBounds.width)
                    + abs(candidateBounds.height - windowBounds.height)
            }

            if !trimmedTitle.isEmpty,
               !candidateTitle.isEmpty,
               candidateTitle == trimmedTitle,
               (windowBounds == nil || boundsDelta <= 24.0) {
                bestWindow = candidate
                break
            }

            if boundsDelta < bestScore {
                bestScore = boundsDelta
                bestWindow = candidate
            }
        }

        let target = (bestScore <= 16.0 ? bestWindow : nil) ?? (!trimmedTitle.isEmpty ? bestWindow : axWindows.first)
        if let target {
            _ = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        }
    }

    private static func rectsIntersect(_ a: RectF, _ b: RectF) -> Bool {
        !a.cgRect.intersection(b.cgRect).isNull
    }
}
