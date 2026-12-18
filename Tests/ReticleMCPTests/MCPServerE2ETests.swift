import Foundation
import XCTest
@testable import ReticleCore
@testable import ReticleMCPCore

private actor LineCollector: MCPOutputWriting {
    private var lines: [String] = []
    private var waiters: [CheckedContinuation<String, Never>] = []

    func writeLine(_ data: Data) {
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .newlines) ?? ""
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.resume(returning: text)
        } else {
            lines.append(text)
        }
    }

    func nextLine() async -> String {
        if !lines.isEmpty {
            return lines.removeFirst()
        }
        return await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func drainCurrentLines() -> [String] {
        let copy = lines
        lines.removeAll()
        return copy
    }
}

final class MCPServerE2ETests: XCTestCase {
    private var tempRoot: String!
    private var store: AnnotationStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("reticle-mcp-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: tempRoot, withIntermediateDirectories: true)
        store = AnnotationStore(homeDir: tempRoot)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(atPath: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    @discardableResult
    private func seedSampleSession(
        sessionId: String = "ses_test_1",
        annotationId: String = "ann_test_1",
        secondAnnotationId: String = "ann_test_2"
    ) throws -> AnnotationSession {
        let surface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            pid: 4242,
            windowTitle: "Dashboard — Journal",
            windowBounds: RectF(x: 0, y: 0, width: 1280, height: 800),
            displayScale: 2.0,
            web: WebPageMeta(
                url: "http://localhost:3000/dashboard",
                pageTitle: "Dashboard",
                browserBundleID: "com.apple.Safari",
                cdpConnected: false
            )
        )
        let target1 = TargetElementMeta(
            role: "AXButton",
            identifier: "save-btn",
            title: "Save",
            cssSelector: "#save-btn",
            hierarchyPath: ["Window", "Toolbar", "Save"],
            screenRect: RectF(x: 100, y: 40, width: 88, height: 32)
        )
        let target2 = TargetElementMeta(
            role: "AXStaticText",
            identifier: "subtitle",
            title: "Net Worth",
            cssSelector: ".subtitle",
            hierarchyPath: ["Window", "Header", "Net Worth"],
            screenRect: RectF(x: 40, y: 120, width: 200, height: 24)
        )
        let ann1 = Annotation(
            id: annotationId,
            pinNumber: 1,
            sessionId: sessionId,
            kind: .element,
            intent: .bug,
            severity: .blocking,
            status: .pending,
            comment: "Primary button label clips on narrow viewports",
            bounds: target1.screenRect,
            targets: [target1]
        )
        let ann2 = Annotation(
            id: secondAnnotationId,
            pinNumber: 2,
            sessionId: sessionId,
            kind: .textSelection,
            intent: .copy,
            severity: .minor,
            status: .pending,
            comment: "Use tabular figures here",
            quotedText: "$12,345.67",
            bounds: target2.screenRect,
            targets: [target2]
        )
        let session = AnnotationSession(
            id: sessionId,
            title: "Safari — localhost:3000",
            surface: surface,
            annotations: [ann1, ann2]
        )
        return try store.createSession(session)
    }

    private func decodeJSONDict(_ line: String) throws -> [String: Any] {
        let data = try XCTUnwrap(line.data(using: .utf8))
        let obj = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(obj as? [String: Any])
    }

    private func makeStreamPair() -> (stream: AsyncStream<String>, yield: @Sendable (String) -> Void, finish: @Sendable () -> Void) {
        var capturedContinuation: AsyncStream<String>.Continuation?
        let stream = AsyncStream<String> { continuation in
            capturedContinuation = continuation
        }
        let cont = capturedContinuation!
        return (
            stream,
            { line in cont.yield(line) },
            { cont.finish() }
        )
    }

    // MARK: - Protocol & Lifecycle Tests

    func testInitializePolymorphicIDsAndSilentNotifications() async throws {
        try seedSampleSession()
        let handlers = MCPHandlers(store: store)
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: handlers, output: collector)

        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task {
            await server.run(lines: stream)
        }

        // 1. Int ID with 2024-11-05
        yield(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","clientInfo":{"name":"test","version":"1.0"}}}"#)
        let resp1 = try decodeJSONDict(await collector.nextLine())
        XCTAssertEqual(resp1["id"] as? Int, 1)
        let res1 = try XCTUnwrap(resp1["result"] as? [String: Any])
        XCTAssertEqual(res1["protocolVersion"] as? String, "2024-11-05")
        let serverInfo = try XCTUnwrap(res1["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, "reticle-mcp")

        // 2. Notification (missing id) -> MUST NOT emit any response
        yield(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        // 3. String ID with 2025-03-26
        yield(#"{"jsonrpc":"2.0","id":"init-str-2","method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        let resp2 = try decodeJSONDict(await collector.nextLine())
        XCTAssertEqual(resp2["id"] as? String, "init-str-2")
        let res2 = try XCTUnwrap(resp2["result"] as? [String: Any])
        XCTAssertEqual(res2["protocolVersion"] as? String, "2025-03-26")

        // 4. tools/list
        yield(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        let toolsResp = try decodeJSONDict(await collector.nextLine())
        let toolsResult = try XCTUnwrap(toolsResp["result"] as? [String: Any])
        let tools = try XCTUnwrap(toolsResult["tools"] as? [[String: Any]])
        let toolNames = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(
            toolNames,
            [
                "reticle_list_sessions",
                "reticle_get_session",
                "reticle_get_all_pending",
                "reticle_get_annotation",
                "reticle_watch_annotations",
                "reticle_acknowledge",
                "reticle_reply",
                "reticle_resolve",
                "reticle_dismiss",
            ]
        )

        // 5. resources/list & resources/read
        yield(#"{"jsonrpc":"2.0","id":"res-list","method":"resources/list"}"#)
        let resListResp = try decodeJSONDict(await collector.nextLine())
        let resList = try XCTUnwrap((resListResp["result"] as? [String: Any])?["resources"] as? [[String: Any]])
        let uris = Set(resList.compactMap { $0["uri"] as? String })
        XCTAssertTrue(uris.contains("reticle://sessions/pending"))
        XCTAssertTrue(uris.contains("reticle://session/ses_test_1"))

        yield(#"{"jsonrpc":"2.0","id":"res-read-1","method":"resources/read","params":{"uri":"reticle://sessions/pending"}}"#)
        let readPendingResp = try decodeJSONDict(await collector.nextLine())
        let pendingContents = try XCTUnwrap((readPendingResp["result"] as? [String: Any])?["contents"] as? [[String: Any]])
        XCTAssertEqual(pendingContents.first?["uri"] as? String, "reticle://sessions/pending")
        XCTAssertTrue((pendingContents.first?["text"] as? String)?.contains("ann_test_1") == true)

        yield(#"{"jsonrpc":"2.0","id":"res-read-2","method":"resources/read","params":{"uri":"reticle://session/ses_test_1"}}"#)
        let readSessionResp = try decodeJSONDict(await collector.nextLine())
        let sessionContents = try XCTUnwrap((readSessionResp["result"] as? [String: Any])?["contents"] as? [[String: Any]])
        XCTAssertEqual(sessionContents.first?["uri"] as? String, "reticle://session/ses_test_1")

        finish()
        await serverTask.value
        let leftovers = await collector.drainCurrentLines()
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testAllNineToolsAndErrorCases() async throws {
        try seedSampleSession()
        let handlers = MCPHandlers(store: store)
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: handlers, output: collector)

        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task { await server.run(lines: stream) }

        func callTool(id: String, name: String, argsJSON: String) async throws -> [String: Any] {
            yield(#"{"jsonrpc":"2.0","id":"\#(id)","method":"tools/call","params":{"name":"\#(name)","arguments":\#(argsJSON)}}"#)
            let resp = try decodeJSONDict(await collector.nextLine())
            XCTAssertEqual(resp["id"] as? String, id)
            return try XCTUnwrap(resp["result"] as? [String: Any])
        }

        // 1. reticle_list_sessions
        let listRes = try await callTool(id: "t1", name: "reticle_list_sessions", argsJSON: #"{"includeResolved":true}"#)
        XCTAssertEqual(listRes["isError"] as? Bool, false)
        let listContent = try XCTUnwrap(listRes["content"] as? [[String: Any]])
        XCTAssertEqual(listContent.count, 2)
        XCTAssertTrue((listContent[1]["text"] as? String)?.contains("ses_test_1") == true)

        // 2. reticle_get_session
        let getSesRes = try await callTool(id: "t2", name: "reticle_get_session", argsJSON: #"{"sessionId":"ses_test_1","verbosity":"forensic"}"#)
        XCTAssertEqual(getSesRes["isError"] as? Bool, false)
        let sesContent = try XCTUnwrap(getSesRes["content"] as? [[String: Any]])
        XCTAssertTrue((sesContent[0]["text"] as? String)?.contains("# Reticle Visual Feedback") == true)
        XCTAssertTrue((sesContent[0]["text"] as? String)?.contains("Forensic JSON") == true)

        // 3. reticle_get_all_pending
        let pendingRes = try await callTool(id: "t3", name: "reticle_get_all_pending", argsJSON: #"{"verbosity":"compact","includeAcknowledged":false}"#)
        XCTAssertEqual(pendingRes["isError"] as? Bool, false)
        let pendingJSONText = try XCTUnwrap((pendingRes["content"] as? [[String: Any]])?[1]["text"] as? String)
        XCTAssertTrue(pendingJSONText.contains("ann_test_1"))
        XCTAssertTrue(pendingJSONText.contains("ann_test_2"))

        // 4. reticle_get_annotation
        let annRes = try await callTool(id: "t4", name: "reticle_get_annotation", argsJSON: #"{"annotationId":"ann_test_1","verbosity":"detailed"}"#)
        XCTAssertEqual(annRes["isError"] as? Bool, false)
        let annContent = try XCTUnwrap(annRes["content"] as? [[String: Any]])
        XCTAssertTrue((annContent[0]["text"] as? String)?.contains("Primary button label clips") == true)

        // 5. reticle_reply with needsClarification: true transitions pending -> acknowledged
        let replyRes = try await callTool(
            id: "t5",
            name: "reticle_reply",
            argsJSON: #"{"annotationId":"ann_test_1","body":"Should we truncate with ellipsis or allow 2 lines?","needsClarification":true}"#
        )
        XCTAssertEqual(replyRes["isError"] as? Bool, false)
        let updated1 = try XCTUnwrap(try store.getAnnotation(id: "ann_test_1")?.annotation)
        XCTAssertEqual(updated1.status, .acknowledged)
        XCTAssertEqual(updated1.thread.count, 1)
        XCTAssertTrue(updated1.thread[0].needsClarification)

        // Verify includeAcknowledged: false excludes ann_test_1 while true includes it
        let pendingOnly = try await callTool(id: "t5b", name: "reticle_get_all_pending", argsJSON: #"{"includeAcknowledged":false}"#)
        let pendingOnlyJSON = try XCTUnwrap((pendingOnly["content"] as? [[String: Any]])?[1]["text"] as? String)
        XCTAssertFalse(pendingOnlyJSON.contains("ann_test_1"))
        XCTAssertTrue(pendingOnlyJSON.contains("ann_test_2"))

        let withAck = try await callTool(id: "t5c", name: "reticle_get_all_pending", argsJSON: #"{"includeAcknowledged":true}"#)
        let withAckJSON = try XCTUnwrap((withAck["content"] as? [[String: Any]])?[1]["text"] as? String)
        XCTAssertTrue(withAckJSON.contains("ann_test_1"))

        // 6. reticle_acknowledge on ann_test_2
        let ackRes = try await callTool(id: "t6", name: "reticle_acknowledge", argsJSON: #"{"annotationId":"ann_test_2","note":"Checking font variants"}"#)
        XCTAssertEqual(ackRes["isError"] as? Bool, false)
        let updated2 = try XCTUnwrap(try store.getAnnotation(id: "ann_test_2")?.annotation)
        XCTAssertEqual(updated2.status, .acknowledged)
        XCTAssertEqual(updated2.thread.last?.body, "Checking font variants")

        // 7. reticle_resolve on ann_test_1
        let resolveRes = try await callTool(id: "t7", name: "reticle_resolve", argsJSON: #"{"annotationId":"ann_test_1","summary":"Added lineLimit(1) + minWidth"}"#)
        XCTAssertEqual(resolveRes["isError"] as? Bool, false)
        let resolved1 = try XCTUnwrap(try store.getAnnotation(id: "ann_test_1")?.annotation)
        XCTAssertEqual(resolved1.status, .resolved)
        XCTAssertEqual(resolved1.resolutionSummary, "Added lineLimit(1) + minWidth")

        // 8. reticle_dismiss on ann_test_2
        let dismissRes = try await callTool(id: "t8", name: "reticle_dismiss", argsJSON: #"{"annotationId":"ann_test_2","reason":"Already uses SF Pro tabular numerals"}"#)
        XCTAssertEqual(dismissRes["isError"] as? Bool, false)
        let dismissed2 = try XCTUnwrap(try store.getAnnotation(id: "ann_test_2")?.annotation)
        XCTAssertEqual(dismissed2.status, .dismissed)
        XCTAssertEqual(dismissed2.dismissalReason, "Already uses SF Pro tabular numerals")

        // 9. Unknown IDs & invalid arguments -> isError: true
        let unknownAnn = try await callTool(id: "err1", name: "reticle_get_annotation", argsJSON: #"{"annotationId":"ann_does_not_exist"}"#)
        XCTAssertEqual(unknownAnn["isError"] as? Bool, true)

        let unknownSes = try await callTool(id: "err2", name: "reticle_get_session", argsJSON: #"{"sessionId":"ses_missing"}"#)
        XCTAssertEqual(unknownSes["isError"] as? Bool, true)

        let invalidReply = try await callTool(id: "err3", name: "reticle_reply", argsJSON: #"{"annotationId":"ann_test_1","body":"   "}"#)
        XCTAssertEqual(invalidReply["isError"] as? Bool, true)

        finish()
        await serverTask.value
    }

    func testConcurrentWatchDoesNotBlockPingOrReplyAndWakesOnUpdate() async throws {
        try seedSampleSession()
        let initialSeq = try store.currentEventSeq()

        let handlers = MCPHandlers(store: store)
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: handlers, output: collector)

        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task { await server.run(lines: stream) }

        // Start a 10s watch waiting for events after initialSeq.
        yield(#"{"jsonrpc":"2.0","id":"watch-1","method":"tools/call","params":{"name":"reticle_watch_annotations","arguments":{"sinceSeq":\#(initialSeq),"timeoutSeconds":10}}}"#)

        // Give the watch task a moment to enter wait loop, then issue ping concurrently.
        try await Task.sleep(nanoseconds: 80_000_000)
        yield(#"{"jsonrpc":"2.0","id":"ping-during-watch","method":"ping"}"#)

        let firstResp = try decodeJSONDict(await collector.nextLine())
        XCTAssertEqual(firstResp["id"] as? String, "ping-during-watch", "ping must not be blocked by active watch_annotations")

        // Now issue reticle_reply concurrently while watch-1 is still active; watch-1 must wake up immediately!
        yield(#"{"jsonrpc":"2.0","id":"reply-during-watch","method":"tools/call","params":{"name":"reticle_reply","arguments":{"annotationId":"ann_test_1","body":"Concurrent reply wakes watch"}}}"#)

        let nextA = try decodeJSONDict(await collector.nextLine())
        let nextB = try decodeJSONDict(await collector.nextLine())
        let byId = Dictionary(uniqueKeysWithValues: [nextA, nextB].compactMap { dict -> (String, [String: Any])? in
            guard let id = dict["id"] as? String else { return nil }
            return (id, dict)
        })

        XCTAssertNotNil(byId["reply-during-watch"])
        let watchResp = try XCTUnwrap(byId["watch-1"])
        let watchResult = try XCTUnwrap(watchResp["result"] as? [String: Any])
        XCTAssertEqual(watchResult["isError"] as? Bool, false)
        let watchJSONText = try XCTUnwrap((watchResult["content"] as? [[String: Any]])?[1]["text"] as? String)
        let watchPayload = try decodeJSONDict(watchJSONText)
        XCTAssertEqual(watchPayload["changed"] as? Bool, true)
        XCTAssertEqual(watchPayload["timedOut"] as? Bool, false)
        let watchedAnns = try XCTUnwrap(watchPayload["annotations"] as? [[String: Any]])
        XCTAssertEqual(watchedAnns.first?["id"] as? String, "ann_test_1")

        // Also verify notifications/cancelled cancels a running watch cleanly.
        let latestSeq = try store.currentEventSeq()
        yield(#"{"jsonrpc":"2.0","id":"watch-cancel","method":"tools/call","params":{"name":"reticle_watch_annotations","arguments":{"sinceSeq":\#(latestSeq),"timeoutSeconds":25}}}"#)
        try await Task.sleep(nanoseconds: 80_000_000)
        yield(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"watch-cancel"}}"#)
        yield(#"{"jsonrpc":"2.0","id":"ping-after-cancel","method":"ping"}"#)

        let cancelOrPing1 = try decodeJSONDict(await collector.nextLine())
        let cancelOrPing2 = try decodeJSONDict(await collector.nextLine())
        let idsAfterCancel = Set([cancelOrPing1["id"] as? String, cancelOrPing2["id"] as? String].compactMap { $0 })
        XCTAssertEqual(idsAfterCancel, ["watch-cancel", "ping-after-cancel"])

        finish()
        await serverTask.value
    }

    func testWatchRapidTimeoutCancellationAndWakeRace() async throws {
        try seedSampleSession()
        let handlers = MCPHandlers(store: store)
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: handlers, output: collector)

        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task { await server.run(lines: stream) }

        // Rapidly interleave short timeouts, immediate cancellations, and store wakes
        for iteration in 0..<25 {
            let seq = try store.currentEventSeq()
            let watchId = "race-watch-\(iteration)"
            yield(#"{"jsonrpc":"2.0","id":"\#(watchId)","method":"tools/call","params":{"name":"reticle_watch_annotations","arguments":{"sinceSeq":\#(seq),"timeoutSeconds":0.05}}}"#)

            if iteration % 3 == 0 {
                yield(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"\#(watchId)"}}"#)
            } else if iteration % 3 == 1 {
                try await Task.sleep(nanoseconds: 10_000_000)
                _ = try store.replyToAnnotation(
                    id: "ann_test_1",
                    author: "agent",
                    body: "Race check \(iteration)"
                )
            }

            let resp = try decodeJSONDict(await collector.nextLine())
            XCTAssertEqual(resp["id"] as? String, watchId)
        }

        finish()
        await serverTask.value
    }

    private func launchMCP() throws -> (Process, Pipe, Pipe) {
        // Locate built `reticle-mcp` adjacent to test bundle or in standard SwiftPM debug directories.
        let testBundleURL = Bundle(for: type(of: self)).bundleURL
        let buildBinDir = testBundleURL.deletingLastPathComponent()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            buildBinDir.appendingPathComponent("reticle-mcp").path,
            repoRoot.appendingPathComponent(".build/debug/reticle-mcp").path,
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/reticle-mcp").path,
        ]
        let mcpBinary = try XCTUnwrap(candidates.first { FileManager.default.isExecutableFile(atPath: $0) })

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: mcpBinary)
        var env = ProcessInfo.processInfo.environment
        env["RETICLE_HOME"] = tempRoot
        env["RETICLE_CLIP_DIR"] = (tempRoot as NSString).appendingPathComponent("clips")
        proc.environment = env
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        return (proc, inPipe, outPipe)
    }

    func testStdioPipeProcessEndToEnd() async throws {
        try seedSampleSession()
        let (proc, inPipe, outPipe) = try launchMCP()

        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":"pending-1","method":"tools/call","params":{"name":"reticle_get_all_pending","arguments":{"verbosity":"standard"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"reticle_resolve","arguments":{"annotationId":"ann_test_1","summary":"Fixed via pipe E2E"}}}"#,
        ].joined(separator: "\n") + "\n"

        try inPipe.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
        try inPipe.fileHandleForWriting.close()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        XCTAssertEqual(proc.terminationStatus, 0)
        let outStr = try XCTUnwrap(String(data: outData, encoding: .utf8))
        let lines = outStr
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        // Exactly 3 responses (notification produces 0 responses)
        XCTAssertEqual(lines.count, 3, "Expected 3 responses, got \(lines.count): \(outStr)")

        let parsed = try lines.map { try decodeJSONDict($0) }
        let intIds = parsed.compactMap { $0["id"] as? Int }
        let strIds = parsed.compactMap { $0["id"] as? String }
        XCTAssertEqual(Set(intIds), [1, 2])
        XCTAssertEqual(Set(strIds), ["pending-1"])

        let resolvedAnn = try XCTUnwrap(try store.getAnnotation(id: "ann_test_1")?.annotation)
        XCTAssertEqual(resolvedAnn.status, .resolved)
        XCTAssertEqual(resolvedAnn.resolutionSummary, "Fixed via pipe E2E")
    }

    func testMutationRemainingPendingDeltaWatchAppFilterAndSettleCoalescing() async throws {
        try seedSampleSession()
        let journalSurface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "dev.example.journal",
            pid: 9001,
            windowTitle: "Portfolio",
            windowID: 301,
            windowBounds: RectF(x: 0, y: 0, width: 1280, height: 800),
            displayScale: 2.0
        )
        let lbAnn1 = Annotation(
            id: "ann_lb_1",
            pinNumber: 1,
            sessionId: "ses_journal",
            kind: .element,
            status: .pending,
            comment: "Trailing chart margin",
            bounds: RectF(x: 20, y: 40, width: 200, height: 80)
        )
        try store.createSession(
            AnnotationSession(
                id: "ses_journal",
                title: "Journal — Portfolio",
                surface: journalSurface,
                annotations: [lbAnn1]
            )
        )

        let handlers = MCPHandlers(store: store)
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: handlers, output: collector)
        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task { await server.run(lines: stream) }

        func callTool(id: String, name: String, argsJSON: String) async throws -> (summary: String, payload: [String: Any]) {
            yield(#"{"jsonrpc":"2.0","id":"\#(id)","method":"tools/call","params":{"name":"\#(name)","arguments":\#(argsJSON)}}"#)
            let resp = try decodeJSONDict(await collector.nextLine())
            XCTAssertEqual(resp["id"] as? String, id)
            let result = try XCTUnwrap(resp["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, false)
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            let summary = try XCTUnwrap(content[0]["text"] as? String)
            let jsonText = try XCTUnwrap(content[1]["text"] as? String)
            let payload = try decodeJSONDict(jsonText)
            return (summary, payload)
        }

        // 1. Acknowledge & resolve include remaining pending siblings in session.
        let ack = try await callTool(
            id: "m-ack",
            name: "reticle_acknowledge",
            argsJSON: #"{"annotationId":"ann_test_1","note":"Working on it"}"#
        )
        XCTAssertEqual(ack.payload["sessionId"] as? String, "ses_test_1")
        XCTAssertEqual(ack.payload["remainingPendingInSessionCount"] as? Int, 1)
        let ackRemaining = try XCTUnwrap(ack.payload["remainingPendingInSession"] as? [[String: Any]])
        XCTAssertEqual(ackRemaining.map { $0["id"] as? String }, ["ann_test_2"])
        XCTAssertTrue(ack.summary.contains("Remaining pending in session"))
        XCTAssertTrue(ack.summary.contains("ann_test_2"))

        let res = try await callTool(
            id: "m-res",
            name: "reticle_resolve",
            argsJSON: #"{"annotationId":"ann_test_1","summary":"Fixed button clip"}"#
        )
        XCTAssertEqual(res.payload["sessionId"] as? String, "ses_test_1")
        XCTAssertEqual(res.payload["remainingPendingInSessionCount"] as? Int, 1)
        let resRemaining = try XCTUnwrap(res.payload["remainingPendingInSession"] as? [[String: Any]])
        XCTAssertEqual(resRemaining.map { $0["id"] as? String }, ["ann_test_2"])
        XCTAssertTrue(res.summary.contains("Remaining pending in session"))
        XCTAssertTrue(res.summary.contains("ann_test_2"))

        // 2. Already-ahead watch returns only annotations with eventSeq > sinceSeq.
        let seqBefore = try store.currentEventSeq()
        let lbAnn2 = Annotation(
            id: "ann_lb_2",
            pinNumber: 2,
            sessionId: "ses_journal",
            kind: .element,
            status: .pending,
            comment: "Delta percentage clipped",
            bounds: RectF(x: 40, y: 120, width: 160, height: 24)
        )
        try store.addAnnotation(lbAnn2, toSession: "ses_journal")

        let aheadWatch = try await callTool(
            id: "w-ahead",
            name: "reticle_watch_annotations",
            argsJSON: #"{"sinceSeq":\#(seqBefore),"timeoutSeconds":2}"#
        )
        XCTAssertEqual(aheadWatch.payload["changed"] as? Bool, true)
        XCTAssertEqual(aheadWatch.payload["timedOut"] as? Bool, false)
        let aheadAnns = try XCTUnwrap(aheadWatch.payload["annotations"] as? [[String: Any]])
        XCTAssertEqual(aheadAnns.map { $0["id"] as? String }, ["ann_lb_2"])

        // 3. app filter applies cleanly to list_sessions, get_all_pending, and watch_annotations.
        let pendingJournal = try await callTool(
            id: "p-lb",
            name: "reticle_get_all_pending",
            argsJSON: #"{"app":"Journal"}"#
        )
        let pendingItems = try XCTUnwrap(pendingJournal.payload["items"] as? [[String: Any]])
        XCTAssertFalse(pendingItems.isEmpty)
        XCTAssertTrue(pendingItems.allSatisfy { ($0["sessionId"] as? String) == "ses_journal" })

        let listJournal = try await callTool(
            id: "l-lb",
            name: "reticle_list_sessions",
            argsJSON: #"{"app":"Journal","includeResolved":true}"#
        )
        let listedSessions = try XCTUnwrap(listJournal.payload["sessions"] as? [[String: Any]])
        XCTAssertEqual(listedSessions.map { $0["id"] as? String }, ["ses_journal"])

        let seqForFilterWatch = try store.currentEventSeq()
        yield(#"{"jsonrpc":"2.0","id":"w-filter","method":"tools/call","params":{"name":"reticle_watch_annotations","arguments":{"sinceSeq":\#(seqForFilterWatch),"app":"Journal","timeoutSeconds":2}}}"#)
        try await Task.sleep(nanoseconds: 60_000_000)
        // Unrelated Safari update must not wake a Journal-filtered watch.
        _ = try store.replyToAnnotation(id: "ann_test_2", author: "agent", body: "Safari update")
        try await Task.sleep(nanoseconds: 60_000_000)
        let lbAnn3 = Annotation(
            id: "ann_lb_3",
            pinNumber: 3,
            sessionId: "ses_journal",
            kind: .element,
            status: .pending,
            comment: "Journal pin 3",
            bounds: RectF(x: 60, y: 160, width: 120, height: 24)
        )
        try store.addAnnotation(lbAnn3, toSession: "ses_journal")

        let filterResp = try decodeJSONDict(await collector.nextLine())
        XCTAssertEqual(filterResp["id"] as? String, "w-filter")
        let filterResult = try XCTUnwrap(filterResp["result"] as? [String: Any])
        let filterJSONText = try XCTUnwrap((filterResult["content"] as? [[String: Any]])?[1]["text"] as? String)
        let filterPayload = try decodeJSONDict(filterJSONText)
        let filterAnns = try XCTUnwrap(filterPayload["annotations"] as? [[String: Any]])
        XCTAssertEqual(filterAnns.map { $0["id"] as? String }, ["ann_lb_3"])

        // 4. settleSeconds coalesces back-to-back Journal drops into one watch response.
        let seqForSettle = try store.currentEventSeq()
        yield(#"{"jsonrpc":"2.0","id":"w-settle","method":"tools/call","params":{"name":"reticle_watch_annotations","arguments":{"sinceSeq":\#(seqForSettle),"app":"Journal","timeoutSeconds":5,"settleSeconds":0.25}}}"#)
        try await Task.sleep(nanoseconds: 60_000_000)
        try store.addAnnotation(
            Annotation(
                id: "ann_lb_4",
                pinNumber: 4,
                sessionId: "ses_journal",
                kind: .element,
                status: .pending,
                comment: "Burst pin A",
                bounds: RectF(x: 80, y: 200, width: 100, height: 24)
            ),
            toSession: "ses_journal"
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        try store.addAnnotation(
            Annotation(
                id: "ann_lb_5",
                pinNumber: 5,
                sessionId: "ses_journal",
                kind: .element,
                status: .pending,
                comment: "Burst pin B",
                bounds: RectF(x: 100, y: 240, width: 100, height: 24)
            ),
            toSession: "ses_journal"
        )

        let settleResp = try decodeJSONDict(await collector.nextLine())
        XCTAssertEqual(settleResp["id"] as? String, "w-settle")
        let settleResult = try XCTUnwrap(settleResp["result"] as? [String: Any])
        let settleContent = try XCTUnwrap(settleResult["content"] as? [[String: Any]])
        let settleSummary = try XCTUnwrap(settleContent[0]["text"] as? String)
        let settlePayload = try decodeJSONDict(try XCTUnwrap(settleContent[1]["text"] as? String))
        let settleAnns = try XCTUnwrap(settlePayload["annotations"] as? [[String: Any]])
        XCTAssertEqual(Set(settleAnns.compactMap { $0["id"] as? String }), ["ann_lb_4", "ann_lb_5"])
        XCTAssertTrue(settleSummary.contains("ses_journal"))
        XCTAssertTrue(settleSummary.contains("Journal"))

        finish()
        await serverTask.value
    }
}

extension MCPServerE2ETests {
    private func payload(_ result: JSONValue) throws -> [String: Any] {
        let content = try XCTUnwrap(result.objectValue?["content"]?.arrayValue)
        let text = try XCTUnwrap(content.last?.objectValue?["text"]?.stringValue)
        return try decodeJSONDict(text)
    }

    func testTimestampRoundTripsPreserveMillisecondsAndLegacyDates() throws {
        let encoder = ReticleJSON.makeEncoder(prettyPrinted: false)
        let decoder = ReticleJSON.makeDecoder()
        for timestamp in [
            "2024-03-01T01:02:03.012Z",
            "2024-03-01T01:02:03.123Z",
            "2024-03-01T01:02:03.999Z",
            "1969-12-31T23:59:59.010Z",
        ] {
            let original = try encoder.encode(timestamp)
            var encoded = original
            for _ in 0..<8 {
                encoded = try encoder.encode(decoder.decode(Date.self, from: encoded))
            }
            XCTAssertEqual(encoded, original, timestamp)
        }
        for value in [#""1970-01-01T01:00:00+01:00""#, #""1970-01-01T00:00:00Z""#, "0"] {
            XCTAssertEqual(try decoder.decode(Date.self, from: Data(value.utf8)), Date(timeIntervalSince1970: 0))
        }
        XCTAssertThrowsError(try decoder.decode(Date.self, from: Data(#""invalid""#.utf8)))
        XCTAssertThrowsError(try decoder.decode(Date.self, from: Data(#""2024-03-01T01:61:00.000Z""#.utf8)))
    }

    func testResavingFreshPinsDoesNotPublishPrecisionOnlyChanges() throws {
        var session = try seedSampleSession()
        let base = floor(Date().timeIntervalSince1970)
        session.annotations = (0..<10).map { i in
            var pin = session.annotations[0]
            pin.id = "ann_precision_\(i)"
            pin.pinNumber = i + 1
            pin.createdAt = Date(timeIntervalSince1970: base + Double(i) / 10_000)
            pin.updatedAt = pin.createdAt
            pin.thread = [ThreadMessage(author: "agent", body: "Seen", createdAt: pin.createdAt)]
            return pin
        }
        let created = try store.createSession(session)
        let repeated = try store.upsertSession(created)
        XCTAssertEqual(repeated.annotations.map(\.eventSeq), created.annotations.map(\.eventSeq))
    }

    func testWarmReadsObserveSameSizeReplacementsInPlaceEditsDeletionAndSymlinks() throws {
        try seedSampleSession()
        let path = store.storeFilePath
        let manager = FileManager.default
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try manager.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
        var snapshot = try store.readSnapshot()
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let encoder = ReticleJSON.makeEncoder()
        snapshot.sessions[0].title = "A" + snapshot.sessions[0].title.dropFirst()
        let replacement = try encoder.encode(snapshot)
        XCTAssertEqual(original.count, replacement.count)
        try SecurityFS.atomicWrite(replacement, to: path)
        try manager.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
        XCTAssertEqual(try store.readSnapshot(), snapshot)

        snapshot.sessions[0].title = "B" + snapshot.sessions[0].title.dropFirst()
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.write(contentsOf: encoder.encode(snapshot))
        try file.close()
        try manager.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
        XCTAssertEqual(try store.readSnapshot(), snapshot)

        let old = path + ".old"
        try manager.moveItem(atPath: path, toPath: old)
        try manager.createSymbolicLink(atPath: path, withDestinationPath: old)
        XCTAssertThrowsError(try store.readSnapshot()) { error in
            XCTAssertEqual(error as? SecurityFSError, .symlinkRejected(path))
        }
        try manager.removeItem(atPath: path)
        XCTAssertTrue(try store.readSnapshot().sessions.isEmpty)
    }

    func testIdleSnapshotReadsLeaveSecureModesUntouchedAndRepairLooseModes() throws {
        try seedSampleSession()
        func changeTime(_ path: String) throws -> Int {
            var info = stat()
            XCTAssertEqual(Darwin.lstat(path, &info), 0)
            return info.st_ctimespec.tv_sec * 1_000_000_000 + info.st_ctimespec.tv_nsec
        }
        let paths = [store.homeDir, store.exportsDir, store.lockFilePath]
        let before = try paths.map(changeTime)
        for _ in 0..<5 { _ = try store.readSnapshot() }
        XCTAssertEqual(try paths.map(changeTime), before)

        for path in paths { XCTAssertEqual(Darwin.chmod(path, 0o777), 0) }
        _ = try store.readSnapshot()
        XCTAssertEqual(try paths.map(SecurityFS.permissions), [0o700, 0o700, 0o600])
    }

    func testConcurrentAgentResponsesUseExactlyTheirOwnCommit() async throws {
        try seedSampleSession()
        let clients = [MCPHandlers(store: store), MCPHandlers(store: AnnotationStore(homeDir: tempRoot))]
        let count = 16
        try await withThrowingTaskGroup(of: JSONValue.self) { group in
            for index in 0..<count {
                let client = clients[index % clients.count]
                group.addTask {
                    await client.callTool(name: "reticle_reply", arguments: [
                        "annotationId": .string("ann_test_1"),
                        "body": .string("Reply \(index)"),
                    ])
                }
            }
            var cursors = Set<Int>()
            for try await response in group {
                let result = try payload(response)
                let annotation = try XCTUnwrap(result["annotation"] as? [String: Any])
                let cursor = try XCTUnwrap(result["lastEventSeq"] as? Int)
                XCTAssertEqual(annotation["eventSeq"] as? Int, cursor)
                XCTAssertEqual((annotation["thread"] as? [[String: Any]])?.count, cursor - 1)
                cursors.insert(cursor)
            }
            XCTAssertEqual(cursors, Set(2...(count + 1)))
        }
        XCTAssertEqual(try store.getAnnotation(id: "ann_test_1")?.annotation.thread.count, count)
    }

    func testNewerEventProtectsRepliesAgainstAStaleSessionWithALaterClock() throws {
        try seedSampleSession()
        var stale = try XCTUnwrap(store.getSession(id: "ses_test_1"))
        let writer = AnnotationStore(homeDir: tempRoot)
        let response = try writer.replyToAnnotation(id: "ann_test_1", author: "agent", body: "Investigating")
        stale.annotations[0].updatedAt = Date().addingTimeInterval(60)
        stale.annotations[0].cropImagePath = "/tmp/crop.png"
        let saved = try store.upsertSession(stale)
        XCTAssertEqual(saved.annotations[0].eventSeq, response.eventSeq)
        XCTAssertEqual(saved.annotations[0].thread.last?.body, "Investigating")
        XCTAssertEqual(saved.annotations[0].cropImagePath, "/tmp/crop.png")
    }

    func testDelayedExportPreservesConcurrentPinMembershipAndLocalDraft() throws {
        try seedSampleSession()
        var exported = try XCTUnwrap(store.getSession(id: "ses_test_1"))
        let writer = AnnotationStore(homeDir: tempRoot)
        var added = exported.annotations[0]
        added.id = "added"
        added.pinNumber = 3
        added.frameId = "new-frame"
        let committed = try writer.addAnnotation(added, toSession: exported.id, frames: [CaptureFrame(id: "new-frame")])
        try writer.updateSession(id: exported.id) { $0.annotations.removeAll { $0.id == "ann_test_1" } }
        var draft = added
        draft.id = "draft"
        draft.eventSeq = nil
        draft.frameId = nil
        draft.cropImagePath = "old-number.png"
        exported.annotations.append(draft)
        exported.compositeImagePath = "stale.png"
        let saved = try store.upsertSession(exported)
        XCTAssertEqual(saved.annotations.map(\.id), ["ann_test_2", "added", "draft"])
        XCTAssertEqual(saved.annotations.map(\.pinNumber), [2, 3, 4])
        XCTAssertEqual(saved.annotations[1].eventSeq, committed.eventSeq)
        XCTAssertEqual(saved.annotations[2].eventSeq, try store.currentEventSeq())
        XCTAssertNil(saved.annotations[2].cropImagePath)
        XCTAssertNil(saved.compositeImagePath)
        XCTAssertEqual(saved.frames?.map(\.id), ["new-frame"])
    }

    func testUpsertAcceptsImportedSessionsAndExplicitReplacements() throws {
        var imported = try seedSampleSession()
        imported.id = "imported"
        for index in imported.annotations.indices {
            imported.annotations[index].id = "imported_\(index)"
            imported.annotations[index].sessionId = imported.id
            imported.annotations[index].eventSeq = 70
        }
        let saved = try store.upsertSession(imported)
        XCTAssertEqual(saved.annotations.compactMap(\.eventSeq), [2, 2])
        imported.annotations.removeFirst()
        let replacement = try store.upsertSession(imported, preserveConcurrentAgentState: false)
        XCTAssertEqual(replacement.annotations.map(\.id), ["imported_1"])
        XCTAssertEqual(replacement.annotations.first?.eventSeq, 3)
    }

    func testDelayedExportCannotRevertNewTextOrAttachAnObsoleteCrop() throws {
        try seedSampleSession()
        var older = try XCTUnwrap(store.getSession(id: "ses_test_1"))
        let writer = AnnotationStore(homeDir: tempRoot)
        let latest = try writer.updateAnnotation(id: "ann_test_1") { pin in
            pin.comment = "Updated comment"
            pin.bounds.x += 40
            pin.cropImagePath = "new.png"
            pin.thread.append(ThreadMessage(author: "agent", body: "Checking"))
        }
        older.annotations[0].cropImagePath = "old.png"
        older.annotations[0].thread.append(ThreadMessage(author: "user", body: "Please check on mobile"))
        let result = try store.upsertSession(older).annotations[0]
        XCTAssertEqual(result.comment, latest.comment)
        XCTAssertEqual(result.bounds, latest.bounds)
        XCTAssertEqual(result.cropImagePath, "new.png")
        XCTAssertEqual(result.thread.map(\.author), ["agent", "user"])
        XCTAssertEqual(result.eventSeq, try store.currentEventSeq())
    }

    func testStaleCommentRequiresTargetedUpdateButMissingRepliesMergeExactlyOnce() throws {
        try seedSampleSession()
        var stale = try XCTUnwrap(store.getSession(id: "ses_test_1"))
        let writer = AnnotationStore(homeDir: tempRoot)
        let committed = try writer.replyToAnnotation(id: "ann_test_1", author: "agent", body: "Checking")
        stale.annotations[0].updatedAt = Date().addingTimeInterval(60)
        stale.annotations[0].comment = "Stale comment"
        stale.annotations[0].thread.append(ThreadMessage(author: "user", body: "Also test at 320pt"))
        let saved = try store.upsertSession(stale).annotations[0]
        XCTAssertEqual(saved.comment, committed.comment)
        XCTAssertEqual(saved.thread.map(\.body), ["Checking", "Also test at 320pt"])
        XCTAssertEqual(saved.eventSeq, 3)
        let replay = try store.upsertSession(stale).annotations[0]
        XCTAssertEqual(replay.thread.map(\.id), saved.thread.map(\.id))
        XCTAssertEqual(replay.eventSeq, saved.eventSeq)
        let edited = try store.updateAnnotation(id: saved.id) { $0.comment = "Explicit edit" }
        XCTAssertEqual(edited.comment, "Explicit edit")
        XCTAssertEqual(edited.thread.map(\.id), saved.thread.map(\.id))
        XCTAssertEqual(edited.eventSeq, 5)
    }

    func testReviewAnswerWakesARealAgentWatchAndAdvancesTheRightPin() async throws {
        try seedSampleSession()
        let handlers = MCPHandlers(store: store)
        let request = await handlers.callTool(name: "reticle_reply", arguments: [
            "annotationId": .string("ann_test_1"), "body": .string("Should I keep the width?"),
            "needsClarification": .bool(true),
        ])
        let cursor = try XCTUnwrap(try payload(request)["lastEventSeq"] as? Int)
        let reviewer = AnnotationStore(homeDir: tempRoot)
        let question = try XCTUnwrap(reviewer.getAnnotation(id: "ann_test_1")?.annotation.thread.last)
        let watch = Task {
            await handlers.callTool(name: "reticle_watch_annotations", arguments: [
                "sinceSeq": .int(cursor), "sessionId": .string("ses_test_1"), "timeoutSeconds": .int(2),
            ])
        }
        try await Task.sleep(for: .milliseconds(25))
        let answer = try await reviewer.answerQuestion(
            sessionID: "ses_test_1", annotationID: "ann_test_1", questionID: question.id, body: "Yes. 88 pt."
        )
        let result = try payload(await watch.value)
        XCTAssertEqual(result["lastEventSeq"] as? Int, Int(answer.lastEventSeq))
        let pins = try XCTUnwrap(result["annotations"] as? [[String: Any]])
        XCTAssertEqual(pins.compactMap { $0["id"] as? String }, ["ann_test_1"])
        let thread = try XCTUnwrap(pins.first?["thread"] as? [[String: Any]])
        XCTAssertEqual(thread.compactMap { $0["author"] as? String }, ["agent", "user"])
        XCTAssertEqual(thread.last?["body"] as? String, "Yes. 88 pt.")
        let next = await handlers.callTool(name: "reticle_watch_annotations", arguments: [
            "sinceSeq": .int(Int(answer.lastEventSeq)), "timeoutSeconds": .int(0),
        ])
        XCTAssertEqual(try payload(next)["changed"] as? Bool, false)
    }

    func testWatchOrdersBySequenceAndRejectsUnrepresentableCursors() async throws {
        try seedSampleSession()
        try store.updateSession(id: "ses_test_1") { $0.annotations[1].comment = "First edit" }
        try store.updateSession(id: "ses_test_1") {
            $0.annotations[0].comment = "Second edit"
            $0.annotations[0].updatedAt = Date(timeIntervalSince1970: 0)
        }
        let handlers = MCPHandlers(store: store)
        let watched = await handlers.callTool(name: "reticle_watch_annotations", arguments: [
            "sinceSeq": .int(1), "timeoutSeconds": .int(0),
        ])
        let annotations = try XCTUnwrap(try payload(watched)["annotations"] as? [[String: Any]])
        XCTAssertEqual(annotations.compactMap { $0["eventSeq"] as? Int }, [2, 3])
        for args: [String: JSONValue] in [
            ["timeoutSeconds": .string("0")], ["settleSeconds": .bool(false)],
            ["sinceSeq": .double(Double(UInt64.max))], ["sinceSeq": .double(1.25)],
        ] {
            let result = await handlers.callTool(name: "reticle_watch_annotations", arguments: args)
            XCTAssertEqual(try payload(result)["code"] as? String, "invalid_arguments")
        }
        XCTAssertNil(JSONValue.double(Double.greatestFiniteMagnitude).intValue)
    }

    func testSettlingWatchDropsDeletedPinsAndRespectsDeadline() async throws {
        try seedSampleSession()
        try store.acknowledgeAnnotation(id: "ann_test_1")
        let handlers = MCPHandlers(store: store)
        let observer = Task {
            await handlers.callTool(name: "reticle_watch_annotations", arguments: [
                "sinceSeq": .int(1), "timeoutSeconds": .double(0.25), "settleSeconds": .int(10),
            ])
        }
        try await Task.sleep(for: .milliseconds(40))
        try AnnotationStore(homeDir: tempRoot).deleteAnnotation(id: "ann_test_1")
        let result = try payload(await observer.value)
        XCTAssertEqual(result["changed"] as? Bool, false)
        XCTAssertEqual(result["timedOut"] as? Bool, true)
        XCTAssertEqual(result["lastEventSeq"] as? Int, 3)
        XCTAssertEqual((result["annotations"] as? [Any])?.count, 0)
    }

    func testFutureCursorSkipsEarlierWrites() async throws {
        try seedSampleSession()
        let handlers = MCPHandlers(store: store)
        let observer = Task {
            await handlers.callTool(name: "reticle_watch_annotations", arguments: [
                "sinceSeq": .int(2), "timeoutSeconds": .double(1),
            ])
        }
        let writer = AnnotationStore(homeDir: tempRoot)
        try await Task.sleep(for: .milliseconds(30))
        try writer.acknowledgeAnnotation(id: "ann_test_1")
        try await Task.sleep(for: .milliseconds(30))
        try writer.acknowledgeAnnotation(id: "ann_test_2")
        let result = try payload(await observer.value)
        let annotations = try XCTUnwrap(result["annotations"] as? [[String: Any]])
        XCTAssertEqual(annotations.compactMap { $0["id"] as? String }, ["ann_test_2"])
        XCTAssertEqual(result["lastEventSeq"] as? Int, 3)
    }

    func testLegacyCatchUpSurvivesUnrelatedChangesWhileSettling() async throws {
        try seedSampleSession()
        try seedSampleSession(sessionId: "other", annotationId: "other_1", secondAnnotationId: "other_2")
        var snapshot = try store.readSnapshot()
        for i in snapshot.sessions.indices {
            for j in snapshot.sessions[i].annotations.indices {
                snapshot.sessions[i].annotations[j].eventSeq = nil
            }
        }
        try SecurityFS.atomicWrite(ReticleJSON.makeEncoder().encode(snapshot), to: store.storeFilePath)
        let handlers = MCPHandlers(store: store)
        let observer = Task {
            await handlers.callTool(name: "reticle_watch_annotations", arguments: [
                "sinceSeq": .int(0), "sessionId": .string("ses_test_1"),
                "timeoutSeconds": .double(1), "settleSeconds": .double(0.25),
            ])
        }
        try await Task.sleep(for: .milliseconds(60))
        try AnnotationStore(homeDir: tempRoot).acknowledgeAnnotation(id: "other_1")
        let result = try payload(await observer.value)
        let pins = try XCTUnwrap(result["annotations"] as? [[String: Any]])
        XCTAssertEqual(pins.compactMap { $0["id"] as? String }, ["ann_test_1", "ann_test_2"])
        XCTAssertEqual(result["lastEventSeq"] as? Int, 3)
    }

    func testInPlaceWriterAfterAtomicReplacementCanWakeWithAnUnchangedPinSequence() async throws {
        try seedSampleSession()
        let handlers = MCPHandlers(store: store)
        let observer = Task {
            await handlers.callTool(name: "reticle_watch_annotations", arguments: [
                "sinceSeq": .int(1), "timeoutSeconds": .double(2),
            ])
        }
        try await Task.sleep(for: .milliseconds(60))
        try store.updateSession(id: "ses_test_1") { $0.title = "Updated title" }
        try await Task.sleep(for: .milliseconds(60))
        var snapshot = try store.readSnapshot()
        snapshot.lastEventSeq += 1
        snapshot.sessions[0].annotations[0].comment = "Text changed by an older client"
        let data = try ReticleJSON.makeEncoder().encode(snapshot)
        let started = ContinuousClock.now
        try SecurityFS.withLock(lockPath: store.lockFilePath) {
            let file = try FileHandle(forWritingTo: URL(fileURLWithPath: store.storeFilePath))
            try file.write(contentsOf: data)
            try file.truncate(atOffset: UInt64(data.count))
            try file.close()
        }
        let result = try payload(await observer.value)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(700))
        let pins = try XCTUnwrap(result["annotations"] as? [[String: Any]])
        XCTAssertEqual(pins.compactMap { $0["id"] as? String }, ["ann_test_1"])
        XCTAssertEqual(result["lastEventSeq"] as? Int, 3)
    }

    func testFailedSaveKeepsExportsReferencedByTheLastGoodSnapshot() throws {
        try seedSampleSession()
        var snapshot = try store.readSnapshot()
        let file = try store.saveExportImage(Data([1, 2, 3]), filename: "prior.png")
        snapshot.sessions.append(AnnotationSession(
            id: "older", title: "Previous work", surface: snapshot.sessions[0].surface,
            compositeImagePath: file, createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0)
        ))
        try SecurityFS.atomicWrite(ReticleJSON.makeEncoder().encode(snapshot), to: store.storeFilePath)
        XCTAssertThrowsError(try store.updateAnnotation(id: "ann_test_1") { $0.bounds.x = .nan })
        XCTAssertEqual(try store.readSnapshot(), snapshot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
        try store.acknowledgeAnnotation(id: "ann_test_1")
        XCTAssertNil(try store.getSession(id: "older"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
    }

    func testLineReaderKeepsSplitUTF8AndUnterminatedTail() async throws {
        let first = String(repeating: "a", count: 65_535) + "🌍" + String(repeating: "b", count: 131_072)
        let url = URL(fileURLWithPath: tempRoot).appendingPathComponent("messages")
        var bytes = Data("\(first)\n\nsecond\r\n".utf8)
        bytes.append(contentsOf: [0xC0, 0xAF, 0x0A])
        bytes.append(contentsOf: "last".utf8)
        try bytes.write(to: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var lines: [String] = []
        for await line in MCPProtocolServer.makeLineStream(from: file) { lines.append(line) }
        XCTAssertEqual(lines, [first, "", "second\r", "last"])
    }

    func testStdinAndStringStreamsAgreeOnWhitespaceMalformedFramesAndEOF() async throws {
        let padding = String(repeating: "半🌍", count: 32_768)
        let frames = [
            "", " \t\r", "\u{00A0}\u{2028}",
            "\u{2003}" + #"{"id":"é","method":"ping"}"# + "\u{3000}\r",
            #"{"id":2,"method":"initialize","params":{"clientInfo":{"name":"\#(padding)"}}}"# + "\r",
            #"{"method":"notifications/initialized"}"#,
            #"{"id":3,"method":"ping","jsonrpc":"1.0"}"#,
            #"{"method":"#,
            #"{"id":"尾","method":"ping"}"#,
        ]
        // Invalid bytes in ignored JSON fields must still discard the entire frame.
        var input = Data(#"{"id":4,"method":"ping","ignored":""#.utf8)
        input.append(0xFF)
        input.append(contentsOf: "\"}\n".utf8)
        input.append(contentsOf: frames.joined(separator: "\n").utf8)
        let url = URL(fileURLWithPath: tempRoot).appendingPathComponent("stdin")
        try input.write(to: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }

        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: MCPHandlers(store: store), output: collector)
        await server.run(inputHandle: file)
        let replies = await collector.drainCurrentLines()
        let stream = AsyncStream<String> { continuation in
            for frame in frames { continuation.yield(frame) }
            continuation.finish()
        }
        await server.run(lines: stream)
        let fromStrings = await collector.drainCurrentLines()
        XCTAssertEqual(replies.sorted(), fromStrings.sorted())

        let decoded = try replies.map(decodeJSONDict)
        XCTAssertEqual(decoded.count, 5)
        XCTAssertEqual(Set(decoded.compactMap { $0["id"] as? String }), ["é", "尾"])
        XCTAssertEqual(decoded.compactMap { $0["id"] as? Int }.sorted(), [2, 3])
        XCTAssertEqual(decoded.compactMap { ($0["error"] as? [String: Any])?["code"] as? Int }.sorted(), [-32700, -32600])
    }

    func testStdinPreservesCancellationOrderAndDropsTruncatedUTF8AtEOF() async throws {
        let messages = [
            #"{"id":"watch","method":"tools/call","params":{"name":"reticle_watch_annotations","arguments":{"timeoutSeconds":3}}}"#,
            #"{"method":"notifications/cancelled","params":{"requestId":"watch"}}"#,
            #"{"id":1,"method":"ping"}"#,
        ]
        var input = Data(messages.joined(separator: "\r\n").utf8)
        input.append(contentsOf: [0x0A, 0xF0, 0x9F])
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: input)
        try pipe.fileHandleForWriting.close()
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: MCPHandlers(store: store), output: collector)
        await server.run(inputHandle: pipe.fileHandleForReading)
        let replies = try await collector.drainCurrentLines().map(decodeJSONDict)
        XCTAssertEqual(replies.count, 2)
        let watch = try XCTUnwrap(replies.first { $0["id"] as? String == "watch" })
        XCTAssertEqual((watch["error"] as? [String: Any])?["code"] as? Int, -32800)
        XCTAssertTrue(replies.contains { $0["id"] as? Int == 1 && $0["result"] != nil })
    }

    func testWatchDeadlineAndCancellationSurviveAContendedStoreLock() async throws {
        try seedSampleSession()
        let lockPath = store.lockFilePath
        let acquired = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writer = DispatchGroup()
        DispatchQueue.global().async(group: writer) {
            try? SecurityFS.withLock(lockPath: lockPath) {
                acquired.signal()
                _ = release.wait(timeout: .now() + 3)
            }
        }
        defer {
            release.signal()
            XCTAssertEqual(writer.wait(timeout: .now() + 1), .success)
        }
        XCTAssertEqual(acquired.wait(timeout: .now() + 1), .success)

        let reader = AnnotationStore(homeDir: tempRoot)
        let handlers = MCPHandlers(store: reader)
        let start = ContinuousClock.now
        let result = await handlers.callTool(name: "reticle_watch_annotations", arguments: [
            "sinceSeq": .int(1), "timeoutSeconds": .double(0.05),
        ])
        let response = try payload(result)
        XCTAssertEqual(response["timedOut"] as? Bool, true)
        XCTAssertEqual(response["lastEventSeq"] as? Int, 1)

        let missingCursor = await handlers.callTool(name: "reticle_watch_annotations", arguments: [
            "timeoutSeconds": .int(0),
        ])
        XCTAssertEqual(try payload(missingCursor)["code"] as? String, "store_busy")

        let pending = Task { try await reader.readSnapshot(until: .now() + 2) }
        try await Task.sleep(for: .milliseconds(20))
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("A cancelled watch read must stop trying to acquire the lock")
        } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

    func testPipelinedPingsFlushAndExitAtEOF() async throws {
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: MCPHandlers(store: store), output: collector)
        let (stream, yield, finish) = makeStreamPair()
        let count = 1_200
        for id in 0..<count {
            yield(#"{"jsonrpc":"2.0","id":\#(id),"method":"ping"}"#)
        }
        finish()
        let done = expectation(description: "All requests complete after closing stdin")
        Task {
            await server.run(lines: stream)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        let lines = await collector.drainCurrentLines()
        XCTAssertEqual(lines.count, count)
        let ids = try lines.compactMap { try decodeJSONDict($0)["id"] as? Int }
        XCTAssertEqual(Set(ids), Set(0..<count))
    }

    func testBlockedReadsCannotStarvePingOrWatchCancellation() async throws {
        try seedSampleSession()
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: MCPHandlers(store: store), output: collector)
        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task { await server.run(lines: stream) }
        let lockPath = store.lockFilePath
        let acquired = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? SecurityFS.withLock(lockPath: lockPath) {
                acquired.signal()
                _ = release.wait(timeout: .now() + 3)
            }
        }
        XCTAssertEqual(acquired.wait(timeout: .now() + 1), .success)
        for id in 10..<42 {
            yield(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"reticle_get_annotation","arguments":{"annotationId":"ann_test_1"}}}"#)
        }
        try await Task.sleep(for: .milliseconds(40))
        yield(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"reticle_watch_annotations","arguments":{"sinceSeq":1}}}"#)
        yield(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
        yield(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        try await Task.sleep(for: .milliseconds(250))
        let beforeRelease = await collector.drainCurrentLines()
        release.signal()
        finish()
        await serverTask.value
        let replies = try beforeRelease.map(decodeJSONDict)
        XCTAssertEqual(replies.compactMap { $0["id"] as? Int }.sorted(), [1, 2])
        XCTAssertEqual(replies.compactMap { ($0["error"] as? [String: Any])?["code"] as? Int }, [-32800])
        let completed = await collector.drainCurrentLines()
        XCTAssertEqual(completed.count, 32)
    }

    func testCancelledMutationWaitingForLockDoesNotCommit() async throws {
        try seedSampleSession()
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: MCPHandlers(store: store), output: collector)
        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task { await server.run(lines: stream) }
        let lockPath = store.lockFilePath
        let acquired = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? SecurityFS.withLock(lockPath: lockPath) {
                acquired.signal()
                _ = release.wait(timeout: .now() + 3)
            }
        }
        defer {
            release.signal()
            finish()
        }
        XCTAssertEqual(acquired.wait(timeout: .now() + 1), .success)
        yield(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"reticle_reply","arguments":{"annotationId":"ann_test_1","body":"Cancelled","needsClarification":true}}}"#)
        try await Task.sleep(for: .milliseconds(80))
        yield(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
        yield(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        // The ping confirms the server has handled cancellation before unlocking.
        var replies: [[String: Any]] = []
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            replies += try await collector.drainCurrentLines().map(decodeJSONDict)
            if replies.contains(where: { $0["id"] as? Int == 2 }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(replies.contains { $0["id"] as? Int == 2 })
        release.signal()
        finish()
        await serverTask.value
        replies += try await collector.drainCurrentLines().map(decodeJSONDict)
        XCTAssertEqual(replies.count, 2)
        let response = try XCTUnwrap(replies.first { $0["id"] as? Int == 1 })
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32800)
        let snapshot = try AnnotationStore(homeDir: tempRoot).readSnapshot()
        XCTAssertEqual(snapshot.lastEventSeq, 1)
        let pin = try XCTUnwrap(snapshot.sessions.first?.annotations.first)
        XCTAssertEqual(pin.status, .pending)
        XCTAssertTrue(pin.thread.isEmpty)
    }

    private func launchReadyMCP() throws -> (Process, FileHandle, FileHandle) {
        let (child, input, output) = try launchMCP()
        let ping = #"{"jsonrpc":"2.0","id":0,"method":"ping"}"#
        try input.fileHandleForWriting.write(contentsOf: Data((ping + "\n").utf8))
        let ready = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        XCTAssertEqual(try decodeJSONDict(ready)["id"] as? Int, 0)
        return (child, input.fileHandleForWriting, output.fileHandleForReading)
    }

    func testCancelledWriterReturnsWhileAnExternalProcessStillOwnsTheLock() throws {
        try seedSampleSession()
        let (child, stdin, stdout) = try launchReadyMCP()
        let exited = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in exited.signal() }
        func send(_ message: String) throws {
            try stdin.write(contentsOf: Data((message + "\n").utf8))
        }

        try SecurityFS.withLock(lockPath: store.lockFilePath) {
            try send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"reticle_reply","arguments":{"annotationId":"ann_test_1","body":"Cancelled"}}}"#)
            Thread.sleep(forTimeInterval: 0.08)
            try send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
            try send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
            try stdin.close()
            // EOF can drain all replies even while this process owns the lock.
            XCTAssertEqual(exited.wait(timeout: .now() + 0.75), .success)
        }
        let data = stdout.readDataToEndOfFile()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        let replies = try String(decoding: data, as: UTF8.self).split(separator: "\n").map { try decodeJSONDict(String($0)) }
        XCTAssertEqual(replies.compactMap { $0["id"] as? Int }.sorted(), [1, 2])
        let response = try XCTUnwrap(replies.first { $0["id"] as? Int == 1 })
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32800)
        XCTAssertEqual(try store.currentEventSeq(), 1)
        XCTAssertEqual(try store.getAnnotation(id: "ann_test_1")?.annotation.thread.count, 0)
    }

    func testLateWriterGetsATurnDuringSustainedContention() throws {
        let session = try seedSampleSession()
        try store.updateSession(id: session.id) { stored in
            for number in 3...192 {
                var pin = session.annotations[1]
                pin.id = "existing-\(number)"
                pin.pinNumber = number
                pin.status = .resolved
                stored.annotations.append(pin)
            }
        }
        let (child, stdin, stdout) = try launchReadyMCP()

        let path = store.lockFilePath
        let active = DispatchGroup()
        let started = DispatchSemaphore(value: 0)
        let firstCommit = DispatchSemaphore(value: 0)
        // The ordinary synchronous store API uses the blocking flock that
        // existing clients use. Keep three writers queued behind one another.
        try SecurityFS.withLock(lockPath: path) {
            for writer in 0..<3 {
                let client = AnnotationStore(homeDir: tempRoot)
                DispatchQueue.global(qos: .userInitiated).async(group: active) {
                    started.signal()
                    for index in 0..<8 {
                        do {
                            try client.replyToAnnotation(id: "ann_test_1", author: "agent", body: "\(writer):\(index)")
                            if index == 0 { firstCommit.signal() }
                        } catch {
                            XCTFail("A competing writer failed: \(error)")
                            return
                        }
                    }
                }
            }
            for _ in 0..<3 { XCTAssertEqual(started.wait(timeout: .now() + 2), .success) }
        }
        XCTAssertEqual(firstCommit.wait(timeout: .now() + 3), .success)
        let reply = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"reticle_reply","arguments":{"annotationId":"ann_test_1","body":"Late writer"}}}"#
        try stdin.write(contentsOf: Data((reply + "\n").utf8))
        try stdin.close()
        let data = stdout.readDataToEndOfFile()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(active.wait(timeout: .now() + 8), .success)
        // Check position in the queue without assuming a machine-specific latency.
        let thread = try XCTUnwrap(store.getAnnotation(id: "ann_test_1")?.annotation.thread)
        XCTAssertEqual(thread.count, 25)
        let ahead = try XCTUnwrap(thread.firstIndex { $0.body == "Late writer" })
        XCTAssertLessThan(ahead, 12, "The late writer lost its turn to \(ahead) earlier transactions")
        let result = try decodeJSONDict(String(decoding: data, as: UTF8.self))
        XCTAssertNotNil(result["result"])
    }

    func testLateCancellationCannotHideACommittedReply() async throws {
        try seedSampleSession()
        // Leave enough response formatting work to cancel after the atomic rename.
        try store.updateAnnotation(id: "ann_test_1") { pin in
            pin.thread = (1...800).map { ThreadMessage(author: "agent", body: "Message \($0)") }
        }
        let path = store.storeFilePath
        func inode() throws -> UInt64 {
            let info = try FileManager.default.attributesOfItem(atPath: path)
            return try XCTUnwrap(info[.systemFileNumber] as? NSNumber).uint64Value
        }
        let before = try inode()
        let collector = LineCollector()
        let server = MCPProtocolServer(handlers: MCPHandlers(store: store), output: collector)
        let (stream, yield, finish) = makeStreamPair()
        let serverTask = Task { await server.run(lines: stream) }
        yield(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"reticle_reply","arguments":{"annotationId":"ann_test_1","body":"Saved"}}}"#)
        let deadline = ContinuousClock.now + .seconds(3)
        while try inode() == before, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        yield(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
        finish()
        await serverTask.value
        XCTAssertNotEqual(try inode(), before)
        let replies = await collector.drainCurrentLines()
        XCTAssertEqual(replies.count, 1)
        let response = try decodeJSONDict(XCTUnwrap(replies.first))
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?[1]["text"] as? String)
        XCTAssertEqual(try decodeJSONDict(text)["lastEventSeq"] as? Int, 3)
        let thread = try XCTUnwrap(store.getAnnotation(id: "ann_test_1")?.annotation.thread)
        XCTAssertEqual(thread.count, 801)
        XCTAssertEqual(thread.last?.body, "Saved")
    }
}
