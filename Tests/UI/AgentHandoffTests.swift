import AppKit
import Darwin
import ReticleCore
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

/// RETICLE_HANDOFF_SAMPLES=20 swift test --filter AgentHandoffTests
/// Each sample saves two controls on a fresh 2880 × 1800 frame. The timer
/// starts at submission, excluding capture, inspection and server startup.
final class AgentHandoffTests: XCTestCase {
    @MainActor
    func testOverlayToWatchingAgentAndBack() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reticle-handoff-\(UUID())")
        let store = AnnotationStore(homeDir: root.path, environment: [:])
        let clips = ClipCache(cacheDir: root.appendingPathComponent("clips").path, environment: [:])
        let board = NSPasteboard.withUniqueName()
        let overlay = OverlayCoordinator(store: store, clipCache: clips, pasteboard: board)
        let panel = OverlayCanvasPanel(
            contentRect: NSRect(x: -3000, y: -3000, width: 1440, height: 900), coordinator: overlay
        )
        addTeardownBlock { @MainActor in
            overlay.dismissOverlay()
            await overlay.flushPendingPersistence()
            board.releaseGlobally()
            XCTAssertFalse(panel.isVisible)
            panel.close()
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        }
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let agent = try HandoffAgent(binary: products.appendingPathComponent("reticle-mcp"), store: store, clips: clips)
        defer { agent.close() }
        try await agent.initialize()
        var cursor: UInt64 = 0
        let count = Int(ProcessInfo.processInfo.environment["RETICLE_HANDOFF_SAMPLES"] ?? "") ?? 1
        for sample in 1...max(1, count) {
            let capture = try makeCapture(sample: sample)
            let session = AnnotationSession(title: "Fieldwork \(sample)", surface: capture.surface)
            overlay.configureOffscreenSession(session, canvas: panel, mode: .element, capture: capture)
            let frameID = try XCTUnwrap(overlay.currentFrameID)
            var ids: [String] = []
            for index in 0..<2 {
                let target = Self.control(index)
                let comment = "Align \(target.title ?? "") with the label. \(sample)"
                let draft = AnnotationDraft(
                    kind: .element, bounds: target.screenRect, targets: [target], surface: capture.surface
                )
                try await agent.watch(after: cursor)
                let previous = Self.inode(store.storeFilePath)
                async let published = Self.observeCommit(store.storeFilePath, replacing: previous)
                async let delivery = agent.readWatch()
                let start = ContinuousClock.now
                overlay.saveNewAnnotation(from: draft, comment: comment)
                let returned = ContinuousClock.now
                let submitted = try XCTUnwrap(overlay.session?.annotations.last)
                ids.append(submitted.id)
                XCTAssertEqual(Set(ids).count, index + 1)

                let (watch, received) = try await delivery
                let committed = try await published
                XCTAssertTrue(watch.changed)
                XCTAssertFalse(watch.timedOut)
                XCTAssertEqual(watch.sinceSeq, cursor)
                XCTAssertEqual(watch.lastEventSeq, cursor + 1)
                XCTAssertEqual(watch.annotations.map(\.id), [submitted.id])
                XCTAssertEqual(watch.items.map(\.annotation), watch.annotations)
                XCTAssertEqual(watch.items.first?.surface, capture.surface)
                let pin = try XCTUnwrap(watch.annotations.first)
                XCTAssertEqual(pin.eventSeq, watch.lastEventSeq)
                XCTAssertEqual(pin.sessionId, session.id)
                XCTAssertEqual(pin.frameId, frameID)
                XCTAssertEqual(pin.pinNumber, index + 1)
                XCTAssertEqual(pin.status, .pending)
                XCTAssertEqual(pin.comment, comment)
                XCTAssertEqual(pin.bounds, target.screenRect)
                XCTAssertEqual(pin.targets, [target])
                try verifyEvidence(pin, clips: clips, first: index == 0)
                let reopened = AnnotationStore(homeDir: root.path, environment: [:])
                let saved = try XCTUnwrap(reopened.getSession(id: session.id))
                XCTAssertEqual(saved.annotations.map(\.id), ids)
                XCTAssertEqual(saved.annotations.last, pin)
                XCTAssertEqual(saved.frames?.first?.imageOriginPoints, PointF(cgPoint: capture.imageOriginPoints))
                XCTAssertEqual(saved.frames?.first?.displayScale, 2)

                let question = "Should \(target.title ?? "") keep its current width?"
                let replyStart = ContinuousClock.now
                let reply = try await agent.reply(to: pin.id, question: question)
                let replyEnd = ContinuousClock.now
                XCTAssertEqual(reply.annotation.id, pin.id)
                XCTAssertEqual(reply.annotation.eventSeq, reply.lastEventSeq)
                XCTAssertEqual(reply.lastEventSeq, watch.lastEventSeq + 1)
                cursor = reply.lastEventSeq
                await overlay.flushPendingPersistence()

                let review = FeedbackReview()
                await review.reload(from: AnnotationStore(homeDir: root.path, environment: [:]))
                XCTAssertNil(review.notice)
                XCTAssertEqual(review.session?.id, session.id)
                XCTAssertEqual(review.conversations.map(\.id), ids)
                let local = try XCTUnwrap(review.conversations.last)
                XCTAssertEqual(local, reply.annotation)
                XCTAssertEqual(local.status, .acknowledged)
                XCTAssertEqual(local.thread.map(\.body), [question])
                XCTAssertEqual(local.thread.first?.author, "agent")
                XCTAssertEqual(local.thread.first?.needsClarification, true)
                XCTAssertEqual(try store.currentEventSeq(), cursor)
                print("handoff sample=\(sample) frame=\(index == 0 ? "new" : "reused")" +
                      " return_ms=\((returned - start) / .milliseconds(1))" +
                      " store_ms=\((committed - start) / .milliseconds(1))" +
                      " watch_ms=\((received - start) / .milliseconds(1))" +
                      " reply_ms=\((replyEnd - replyStart) / .milliseconds(1))")
            }
            overlay.dismissOverlay()
            let saved = try XCTUnwrap(store.getSession(id: session.id))
            // Acknowledgement changes the badge. Validate the exported
            // composite against its own clip after the cache is refreshed.
            let exportStart = ContinuousClock.now
            let result = try await overlay.exporter.exportSessionAsync(
                saved, frozenImage: nil, imageOriginPoints: capture.imageOriginPoints,
                verbosity: .standard, copyToPasteboard: false, activeFrameID: frameID, persistToStore: false
            )
            let exportTime = (ContinuousClock.now - exportStart) / .milliseconds(1)
            for pin in saved.annotations {
                XCTAssertTrue(result.markdown.contains(pin.comment))
                XCTAssertTrue(result.markdown.contains(try XCTUnwrap(pin.thread.first?.body)))
            }
            let frame = try XCTUnwrap(result.session.frames?.first)
            let clip = try XCTUnwrap(clips.resolve(id: XCTUnwrap(frame.compositeClipId)))
            let png = try XCTUnwrap(result.primaryClipPNG)
            XCTAssertEqual(png, try Data(contentsOf: URL(fileURLWithPath: clip.path)))
            XCTAssertEqual(png, try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(frame.compositeImagePath))))
            XCTAssertEqual(clip.width, 2880)
            XCTAssertEqual(clip.height, 1800)
            print("handoff sample=\(sample) export_ms=\(exportTime) composite_bytes=\(png.count)")
        }
        try await agent.assertNoReplay(after: cursor)
    }

    // A store commit atomically replaces store.json. Observe the inode without
    // taking the lock or waiting for AppKit. This is a sampled upper bound.
    private static func inode(_ path: String) -> ino_t {
        var file = stat()
        return Darwin.lstat(path, &file) == 0 ? file.st_ino : 0
    }

    private static func observeCommit(_ path: String, replacing previous: ino_t) async throws -> ContinuousClock.Instant {
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            let next = inode(path)
            if next != 0, next != previous { return .now }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw POSIXError(.ETIMEDOUT)
    }

    private static func control(_ index: Int) -> TargetElementMeta {
        TargetElementMeta(
            role: "AXButton", identifier: "action-\(index)", title: index == 0 ? "Remove" : "Invite",
            screenRect: RectF(x: -204, y: 180 + 480 * Double(index), width: 104, height: 32)
        )
    }

    @MainActor
    private func makeCapture(sample: Int) throws -> CaptureSessionBootstrap {
        let display = RectF(x: -1440, y: 40, width: 1440, height: 900)
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS, appName: "Fieldwork", windowTitle: "Team \(sample)",
            windowBounds: display, displayScale: 2
        )
        let pixels = try XCTUnwrap(CGContext(
            data: nil, width: 2880, height: 1800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        pixels.scaleBy(x: 2, y: 2)
        pixels.setFillColor(CGColor(gray: 0.96, alpha: 1))
        pixels.fill(CGRect(x: 0, y: 0, width: 1440, height: 900))
        for row in 0..<16 {
            let y = CGFloat(728 - row * 48)
            pixels.setFillColor(CGColor(gray: 1, alpha: 1))
            pixels.fill(CGRect(x: 64, y: y, width: 1312, height: 46))
            let name = NSAttributedString(
                string: "Team \(sample)      Member \(row + 1)      member\(row + 1)@example.org",
                attributes: [.font: NSFont.systemFont(ofSize: 15)]
            )
            pixels.textPosition = CGPoint(x: 84, y: y + 18)
            CTLineDraw(CTLineCreateWithAttributedString(name), pixels)
        }
        let controls = [Self.control(0), Self.control(1)]
        for (index, control) in controls.enumerated() {
            let rect = control.screenRect.cgRect
            // Vary even the cropped pixels to exercise fresh clip registration.
            pixels.setFillColor(CGColor(red: index == 0 ? 1 : 0, green: index == 1 ? 1 : 0,
                                        blue: CGFloat(sample % 100) / 100, alpha: 1))
            pixels.fill(CGRect(x: rect.minX + 1440, y: 940 - rect.maxY, width: rect.width, height: rect.height))
        }
        return CaptureSessionBootstrap(
            surface: surface, frozenImage: SendableCGImage(try XCTUnwrap(pixels.makeImage())),
            displayID: 1, displayBounds: display, imageOriginPoints: display.cgRect.origin, displayScale: 2,
            warmUp: AXWarmUpSnapshot(pid: 42, cachedElements: controls),
            permissions: .init(screenRecording: true, accessibility: true), captureError: nil, activationDurationMs: 0
        )
    }

    @MainActor
    private func verifyEvidence(_ pin: Annotation, clips: ClipCache, first: Bool) throws {
        let clip = try XCTUnwrap(clips.resolve(id: XCTUnwrap(pin.clipId)))
        let data = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(pin.cropImagePath)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: clip.path)), data)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(bitmap.pixelsWide, (104 + 2 * 56) * 2)
        XCTAssertEqual(bitmap.pixelsHigh, (32 + 2 * 56) * 2)
        let center = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        // Device RGB conversion can shift channel values across monitors.
        let redMinusGreen = center.redComponent - center.greenComponent
        XCTAssertGreaterThan(first ? redMinusGreen : -redMinusGreen, 0.5)
    }
}

