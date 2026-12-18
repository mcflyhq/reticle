import Darwin
import Foundation
import ReticleCore

public enum MCPResourceError: Error, LocalizedError, Sendable {
    case notFound(String)
    case invalidURI(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let uri):
            return "Resource not found: \(uri)"
        case .invalidURI(let uri):
            return "Unsupported resource URI: \(uri)"
        }
    }
}

// A regular tool can wait for the writer's flock. Keep blocking I/O off
// Swift's cooperative pool so pings, watch timers and cancellation can run.
actor MCPStoreWorker {
    private nonisolated let queue = DispatchSerialQueue(label: "dev.reticle.mcp.store", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func run<T: Sendable>(_ body: @Sendable () throws -> T) rethrows -> T {
        try body()
    }
}

public final class MCPHandlers: Sendable {
    public let store: AnnotationStore
    let worker = MCPStoreWorker()
    private let watchQueue = DispatchQueue(label: "dev.reticle.mcp.watch", qos: .utility)

    public init(store: AnnotationStore = AnnotationStore()) {
        self.store = store
    }

    // MARK: - Tool Definitions

    public func toolDefinitions() -> [JSONValue] {
        [
            toolSchema(
                name: "reticle_list_sessions",
                description: "List Reticle visual annotation sessions stored locally.",
                properties: [
                    "includeResolved": .object([
                        "type": .string("boolean"),
                        "description": .string("Include sessions whose annotations are all resolved/dismissed (default true)."),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Filter by target app name, bundle identifier, or session title (case-insensitive substring)."),
                    ]),
                ],
                required: []
            ),
            toolSchema(
                name: "reticle_get_session",
                description: "Fetch a full Reticle annotation session with formatted Markdown and canonical JSON.",
                properties: [
                    "sessionId": .object([
                        "type": .string("string"),
                        "description": .string("Target session ID (e.g. ses_...)."),
                    ]),
                    "verbosity": verbositySchema(),
                ],
                required: ["sessionId"]
            ),
            toolSchema(
                name: "reticle_get_all_pending",
                description: "Fetch all pending (and optionally acknowledged) annotations across sessions.",
                properties: [
                    "verbosity": verbositySchema(),
                    "includeAcknowledged": .object([
                        "type": .string("boolean"),
                        "description": .string("Include annotations in 'acknowledged' status in addition to 'pending' (default false)."),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Filter by target app name, bundle identifier, or session title (case-insensitive substring)."),
                    ]),
                    "sessionId": .object([
                        "type": .string("string"),
                        "description": .string("Filter to a specific Reticle session ID (e.g. ses_...)."),
                    ]),
                ],
                required: []
            ),
            toolSchema(
                name: "reticle_get_annotation",
                description: "Fetch a single annotation by ID along with its parent session context.",
                properties: [
                    "annotationId": .object([
                        "type": .string("string"),
                        "description": .string("Target annotation ID (e.g. ann_...)."),
                    ]),
                    "verbosity": verbositySchema(),
                ],
                required: ["annotationId"]
            ),
            toolSchema(
                name: "reticle_watch_annotations",
                description: "Wait for new or updated annotations after sinceSeq (up to 30 seconds). Pass app or sessionId to filter, and optional settleSeconds to coalesce rapid multi-pin drops.",
                properties: [
                    "sinceSeq": .object([
                        "type": .string("integer"),
                        "description": .string("Last known store event sequence number. If omitted, waits from current sequence."),
                    ]),
                    "timeoutSeconds": .object([
                        "type": .string("number"),
                        "description": .string("Max seconds to wait (default 15, max 30)."),
                    ]),
                    "settleSeconds": .object([
                        "type": .string("number"),
                        "description": .string("Optional quiet debounce window in seconds (default 0, max 10) after the first event so multi-pin drops coalesce into one wakeup."),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Filter by target app name, bundle identifier, or session title (case-insensitive substring)."),
                    ]),
                    "sessionId": .object([
                        "type": .string("string"),
                        "description": .string("Filter to a specific Reticle session ID (e.g. ses_...)."),
                    ]),
                ],
                required: []
            ),
            toolSchema(
                name: "reticle_acknowledge",
                description: "Acknowledge an annotation and optionally attach an agent note.",
                properties: [
                    "annotationId": .object([
                        "type": .string("string"),
                        "description": .string("Annotation ID to acknowledge."),
                    ]),
                    "note": .object([
                        "type": .string("string"),
                        "description": .string("Optional acknowledgement note appended to the thread."),
                    ]),
                ],
                required: ["annotationId"]
            ),
            toolSchema(
                name: "reticle_reply",
                description: "Post an agent reply to an annotation thread. If needsClarification is true and status is pending, transitions status to acknowledged.",
                properties: [
                    "annotationId": .object([
                        "type": .string("string"),
                        "description": .string("Annotation ID to reply to."),
                    ]),
                    "body": .object([
                        "type": .string("string"),
                        "description": .string("Reply message body."),
                    ]),
                    "needsClarification": .object([
                        "type": .string("boolean"),
                        "description": .string("Set true when asking the designer a follow-up clarification question."),
                    ]),
                ],
                required: ["annotationId", "body"]
            ),
            toolSchema(
                name: "reticle_resolve",
                description: "Mark an annotation as resolved with an optional resolution summary.",
                properties: [
                    "annotationId": .object([
                        "type": .string("string"),
                        "description": .string("Annotation ID to resolve."),
                    ]),
                    "summary": .object([
                        "type": .string("string"),
                        "description": .string("Optional summary of the fix or change applied."),
                    ]),
                ],
                required: ["annotationId"]
            ),
            toolSchema(
                name: "reticle_dismiss",
                description: "Dismiss an annotation with an explicit reason.",
                properties: [
                    "annotationId": .object([
                        "type": .string("string"),
                        "description": .string("Annotation ID to dismiss."),
                    ]),
                    "reason": .object([
                        "type": .string("string"),
                        "description": .string("Reason for dismissing this annotation."),
                    ]),
                ],
                required: ["annotationId", "reason"]
            ),
        ]
    }

    // MARK: - Tool Dispatch

    public func callTool(name: String, arguments: [String: JSONValue]) async -> JSONValue {
        do {
            return try await performTool(name: name, arguments: arguments)
        } catch {
            return makeErrorToolResult(message: "Request cancelled", code: "cancelled")
        }
    }

    // Only a cancellation actually observed by the operation can abort it.
    // In particular, never replace a successful commit with a late cancellation.
    func performTool(name: String, arguments: [String: JSONValue]) async throws(CancellationError) -> JSONValue {
        do {
            if name == "reticle_watch_annotations" {
                let result = try await handleWatchAnnotations(arguments: arguments)
                try Task.checkCancellation()
                return result
            }
            return try await worker.run {
                try Task.checkCancellation()
                let result: JSONValue
                switch name {
                case "reticle_list_sessions":
                    result = try handleListSessions(arguments: arguments)
                case "reticle_get_session":
                    result = try handleGetSession(arguments: arguments)
                case "reticle_get_all_pending":
                    result = try handleGetAllPending(arguments: arguments)
                case "reticle_get_annotation":
                    result = try handleGetAnnotation(arguments: arguments)
                case "reticle_acknowledge":
                    return try handleAcknowledge(arguments: arguments)
                case "reticle_reply":
                    return try handleReply(arguments: arguments)
                case "reticle_resolve":
                    return try handleResolve(arguments: arguments)
                case "reticle_dismiss":
                    return try handleDismiss(arguments: arguments)
                default:
                    return makeErrorToolResult(message: "Unknown tool: \(name)", code: "unknown_tool")
                }
                try Task.checkCancellation()
                return result
            }
        } catch let error as CancellationError {
            throw error
        } catch let err as AnnotationStoreError {
            return makeErrorToolResult(
                message: err.localizedDescription,
                code: "not_found"
            )
        } catch let err as MCPValidationError {
            return makeErrorToolResult(
                message: err.localizedDescription,
                code: "invalid_arguments"
            )
        } catch {
            return makeErrorToolResult(
                message: error.localizedDescription,
                code: "internal_error"
            )
        }
    }

    // MARK: - Resource Definitions & Readers

    public func resourceDefinitions() -> [JSONValue] {
        var resources: [JSONValue] = [
            .object([
                "uri": .string("reticle://sessions/pending"),
                "name": .string("Pending Reticle Annotations"),
                "description": .string("All pending and acknowledged annotations across active Reticle sessions."),
                "mimeType": .string("application/json"),
            ]),
        ]

        if let sessions = try? store.listSessions(includeResolved: true) {
            for session in sessions {
                resources.append(.object([
                    "uri": .string("reticle://session/\(session.id)"),
                    "name": .string(session.title),
                    "description": .string("Reticle session \(session.id) (\(session.annotations.count) annotations)"),
                    "mimeType": .string("application/json"),
                ]))
            }
        }

        return resources
    }

    public func readResource(uri: String) throws -> JSONValue {
        if uri == "reticle://sessions/pending" {
            let snapshot = try store.readSnapshot()
            let pendingItems = snapshot.pendingAnnotations(includeAcknowledged: true)
            let payload = PendingListPayload(
                lastEventSeq: snapshot.lastEventSeq,
                count: pendingItems.count,
                items: pendingItems.map { pair in
                    PendingAnnotationItem(
                        sessionId: pair.session.id,
                        sessionTitle: pair.session.title,
                        surface: pair.session.surface,
                        annotation: pair.annotation
                    )
                }
            )
            let jsonText = try encodeCanonicalJSON(payload)
            return .object([
                "contents": .array([
                    .object([
                        "uri": .string(uri),
                        "mimeType": .string("application/json"),
                        "text": .string(jsonText),
                    ]),
                ]),
            ])
        }

        let sessionPrefix = "reticle://session/"
        if uri.hasPrefix(sessionPrefix) {
            let sessionId = String(uri.dropFirst(sessionPrefix.count))
            guard !sessionId.isEmpty, !sessionId.contains("/") else {
                throw MCPResourceError.invalidURI(uri)
            }
            guard let session = try store.getSession(id: sessionId) else {
                throw MCPResourceError.notFound(uri)
            }
            let jsonText = try encodeCanonicalJSON(SessionWrapperPayload(session: session))
            return .object([
                "contents": .array([
                    .object([
                        "uri": .string(uri),
                        "mimeType": .string("application/json"),
                        "text": .string(jsonText),
                    ]),
                ]),
            ])
        }

        throw MCPResourceError.invalidURI(uri)
    }

    // MARK: - Tool Implementations

    private func handleListSessions(arguments: [String: JSONValue]) throws -> JSONValue {
        let includeResolved = arguments["includeResolved"]?.boolValue ?? true
        let appFilter = try optionalTrimmedString("app", in: arguments)
        let snapshot = try store.readSnapshot()
        let sessions = snapshot.sessions.filter { session in
            guard sessionMatchesFilter(session, appFilter: appFilter, sessionIdFilter: nil) else {
                return false
            }
            if includeResolved {
                return true
            }
            return session.annotations.isEmpty ||
                session.annotations.contains { $0.status == .pending || $0.status == .acknowledged }
        }

        var lines: [String] = []
        lines.append("# Reticle Sessions (\(sessions.count))")
        lines.append("Event Sequence: `\(snapshot.lastEventSeq)`")
        if sessions.isEmpty {
            lines.append("")
            lines.append("_No annotation sessions found._")
        } else {
            for session in sessions {
                let pending = session.annotations.filter { $0.status == .pending }.count
                let ack = session.annotations.filter { $0.status == .acknowledged }.count
                let resolved = session.annotations.filter { $0.status == .resolved }.count
                lines.append("- **\(session.title)** (`\(session.id)`) — surface `\(session.surface.surfaceKind.rawValue)` · pending: \(pending), acknowledged: \(ack), resolved: \(resolved)")
            }
        }

        let payload = SessionListPayload(
            lastEventSeq: snapshot.lastEventSeq,
            count: sessions.count,
            sessions: sessions
        )
        return try makeSuccessToolResult(
            summary: lines.joined(separator: "\n"),
            payload: payload
        )
    }

    private func handleGetSession(arguments: [String: JSONValue]) throws -> JSONValue {
        let sessionId = try requiredNonEmptyString("sessionId", in: arguments)
        let verbosity = try parseVerbosity(arguments["verbosity"])

        guard let session = try store.getSession(id: sessionId) else {
            return makeErrorToolResult(
                message: "Session not found: \(sessionId)",
                code: "session_not_found"
            )
        }

        let markdown = MarkdownExporter.export(
            session: session,
            options: MarkdownExportOptions(verbosity: verbosity)
        )
        return try makeSuccessToolResult(
            summary: markdown,
            payload: SessionWrapperPayload(session: session)
        )
    }

    private func handleGetAllPending(arguments: [String: JSONValue]) throws -> JSONValue {
        let verbosity = try parseVerbosity(arguments["verbosity"])
        let includeAcknowledged = arguments["includeAcknowledged"]?.boolValue ?? false
        let appFilter = try optionalTrimmedString("app", in: arguments)
        let sessionIdFilter = try optionalTrimmedString("sessionId", in: arguments)

        let snapshot = try store.readSnapshot()
        let allowedStatuses: Set<AnnotationStatus> = includeAcknowledged
            ? [.pending, .acknowledged]
            : [.pending]

        var items: [PendingAnnotationItem] = []
        var filteredSessions: [AnnotationSession] = []

        for session in snapshot.sessions where sessionMatchesFilter(session, appFilter: appFilter, sessionIdFilter: sessionIdFilter) {
            let matching = session.annotations.filter { allowedStatuses.contains($0.status) }
            guard !matching.isEmpty else { continue }
            var copy = session
            copy.annotations = matching
            filteredSessions.append(copy)
            for ann in matching {
                items.append(
                    PendingAnnotationItem(
                        sessionId: session.id,
                        sessionTitle: session.title,
                        surface: session.surface,
                        annotation: ann
                    )
                )
            }
        }

        let markdown = MarkdownExporter.exportAllPending(
            sessions: filteredSessions,
            options: MarkdownExportOptions(
                verbosity: verbosity,
                includeResolved: false,
                includeDismissed: false
            )
        )
        let payload = PendingListPayload(
            lastEventSeq: snapshot.lastEventSeq,
            count: items.count,
            items: items
        )
        return try makeSuccessToolResult(summary: markdown, payload: payload)
    }

    private func handleGetAnnotation(arguments: [String: JSONValue]) throws -> JSONValue {
        let annotationId = try requiredNonEmptyString("annotationId", in: arguments)
        let verbosity = try parseVerbosity(arguments["verbosity"])

        guard let pair = try store.getAnnotation(id: annotationId) else {
            return makeErrorToolResult(
                message: "Annotation not found: \(annotationId)",
                code: "annotation_not_found"
            )
        }

        let markdown = MarkdownExporter.export(
            annotation: pair.annotation,
            session: pair.session,
            options: MarkdownExportOptions(verbosity: verbosity)
        )
        let payload = AnnotationDetailPayload(
            sessionId: pair.session.id,
            sessionTitle: pair.session.title,
            annotation: pair.annotation
        )
        return try makeSuccessToolResult(summary: markdown, payload: payload)
    }

    private func handleWatchAnnotations(arguments: [String: JSONValue]) async throws -> JSONValue {
        func seconds(_ key: String, default fallback: Double, max limit: Double) throws -> Double {
            guard let value = arguments[key] else { return fallback }
            guard let number = value.doubleValue, number.isFinite, number >= 0 else {
                throw MCPValidationError.invalidParameter("\(key) must be a non-negative number")
            }
            return min(limit, number)
        }

        let deadline = DispatchTime.now() + (try seconds("timeoutSeconds", default: 15, max: 30))
        let settle = try seconds("settleSeconds", default: 0, max: 10)
        let appFilter = try optionalTrimmedString("app", in: arguments)
        let sessionIdFilter = try optionalTrimmedString("sessionId", in: arguments)
        let suppliedSeq = arguments["sinceSeq"]?.uint64Value
        if arguments["sinceSeq"] != nil && suppliedSeq == nil {
            throw MCPValidationError.invalidParameter("sinceSeq must be a non-negative integer")
        }

        guard let initial = try await store.readSnapshot(until: deadline) else {
            guard let suppliedSeq else {
                return makeErrorToolResult(message: "Store busy. Could not establish a watch cursor before the deadline.", code: "store_busy")
            }
            return try makeWatchToolResult(
                changed: false, timedOut: true, sinceSeq: suppliedSeq, lastEventSeq: suppliedSeq, items: []
            )
        }
        let sinceSeq = suppliedSeq ?? initial.lastEventSeq
        func matches(in snapshot: StoreSnapshot, baseline: [String: [String: Annotation]]?) -> [PendingAnnotationItem] {
            guard snapshot.lastEventSeq > sinceSeq else { return [] }
            return collectChangedItems(
                from: snapshot, baseline: baseline, sinceSeq: sinceSeq,
                appFilter: appFilter, sessionIdFilter: sessionIdFilter
            )
        }

        var lastSeen = initial.lastEventSeq
        var items = matches(in: initial, baseline: nil)
        var waitUntil = items.isEmpty ? deadline : min(deadline, .now() + settle)
        if waitUntil > .now() && !Task.isCancelled {
            var baselineSnapshot: StoreSnapshot? = initial
            var baseline: [String: [String: Annotation]] = [:]
            let watcher = DirectoryChangeWatcher(store: store, queue: watchQueue)
            defer { watcher.stop() }
            var changes = watcher.changes.makeAsyncIterator()
            while !Task.isCancelled && waitUntil > .now() {
                watcher.armTimer(until: waitUntil)
                guard await changes.next() != nil, !Task.isCancelled else { break }
                guard let current = try await store.readSnapshot(until: waitUntil) else { break }
                guard current.lastEventSeq != lastSeen else { continue }
                lastSeen = current.lastEventSeq
                if lastSeen <= sinceSeq {
                    baselineSnapshot = current
                    baseline.removeAll()
                } else if let prior = baselineSnapshot {
                    // Build the comparison index once, only on a real change.
                    // Some older writers advanced the store cursor but left a
                    // pin's sequence unchanged after merging a reply.
                    for session in prior.sessions {
                        for pin in session.annotations where (pin.eventSeq ?? 0) <= sinceSeq {
                            baseline[session.id, default: [:]][pin.id] = pin
                        }
                    }
                    // Keep legacy catch-up matches eligible during settling.
                    for item in items where item.annotation.eventSeq == nil {
                        baseline[item.sessionId]?[item.annotation.id] = nil
                    }
                    baselineSnapshot = nil
                }
                let candidates = matches(in: current, baseline: baseline)
                // Ignore other apps' activity and remove pins deleted during
                // the quiet window. Never extend the original request deadline.
                if candidates != items {
                    items = candidates
                    waitUntil = items.isEmpty ? deadline : min(deadline, .now() + settle)
                }
            }
        }

        return try makeWatchToolResult(
            changed: !items.isEmpty,
            timedOut: items.isEmpty,
            sinceSeq: sinceSeq,
            lastEventSeq: lastSeen,
            items: items
        )
    }

    private func makeWatchToolResult(
        changed: Bool,
        timedOut: Bool,
        sinceSeq: UInt64,
        lastEventSeq: UInt64,
        items: [PendingAnnotationItem]
    ) throws -> JSONValue {
        let summary = formatWatchSummary(
            changed: changed,
            timedOut: timedOut,
            sinceSeq: sinceSeq,
            lastEventSeq: lastEventSeq,
            items: items
        )
        let payload = WatchPayload(
            changed: changed,
            timedOut: timedOut,
            sinceSeq: sinceSeq,
            lastEventSeq: lastEventSeq,
            annotations: items.map(\.annotation),
            items: items
        )
        return try makeSuccessToolResult(summary: summary, payload: payload)
    }

    private func makeMutationToolResult(actionSummary: String, commit: AnnotationStore.AnnotationCommit) throws -> JSONValue {
        let updated = commit.annotation
        let siblings = commit.session.annotations
        let remainingPending = siblings
            .filter { $0.status == .pending && $0.id != updated.id }
            .sorted { $0.pinNumber < $1.pinNumber }
        let remainingAckCount = siblings
            .filter { $0.status == .acknowledged && $0.id != updated.id }
            .count

        var summaryLines = [actionSummary]
        if !remainingPending.isEmpty {
            summaryLines.append("")
            summaryLines.append("Remaining pending in session `\(updated.sessionId)` (\(remainingPending.count)):")
            for ann in remainingPending {
                let cropSuffix = ann.cropImagePath.map { " (crop: \($0))" } ?? ""
                summaryLines.append("- `#\(ann.pinNumber)` `\(ann.id)` [pending]: \(ann.comment)\(cropSuffix)")
            }
        }
        let payload = MutationPayload(
            sessionId: updated.sessionId,
            annotation: updated,
            lastEventSeq: commit.lastEventSeq,
            remainingPendingInSessionCount: remainingPending.count,
            remainingPendingInSession: remainingPending,
            remainingAcknowledgedInSessionCount: remainingAckCount
        )
        return try makeSuccessToolResult(
            summary: summaryLines.joined(separator: "\n"),
            payload: payload
        )
    }

    private func handleAcknowledge(arguments: [String: JSONValue]) throws -> JSONValue {
        let annotationId = try requiredNonEmptyString("annotationId", in: arguments)
        let note = arguments["note"]?.stringValue
        let commit = try store.apply(.acknowledge(note: note), to: annotationId)
        let updated = commit.annotation
        let summary = "Acknowledged annotation `\(updated.id)` (pin #\(updated.pinNumber), status: `\(updated.status.rawValue)`)."
        return try makeMutationToolResult(actionSummary: summary, commit: commit)
    }

    private func handleReply(arguments: [String: JSONValue]) throws -> JSONValue {
        let annotationId = try requiredNonEmptyString("annotationId", in: arguments)
        let body = try requiredNonEmptyString("body", in: arguments)
        let needsClarification = arguments["needsClarification"]?.boolValue ?? false

        let commit = try store.apply(.reply(body: body, needsClarification: needsClarification), to: annotationId)
        let updated = commit.annotation
        let summary = "Posted agent reply to `\(updated.id)` (status: `\(updated.status.rawValue)`, thread messages: \(updated.thread.count))."
        return try makeMutationToolResult(actionSummary: summary, commit: commit)
    }

    private func handleResolve(arguments: [String: JSONValue]) throws -> JSONValue {
        let annotationId = try requiredNonEmptyString("annotationId", in: arguments)
        let summaryText = arguments["summary"]?.stringValue

        let commit = try store.apply(.resolve(summary: summaryText), to: annotationId)
        let updated = commit.annotation
        let summary = "Resolved annotation `\(updated.id)` (pin #\(updated.pinNumber))."
        return try makeMutationToolResult(actionSummary: summary, commit: commit)
    }

    private func handleDismiss(arguments: [String: JSONValue]) throws -> JSONValue {
        let annotationId = try requiredNonEmptyString("annotationId", in: arguments)
        let reason = try requiredNonEmptyString("reason", in: arguments)

        let commit = try store.apply(.dismiss(reason: reason), to: annotationId)
        let updated = commit.annotation
        let summary = "Dismissed annotation `\(updated.id)` (reason: \(reason))."
        return try makeMutationToolResult(actionSummary: summary, commit: commit)
    }

    // MARK: - Helpers

    private func sessionMatchesFilter(
        _ session: AnnotationSession,
        appFilter: String?,
        sessionIdFilter: String?
    ) -> Bool {
        if let sessionIdFilter, session.id != sessionIdFilter {
            return false
        }
        if let appFilter {
            let needle = appFilter.lowercased()
            let matchesName = session.surface.appName.lowercased().contains(needle)
            let matchesBundle = session.surface.bundleIdentifier?.lowercased().contains(needle) == true
            let matchesTitle = session.title.lowercased().contains(needle)
            if !matchesName && !matchesBundle && !matchesTitle {
                return false
            }
        }
        return true
    }

    private func collectChangedItems(
        from current: StoreSnapshot,
        baseline: [String: [String: Annotation]]?,
        sinceSeq: UInt64,
        appFilter: String?,
        sessionIdFilter: String?
    ) -> [PendingAnnotationItem] {
        let matchingSessions = current.sessions.filter {
            sessionMatchesFilter($0, appFilter: appFilter, sessionIdFilter: sessionIdFilter)
        }
        // Legacy stores have no per-pin sequence numbers. On a catch-up
        // request use their latest open session, then diff against the baseline.
        if baseline == nil && !current.sessions.contains(where: { session in
            session.annotations.contains { $0.eventSeq != nil }
        }) {
            var items: [PendingAnnotationItem] = []
            let openSessions = matchingSessions.filter { session in
                session.annotations.contains { $0.status == .pending || $0.status == .acknowledged }
            }
            if let latestSession = (openSessions.isEmpty ? matchingSessions : openSessions).max(by: { $0.updatedAt < $1.updatedAt }) {
                let openAnns = latestSession.annotations.filter { $0.status == .pending || $0.status == .acknowledged }
                let chosen = openAnns.isEmpty ? latestSession.annotations : openAnns
                for ann in chosen.sorted(by: { $0.pinNumber < $1.pinNumber }) {
                    items.append(
                        PendingAnnotationItem(
                            sessionId: latestSession.id,
                            sessionTitle: latestSession.title,
                            surface: latestSession.surface,
                            annotation: ann
                        )
                    )
                }
            }
            return items
        }

        var items: [PendingAnnotationItem] = []
        for session in matchingSessions {
            for ann in session.annotations {
                if let seq = ann.eventSeq {
                    if seq <= sinceSeq {
                        guard let previous = baseline?[session.id]?[ann.id],
                              previous.eventSeq == seq, previous != ann else { continue }
                    }
                } else {
                    guard let baseline, baseline[session.id]?[ann.id] != ann else { continue }
                }
                items.append(PendingAnnotationItem(
                    sessionId: session.id,
                    sessionTitle: session.title,
                    surface: session.surface,
                    annotation: ann
                ))
            }
        }
        return items.sorted { lhs, rhs in
            let left = lhs.annotation.eventSeq ?? 0
            let right = rhs.annotation.eventSeq ?? 0
            if left != right { return left < right }
            if lhs.annotation.updatedAt != rhs.annotation.updatedAt {
                return lhs.annotation.updatedAt < rhs.annotation.updatedAt
            }
            return lhs.annotation.pinNumber < rhs.annotation.pinNumber
        }
    }

    private func formatWatchSummary(
        changed: Bool,
        timedOut: Bool,
        sinceSeq: UInt64,
        lastEventSeq: UInt64,
        items: [PendingAnnotationItem]
    ) -> String {
        if !changed {
            return "No new annotation events (sinceSeq: \(sinceSeq), lastEventSeq: \(lastEventSeq), timedOut: \(timedOut))."
        }
        var lines = [
            "Detected store update (sinceSeq: \(sinceSeq) -> lastEventSeq: \(lastEventSeq), annotations: \(items.count)).",
        ]
        for item in items {
            let ann = item.annotation
            let cropSuffix = ann.cropImagePath.map { " (crop: \($0))" } ?? ""
            lines.append("- `#\(ann.pinNumber)` `\(ann.id)` [\(ann.status.rawValue)] in `\(item.sessionId)` (\(item.surface.appName)): \(ann.comment)\(cropSuffix)")
        }
        return lines.joined(separator: "\n")
    }

    private func optionalTrimmedString(_ key: String, in arguments: [String: JSONValue]) throws -> String? {
        guard let value = arguments[key], value != .null else {
            return nil
        }
        guard let raw = value.stringValue else {
            throw MCPValidationError.invalidParameter("Parameter '\(key)' must be a string")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func requiredNonEmptyString(_ key: String, in arguments: [String: JSONValue]) throws -> String {
        guard let value = arguments[key]?.stringValue else {
            throw MCPValidationError.invalidParameter("Missing required string parameter '\(key)'")
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPValidationError.invalidParameter("Parameter '\(key)' must not be empty")
        }
        return trimmed
    }

    private func parseVerbosity(_ value: JSONValue?) throws -> OutputVerbosity {
        guard let value, value != .null else {
            return .standard
        }
        guard let raw = value.stringValue, let parsed = OutputVerbosity(rawValue: raw) else {
            throw MCPValidationError.invalidParameter(
                "Invalid verbosity (expected compact, standard, detailed, or forensic)"
            )
        }
        return parsed
    }

    private func makeSuccessToolResult<T: Encodable>(summary: String, payload: T) throws -> JSONValue {
        let jsonText = try encodeCanonicalJSON(payload)
        return .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(summary),
                ]),
                .object([
                    "type": .string("text"),
                    "text": .string(jsonText),
                ]),
            ]),
            "isError": .bool(false),
        ])
    }

    private func makeErrorToolResult(message: String, code: String) -> JSONValue {
        let errorPayload = ErrorToolPayload(error: message, code: code)
        let jsonText = (try? encodeCanonicalJSON(errorPayload)) ?? "{\"code\":\"\(code)\",\"error\":\"\(message)\"}"
        return .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string("Error: \(message)"),
                ]),
                .object([
                    "type": .string("text"),
                    "text": .string(jsonText),
                ]),
            ]),
            "isError": .bool(true),
        ])
    }

    private func encodeCanonicalJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try ReticleJSON.makeEncoder(prettyPrinted: false).encode(value)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func toolSchema(
        name: String,
        description: String,
        properties: [String: JSONValue],
        required: [String]
    ) -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map { .string($0) }),
                "additionalProperties": .bool(false),
            ]),
        ])
    }

    private func verbositySchema() -> JSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(OutputVerbosity.allCases.map { .string($0.rawValue) }),
            "description": .string("Markdown detail level (compact, standard, detailed, forensic)."),
        ])
    }
}

