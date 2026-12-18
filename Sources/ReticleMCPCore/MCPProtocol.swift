import Darwin
import Foundation

// MARK: - Polymorphic JSON-RPC ID & JSONValue

public enum JSONRPCId: Codable, Sendable, Hashable {
    case int(Int)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
            return
        }
        if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
            return
        }
        throw DecodingError.typeMismatch(
            JSONRPCId.self,
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "JSON-RPC id must be an integer or string"
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        }
    }
}

public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
            return
        }
        if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
            return
        }
        if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
            return
        }
        if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
            return
        }
        if let arrVal = try? container.decode([JSONValue].self) {
            self = .array(arrVal)
            return
        }
        if let objVal = try? container.decode([String: JSONValue].self) {
            self = .object(objVal)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported JSON value"
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let value):
            return value
        case .double(let value):
            return Int(exactly: value)
        default:
            return nil
        }
    }

    public var uint64Value: UInt64? {
        switch self {
        case .int(let value) where value >= 0:
            return UInt64(value)
        case .double(let value):
            return UInt64(exactly: value)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value):
            return value
        case .int(let value):
            return Double(value)
        default:
            return nil
        }
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}

public typealias AnyCodableValue = JSONValue

// MARK: - JSON-RPC 2.0 Wire Structures

public struct JSONRPCRequest: Codable, Sendable {
    public let jsonrpc: String?
    public let id: JSONRPCId?
    public let method: String
    public let params: JSONValue?

    public init(
        jsonrpc: String? = "2.0",
        id: JSONRPCId? = nil,
        method: String,
        params: JSONValue? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct JSONRPCErrorPayload: Codable, Sendable, Equatable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct JSONRPCResponse: Codable, Sendable {
    public let jsonrpc: String
    public let id: JSONRPCId?
    public let result: JSONValue?
    public let error: JSONRPCErrorPayload?

    private enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case result
        case error
    }

    public init(id: JSONRPCId?, result: JSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: JSONRPCId?, error: JSONRPCErrorPayload) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        if let id {
            try container.encode(id, forKey: .id)
        } else {
            try container.encodeNil(forKey: .id)
        }
        if let result {
            try container.encode(result, forKey: .result)
        } else if let error {
            try container.encode(error, forKey: .error)
        }
    }
}

// MARK: - Serialized Stdout Writer

public protocol MCPOutputWriting: Sendable {
    func writeLine(_ data: Data) async
}

public actor StdoutWriter: MCPOutputWriting {
    private let fileHandle: FileHandle?
    private let isStdOutput: Bool

    public init() {
        self.fileHandle = nil
        self.isStdOutput = true
    }

    public init(fileHandle: FileHandle) {
        self.fileHandle = fileHandle
        self.isStdOutput = false
    }

    public func writeLine(_ data: Data) {
        var lineData = data
        if lineData.last != 0x0A {
            lineData.append(0x0A)
        }

        if isStdOutput {
            lineData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                _ = Darwin.fwrite(base, 1, rawBuf.count, Darwin.stdout)
            }
            Darwin.fflush(Darwin.stdout)
        } else if let fileHandle {
            try? fileHandle.write(contentsOf: lineData)
        }
    }
}

// MARK: - In-Flight Request Registry

// Isolated to the server actor. Register before its new task can finish, even
// for a ping that never suspends. A late registration would strand EOF.
private struct ActiveRequestRegistry {
    private struct Entry {
        let token: UUID
        let task: Task<Void, Never>
    }

    private var entries: [JSONRPCId: Entry] = [:]
    private var allTasks: [UUID: Task<Void, Never>] = [:]

    mutating func register(id: JSONRPCId?, token: UUID, task: Task<Void, Never>) {
        allTasks[token] = task
        if let id {
            entries[id] = Entry(token: token, task: task)
        }
    }

    mutating func finish(id: JSONRPCId?, token: UUID) {
        allTasks.removeValue(forKey: token)
        if let id, entries[id]?.token == token {
            entries.removeValue(forKey: id)
        }
    }

    func cancel(id: JSONRPCId) {
        entries[id]?.task.cancel()
    }

    func snapshotTasks() -> [Task<Void, Never>] {
        Array(allTasks.values)
    }
}

// MARK: - MCP Server

