import CoreGraphics
import CoreText
import CryptoKit
import Foundation
import Network
import os
import ReticleCore
@testable import ReticleInspect
@preconcurrency import Vision
import XCTest

// MARK: - Minimal Localhost Mock CDP HTTP + RFC 6455 WebSocket Server

private final class MockLoopbackCDPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.reticle.test.mock-cdp")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var activeConnections: [NWConnection] = []
    private let stateLock = OSAllocatedUnfairLock(initialState: (failAllCommands: false, lastLocation: CGPoint?.none))

    var failAllCommands: Bool {
        get { stateLock.withLock { $0.failAllCommands } }
        set { stateLock.withLock { $0.failAllCommands = newValue } }
    }

    var lastNodeLocationPoint: CGPoint? {
        stateLock.withLock { $0.lastLocation }
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        return try await withCheckedThrowingContinuation { continuation in
            let resumedLock = OSAllocatedUnfairLock(initialState: false)

            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let assigned = listener.port?.rawValue, assigned > 0 {
                        let shouldResume = resumedLock.withLock { alreadyResumed -> Bool in
                            if alreadyResumed { return false }
                            alreadyResumed = true
                            return true
                        }
                        if shouldResume {
                            self.port = assigned
                            continuation.resume(returning: assigned)
                        }
                    }
                case .failed(let error):
                    let shouldResume = resumedLock.withLock { alreadyResumed -> Bool in
                        if alreadyResumed { return false }
                        alreadyResumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for conn in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()
    }

    private func handleConnection(_ conn: NWConnection) {
        activeConnections.append(conn)
        conn.start(queue: queue)
        readHTTPHandshake(conn: conn, buffer: Data())
    }

    private func readHTTPHandshake(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                var accumulated = buffer
                accumulated.append(data)
                let separator = Data("\r\n\r\n".utf8)
                if let range = accumulated.range(of: separator) {
                    let headerData = accumulated[..<range.lowerBound]
                    let remainder = Data(accumulated[range.upperBound...])
                    let headerText = String(data: headerData, encoding: .utf8) ?? ""
                    self.processHTTPRequest(headerText: headerText, trailingBytes: remainder, conn: conn)
                    return
                }
                if !isComplete && error == nil {
                    self.readHTTPHandshake(conn: conn, buffer: accumulated)
                    return
                }
            }
            conn.cancel()
        }
    }

    private func processHTTPRequest(headerText: String, trailingBytes: Data, conn: NWConnection) {
        let lines = headerText.components(separatedBy: "\r\n")
        let requestLine = lines.first ?? ""

        if requestLine.contains("GET /json/list") {
            let targetsJSON = """
            [
              {
                "id": "page-1",
                "type": "page",
                "title": "Journal Dashboard",
                "url": "http://127.0.0.1:3000/dashboard",
                "webSocketDebuggerUrl": "ws://127.0.0.1:\(port)/devtools/page/1"
              }
            ]
            """
            let body = Data(targetsJSON.utf8)
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var full = Data(response.utf8)
            full.append(body)
            conn.send(content: full, completion: .contentProcessed { _ in
                conn.cancel()
            })
            return
        }

        // Handle WebSocket upgrade
        var wsKey: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if name == "sec-websocket-key" {
                    wsKey = value
                }
            }
        }

        guard let wsKey else {
            conn.cancel()
            return
        }

        let acceptSource = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(acceptSource.utf8))
        let acceptValue = Data(digest).base64EncodedString()

        let handshakeResponse =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(acceptValue)\r\n\r\n"

        conn.send(content: Data(handshakeResponse.utf8), completion: .contentProcessed { [weak self] err in
            guard err == nil else {
                conn.cancel()
                return
            }
            self?.readWebSocketFrames(conn: conn, buffer: trailingBytes)
        })
    }

    private func readWebSocketFrames(conn: NWConnection, buffer: Data) {
        var working = buffer
        while let parsed = parseNextClientFrame(from: &working) {
            switch parsed.opcode {
            case 0x1: // Text frame
                if let text = String(data: parsed.payload, encoding: .utf8) {
                    handleCDPMessage(text: text, conn: conn)
                }
            case 0x8: // Close frame
                conn.cancel()
                return
            case 0x9: // Ping -> Pong
                sendServerFrame(opcode: 0xA, payload: parsed.payload, conn: conn)
            default:
                break
            }
        }

        let remainingBuffer = working
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                var nextBuffer = remainingBuffer
                nextBuffer.append(data)
                self.readWebSocketFrames(conn: conn, buffer: nextBuffer)
                return
            }
            if isComplete || error != nil {
                conn.cancel()
            }
        }
    }

    private func parseNextClientFrame(from buffer: inout Data) -> (opcode: UInt8, payload: Data)? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.startIndex + 1]
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var length = UInt64(b1 & 0x7F)
        var offset = 2

        if length == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            length = UInt64(buffer[buffer.startIndex + offset]) << 8 |
                     UInt64(buffer[buffer.startIndex + offset + 1])
            offset += 2
        } else if length == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            var len64: UInt64 = 0
            for i in 0..<8 {
                len64 = (len64 << 8) | UInt64(buffer[buffer.startIndex + offset + i])
            }
            length = len64
            offset += 8
        }

        let maskLen = masked ? 4 : 0
        let totalNeeded = offset + maskLen + Int(length)
        guard buffer.count >= totalNeeded else { return nil }

        var maskKey: [UInt8] = []
        if masked {
            maskKey = Array(buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + 4)])
            offset += 4
        }

        var payload = Data(buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + Int(length))])
        if masked {
            for i in 0..<payload.count {
                payload[i] ^= maskKey[i % 4]
            }
        }
        buffer.removeFirst(totalNeeded)
        return (opcode, payload)
    }

    private func sendServerFrame(opcode: UInt8, payload: Data, conn: NWConnection) {
        var frame = Data()
        frame.append(0x80 | opcode)
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count < 65536 {
            frame.append(126)
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        } else {
            frame.append(127)
            let len = UInt64(payload.count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func handleCDPMessage(text: String, conn: NWConnection) {
        guard let data = text.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = req["id"] as? Int,
              let method = req["method"] as? String else {
            return
        }

        if failAllCommands {
            let errorObj: [String: Any] = [
                "id": id,
                "error": ["code": -32000, "message": "CDP command failed"],
            ]
            if let respData = try? JSONSerialization.data(withJSONObject: errorObj) {
                sendServerFrame(opcode: 0x1, payload: respData, conn: conn)
            }
            return
        }

        let result: [String: Any]
        switch method {
        case "DOM.enable", "CSS.enable":
            result = [:]
        case "DOM.getNodeForLocation":
            if let params = req["params"] as? [String: Any],
               let x = params["x"] as? Int,
               let y = params["y"] as? Int {
                stateLock.withLock { $0.lastLocation = CGPoint(x: x, y: y) }
            }
            result = ["nodeId": 42, "backendNodeId": 1042]
        case "CSS.getComputedStylesForNode":
            result = [
                "computedStyle": [
                    ["name": "display", "value": "flex"],
                    ["name": "color", "value": "rgb(78, 190, 150)"],
                    ["name": "font-size", "value": "14px"],
                ],
            ]
        case "Runtime.evaluate":
            result = [
                "result": [
                    "type": "object",
                    "value": [
                        "cssSelector": "#refresh-btn",
                        "componentStack": ["App", "Header", "RefreshButton"],
                        "sourceLocation": "src/Header.tsx:42",
                    ],
                ],
            ]
        default:
            result = [:]
        }

        let responseObj: [String: Any] = ["id": id, "result": result]
        if let respData = try? JSONSerialization.data(withJSONObject: responseObj) {
            sendServerFrame(opcode: 0x1, payload: respData, conn: conn)
        }
    }
}

final class WebAndOCRTests: XCTestCase {
    // MARK: - Browser Bundle Detection & CSS Selector Synthesis

    func testBrowserBundleDetectionAndWebSurfaceRecognition() {
        XCTAssertTrue(WebInspector.isKnownBrowser(bundleIdentifier: "com.apple.Safari"))
        XCTAssertTrue(WebInspector.isKnownBrowser(bundleIdentifier: "com.google.Chrome"))
        XCTAssertTrue(WebInspector.isKnownBrowser(bundleIdentifier: "company.thebrowser.Browser"))
        XCTAssertTrue(WebInspector.isKnownBrowser(bundleIdentifier: "company.thebrowser.dia"))
        XCTAssertTrue(WebInspector.isKnownBrowser(bundleIdentifier: "org.mozilla.firefox"))
        XCTAssertTrue(WebInspector.isKnownBrowser(bundleIdentifier: "com.brave.Browser"))
        XCTAssertTrue(WebInspector.isKnownBrowser(bundleIdentifier: "com.microsoft.edgemac"))
        XCTAssertFalse(WebInspector.isKnownBrowser(bundleIdentifier: "com.apple.finder"))

        // Embedded WKWebView detection via AXWebArea
        XCTAssertTrue(
            WebInspector.isWebSurface(
                bundleIdentifier: "dev.reticle.MockTargetApp",
                webArea: WebAreaAXContext(url: "http://127.0.0.1:8080/", pageTitle: "Mock", hasWebArea: true)
            )
        )
        XCTAssertFalse(
            WebInspector.isWebSurface(
                bundleIdentifier: "dev.reticle.MockTargetApp",
                webArea: nil
            )
        )
    }

    func testWebAreaIgnoresResourceAndBrowserControlURLs() {
        let document = AXNodeSnapshot(
            role: "AXWebArea", title: "Release review", documentURL: "http://127.0.0.1:8123/review/#s9",
            frame: RectF(x: 0, y: 80, width: 1200, height: 800)
        )
        let expected = WebAreaAXContext(
            url: document.documentURL, pageTitle: document.title, hasWebArea: true, frame: document.frame
        )
        for role in ["AXImage", "AXLink", "AXTab", "AXRadioButton", "AXTextField", "AXWindow"] {
            let child = AXNodeSnapshot(role: role, title: "Installer",
                documentURL: "http://127.0.0.1:8123/review/setup-4-dmg.png",
                frame: RectF(x: 120, y: 144, width: 960, height: 585))
            XCTAssertNil(AXInspector.webDocumentURL(role: role) { _ in
                XCTFail("Unexpected URL read from \(role)")
                return child.documentURL
            })
            XCTAssertNil(AXInspector.extractWebAreaContext(from: [child]), role)
            XCTAssertEqual(AXInspector.extractWebAreaContext(from: [child, document]), expected, role)
        }
    }

    func testWebAreaPrefersDocumentThenURLAndRetainsTitleWithoutEither() {
        var attributes: [String] = []
        let preferred = AXInspector.webDocumentURL(role: "AXWebArea") { attribute in
            attributes.append(attribute)
            return "https://example.com/document"
        }
        XCTAssertEqual(preferred, "https://example.com/document")
        XCTAssertEqual(attributes, ["AXDocument"])

        attributes.removeAll()
        let fallback = AXInspector.webDocumentURL(role: "AXWebArea") { attribute in
            attributes.append(attribute)
            return attribute == "AXURL" ? "https://example.com/fallback" : nil
        }
        XCTAssertEqual(fallback, "https://example.com/fallback")
        XCTAssertEqual(attributes, ["AXDocument", "AXURL"])

        let titleOnly = AXNodeSnapshot(role: "AXWebArea", title: "Release review")
        let link = AXNodeSnapshot(role: "AXLink", documentURL: "https://example.com/download")
        XCTAssertEqual(AXInspector.extractWebAreaContext(from: [link, titleOnly]),
                       WebAreaAXContext(pageTitle: "Release review", hasWebArea: true))
    }

    func testCSSSelectorSynthesisFromAXAttributes() {
        let idSelector = WebInspector.synthesizeCSSSelector(
            domID: "submit-btn",
            domClasses: ["primary", "cta"],
            role: "AXButton"
        )
        XCTAssertEqual(idSelector, "#submit-btn")

        let classSelector = WebInspector.synthesizeCSSSelector(
            domID: nil,
            domClasses: ["primary", "cta"],
            role: "AXButton"
        )
        XCTAssertEqual(classSelector, "button.primary.cta")

        let linkSelector = WebInspector.synthesizeCSSSelector(
            domID: nil,
            domClasses: ["nav-link"],
            role: "AXLink"
        )
        XCTAssertEqual(linkSelector, "a.nav-link")

        let axNode = AXNodeSnapshot(
            role: "AXButton",
            domIdentifier: "hero-action",
            domClasses: ["btn", "mint"]
        )
        XCTAssertEqual(AXInspector.synthesizeCSSSelector(from: axNode), "#hero-action")
    }

    func testAnchoredCSSSelectorSynthesisAndHeadingSubroles() {
        let webArea = AXNodeSnapshot(role: "AXWebArea", documentURL: "https://layout.example/")
        let siteHeader = AXNodeSnapshot(role: "AXGroup", domIdentifier: "siteHeader")
        let brandLink = AXNodeSnapshot(role: "AXLink", domClasses: ["brand"])
        let spanText = AXNodeSnapshot(role: "AXStaticText", title: "Folio")

        XCTAssertEqual(
            AXInspector.synthesizeCSSSelector(from: spanText, ancestors: [brandLink, siteHeader, webArea]),
            "#siteHeader > a.brand > span"
        )

        let heading2 = AXNodeSnapshot(role: "AXHeading", subrole: "AXHeading2")
        let mainLandmark = AXNodeSnapshot(role: "AXLandmarkMain")
        XCTAssertEqual(
            AXInspector.synthesizeCSSSelector(from: heading2, ancestors: [mainLandmark, webArea]),
            "main > h2"
        )

        let nativeButton = AXNodeSnapshot(role: "AXButton", identifier: "apply-btn", title: "Apply to 1")
        let nativeAncestors = [AXNodeSnapshot(role: "AXGroup"), AXNodeSnapshot(role: "AXWindow")]
        XCTAssertNil(AXInspector.synthesizeCSSSelector(from: nativeButton, ancestors: nativeAncestors))

        XCTAssertEqual(
            WebInspector.synthesizeCSSSelector(
                domID: nil,
                domClasses: nil,
                role: "AXStaticText",
                hierarchyPath: ["AXWebArea", "AXGroup#siteHeader", "AXLink"]
            ),
            "#siteHeader span"
        )
    }

    // MARK: - Loopback Mock CDP WebSocket & Negative Probe Cache

    func testLoopbackMockCDPWebSocketEnrichmentAndEnvControl() async throws {
        let server = MockLoopbackCDPServer()
        let port = try await server.start()
        defer { server.stop() }

        let inspector = WebInspector(
            cdpPorts: [port],
            connectTimeoutMs: 250,
            negativeCacheTTL: 10.0
        )

        let hitElement = TargetElementMeta(
            role: "AXButton",
            title: "Refresh",
            screenRect: RectF(x: 120, y: 140, width: 100, height: 32),
            windowRelativeRect: RectF(x: 40, y: 80, width: 100, height: 32)
        )
        let hitResult = AXHitResult(
            element: hitElement,
            webArea: WebAreaAXContext(
                url: "http://127.0.0.1:3000/dashboard",
                pageTitle: "Journal Dashboard",
                hasWebArea: true
            ),
            windowTitle: "Journal Dashboard",
            windowBounds: RectF(x: 80, y: 60, width: 1024, height: 768)
        )

        // Disabled via environment variable -> no CDP connection
        let disabledRes = await inspector.inspect(
            bundleIdentifier: "com.google.Chrome",
            windowTitle: "Journal Dashboard",
            windowBounds: RectF(x: 80, y: 60, width: 1024, height: 768),
            hitResult: hitResult,
            allowCDP: true,
            environment: ["RETICLE_ENABLE_CDP": "0"]
        )
        XCTAssertEqual(disabledRes?.meta.cdpConnected, false)
        XCTAssertEqual(inspector.probeAttempts(for: port), 0)

        // Enabled -> connects over loopback WebSocket using AXWebArea frame origin (excluding 60pt browser toolbar)
        let webAreaFrame = RectF(x: 80, y: 120, width: 1024, height: 708)
        let hitWithWebArea = AXHitResult(
            element: hitElement,
            webArea: WebAreaAXContext(
                url: "http://127.0.0.1:3000/dashboard",
                pageTitle: "Journal Dashboard",
                hasWebArea: true,
                frame: webAreaFrame
            ),
            windowTitle: "Journal Dashboard",
            windowBounds: RectF(x: 80, y: 60, width: 1024, height: 768)
        )

        // Verify viewport point math: element center is (170, 156); webArea origin is (80, 120) -> (90, 36)
        let computedPt = WebInspector.cdpViewportPoint(
            element: hitElement,
            webAreaFrame: webAreaFrame,
            windowBounds: hitWithWebArea.windowBounds
        )
        XCTAssertEqual(computedPt.x, 90, accuracy: 0.001)
        XCTAssertEqual(computedPt.y, 36, accuracy: 0.001)

        // Fallback when AXWebArea frame is nil uses windowRelativeRect center: (40+50, 80+16) = (90, 96)
        let fallbackPt = WebInspector.cdpViewportPoint(
            element: hitElement,
            webAreaFrame: nil,
            windowBounds: hitWithWebArea.windowBounds
        )
        XCTAssertEqual(fallbackPt.x, 90, accuracy: 0.001)
        XCTAssertEqual(fallbackPt.y, 96, accuracy: 0.001)

        let enriched = await inspector.inspect(
            bundleIdentifier: "com.google.Chrome",
            windowTitle: "Journal Dashboard",
            windowBounds: RectF(x: 80, y: 60, width: 1024, height: 768),
            hitResult: hitWithWebArea,
            allowCDP: true,
            environment: ["RETICLE_ENABLE_CDP": "1"]
        )

        XCTAssertEqual(enriched?.meta.cdpConnected, true)
        XCTAssertEqual(server.lastNodeLocationPoint, CGPoint(x: 90, y: 36))
        XCTAssertEqual(enriched?.meta.url, "http://127.0.0.1:3000/dashboard")
        XCTAssertEqual(enriched?.enrichedElement?.cssSelector, "#refresh-btn")
        XCTAssertEqual(enriched?.enrichedElement?.componentStack, ["App", "Header", "RefreshButton"])
        XCTAssertEqual(enriched?.enrichedElement?.sourceLocation, "src/Header.tsx:42")
        XCTAssertEqual(enriched?.enrichedElement?.computedStyles?["display"], "flex")
        XCTAssertEqual(enriched?.enrichedElement?.computedStyles?["color"], "rgb(78, 190, 150)")

        // When all CDP WebSocket commands fail/return error, cdpConnected must be false
        server.failAllCommands = true
        let failedWS = await inspector.inspect(
            bundleIdentifier: "com.google.Chrome",
            windowTitle: "Journal Dashboard",
            windowBounds: RectF(x: 80, y: 60, width: 1024, height: 768),
            hitResult: hitWithWebArea,
            allowCDP: true,
            environment: ["RETICLE_ENABLE_CDP": "1"]
        )
        XCTAssertEqual(failedWS?.meta.cdpConnected, false)

        // Non-loopback URLs must always be rejected
        XCTAssertFalse(WebInspector.isLoopbackWebSocketURL(URL(string: "ws://example.com:9222/devtools")!))
        XCTAssertTrue(WebInspector.isLoopbackWebSocketURL(URL(string: "ws://127.0.0.1:\(port)/devtools")!))
    }

    func testNegativeProbeCachePreventsRepeatedPortProbes() async throws {
        // Reserve an ephemeral port, then immediately close it so we get a guaranteed closed loopback port.
        let server = MockLoopbackCDPServer()
        let closedPort = try await server.start()
        server.stop()

        let inspector = WebInspector(
            cdpPorts: [closedPort],
            connectTimeoutMs: 40,
            negativeCacheTTL: 10.0
        )

        let first = await inspector.enrichViaLoopbackCDP(
            targetURL: "http://127.0.0.1:3000",
            viewportPoint: CGPoint(x: 50, y: 50)
        )
        XCTAssertNil(first)
        XCTAssertTrue(inspector.isPortNegativelyCached(closedPort))
        XCTAssertEqual(inspector.probeAttempts(for: closedPort), 1)

        // Second call within 10s TTL must hit negative cache and perform 0 additional probes.
        let second = await inspector.enrichViaLoopbackCDP(
            targetURL: "http://127.0.0.1:3000",
            viewportPoint: CGPoint(x: 50, y: 50)
        )
        XCTAssertNil(second)
        XCTAssertEqual(inspector.probeAttempts(for: closedPort), 1)
    }

    // MARK: - Vision OCR Text Extraction on Synthetic Image

    func testOCRCancellationReturnsBeforeStalledRequestAndIgnoresLateReply() async {
        let recognizer = OCRRecognizer()
        let started = expectation(description: "OCR worker started")
        let finished = expectation(description: "Stalled OCR worker released")
        let gate = WorkerGate()
        let task = Task {
            await recognizer.recognize(timeoutSeconds: 3) { request in
                XCTAssertEqual(request.recognitionLevel, .fast)
                started.fulfill()
                gate.wait(timeout: 4)
                finished.fulfill()
                return TextExtractionResult(quotedText: "Late quote", source: .visionOCR)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let start = ContinuousClock.now
        task.cancel()
        let cancelled = await task.value
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(400))
        XCTAssertEqual(cancelled, TextExtractionResult())
        let fresh = await recognizer.recognize { _ in
            TextExtractionResult(quotedText: "Fresh quote", source: .visionOCR)
        }
        XCTAssertEqual(fresh.quotedText, "Fresh quote")
        gate.open()
        await fulfillment(of: [finished], timeout: 1)
    }

    func testOCRDeadlineAndWorkerLimitBoundRepeatedStalls() async {
        let recognizer = OCRRecognizer()
        let gate = WorkerGate()
        let started = OSAllocatedUnfairLock(initialState: 0)
        let finished = expectation(description: "Both stalled workers returned")
        finished.expectedFulfillmentCount = 2
        let start = ContinuousClock.now
        for _ in 0..<12 {
            let result = await recognizer.recognize(timeoutSeconds: 0.08) { request in
                guard request.recognitionLevel == .accurate else { return TextExtractionResult() }
                started.withLock { $0 += 1 }
                gate.wait(timeout: 3)
                finished.fulfill()
                return TextExtractionResult(quotedText: "Expired", source: .visionOCR)
            }
            XCTAssertEqual(result, TextExtractionResult())
        }
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(600))
        XCTAssertEqual(started.withLock { $0 }, 2)
        gate.open()
        await fulfillment(of: [finished], timeout: 1)
    }

    func testOCRRequiresAccurateRecognitionForUncertainOrComplexLabels() async {
        XCTAssertTrue(TextExtractor.isSimpleLabel("Save changes", confidence: 0.5))
        XCTAssertFalse(TextExtractor.isSimpleLabel("Save changes", confidence: 0.3))
        for text in ["Wo 1st die StraBe?", "Total: £14.99", "CMeHa naponA", "すべての注文", "Two\nlines"] {
            XCTAssertFalse(TextExtractor.isSimpleLabel(text, confidence: 1))
        }
        let recognizer = OCRRecognizer()
        let levels = OSAllocatedUnfairLock(initialState: [VNRequestTextRecognitionLevel]())
        let result = await recognizer.recognize { request in
            levels.withLock { $0.append(request.recognitionLevel) }
            XCTAssertTrue(request.usesLanguageCorrection)
            if request.recognitionLevel == .fast { return TextExtractionResult() }
            XCTAssertTrue(request.automaticallyDetectsLanguage)
            return TextExtractionResult(quotedText: "すべての注文", source: .visionOCR)
        }
        XCTAssertEqual(levels.withLock { $0 }, [.fast, .accurate])
        XCTAssertEqual(result.quotedText, "すべての注文")

        let blank = await recognizer.recognize { request in
            levels.withLock { $0.append(request.recognitionLevel) }
            return TextExtractionResult()
        }
        XCTAssertEqual(blank, TextExtractionResult())
        XCTAssertEqual(levels.withLock { $0 }, [.fast, .accurate, .accurate])

        let recovered = await recognizer.recognize { request in
            levels.withLock { $0.append(request.recognitionLevel) }
            if request.recognitionLevel == .accurate { throw CocoaError(.coderInvalidValue) }
            return TextExtractionResult(quotedText: "Save changes", source: .visionOCR)
        }
        XCTAssertEqual(recovered.quotedText, "Save changes")
        XCTAssertEqual(levels.withLock { $0 }, [.fast, .accurate, .accurate, .accurate, .fast])
    }

    func testOCRPrecancelledTaskDoesNotStartVision() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await OCRRecognizer().recognize { _ in
                XCTFail("Started recognition in a cancelled task")
                return TextExtractionResult()
            }
        }
        let result = await task.value
        XCTAssertEqual(result, TextExtractionResult())
    }

    func testOCRDetachedCropReleasesTheOriginalImageProvider() throws {
        let released = DispatchSemaphore(value: 0)
        let crop = try autoreleasepool {
            let count = 400 * 300 * 4
            let pixels = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
            pixels.initializeMemory(as: UInt8.self, repeating: 255, count: count)
            let signal = Unmanaged.passRetained(released)
            guard let provider = CGDataProvider(
                dataInfo: signal.toOpaque(), data: pixels, size: count,
                releaseData: { info, pixels, _ in
                    pixels.deallocate()
                    Unmanaged<DispatchSemaphore>.fromOpaque(info!).takeRetainedValue().signal()
                }
            ) else {
                pixels.deallocate()
                signal.release()
                throw CocoaError(.coderInvalidValue)
            }
            let image = try XCTUnwrap(CGImage(
                width: 400, height: 300, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 400 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            return try XCTUnwrap(TextExtractor.detachedCrop(image, to: CGRect(x: 20, y: 30, width: 64, height: 36)))
        }
        XCTAssertEqual(released.wait(timeout: .now() + 0.5), .success)
        XCTAssertEqual(crop.width, 64)
        XCTAssertEqual(crop.height, 36)
    }

    func testOCRSecureTargetRedactsBeforeReturningSelectedText() async throws {
        let bounds = RectF(x: 10, y: 10, width: 50, height: 18)
        let image = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
        let target = TargetElementMeta(
            role: "AXTextField", subrole: "AXSecureTextField",
            screenRect: bounds, windowRelativeRect: bounds
        )
        let result = await TextExtractor.extract(
            in: bounds, frozenImage: SendableCGImage(image), hitMeta: target, axSelectedText: "synthetic secret"
        )
        XCTAssertEqual(result.source, .redactedSecureField)
        XCTAssertEqual(result.quotedText, ReticleConstants.redactedSecureFieldValue)
        XCTAssertTrue(result.lineBounds.isEmpty)
    }

    func testTextExtractorVisionOCROnSyntheticCGImage() async throws {
        let widthPts = 420
        let heightPts = 140
        let scale = 2.0
        let widthPx = Int(Double(widthPts) * scale)
        let heightPx = Int(Double(heightPts) * scale)

        guard let ctx = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            XCTFail("Failed to allocate CGContext")
            return
        }

        // High-contrast white canvas with crisp black text
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 42.0 * scale, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
            NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ]
        let attrStr = NSAttributedString(string: "Submit Order", attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 32.0 * scale, y: 56.0 * scale)
        CTLineDraw(line, ctx)

        guard let cgImage = ctx.makeImage() else {
            XCTFail("Failed to create synthetic text CGImage")
            return
        }

        let sendable = SendableCGImage(cgImage)
        let cropRegion = RectF(x: 100, y: 200, width: Double(widthPts), height: Double(heightPts))
        let result = await TextExtractor.extract(
            in: cropRegion,
            frozenImage: sendable,
            imageOriginPoints: CGPoint(x: 100, y: 200),
            displayScale: scale
        )

        XCTAssertEqual(result.source, .visionOCR)
        let text = result.quotedText ?? ""
        XCTAssertTrue(
            text.localizedCaseInsensitiveContains("Submit") && text.localizedCaseInsensitiveContains("Order"),
            "Unexpected OCR result: \(text)"
        )
        XCTAssertFalse(result.lineBounds.isEmpty)
        if let firstBounds = result.lineBounds.first {
            XCTAssertGreaterThanOrEqual(firstBounds.x, 100.0)
            XCTAssertGreaterThanOrEqual(firstBounds.y, 200.0)
            XCTAssertLessThanOrEqual(firstBounds.x + firstBounds.width, 100.0 + Double(widthPts) + 1.0)
            XCTAssertLessThanOrEqual(firstBounds.y + firstBounds.height, 200.0 + Double(heightPts) + 1.0)
        }
    }

    func testSelectGeometricallyValidHitChainRejectsOffscreen1pxClampedHitAndPromotesValidAncestor() {
        let clickPoint = CGPoint(x: 420, y: 660)
        let clampedImage = AXNodeSnapshot(
            role: "AXImage",
            domClasses: ["plate-img"],
            frame: RectF(x: 200, y: 83, width: 687, height: 1)
        )
        let clampedWrapper = AXNodeSnapshot(
            role: "AXGroup",
            domClasses: ["plate-frame"],
            frame: RectF(x: 200, y: 83, width: 687, height: 2)
        )
        let validFooter = AXNodeSnapshot(
            role: "AXGroup",
            domIdentifier: "siteFooter",
            frame: RectF(x: 120, y: 560, width: 1100, height: 220)
        )
        let webArea = AXNodeSnapshot(
            role: "AXWebArea",
            frame: RectF(x: 10, y: 83, width: 1492, height: 889)
        )

        let promoted = AXInspector.selectGeometricallyValidHitChain(
            [clampedImage, clampedWrapper, validFooter, webArea],
            at: clickPoint
        )
        XCTAssertEqual(promoted?.target.domIdentifier, "siteFooter")
        XCTAssertEqual(promoted?.ancestors.map(\.role), ["AXWebArea"])

        // When only a root container encloses the click point, reject entirely.
        XCTAssertNil(
            AXInspector.selectGeometricallyValidHitChain([clampedImage, clampedWrapper, webArea], at: clickPoint)
        )

        // Direct hit on root container role returns nil.
        XCTAssertNil(AXInspector.selectGeometricallyValidHitChain([webArea], at: clickPoint))

        // Empty-frame leaf is accepted only when its nearest framed non-root ancestor contains the click point.
        let emptyText = AXNodeSnapshot(role: "AXStaticText", title: "Walkthrough", frame: .zero)
        let enclosingBtn = AXNodeSnapshot(role: "AXButton", frame: RectF(x: 380, y: 644, width: 120, height: 32))
        let acceptedEmpty = AXInspector.selectGeometricallyValidHitChain([emptyText, enclosingBtn, webArea], at: clickPoint)
        XCTAssertEqual(acceptedEmpty?.target.title, "Walkthrough")
        XCTAssertNil(AXInspector.selectGeometricallyValidHitChain([emptyText, clampedImage, validFooter, webArea], at: clickPoint))
    }

    func testTextExtractorSubSpanHorizontalDragExtractsOnlyDraggedWordsAndTightLineBounds() async throws {
        let widthPts = 760.0
        let heightPts = 140.0
        let scale = 2.0
        let widthPx = Int(widthPts * scale)
        let heightPx = Int(heightPts * scale)

        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))

        let fullText = "Make every software secure"
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 36.0 * scale, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
            NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: fullText, attributes: attrs))
        let originXPts = 40.0
        let baselineYPts = 54.0

        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: originXPts * scale, y: baselineYPts * scale)
        CTLineDraw(line, ctx)

        let cgImage = try XCTUnwrap(ctx.makeImage())
        var ascentPx: CGFloat = 0
        var descentPx: CGFloat = 0
        let lineWidthPts = Double(CTLineGetTypographicBounds(line, &ascentPx, &descentPx, nil)) / scale
        let ascentPts = Double(ascentPx) / scale
        let descentPts = Double(descentPx) / scale
        let topYPts = heightPts - (baselineYPts + ascentPts)
        let lineHeightPts = ascentPts + descentPts
        let midYPts = topYPts + lineHeightPts / 2.0

        let targetRange = (fullText as NSString).range(of: "every software")
        XCTAssertNotEqual(targetRange.location, NSNotFound)
        let startOffsetPts = Double(CTLineGetOffsetForStringIndex(line, targetRange.location, nil)) / scale
        let endOffsetPts = Double(CTLineGetOffsetForStringIndex(line, targetRange.location + targetRange.length, nil)) / scale

        let imageOrigin = CGPoint(x: 100, y: 200)
        let anchorRect = RectF(
            x: Double(imageOrigin.x) + originXPts,
            y: Double(imageOrigin.y) + topYPts,
            width: lineWidthPts,
            height: lineHeightPts
        )
        let dragRect = TargetPipeline.resolveTextSelectionRect(
            start: CGPoint(x: Double(imageOrigin.x) + originXPts + startOffsetPts, y: Double(imageOrigin.y) + midYPts),
            current: CGPoint(x: Double(imageOrigin.x) + originXPts + endOffsetPts, y: Double(imageOrigin.y) + midYPts + 1.0),
            anchorElementRect: anchorRect
        )

        let result = await TextExtractor.extract(
            in: dragRect,
            frozenImage: SendableCGImage(cgImage),
            imageOriginPoints: imageOrigin,
            displayScale: scale,
            hitMeta: nil,
            targetPID: nil
        )

        let quoted = try XCTUnwrap(result.quotedText)
        XCTAssertTrue(quoted.localizedCaseInsensitiveContains("every"), "Expected 'every' in '\(quoted)'")
        XCTAssertTrue(quoted.localizedCaseInsensitiveContains("software"), "Expected 'software' in '\(quoted)'")
        XCTAssertFalse(quoted.localizedCaseInsensitiveContains("Make"), "Did not expect 'Make' in '\(quoted)'")
        XCTAssertFalse(quoted.localizedCaseInsensitiveContains("secure"), "Did not expect 'secure' in '\(quoted)'")
        XCTAssertFalse(result.lineBounds.isEmpty)

        let union = result.lineBounds.dropFirst().reduce(result.lineBounds[0]) { $0.union($1) }
        XCTAssertLessThan(union.width, lineWidthPts * 0.80)
        XCTAssertGreaterThanOrEqual(union.height, 10.0)
        XCTAssertLessThanOrEqual(union.height, 60.0)
    }
}
