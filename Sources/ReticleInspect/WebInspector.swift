import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ReticleCore

public struct CDPEnrichmentResult: Sendable, Equatable {
    public var url: String?
    public var pageTitle: String?
    public var cssSelector: String?
    public var componentStack: [String]?
    public var sourceLocation: String?
    public var computedStyles: [String: String]?
    public var cdpConnected: Bool

    public init(
        url: String? = nil,
        pageTitle: String? = nil,
        cssSelector: String? = nil,
        componentStack: [String]? = nil,
        sourceLocation: String? = nil,
        computedStyles: [String: String]? = nil,
        cdpConnected: Bool = false
    ) {
        self.url = url
        self.pageTitle = pageTitle
        self.cssSelector = cssSelector
        self.componentStack = componentStack
        self.sourceLocation = sourceLocation
        self.computedStyles = computedStyles
        self.cdpConnected = cdpConnected
    }
}

public struct WebInspectionResult: Sendable, Equatable {
    public var meta: WebPageMeta
    public var enrichedElement: TargetElementMeta?

    public init(meta: WebPageMeta, enrichedElement: TargetElementMeta? = nil) {
        self.meta = meta
        self.enrichedElement = enrichedElement
    }
}

public final class WebInspector: @unchecked Sendable {
    public static let knownBrowserBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.google.chrome.beta",
        "company.thebrowser.browser", // Arc
        "company.thebrowser.dia",     // Dia
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "com.brave.browser",
        "com.microsoft.edgemac",
    ]

    public static let defaultCDPPorts: [UInt16] = Array(9222...9229)
    public static let defaultConnectTimeoutMs: Int = 40
    public static let defaultNegativeCacheTTL: TimeInterval = 10.0

    private let cdpPorts: [UInt16]
    private let connectTimeoutMs: Int
    private let negativeCacheTTL: TimeInterval
    private let lock = NSLock()
    private var negativePortCache: [UInt16: Date] = [:]
    private var probeCountByPort: [UInt16: Int] = [:]

    public init(
        cdpPorts: [UInt16] = WebInspector.defaultCDPPorts,
        connectTimeoutMs: Int = WebInspector.defaultConnectTimeoutMs,
        negativeCacheTTL: TimeInterval = WebInspector.defaultNegativeCacheTTL
    ) {
        self.cdpPorts = cdpPorts
        self.connectTimeoutMs = connectTimeoutMs
        self.negativeCacheTTL = negativeCacheTTL
    }

    // MARK: - Browser & Web Surface Recognition

    public static func isKnownBrowser(bundleIdentifier: String?) -> Bool {
        guard let bundleID = bundleIdentifier?.lowercased() else {
            return false
        }
        return knownBrowserBundleIDs.contains(bundleID)
    }

    public static func isWebSurface(
        bundleIdentifier: String?,
        webArea: WebAreaAXContext?
    ) -> Bool {
        if isKnownBrowser(bundleIdentifier: bundleIdentifier) {
            return true
        }
        return webArea?.hasWebArea == true || webArea?.url != nil
    }

    public static func shouldEnableCDP(
        explicitOverride: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let explicitOverride {
            return explicitOverride
        }
        if let raw = environment["RETICLE_ENABLE_CDP"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !raw.isEmpty {
            return raw == "1" || raw == "true" || raw == "yes"
        }
        return true
    }

    // MARK: - CSS Selector Synthesis

    private static let nonWebStructuralAnchors: Set<String> = [
        "AXSheet", "AXPopover", "AXDialog", "AXOutlineRow", "AXSectionList",
        "AXLandmarkBanner", "AXLandmarkNavigation", "AXLandmarkMain", "AXLandmarkContentInfo",
    ]

    public static func synthesizeCSSSelector(
        tag: String? = nil,
        domID: String? = nil,
        domClasses: [String]? = nil,
        role: String? = nil,
        subrole: String? = nil,
        hierarchyPath: [String] = []
    ) -> String? {
        let cleanID = (domID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanID.isEmpty {
            return "#\(sanitizeCSSIdentifier(cleanID))"
        }

        let cleanClasses = (domClasses ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let resolvedTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? inferHTMLTag(role: role, subrole: subrole)

        if !cleanClasses.isEmpty {
            let classPart = cleanClasses.prefix(4).map { ".\(sanitizeCSSIdentifier($0))" }.joined()
            if let resolvedTag, !resolvedTag.isEmpty {
                return "\(resolvedTag)\(classPart)"
            }
            return classPart
        }

        if let resolvedTag, !resolvedTag.isEmpty {
            if !hierarchyPath.isEmpty {
                for label in hierarchyPath.reversed() {
                    guard !label.hasPrefix("AXWindow#"),
                          !label.hasPrefix("AXApplication#"),
                          let hashIdx = label.firstIndex(of: "#") else {
                        continue
                    }
                    let rawSuffix = String(label[label.index(after: hashIdx)...])
                    let anchorID = rawSuffix.split(separator: "(", maxSplits: 1).first.map(String.init) ?? rawSuffix
                    let trimmedAnchor = anchorID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedAnchor.isEmpty,
                          !nonWebStructuralAnchors.contains(trimmedAnchor) else {
                        continue
                    }
                    return "#\(sanitizeCSSIdentifier(trimmedAnchor)) \(resolvedTag)"
                }
            }
            return resolvedTag
        }
        return nil
    }

    private static func inferHTMLTag(role: String?, subrole: String?) -> String? {
        switch role {
        case "AXButton": return "button"
        case "AXLink": return "a"
        case "AXTextField", "AXSecureTextField", "AXCheckBox", "AXRadioButton": return "input"
        case "AXTextArea": return "textarea"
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
        case "AXGroup", "AXGenericElement": return "div"
        case "AXStaticText": return "span"
        case "AXList": return "ul"
        case "AXTable": return "table"
        default: return nil
        }
    }

    private static func sanitizeCSSIdentifier(_ raw: String) -> String {
        raw.replacingOccurrences(of: " ", with: "-")
    }

    // MARK: - Inspection Entrypoint (Selection / Capture Only for CDP)

    public func inspect(
        bundleIdentifier: String?,
        windowTitle: String?,
        windowBounds: RectF?,
        hitResult: AXHitResult?,
        warmUpWebArea: WebAreaAXContext? = nil,
        allowCDP: Bool = false,
        allowAppleScriptFallback: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> WebInspectionResult? {
        let webArea = hitResult?.webArea ?? warmUpWebArea
        guard Self.isWebSurface(bundleIdentifier: bundleIdentifier, webArea: webArea) else {
            return nil
        }

        var pageURL = webArea?.url
        var pageTitle = webArea?.pageTitle ?? windowTitle
        var element = hitResult?.element

        let isBareSelector = element?.cssSelector.map { sel in
            !sel.contains("#") && !sel.contains(".") && !sel.contains(" ") && !sel.contains(">")
        } ?? true
        if let elem = element, isBareSelector {
            var updated = elem
            if let synthesized = Self.synthesizeCSSSelector(
                domID: elem.identifier,
                domClasses: elem.domClasses,
                role: elem.role,
                subrole: elem.subrole,
                hierarchyPath: elem.hierarchyPath
            ) {
                updated.cssSelector = synthesized
                element = updated
            }
        }

        // Optional AppleScript fallback ONLY when AXDocument/AXURL is missing and explicitly opted in.
        let appleScriptEnabled = allowAppleScriptFallback ||
            (environment["RETICLE_ENABLE_APPLESCRIPT"] == "1")
        if pageURL == nil, appleScriptEnabled, let bundleID = bundleIdentifier {
            if let scriptMeta = await queryActiveTabViaAppleScript(bundleIdentifier: bundleID) {
                pageURL = scriptMeta.url ?? pageURL
                pageTitle = scriptMeta.title ?? pageTitle
            }
        }

        var cdpConnected = false
        if allowCDP && Self.shouldEnableCDP(environment: environment) {
            let webAreaFrame = hitResult?.webArea?.frame ?? warmUpWebArea?.frame
            let localPoint = Self.cdpViewportPoint(
                element: element,
                webAreaFrame: webAreaFrame,
                windowBounds: windowBounds
            )

            if let cdpResult = await enrichViaLoopbackCDP(
                targetURL: pageURL,
                viewportPoint: localPoint
            ) {
                cdpConnected = cdpResult.cdpConnected
                pageURL = pageURL ?? cdpResult.url
                pageTitle = pageTitle ?? cdpResult.pageTitle

                if var elem = element {
                    if let cdpSelector = cdpResult.cssSelector, !cdpSelector.isEmpty {
                        elem.cssSelector = cdpSelector
                    }
                    if let stack = cdpResult.componentStack, !stack.isEmpty {
                        elem.componentStack = stack
                    }
                    if let sourceLoc = cdpResult.sourceLocation, !sourceLoc.isEmpty {
                        elem.sourceLocation = sourceLoc
                    }
                    if let styles = cdpResult.computedStyles, !styles.isEmpty {
                        elem.computedStyles = styles
                    }
                    element = elem
                }
            }
        }

        let meta = WebPageMeta(
            url: pageURL,
            pageTitle: pageTitle,
            browserBundleID: bundleIdentifier,
            cdpConnected: cdpConnected
        )
        return WebInspectionResult(meta: meta, enrichedElement: element)
    }

    /// Computes viewport-relative coordinates for CDP `DOM.getNodeForLocation` / `elementFromPoint`,
    /// preferring `AXWebArea` frame origin so browser toolbars/chrome are excluded, with fallback
    /// to `windowRelativeRect` when `AXWebArea` bounds are unavailable.
    public static func cdpViewportPoint(
        element: TargetElementMeta?,
        webAreaFrame: RectF?,
        windowBounds: RectF?
    ) -> CGPoint {
        if let webAreaFrame, !webAreaFrame.isEmpty {
            if let elem = element, !elem.screenRect.isEmpty {
                let cx = elem.screenRect.x + elem.screenRect.width / 2.0
                let cy = elem.screenRect.y + elem.screenRect.height / 2.0
                return CGPoint(
                    x: max(0, cx - webAreaFrame.x),
                    y: max(0, cy - webAreaFrame.y)
                )
            }
            return CGPoint(x: webAreaFrame.width / 2.0, y: webAreaFrame.height / 2.0)
        }

        if let winRel = element?.windowRelativeRect {
            return CGPoint(
                x: max(0, winRel.x + winRel.width / 2.0),
                y: max(0, winRel.y + winRel.height / 2.0)
            )
        }

        return CGPoint(
            x: (windowBounds?.width ?? 200) / 2.0,
            y: (windowBounds?.height ?? 200) / 2.0
        )
    }

    // MARK: - Negative Cache Diagnostics (for Unit Tests)

    public func clearNegativeProbeCache() {
        lock.lock()
        negativePortCache.removeAll()
        probeCountByPort.removeAll()
        lock.unlock()
    }

    public func isPortNegativelyCached(_ port: UInt16, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let cachedAt = negativePortCache[port] else {
            return false
        }
        if now.timeIntervalSince(cachedAt) < negativeCacheTTL {
            return true
        }
        negativePortCache.removeValue(forKey: port)
        return false
    }

    public func probeAttempts(for port: UInt16) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return probeCountByPort[port, default: 0]
    }

    // MARK: - Loopback-Only CDP Enrichment

    public func enrichViaLoopbackCDP(
        targetURL: String?,
        viewportPoint: CGPoint
    ) async -> CDPEnrichmentResult? {
        for port in cdpPorts {
            if isPortNegativelyCached(port) {
                continue
            }

            recordProbeAttempt(port: port)
            let reachable = await checkLoopbackPortAsync(port: port, timeoutMs: connectTimeoutMs)
            guard reachable else {
                markPortNegative(port)
                continue
            }

            guard let target = await fetchMatchingCDPTarget(port: port, preferredURL: targetURL),
                  let wsURLString = target.webSocketDebuggerUrl,
                  let wsURL = URL(string: wsURLString),
                  Self.isLoopbackWebSocketURL(wsURL) else {
                markPortNegative(port)
                continue
            }

            if let cdpData = await queryCDPWebSocket(
                wsURL: wsURL,
                viewportPoint: viewportPoint,
                targetURL: target.url,
                targetTitle: target.title
            ) {
                return cdpData
            }
        }
        return nil
    }

    public static func isLoopbackWebSocketURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss" else {
            return false
        }
        guard let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "::1" || host == "localhost"
    }

    private func recordProbeAttempt(port: UInt16) {
        lock.lock()
        probeCountByPort[port, default: 0] += 1
        lock.unlock()
    }

    private func markPortNegative(_ port: UInt16) {
        lock.lock()
        negativePortCache[port] = Date()
        lock.unlock()
    }

    private func checkLoopbackPortAsync(port: UInt16, timeoutMs: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = Self.isLoopbackPortReachable(port: port, timeoutMs: timeoutMs)
                continuation.resume(returning: ok)
            }
        }
    }

    /// Strict 127.0.0.1 IPv4 non-blocking TCP connect with `timeoutMs` (40ms default).
    public static func isLoopbackPortReachable(port: UInt16, timeoutMs: Int = 40) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let currentFlags = Darwin.fcntl(fd, F_GETFL, 0)
        guard currentFlags >= 0, Darwin.fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK) == 0 else {
            return false
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard Darwin.inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1 else {
            return false
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectRes == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = Darwin.poll(&pfd, 1, Int32(max(1, timeoutMs)))
        guard pollRes > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else {
            return false
        }
        return soError == 0
    }

    private struct CDPTargetInfo: Decodable, Sendable {
        let id: String?
        let type: String?
        let title: String?
        let url: String?
        let webSocketDebuggerUrl: String?
    }

    private func fetchMatchingCDPTarget(port: UInt16, preferredURL: String?) async -> CDPTargetInfo? {
        guard let listURL = URL(string: "http://127.0.0.1:\(port)/json/list") else {
            return nil
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.20
        config.timeoutIntervalForResource = 0.25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        do {
            let (data, response) = try await session.data(from: listURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            let targets = try JSONDecoder().decode([CDPTargetInfo].self, from: data)
            let pageTargets = targets.filter {
                ($0.type == nil || $0.type == "page") && $0.webSocketDebuggerUrl != nil
            }
            guard !pageTargets.isEmpty else { return nil }

            if let preferredURL, !preferredURL.isEmpty {
                if let exact = pageTargets.first(where: { $0.url == preferredURL }) {
                    return exact
                }
                if let prefHost = URL(string: preferredURL)?.host,
                   let hostMatch = pageTargets.first(where: {
                       guard let u = $0.url, let parsed = URL(string: u) else { return false }
                       return parsed.host == prefHost
                   }) {
                    return hostMatch
                }
            }
            return pageTargets.first
        } catch {
            return nil
        }
    }

    private func queryCDPWebSocket(
        wsURL: URL,
        viewportPoint: CGPoint,
        targetURL: String?,
        targetTitle: String?
    ) async -> CDPEnrichmentResult? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.35
        config.timeoutIntervalForResource = 0.50
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let wsTask = session.webSocketTask(with: wsURL)
        wsTask.resume()
        defer { wsTask.cancel(with: .normalClosure, reason: nil) }

        var nextID = 1
        func allocateID() -> Int {
            defer { nextID += 1 }
            return nextID
        }

        var anySucceeded = false

        // Enable DOM + CSS domains (ignore errors if mock server omits enable handlers).
        if (try? await sendCDPCommand(
            wsTask: wsTask,
            id: allocateID(),
            method: "DOM.enable",
            params: [:]
        )) != nil {
            anySucceeded = true
        }
        if (try? await sendCDPCommand(
            wsTask: wsTask,
            id: allocateID(),
            method: "CSS.enable",
            params: [:]
        )) != nil {
            anySucceeded = true
        }

        let x = max(0, Int(viewportPoint.x.rounded()))
        let y = max(0, Int(viewportPoint.y.rounded()))
        let locResp = try? await sendCDPCommand(
            wsTask: wsTask,
            id: allocateID(),
            method: "DOM.getNodeForLocation",
            params: [
                "x": x,
                "y": y,
                "includeUserAgentShadowDOM": true,
            ]
        )
        if locResp != nil {
            anySucceeded = true
        }

        var computedStyles: [String: String]? = nil
        if let nodeID = (locResp?["nodeId"] as? Int) ?? (locResp?["nodeId"] as? NSNumber)?.intValue,
           nodeID > 0 {
            if let cssResp = try? await sendCDPCommand(
                wsTask: wsTask,
                id: allocateID(),
                method: "CSS.getComputedStylesForNode",
                params: ["nodeId": nodeID]
            ) {
                anySucceeded = true
                computedStyles = Self.extractInterestingStyles(from: cssResp)
            }
        }

        // Read-only React Fiber / Vue / Svelte inspection at target point.
        let evalExpr = Self.makeReadOnlyFrameworkInspectionJS(x: x, y: y)
        let evalResp = try? await sendCDPCommand(
            wsTask: wsTask,
            id: allocateID(),
            method: "Runtime.evaluate",
            params: [
                "expression": evalExpr,
                "returnByValue": true,
            ]
        )
        if evalResp != nil {
            anySucceeded = true
        }

        guard anySucceeded else {
            return nil
        }

        var cssSelector: String? = nil
        var componentStack: [String]? = nil
        var sourceLocation: String? = nil

        if let resultObj = evalResp?["result"] as? [String: Any],
           let valueDict = resultObj["value"] as? [String: Any] {
            if let sel = valueDict["cssSelector"] as? String, !sel.isEmpty {
                cssSelector = sel
            }
            if let stack = valueDict["componentStack"] as? [String], !stack.isEmpty {
                componentStack = stack
            }
            if let src = valueDict["sourceLocation"] as? String, !src.isEmpty {
                sourceLocation = src
            }
        }

        return CDPEnrichmentResult(
            url: targetURL,
            pageTitle: targetTitle,
            cssSelector: cssSelector,
            componentStack: componentStack,
            sourceLocation: sourceLocation,
            computedStyles: computedStyles,
            cdpConnected: anySucceeded
        )
    }

    private func sendCDPCommand(
        wsTask: URLSessionWebSocketTask,
        id: Int,
        method: String,
        params: [String: Any],
        timeoutSeconds: TimeInterval = 0.25
    ) async throws -> [String: Any]? {
        let payload: [String: Any] = [
            "id": id,
            "method": method,
            "params": params,
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            return nil
        }

        try await wsTask.send(.string(jsonString))

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let remaining = max(0.01, deadline.timeIntervalSinceNow)
            let message = try await receiveWithTimeout(wsTask: wsTask, timeout: remaining)
            let msgData: Data?
            switch message {
            case .string(let str):
                msgData = str.data(using: .utf8)
            case .data(let data):
                msgData = data
            @unknown default:
                msgData = nil
            }
            guard let msgData,
                  let dict = try? JSONSerialization.jsonObject(with: msgData) as? [String: Any] else {
                continue
            }
            if let respID = dict["id"] as? Int, respID == id {
                return dict["result"] as? [String: Any]
            }
        }
        return nil
    }

    private func receiveWithTimeout(
        wsTask: URLSessionWebSocketTask,
        timeout: TimeInterval
    ) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask {
                try await wsTask.receive()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw CancellationError()
            }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return first
        }
    }

    private static func extractInterestingStyles(from response: [String: Any]) -> [String: String]? {
        let interestingKeys: Set<String> = [
            "display", "position", "color", "background-color",
            "font-family", "font-size", "font-weight",
            "padding", "margin", "border-radius", "width", "height", "gap",
        ]
        guard let list = response["computedStyle"] as? [[String: Any]] else {
            return nil
        }
        var extracted: [String: String] = [:]
        for item in list {
            guard let name = item["name"] as? String,
                  let value = item["value"] as? String,
                  interestingKeys.contains(name),
                  !value.isEmpty else {
                continue
            }
            extracted[name] = value
        }
        return extracted.isEmpty ? nil : extracted
    }

    private static func makeReadOnlyFrameworkInspectionJS(x: Int, y: Int) -> String {
        """
        (() => {
          const el = document.elementFromPoint(\(x), \(y));
          if (!el) return null;
          function segFor(node, isLeaf) {
            const tag = node.tagName ? node.tagName.toLowerCase() : '';
            if (node.id) return '#' + node.id;
            const classes = node.classList ? Array.from(node.classList).filter(Boolean).slice(0, isLeaf ? 4 : 2) : [];
            if (classes.length > 0) return tag + '.' + classes.join('.');
            if (node.parentElement && tag) {
              const sameTag = Array.from(node.parentElement.children).filter(c => c.tagName && c.tagName.toLowerCase() === tag);
              if (sameTag.length > 1) {
                return tag + ':nth-of-type(' + (sameTag.indexOf(node) + 1) + ')';
              }
            }
            return tag;
          }
          let cssSelector = '';
          if (el.id) {
            cssSelector = '#' + el.id;
          } else {
            const parts = [];
            let cur = el;
            let depth = 0;
            while (cur && cur.nodeType === 1 && cur.tagName && cur.tagName !== 'HTML' && depth < 5) {
              const part = segFor(cur, depth === 0);
              if (part) parts.unshift(part);
              if (cur.id) break;
              cur = cur.parentElement;
              depth++;
            }
            cssSelector = parts.join(' > ');
          }
          const componentStack = [];
          let sourceLocation = null;
          const keys = Object.keys(el);
          const fiberKey = keys.find(k => k.startsWith('__reactFiber$') || k.startsWith('__reactInternalInstance$'));
          if (fiberKey) {
            let fiber = el[fiberKey];
            while (fiber && componentStack.length < 10) {
              if (typeof fiber.type === 'function' || (typeof fiber.type === 'object' && fiber.type)) {
                const name = fiber.type.displayName || fiber.type.name;
                if (name) componentStack.unshift(name);
              }
              if (!sourceLocation && fiber._debugSource && fiber._debugSource.fileName) {
                sourceLocation = fiber._debugSource.fileName + ':' + (fiber._debugSource.lineNumber || 1);
              }
              fiber = fiber.return;
            }
          }
          if (componentStack.length === 0 && el.__vueParentComponent) {
            let comp = el.__vueParentComponent;
            while (comp && componentStack.length < 10) {
              const name = comp.type && (comp.type.name || comp.type.__name);
              if (name) componentStack.unshift(name);
              if (!sourceLocation && comp.type && comp.type.__file) {
                sourceLocation = comp.type.__file;
              }
              comp = comp.parent;
            }
          }
          if (el.__svelte_meta && el.__svelte_meta.loc) {
            const loc = el.__svelte_meta.loc;
            if (loc.file) sourceLocation = loc.file + ':' + (loc.line || 1);
          }
          return { cssSelector, componentStack, sourceLocation };
        })()
        """
    }

    // MARK: - Optional Non-Blocking AppleScript Fallback (Explicit Opt-In Only)

    private func queryActiveTabViaAppleScript(
        bundleIdentifier: String
    ) async -> (url: String?, title: String?)? {
        let lower = bundleIdentifier.lowercased()
        let scriptSource: String?
        if lower == "com.apple.safari" || lower == "com.apple.safaritechnologypreview" {
            scriptSource = """
            tell application id "\(bundleIdentifier)"
                if (count of windows) > 0 then
                    set t to current tab of front window
                    return (URL of t) & "\n" & (name of t)
                end if
            end tell
            """
        } else if lower.contains("chrome") || lower.contains("brave") || lower.contains("edgemac") || lower == "company.thebrowser.browser" {
            scriptSource = """
            tell application id "\(bundleIdentifier)"
                if (count of windows) > 0 then
                    set t to active tab of front window
                    return (URL of t) & "\n" & (title of t)
                end if
            end tell
            """
        } else {
            scriptSource = nil
        }

        guard let scriptSource else { return nil }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", scriptSource]
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let lock = NSLock()
                var resumed = false
                func finish(_ val: (String?, String?)?) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: val)
                }

                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + 0.200)
                timer.setEventHandler {
                    if process.isRunning { process.terminate() }
                    finish(nil)
                }
                timer.resume()

                do {
                    try process.run()
                } catch {
                    timer.cancel()
                    finish(nil)
                    return
                }

                process.waitUntilExit()
                timer.cancel()

                guard process.terminationStatus == 0 else {
                    finish(nil)
                    return
                }
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                guard let output = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !output.isEmpty else {
                    finish(nil)
                    return
                }
                let lines = output.components(separatedBy: "\n")
                let url = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : nil
                finish((url?.isEmpty == true ? nil : url, title?.isEmpty == true ? nil : title))
            }
        }
    }
}