/// Keep blocking stdio off the main actor and Swift's cooperative thread pool.
actor HandoffAgent {
    private nonisolated let queue = DispatchSerialQueue(label: "reticle.tests.handoff")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let exited = DispatchSemaphore(value: 0)

    struct Watch: Decodable, Sendable {
        struct Item: Decodable, Sendable {
            let annotation: Annotation
            let surface: TargetSurfaceContext
        }
        let sinceSeq, lastEventSeq: UInt64
        let changed, timedOut: Bool
        let annotations: [Annotation]
        let items: [Item]
    }
    struct Reply: Decodable, Sendable {
        let lastEventSeq: UInt64
        let annotation: Annotation
    }

    init(binary: URL, store: AnnotationStore, clips: ClipCache) throws {
        process.executableURL = binary
        process.environment = ["HOME": store.homeDir, "RETICLE_HOME": store.homeDir, "RETICLE_CLIP_DIR": clips.cacheDir]
        process.standardInput = input
        process.standardOutput = output
        process.terminationHandler = { [exited] _ in exited.signal() }
        // Report an early subprocess exit as a write error in this test.
        _ = Darwin.fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    nonisolated func close() {
        try? input.fileHandleForWriting.close()
        if exited.wait(timeout: .now() + 2) != .success {
            if process.isRunning { process.terminate() }
            XCTFail("reticle-mcp did not exit after EOF")
        } else {
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try? output.fileHandleForReading.close()
    }

    func initialize() throws {
        let version = "2025-03-26"
        try send(id: 0, method: "initialize", params: [
            "protocolVersion": version, "capabilities": [:],
            "clientInfo": ["name": "ReticleHandoffTests", "version": "1"]
        ])
        let (server, _) = try receive(id: 0)
        XCTAssertEqual(server["protocolVersion"] as? String, version)
        try send(method: "notifications/initialized")
    }

    func watch(after cursor: UInt64) throws {
        try call(id: 1, tool: "reticle_watch_annotations", arguments: ["sinceSeq": cursor, "timeoutSeconds": 10])
        // A pipelined ping confirms the subprocess has accepted the watch.
        try send(id: 2, method: "ping")
        _ = try receive(id: 2)
    }

    func readWatch(recordingIn directory: URL? = nil) throws -> (Watch, ContinuousClock.Instant) {
        let (result, time) = try receive(id: 1, recordingAt: directory?.appendingPathComponent("watch-rpc.json"))
        let payload = try content(of: result)
        if let directory { try payload.write(to: directory.appendingPathComponent("watch.json"), options: .atomic) }
        return (try ReticleJSON.makeDecoder().decode(Watch.self, from: payload), time)
    }

    func reply(to pin: String, question: String) throws -> Reply {
        try call(id: 3, tool: "reticle_reply", arguments: [
            "annotationId": pin, "body": question, "needsClarification": true
        ])
        return try ReticleJSON.makeDecoder().decode(Reply.self, from: content(of: receive(id: 3).0))
    }

    /// Save the same tool results a connected client sees, in the isolated test store.
    private func record(_ id: Int, _ tool: String, _ arguments: Object, in directory: URL) throws -> Data {
        try call(id: id, tool: tool, arguments: arguments)
        let payload = try content(of: receive(id: id).0)
        try payload.write(to: directory.appendingPathComponent(tool + ".json"), options: .atomic)
        return payload
    }

    func acknowledge(_ pin: String, recordingIn directory: URL) throws -> Reply {
        _ = try record(4, "reticle_get_annotation", ["annotationId": pin], in: directory)
        let data = try record(5, "reticle_acknowledge", ["annotationId": pin], in: directory)
        return try ReticleJSON.makeDecoder().decode(Reply.self, from: data)
    }

    func resolve(_ pin: String, summary: String, recordingIn directory: URL) throws -> Reply {
        let data = try record(6, "reticle_resolve", ["annotationId": pin, "summary": summary], in: directory)
        return try ReticleJSON.makeDecoder().decode(Reply.self, from: data)
    }

    func assertNoReplay(after cursor: UInt64) throws {
        try call(id: 1, tool: "reticle_watch_annotations", arguments: ["sinceSeq": cursor, "timeoutSeconds": 0])
        let (watch, _) = try readWatch()
        XCTAssertTrue(watch.timedOut)
        XCTAssertEqual(watch.lastEventSeq, cursor)
        XCTAssertTrue(watch.annotations.isEmpty)
    }

    private typealias Object = [String: Any]

    private func call(id: Int, tool: String, arguments: Object) throws {
        try send(id: id, method: "tools/call", params: ["name": tool, "arguments": arguments])
    }

    private func send(id: Int? = nil, method: String, params: Object = [:]) throws {
        var request: Object = ["jsonrpc": "2.0", "method": method, "params": params]
        if let id { request["id"] = id }
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func content(of result: Object) throws -> Data {
        let parts = try XCTUnwrap(result["content"] as? [Object])
        let json = try XCTUnwrap(parts.last?["text"] as? String)
        return Data(json.utf8)
    }

    private func receive(id: Int, recordingAt url: URL? = nil) throws -> (Object, ContinuousClock.Instant) {
        let deadline = ContinuousClock.now + .seconds(12)
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var line = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while ContinuousClock.now < deadline {
            let remaining = max(1, Int32((deadline - ContinuousClock.now) / .milliseconds(1)))
            let ready = Darwin.poll(&descriptor, 1, remaining)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { throw POSIXError(.ETIMEDOUT) }
            let n = Darwin.read(descriptor.fd, &bytes, bytes.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw POSIXError(.EPIPE) }
            line.append(contentsOf: bytes.prefix(n))
            // There is only one eligible response at a time. A second line
            // here is a protocol failure and must not be silently discarded.
            guard line.contains(10) else { continue }
            let time = ContinuousClock.now
            if let url { try line.write(to: url, options: .atomic) }
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? Object)
            XCTAssertEqual(response["id"] as? Int, id)
            let result = try XCTUnwrap(response["result"] as? Object, "\(response)")
            XCTAssertNotEqual(result["isError"] as? Bool, true, "\(result)")
            return (result, time)
        }
        throw POSIXError(.ETIMEDOUT)
    }
}
