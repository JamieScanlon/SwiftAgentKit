import Foundation
import Network
import SwiftAgentKit
import Synchronization
@testable import SwiftAgentKitMCP

/// One request a scripted server received.
struct ScriptedRequest: Sendable {
    var httpMethod = "POST"
    var path = "/"
    /// Names in lowercase.
    var headers: [String: String] = [:]
    var body: JSONValue = .null

    var method: String? { body["method"]?.stringValue }
    var params: JSONValue? { body["params"] }
    var tool: String? { params?["name"]?.stringValue }
    var cursor: String? { params?["cursor"]?.stringValue }

    func result(_ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": body["id"] ?? .null, "result": result]
    }

    func error(_ code: Int, _ message: String, data: JSONValue? = nil) -> JSONValue {
        var error: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
        error["data"] = data
        return ["jsonrpc": "2.0", "id": body["id"] ?? .null, "error": .object(error)]
    }
}

enum ScriptedReply: Sendable {
    case json(JSONValue, status: Int = 200, headers: [String: String] = [:])
    case status(Int, headers: [String: String] = [:])
    /// Events on a stream, which then ends as `end` says.
    case stream([JSONValue], end: StreamEnd = .clean)

    enum StreamEnd: Sendable { case clean, dropped, staysOpen }
}

/// An HTTP server on localhost that answers each request with what `handler` returns. One request per connection.
final class ScriptedHTTPServer: Sendable {
    typealias Handler = @Sendable (ScriptedRequest) async -> ScriptedReply

    private let listener: NWListener
    private let received = Mutex<[ScriptedRequest]>([])
    private let open = Mutex<[NWConnection]>([])
    private let handler: Handler
    let port: UInt16

    var url: URL { URL(string: "http://127.0.0.1:\(port)/mcp")! }
    var requests: [ScriptedRequest] { received.withLock { $0 } }
    func count(_ method: String) -> Int { requests.filter { $0.method == method }.count }
    func last(_ method: String) -> ScriptedRequest? { requests.last { $0.method == method } }

    init(_ handler: @escaping Handler) async throws {
        self.handler = handler
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        port = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let result: Result<UInt16, any Error>
                switch state {
                case .ready: result = .success(listener.port!.rawValue)
                case .failed(let error): result = .failure(error)
                default: return
                }
                if resumed.withLock({ was in defer { was = true }; return !was }) { continuation.resume(with: result) }
            }
            listener.newConnectionHandler = { _ in }
            listener.start(queue: .global())
        }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.read(connection, Data())
        }
    }

    deinit { stop() }

    func stop() {
        listener.cancel()
        open.withLock { connections in
            connections.forEach { $0.cancel() }
            connections = []
        }
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            if let request = Self.parse(buffer) {
                self.received.withLock { $0.append(request) }
                Task { self.write(await self.handler(request), to: connection) }
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.read(connection, buffer)
            }
        }
    }

    private static func parse(_ data: Data) -> ScriptedRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines.removeFirst().components(separatedBy: " ")
        var request = ScriptedRequest()
        request.httpMethod = start[0]
        request.path = start[1]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            request.headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[end.upperBound...]
        guard body.count >= Int(request.headers["content-length"] ?? "0")! else { return nil }
        request.body = (try? JSONDecoder().decode(JSONValue.self, from: Data(body))) ?? .null
        return request
    }

    private func write(_ reply: ScriptedReply, to connection: NWConnection) {
        func head(_ status: Int, _ headers: [String: String]) -> String {
            "HTTP/1.1 \(status) Status\r\n" + headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
        }
        let bytes: String
        var end = ScriptedReply.StreamEnd.clean
        switch reply {
        case .json(let body, let status, let headers):
            let text = body.jsonString
            bytes = head(status, headers.merging([
                "Content-Type": "application/json", "Content-Length": "\(text.utf8.count)", "Connection": "close",
            ]) { $1 }) + text
        case .status(let status, let headers):
            bytes = head(status, headers.merging(["Content-Length": "0", "Connection": "close"]) { $1 })
        case .stream(let events, let streamEnd):
            end = streamEnd
            let chunks = events.map { event in
                let text = "data: \(event.jsonString)\n\n"
                return String(text.utf8.count, radix: 16) + "\r\n\(text)\r\n"
            }
            bytes = head(200, ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"])
                + chunks.joined() + (end == .clean ? "0\r\n\r\n" : "")
        }
        open.withLock { $0.append(connection) }
        connection.send(content: Data(bytes.utf8), completion: .contentProcessed { _ in
            if end != .staysOpen { connection.cancel() }
        })
    }
}

/// A stdio server in this process. `handler` returns the lines to write, or `nil` to exit.
final class ScriptedStdioServer: Sendable {
    typealias Handler = @Sendable (ScriptedRequest) -> [JSONValue]?

    let input = Pipe()
    let output = Pipe()
    private let received = Mutex<[ScriptedRequest]>([])
    private let buffer = Mutex(Data())

