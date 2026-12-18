import AppStoreConnectKit
import Foundation
import MCP
import Testing

@testable import AppStoreConnectMCPServer

private enum WireTimeout: Error { case expired }

private func withinDeadline<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(5))
            throw WireTimeout.expired
        }
        defer { group.cancelAll() }
        return try await #require(group.next())
    }
}

private let modernMeta: [String: Value] = [
    MetaKey.protocolVersion: .string("2026-07-28"),
    MetaKey.clientCapabilities: .object([:]),
]

private func requestData(_ method: String, id: Value = .int(1), params: [String: Value] = [:], modern: Bool = true) throws -> Data {
    var params = params
    if modern { params["_meta"] = params["_meta"] ?? .object(modernMeta) }
    return try JSONEncoder().encode(
        Value.object([
            "jsonrpc": .string("2.0"), "id": id, "method": .string(method), "params": .object(params),
        ]))
}

private struct WireHarness: Sendable {
    let transport: InMemoryTransport
    let responses: AsyncThrowingStream<Data, any Error>

    func call(_ method: String, params: [String: Value] = [:], modern: Bool = true) async throws -> [String: Value] {
        let data = try requestData(method, params: params, modern: modern)
        return try await withinDeadline {
            try await transport.send(data)
            var iterator = responses.makeAsyncIterator()
            let response = try await #require(iterator.next())
            return try #require(JSONDecoder().decode(Value.self, from: response).objectValue)
        }
    }
}