// MARK: - Supporting Payloads & Directory Watcher

private enum MCPValidationError: Error, LocalizedError {
    case invalidParameter(String)

    var errorDescription: String? {
        switch self {
        case .invalidParameter(let msg):
            return msg
        }
    }
}

private struct SessionListPayload: Codable, Sendable {
    let lastEventSeq: UInt64
    let count: Int
    let sessions: [AnnotationSession]
}

private struct SessionWrapperPayload: Codable, Sendable {
    let session: AnnotationSession
}

private struct PendingAnnotationItem: Codable, Sendable, Equatable {
    let sessionId: String
    let sessionTitle: String
    let surface: TargetSurfaceContext
    let annotation: Annotation
}

private struct PendingListPayload: Codable, Sendable {
    let lastEventSeq: UInt64
    let count: Int
    let items: [PendingAnnotationItem]
}

private struct AnnotationDetailPayload: Codable, Sendable {
    let sessionId: String
    let sessionTitle: String
    let annotation: Annotation
}

private struct WatchPayload: Codable, Sendable {
    let changed: Bool
    let timedOut: Bool
    let sinceSeq: UInt64
    let lastEventSeq: UInt64
    let annotations: [Annotation]
    let items: [PendingAnnotationItem]
}

private struct MutationPayload: Codable, Sendable {
    let sessionId: String
    let annotation: Annotation
    let lastEventSeq: UInt64
    let remainingPendingInSessionCount: Int
    let remainingPendingInSession: [Annotation]
    let remainingAcknowledgedInSessionCount: Int
}