    var requests: [ScriptedRequest] { received.withLock { $0 } }
    var methods: [String] { requests.compactMap(\.method) }
    var pipes: (inPipe: Pipe, outPipe: Pipe) { (input, output) }

    init(_ handler: @escaping Handler) {
        input.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let data = handle.availableData
            guard !data.isEmpty else { return handle.readabilityHandler = nil }
            let lines = self.buffer.withLock { buffer in
                buffer.append(data)
                var lines: [Data] = []
                while let newline = buffer.firstIndex(of: 10) {
                    lines.append(Data(buffer[..<newline]))
                    buffer = Data(buffer[(newline + 1)...])
                }
                return lines
            }
            for line in lines {
                guard let body = try? JSONDecoder().decode(JSONValue.self, from: line) else { continue }
                let request = ScriptedRequest(body: body)
                self.received.withLock { $0.append(request) }
                guard let replies = handler(request) else {
                    handle.readabilityHandler = nil
                    try? self.output.fileHandleForWriting.close()
                    return
                }
                replies.forEach(self.write)
            }
        }
    }

    func write(_ message: JSONValue) {
        try? output.fileHandleForWriting.write(contentsOf: Data((message.jsonString + "\n").utf8))
    }
}

/// What a well-behaved server answers.
enum Standard {
    static let echo: JSONValue = ["name": "echo", "description": "Echoes", "inputSchema": ["type": "object"]]

    static func initialize(
        _ request: ScriptedRequest, version: String = "2025-11-25", capabilities: JSONValue = ["tools": [:]]
    ) -> JSONValue {
        request.result([
            "protocolVersion": .string(version), "capabilities": capabilities,
            "serverInfo": ["name": "legacy-server", "version": "1"], "instructions": "Be kind",
        ])
    }

    static func discover(_ request: ScriptedRequest, capabilities: JSONValue = ["tools": [:]]) -> JSONValue {
        request.result([
            "resultType": "complete", "supportedVersions": ["2026-07-28"], "capabilities": capabilities,
            "_meta": ["io.modelcontextprotocol/serverInfo": ["name": "modern-server", "version": "2"]],
            "instructions": "Be modern", "ttlMs": 0, "cacheScope": "private",
        ])
    }

    static func tools(_ request: ScriptedRequest, _ tools: [JSONValue] = [echo], next: String? = nil) -> JSONValue {
        var result: [String: JSONValue] = [
            "resultType": "complete", "tools": .array(tools), "ttlMs": 60000, "cacheScope": "private",
        ]
        result["nextCursor"] = next.map { .string($0) }
        return request.result(.object(result))
    }

    static func text(_ request: ScriptedRequest, _ text: String) -> JSONValue {
        request.result(["resultType": "complete", "content": [["type": "text", "text": .string(text)]]])
    }

    /// A modern HTTP server. `override` answers first, if it answers.
    static func modern(_ override: @escaping @Sendable (ScriptedRequest) async -> ScriptedReply? = { _ in nil })
        -> ScriptedHTTPServer.Handler
    {
        { request in
            if let reply = await override(request) { return reply }
            switch request.method {
            case "server/discover": return .json(discover(request))
            case "tools/list": return .json(tools(request))
            case "tools/call": return .json(text(request, "done"))
            default: return .json(request.error(-32601, "Method not found"), status: 404)
            }
        }
    }

    /// A legacy HTTP server, which refuses a request before `initialize` with a 400.
    static func legacy(_ override: @escaping @Sendable (ScriptedRequest) async -> ScriptedReply? = { _ in nil })
        -> ScriptedHTTPServer.Handler
    {
        { request in
            if let reply = await override(request) { return reply }
            switch request.method {
            case "initialize": return .json(initialize(request), headers: ["Mcp-Session-Id": "session-1"])
            case "server/discover": return .json(["error": "Bad Request: Missing session ID"], status: 400)
            case "tools/list": return .json(tools(request))
            case "tools/call": return .json(text(request, "done"))
            case "notifications/initialized", "notifications/cancelled": return .status(202)
            default: return .status(405)
            }
        }
    }
}

extension MCPClient {
    /// A client for a scripted server. Transport retries are limited to one.
    static func connected(
        to server: ScriptedHTTPServer, auth: (any AuthenticationProvider)? = nil, pin: MCPProtocolPin = .auto,
        remembered: MCPProtocolEra? = nil, retries: Int = 1, timeout: TimeInterval = 5
    ) async throws -> MCPClient {
        let client = MCPClient(name: "test", connectionTimeout: timeout)
        try await client.connectToRemoteServer(
            serverURL: server.url, authProvider: auth, maxRetries: retries, protocolPin: pin, rememberedEra: remembered)
        return client
    }
}

/// Waits until `condition` holds, for up to five seconds.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<250 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// A value shared between a test and its scripted server.
final class Shared<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}