private func withWireServer(_ operation: @Sendable (WireHarness, Server) async throws -> Void) async throws {
    let pair = InMemoryTransport.makePair()
    let server = try await AppStoreConnectMCP.makeServer(makeClient: {
        makeMockMCPClient([jsonCanned(["data": []])])
    })
    try await server.start(transport: pair.server)
    try await pair.client.connect()
    let harness = WireHarness(transport: pair.client, responses: await pair.client.receive())
    do {
        try await operation(harness, server)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Suite("Modern and legacy MCP wire protocol", .serialized)
struct ModernProtocolTests {
    @Test("All plugin skills are discoverable and readable without filesystem access")
    func skills() async throws {
        try await withWireServer { wire, _ in
            let response = try await wire.call("skills/list")
            let skills = try #require(response["result"]?.objectValue?["skills"]?.arrayValue)
            #expect(skills.count == 4)
            for skill in skills {
                let uri = try #require(skill.objectValue?["uri"])
                let result = try await wire.call("resources/read", params: ["uri": uri])
                let content = try #require(result["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue)
                #expect(content["text"]?.stringValue?.contains("name: ") == true)
            }
        }
    }

    @Test("Log analysis reports ordered progress only for the requesting token")
    func progress() async throws {
        try await withWireServer { wire, _ in
            var meta = modernMeta
            meta["progressToken"] = "analysis"
            try await wire.transport.send(
                requestData(
                    "tools/call",
                    params: [
                        "name": "asc_ci_analyze_log", "arguments": ["text": "error: example"], "_meta": .object(meta),
                    ]))
            try await withinDeadline {
                var iterator = wire.responses.makeAsyncIterator()
                for step in 0...1 {
                    let data = try await #require(iterator.next())
                    let event = try #require(JSONDecoder().decode(Value.self, from: data).objectValue)
                    #expect(event["method"] == "notifications/progress")
                    #expect(event["params"]?.objectValue?["progressToken"] == "analysis")
                    #expect(event["params"]?.objectValue?["progress"] == .int(step))
                }
                let data = try await #require(iterator.next())
                #expect(try JSONDecoder().decode(Value.self, from: data).objectValue?["result"] != nil)
            }
        }
    }

    @Test("Cancelled handlers that return a result do not emit a late stdio response")
    func cancellationWithSwallowedError() async throws {
        try await withWireServer { wire, server in
            let started = AsyncStream<Void>.makeStream()
            let cancelled = AsyncStream<Void>.makeStream()
            await server.setHandler(for: ContextProbe.self) { _, _ in
                started.continuation.yield(())
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    cancelled.continuation.yield(())
                }
                return .object([:])
            }
            try await wire.transport.send(requestData(ContextProbe.name))
            try await withinDeadline {
                var iterator = started.stream.makeAsyncIterator()
                _ = try #require(await iterator.next())
            }
            try await wire.transport.send(JSONEncoder().encode(CancelledNotification.message(.init(requestID: .number(1)))))
            try await withinDeadline {
                var iterator = cancelled.stream.makeAsyncIterator()
                _ = try #require(await iterator.next())
            }
            await server.setHandler(for: ContextProbe.self) { _, _ in
                try await Task.sleep(for: .milliseconds(30))
                return .object([:])
            }
            try await wire.transport.send(requestData(ContextProbe.name, id: .int(2)))
            let response = try await withinDeadline {
                var iterator = wire.responses.makeAsyncIterator()
                return try #require(await iterator.next())
            }
            #expect(try JSONDecoder().decode(Value.self, from: response).objectValue?["id"] == .int(2))
        }
    }

    @Test("Modern discovery is complete and does not select a legacy session")
    func discoveryAndLegacy() async throws {
        try await withWireServer { wire, _ in
            let discover = try await wire.call("server/discover")
            let result = try #require(discover["result"]?.objectValue)
            #expect(result["resultType"] == .string("complete"))
            #expect(result["supportedVersions"]?.arrayValue?.contains(.string("2026-07-28")) == true)
            #expect(result["_meta"]?.objectValue?[MetaKey.serverInfo]?.objectValue?["name"] == .string(AppStoreConnectMCP.info.name))
            #expect(result["instructions"]?.stringValue?.isEmpty == false)
            #expect(result["ttlMs"] == .int(0))
            #expect(result["cacheScope"] == .string("private"))
            #expect(result["capabilities"]?.objectValue?["resources"]?.objectValue?["subscribe"] == nil)

            let initialized = try await wire.call(
                "initialize",
                params: [
                    "protocolVersion": .string("2025-11-25"), "capabilities": .object([:]),
                    "clientInfo": .object(["name": .string("legacy"), "version": .string("1")]),
                ], modern: false)
            #expect(initialized["result"]?.objectValue?["protocolVersion"] == .string("2025-11-25"))
            #expect(initialized["result"]?.objectValue?["resultType"] == nil)
            let tools = try await wire.call("tools/list", modern: false)
            #expect(tools["result"]?.objectValue?["tools"]?.arrayValue?.isEmpty == false)
            #expect(tools["result"]?.objectValue?["resultType"] == nil)
            #expect(tools["result"]?.objectValue?["ttlMs"] == nil)

            let modernTools = try await wire.call("tools/list")
            #expect(modernTools["result"]?.objectValue?["resultType"] == .string("complete"))
        }
    }

    @Test("Lists, reads, prompts and tool calls work without discovery or initialization")
    func inlineRequests() async throws {
        try await withWireServer { wire, _ in
            for method in ["tools/list", "resources/list", "resources/templates/list", "prompts/list"] {
                let response = try await wire.call(method)
                let result = try #require(response["result"]?.objectValue)
                #expect(result["resultType"] == .string("complete"))
                let ttl = ["tools/list", "resources/list"].contains(method) ? 300_000 : 1_800_000
                #expect(result["ttlMs"] == .int(ttl))
                #expect(result["cacheScope"] == .string("private"))
            }
            let resource = try await wire.call("resources/read", params: ["uri": .string("asc://apps")])
            #expect(resource["result"]?.objectValue?["contents"]?.arrayValue?.isEmpty == false)
            #expect(resource["result"]?.objectValue?["ttlMs"] == .int(0))
            #expect(resource["result"]?.objectValue?["cacheScope"] == .string("private"))
            let prompt = try await wire.call("prompts/get", params: ["name": .string("triage_ci_failure")])
            #expect(prompt["result"]?.objectValue?["resultType"] == .string("complete"))
            let tool = try await wire.call("tools/call", params: ["name": .string("asc_list_apps")])
            #expect(tool["result"]?.objectValue?["resultType"] == .string("complete"))
            #expect(tool["result"]?.objectValue?["isError"] != .bool(true))
        }
    }

    @Test("Unsupported versions return structured protocol errors")
    func versionMismatch() async throws {
        try await withWireServer { wire, _ in
            var meta = modernMeta
            meta[MetaKey.protocolVersion] = .string("2099-01-01")
            let response = try await wire.call("tools/list", params: ["_meta": .object(meta)])
            let error = try #require(response["error"]?.objectValue)
            #expect(error["code"] == .int(-32_022))
            #expect(error["data"]?.objectValue?["requested"] == .string("2099-01-01"))
            #expect(error["data"]?.objectValue?["supported"]?.arrayValue?.contains(.string("2026-07-28")) == true)
        }
    }

    @Test("Uninitialized and malformed requests return distinct protocol errors")
    func malformedRequests() async throws {
        try await withWireServer { wire, _ in
            let malformedMetadata: [[String: Value]] = [
                [MetaKey.protocolVersion: .string("2026-07-28")],
                [MetaKey.protocolVersion: .int(2), MetaKey.clientCapabilities: .object([:])],
            ]
            for meta in malformedMetadata {
                let response = try await wire.call("server/discover", params: ["_meta": .object(meta)])
                #expect(response["error"]?.objectValue?["code"] == .int(-32_602))
            }
            let missing = try await wire.call("tools/list", modern: false)
            #expect(missing["error"]?.objectValue?["code"] == .int(-32_600))
            let discovery = try await wire.call("server/discover", modern: false)
            #expect(discovery["error"]?.objectValue?["code"] == .int(-32_601))
            let malformed = try await wire.call("tools/call", params: ["name": .int(7)])
            #expect(malformed["error"]?.objectValue?["code"] == .int(-32_602))
            // Processing continues after errors.
            let response = try await wire.call("tools/list")
            #expect(response["result"] != nil)
        }
    }

    @Test("Removed methods cannot execute under modern semantics")
    func removedMethods() async throws {
        try await withWireServer { wire, _ in
            for method in ["initialize", "ping", "logging/setLevel", "resources/subscribe", "resources/unsubscribe"] {
                let response = try await wire.call(method)
                #expect(response["error"]?.objectValue?["code"] == .int(-32_601))
            }
        }
    }

    @Test("Per-request client capabilities remain independent on the same process")
    func independentCapabilities() async throws {
        try await withWireServer { wire, server in
            await server.setHandler(for: ContextProbe.self) { _, context in
                return .object(["hasRoots": .bool(context.clientCapabilities?.roots != nil)])
            }
            var meta = modernMeta
            meta[MetaKey.clientCapabilities] = .object(["roots": .object([:])])
            let withRoots = try await wire.call(ContextProbe.name, params: ["_meta": .object(meta)])
            let withoutRoots = try await wire.call(ContextProbe.name)
            #expect(withRoots["result"]?.objectValue?["hasRoots"] == .bool(true))
            #expect(withoutRoots["result"]?.objectValue?["hasRoots"] == .bool(false))
        }
    }

    @Test("New errors preserve data through coding and the client keeps its legacy default")
    func errorCodingAndLegacyDefaults() throws {
        for error in [
            MCPError.unsupportedProtocolVersion(supported: ["2026-07-28"], requested: "2099-01-01"),
            .headerMismatch("Mcp-Name"), .missingRequiredClientCapabilities(.init(elicitation: .init())),
        ] {
            #expect(try JSONDecoder().decode(MCPError.self, from: JSONEncoder().encode(error)) == error)
        }
        let initParams = Initialize.Parameters(capabilities: .init(), clientInfo: .init(name: "legacy", version: "1"))
        #expect(initParams.protocolVersion == "2025-11-25")
    }

    @Test("Missing elicitation capability returns structured error data")
    func capabilityError() async throws {
        try await withWireServer { wire, server in
            await server.setHandler(for: ContextProbe.self) { _, context in
                guard context.clientCapabilities?.elicitation != nil else {
                    throw MCPError.missingRequiredClientCapabilities(.init(elicitation: .init()))
                }
                return .object([:])
            }
            let response = try await wire.call(ContextProbe.name)
            let error = try #require(response["error"]?.objectValue)
            #expect(error["code"] == .int(-32_021))
            #expect(error["data"]?.objectValue?["requiredCapabilities"]?.objectValue?["elicitation"]?.objectValue != nil)
        }
    }

    @Test("Every advertised tool has a title and the appropriate review hints")
    func toolReviewMetadata() {
        for spec in CITools.specs(writesEnabled: true) {
            #expect(spec.tool.title?.isEmpty == false)
            #expect(spec.tool.annotations.title == spec.tool.title)
            #expect(spec.tool.annotations.readOnlyHint == spec.isReadOnly)
            #expect(spec.tool.annotations.destructiveHint == !spec.isReadOnly)
            #expect(spec.tool.name.count <= 64)
        }
    }
}

private enum ContextProbe: MCP.Method {
    static let name = "test/context"
    typealias Parameters = Value
    typealias Result = Value
}

@Test("A task-capable client can poll for log findings")
func backgroundAnalysis() async throws {
    let server = try await AppStoreConnectMCP.makeServer()
    let pair = InMemoryTransport.makePair()
    try await server.start(transport: pair.server)
    let client = Client(
        name: "ExampleApp", version: "1",
        configuration: [
            .tasks(minimumPollInterval: .milliseconds(20), augmentation: .whenSupported)
        ])
    _ = try await client.connect(transport: pair.client)
    _ = try await client.listTools()
    let submission = try await client.submitToolCall(name: "asc_ci_analyze_log", arguments: ["text": "error: example"])
    if case .task(let handle) = submission {
        let result = try await handle.result()
        #expect(!result.isError)
        #expect(!result.content.isEmpty)
    } else {
        Issue.record("Expected background execution")
    }
    await client.disconnect()
    await server.stop()
}

@Test("Prompt and template completions reuse one app catalog")
func appCompletions() async throws {
    let catalog = AppCompletions()
    let client = makeMockMCPClient([
        jsonCanned([
            "data": [
                ["id": "123", "type": "apps", "attributes": ["bundleId": "com.example.app"]]
            ]
        ])
    ])
    let bundles = try await catalog.values(argument: "bundle_id", prefix: "COM.EXAMPLE.", makeClient: { client })
    #expect(bundles.completion.values == ["com.example.app"])
    let apps = try await catalog.values(argument: "app_id", prefix: "12", makeClient: { client })
    #expect(apps.completion.values == ["123"])
}

@Test("Report views are readable by URI and linked only from report tools")
func reportViews() async throws {
    #expect(Set(CITools.all.filter { $0.ui?.resourceURI == ReportView.uri }.map(\.name)) == ReportView.tools)
    try await withWireServer { wire, _ in
        let response = try await wire.call("resources/read", params: ["uri": .string(ReportView.uri)])
        let view = try #require(response["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue)
        #expect(view["text"]?.stringValue == ReportView.html)
    }
}

@Test("Local summaries require opt-in and a bounded excerpt")
func localModelGate() throws {
    #expect(!LocalSummary.available(enabled: false))
    #if !os(macOS)
    #expect(!LocalSummary.available(enabled: true))
    #endif
    var call = CallTool.Parameters(name: LocalSummary.tool.name, arguments: ["excerpt": "Compilation failed"])
    #expect(try LocalSummary.excerpt(call) == "Compilation failed")
    call.arguments = ["excerpt": .string(String(repeating: "a", count: LocalSummary.maximumExcerptLength + 1))]
    #expect(throws: MCPError.self) { try LocalSummary.excerpt(call) }
    call.arguments = [:]
    #expect(throws: (any Error).self) { try LocalSummary.excerpt(call) }
}

@Test("An unknown tool is a protocol error, while a disabled write tool still names its switch")
func unknownTool() async throws {
    let server = try await AppStoreConnectMCP.makeServer(environment: [:]) { makeMockMCPClient([]) }
    let pair = InMemoryTransport.makePair()
    try await server.start(transport: pair.server)
    let client = Client(name: "ExampleApp", version: "1")
    _ = try await client.connect(transport: pair.client)
    await #expect(throws: MCPError.self) { _ = try await client.callTool(name: "asc_does_not_exist", arguments: [:]) }
    let disabled = try await client.callTool(name: "asc_submit_for_review", arguments: [:])
    #expect(disabled.isError)
    #expect(disabled.content.first?.text?.contains(WriteTools.enableVariable) == true)
    await client.disconnect()
    await server.stop()
}

@Test("An unrecognised confirmation switch stops the server from starting")
func confirmationSwitchAtStartup() async throws {
    await #expect(throws: ASCError.self) {
        _ = try await AppStoreConnectMCP.makeServer(environment: ["ASC_CONFIRM_WRITES": "maybe"]) { makeMockMCPClient([]) }
    }
}

@Test("A startup failure is described in one line")
func startupFailureMessage() {
    let message = AppStoreConnectMCP.describe(ASCError.invalidConfiguration(reason: "Missing ASC_OAUTH_SUBJECT for HTTP mode."))
    #expect(message.contains("ASC_OAUTH_SUBJECT"))
    #expect(!message.contains("\n"))
}

@Test("A background tool that fails still completes its task with an error result")
func backgroundFailure() async throws {
    let server = try await AppStoreConnectMCP.makeServer(environment: [:]) { makeMockMCPClient([]) }
    let pair = InMemoryTransport.makePair()
    try await server.start(transport: pair.server)
    let client = Client(
        name: "ExampleApp", version: "1",
        configuration: [.tasks(minimumPollInterval: .milliseconds(20), augmentation: .whenSupported)])
    _ = try await client.connect(transport: pair.client)
    _ = try await client.listTools()
    let submission = try await client.submitToolCall(name: "asc_ci_analyze_log", arguments: [:])
    if case .task(let handle) = submission {
        let result = try await handle.result()
        #expect(result.isError)
    } else {
        Issue.record("Expected background execution")
    }
    await client.disconnect()
    await server.stop()
}