public actor MCPProtocolServer {
    public static let supportedProtocolVersions = ["2025-03-26", "2024-11-05"]
    public static let serverName = "reticle-mcp"
    public static let serverVersion = "0.1.10"

    private let handlers: MCPHandlers
    private let output: any MCPOutputWriting
    private var registry = ActiveRequestRegistry()

    public init(
        handlers: MCPHandlers,
        output: any MCPOutputWriting = StdoutWriter()
    ) {
        self.handlers = handlers
        self.output = output
    }

    /// Read and decode frames in order on the stdin thread. The server actor
    /// can finish earlier requests while the next frame is being decoded.
    public func run(inputHandle: FileHandle = .standardInput) async {
        let decoder = JSONDecoder()
        let messages = Self.makeLineStream(from: inputHandle) { line -> Result<JSONRPCRequest, Error>? in
            guard let data = Self.requestData(line) else { return nil }
            return Result { try decoder.decode(JSONRPCRequest.self, from: data) }
        }
        for await message in messages {
            await handleIncomingLine(message)
        }
        await finishRequests()
    }

    public func run(lines: AsyncStream<String>) async {
        let decoder = JSONDecoder()
        for await rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard let data = trimmed.data(using: .utf8) else {
                await sendResponse(JSONRPCResponse(
                    id: nil,
                    error: JSONRPCErrorPayload(code: -32700, message: "Invalid UTF-8 payload")
                ))
                continue
            }
            await handleIncomingLine(Result { try decoder.decode(JSONRPCRequest.self, from: data) })
        }
        await finishRequests()
    }

    private func finishRequests() async {
        // Wait for all in-flight request tasks to finish flushing responses after EOF.
        for task in registry.snapshotTasks() {
            await task.value
        }
    }

    private static func requestData(_ raw: Data) -> Data? {
        let line = raw.last == 0x0D ? raw.dropLast() : raw
        guard let first = line.first, let last = line.last else { return nil }
        // Keep Foundation's full Unicode trimming rules whenever an edge
        // could be whitespace. Ordinary frames can stay in their original bytes.
        let printable = UInt8(0x21)...0x7E
        guard printable.contains(first), printable.contains(last) else {
            guard let string = String(data: line, encoding: .utf8) else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Data(trimmed.utf8)
        }

        // JSONDecoder can skip unknown keys, so validate the entire frame
        // before decoding. Invalid UTF-8 lines have always been discarded.
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            do {
                _ = try UTF8Span(validating: line.span)
                return line
            } catch {
                return nil
            }
        }
        #endif
        return String(data: line, encoding: .utf8) == nil ? nil : line
    }

    private func handleIncomingLine(_ message: Result<JSONRPCRequest, Error>) async {
        let request: JSONRPCRequest
        do {
            request = try message.get()
        } catch {
            await sendResponse(
                JSONRPCResponse(
                    id: nil,
                    error: JSONRPCErrorPayload(
                        code: -32700,
                        message: "Parse error: \(error.localizedDescription)"
                    )
                )
            )
            return
        }

        if let jsonrpc = request.jsonrpc, jsonrpc != "2.0" {
            if let id = request.id {
                await sendResponse(
                    JSONRPCResponse(
                        id: id,
                        error: JSONRPCErrorPayload(code: -32600, message: "Unsupported jsonrpc version: \(jsonrpc)")
                    )
                )
            }
            return
        }

        // Notifications have no `id` and MUST NOT emit a response.
        guard let requestId = request.id else {
            handleNotification(request)
            return
        }

        let token = UUID()
        let handlers = self.handlers
        let task = Task {
            let response = await Self.dispatchRequest(request, id: requestId, handlers: handlers)
            await self.sendResponse(response)
            self.registry.finish(id: requestId, token: token)
        }

        registry.register(id: requestId, token: token, task: task)
    }

    private func handleNotification(_ request: JSONRPCRequest) {
        switch request.method {
        case "notifications/initialized", "initialized":
            return
        case "notifications/cancelled":
            if let obj = request.params?.objectValue, let rawId = obj["requestId"] {
                let targetId: JSONRPCId?
                switch rawId {
                case .int(let i):
                    targetId = .int(i)
                case .string(let s):
                    targetId = .string(s)
                default:
                    targetId = nil
                }
                if let targetId {
                    registry.cancel(id: targetId)
                }
            }
        default:
            return
        }
    }

    private static func dispatchRequest(
        _ request: JSONRPCRequest,
        id: JSONRPCId,
        handlers: MCPHandlers
    ) async -> JSONRPCResponse {
        switch request.method {
        case "initialize":
            let requestedVersion = request.params?.objectValue?["protocolVersion"]?.stringValue
            let negotiatedVersion: String
            if let requestedVersion, supportedProtocolVersions.contains(requestedVersion) {
                negotiatedVersion = requestedVersion
            } else {
                negotiatedVersion = supportedProtocolVersions[0]
            }
            let result: JSONValue = .object([
                "protocolVersion": .string(negotiatedVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                    "resources": .object([
                        "subscribe": .bool(false),
                        "listChanged": .bool(false),
                    ]),
                ]),
                "serverInfo": .object([
                    "name": .string(serverName),
                    "version": .string(serverVersion),
                ]),
                "instructions": .string(
                    "Reticle local visual annotation MCP server. Workflow: (1) Query or watch UI pins with reticle_get_all_pending or reticle_watch_annotations (pass 'app' to scope to a target app, and optional 'settleSeconds' to coalesce multi-pin drops). (2) Call reticle_acknowledge immediately so the live screen badge updates, then inspect cropImagePath. (3) Apply and verify the fix, then call reticle_resolve with a concise summary. (4) Always check remainingPendingInSession in acknowledge/resolve responses and drain any new pins added to the session before ending your turn."
                ),
            ])
            return JSONRPCResponse(id: id, result: result)

        case "ping":
            return JSONRPCResponse(id: id, result: .object([:]))

        case "tools/list":
            return JSONRPCResponse(id: id, result: .object([
                "tools": .array(handlers.toolDefinitions()),
            ]))

        case "tools/call":
            guard let paramsObj = request.params?.objectValue,
                  let name = paramsObj["name"]?.stringValue else {
                return JSONRPCResponse(
                    id: id,
                    error: JSONRPCErrorPayload(code: -32602, message: "tools/call requires 'name' parameter")
                )
            }
            let arguments = paramsObj["arguments"]?.objectValue ?? [:]
            do {
                let result = try await handlers.performTool(name: name, arguments: arguments)
                return JSONRPCResponse(id: id, result: result)
            } catch {
                return JSONRPCResponse(
                    id: id,
                    error: JSONRPCErrorPayload(code: -32800, message: "Request cancelled")
                )
            }

        case "resources/list":
            let resources = await handlers.worker.run { handlers.resourceDefinitions() }
            return JSONRPCResponse(id: id, result: .object([
                "resources": .array(resources),
            ]))

        case "resources/read":
            guard let paramsObj = request.params?.objectValue,
                  let uri = paramsObj["uri"]?.stringValue else {
                return JSONRPCResponse(
                    id: id,
                    error: JSONRPCErrorPayload(code: -32602, message: "resources/read requires 'uri' parameter")
                )
            }
            do {
                let result = try await handlers.worker.run { try handlers.readResource(uri: uri) }
                return JSONRPCResponse(id: id, result: result)
            } catch let mcpErr as MCPResourceError {
                return JSONRPCResponse(
                    id: id,
                    error: JSONRPCErrorPayload(code: -32002, message: mcpErr.localizedDescription)
                )
            } catch {
                return JSONRPCResponse(
                    id: id,
                    error: JSONRPCErrorPayload(code: -32603, message: error.localizedDescription)
                )
            }

        default:
            return JSONRPCResponse(
                id: id,
                error: JSONRPCErrorPayload(code: -32601, message: "Method not found: \(request.method)")
            )
        }
    }

    // Encoding a large reply must not block the actor that handles cancellations.
    // The output writer still serializes writes.
    private nonisolated func sendResponse(_ response: JSONRPCResponse) async {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(response) {
            await output.writeLine(data)
        }
    }

    public static func makeLineStream(from inputHandle: FileHandle) -> AsyncStream<String> {
        makeLineStream(from: inputHandle) { String(data: $0, encoding: .utf8) }
    }

    private static func makeLineStream<Line: Sendable>(
        from inputHandle: FileHandle,
        decode: @escaping @Sendable (Data) -> Line?
    ) -> AsyncStream<Line> {
        AsyncStream { continuation in
            let thread = Thread {
                defer { continuation.finish() }
                let fd = inputHandle.fileDescriptor
                // Accumulate only incomplete lines. Growing a Data with repeated
                // appends retains large allocations across frames on macOS.
                var partial = [UInt8]()
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                func emit(_ tail: UnsafeBufferPointer<UInt8>) -> Bool {
                    var frame = Data(capacity: partial.count + tail.count)
                    frame.append(contentsOf: partial)
                    frame.append(contentsOf: tail)
                    partial = []
                    guard let line = decode(frame) else { return true }
                    if case .terminated = continuation.yield(line) { return false }
                    return true
                }
                chunk.withUnsafeMutableBufferPointer { bytes in
                    guard let base = bytes.baseAddress else { return }
                    while true {
                        let count = Darwin.read(fd, base, bytes.count)
                        if count < 0 && errno == EINTR { continue }
                        if count <= 0 {
                            if !partial.isEmpty { _ = emit(UnsafeBufferPointer(start: nil, count: 0)) }
                            return
                        }
                        // Search only the new bytes, including for frames spanning reads.
                        var start = base
                        let end = base + count
                        while let match = memchr(start, 0x0A, end - start) {
                            let newline = match.assumingMemoryBound(to: UInt8.self)
                            guard emit(UnsafeBufferPointer(start: start, count: newline - start)) else { return }
                            start = newline + 1
                        }
                        partial.append(contentsOf: UnsafeBufferPointer(start: start, count: end - start))
                    }
                }
            }
            thread.name = "dev.reticle.mcp.stdin"
            thread.start()
        }
    }
}