private struct ErrorToolPayload: Codable, Sendable {
    let error: String
    let code: String
}

/// Directory events cover atomic renames of store.json. The one-element
/// buffer coalesces bursts while preserving a wake that arrives during a read.
private final class DirectoryChangeWatcher {
    let changes: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private let storeFile: String
    private let queue: DispatchQueue
    private let timer: DispatchSourceTimer

    init(store: AnnotationStore, queue: DispatchQueue) {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.changes = changes
        self.continuation = continuation
        self.storeFile = store.storeFilePath
        self.queue = queue
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { continuation.yield(()) }
        self.timer = timer
        timer.activate()

        directorySource = Self.observe(store.homeDir, directory: true, queue: queue, continuation: continuation)
    }

    private static func observe(
        _ path: String, directory: Bool, queue: DispatchQueue, continuation: AsyncStream<Void>.Continuation
    ) -> DispatchSourceFileSystemObject? {
        let fd = Darwin.open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { return nil }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else {
            Darwin.close(fd)
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: queue
        )
        // A commit can land between the first read and kernel registration.
        source.setRegistrationHandler { continuation.yield(()) }
        source.setEventHandler { continuation.yield(()) }
        source.setCancelHandler { Darwin.close(fd) }
        source.activate()
        return source
    }

    func armTimer(until deadline: DispatchTime) {
        // Legacy writers can edit the file in place without touching its
        // directory. Rebind the file source after every atomic replacement.
        var current = stat()
        var observed = stat()
        let exists = Darwin.lstat(storeFile, &current) == 0 && current.st_mode & S_IFMT == S_IFREG
        if let fileSource, !exists || Darwin.fstat(fileSource.handle, &observed) != 0 ||
            observed.st_dev != current.st_dev || observed.st_ino != current.st_ino {
            fileSource.cancel()
            self.fileSource = nil
        }
        if exists && fileSource == nil {
            fileSource = Self.observe(storeFile, directory: false, queue: queue, continuation: continuation)
        }
        let missingSource = directorySource == nil || (exists && fileSource == nil)
        let fallback = DispatchTime.now() + (missingSource ? 0.05 : 1.0)
        timer.schedule(deadline: min(deadline, fallback))
    }

    func stop() {
        timer.cancel()
        fileSource?.cancel()
        directorySource?.cancel()
        continuation.finish()
    }
}
