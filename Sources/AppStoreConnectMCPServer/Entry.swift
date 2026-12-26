import AppStoreConnectKit
import Foundation
import Logging
import MCP

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// MCP server exposing the App Store Connect read API — Xcode Cloud diagnostics,
/// App Store versions and builds, TestFlight state and tester feedback, customer
/// reviews, and a raw `GET` passthrough for everything else.
///
/// The server itself performs no analysis — it is driven by an AI agent (the MCP
/// host), which calls these tools to gather data and reason about *what broke*.
///
/// Credentials are read from the environment: `ASC_KEY_ID`, `ASC_ISSUER_ID`, and
/// either `ASC_PRIVATE_KEY` (raw PEM) or `ASC_PRIVATE_KEY_PATH`.
@main
struct AppStoreConnectMCP {
    /// The server's identity on every transport. The name is reverse-DNS because the HTTP
    /// server card needs that form, and a client compares the card's name with this one.
    static let info = Implementation(
        name: "io.github.shipitswifty/app-store-connect-mcp", version: ASCMCPVersion.current, title: "App Store Connect")

    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("app-store-connect-mcp: \(describe(error))\n".utf8))
            exit(1)
        }
    }

    /// A one-line reason for a startup failure, for standard error.
    ///
    /// Without this a throw out of `main` ends in a runtime trap with a backtrace, which reads
    /// as a crash when the cause is a mistyped variable or a port that is taken.
    static func describe(_ error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? "\(error)"
    }

    private static func run() async throws {
        switch CLIMode(arguments: CommandLine.arguments) {
        case .version:
            print(ASCMCPVersion.current)
            return
        case .help:
            print(Self.usage)
            return
        case .serve:
            break
        }

        var log = Logger(label: "app-store-connect-mcp")
        log.logLevel = .info

        let environment = ProcessInfo.processInfo.environment
        let writes = WriteTools.isEnabled(environment)
        let confirmation = try WriteTools.confirmationRequired(environment)
        if environment["ASC_HTTP_PORT"] != nil {
            try await HTTPHost(access: HTTPAccess(environment), logger: log).run()
            return
        }
        let monitor = try StatusMonitor(environment["ASC_WATCH_URIS"] ?? "", logger: log)
        let server = try await makeServer(environment: environment, monitor: monitor)

        let transport = StdioTransport(logger: log)
        try await server.start(transport: transport)
        log.info(
            """
            app-store-connect-mcp \(ASCMCPVersion.current) ready on stdio (writes \(writes ? "enabled" : "disabled"), \
            confirmation \(writes && confirmation ? "required" : "not required"), \(monitor.allowed.count) watched resources)
            """)

        // Blocks while the transport runs the stdio read loop, and returns once the
        // client closes it — so the process exits with its host instead of lingering.
        let polling = Task { await monitor.watch(on: server) }
        defer { polling.cancel() }
        try await server.waitUntilFinished()
    }

    /// Shared registration for the executable and wire-protocol checks.
    ///
    /// - Parameters:
    ///   - environment: The variables that switch optional features on: `ASC_CONFIRM_WRITES`
    ///     and `ASC_ENABLE_LOCAL_MODEL`. The write catalog itself follows the process's
    ///     `ASC_ENABLE_WRITES` (see ``CITools/specs``).
    ///   - monitor: Polls the resources named by `ASC_WATCH_URIS` for subscribers.
    ///   - http: Serve only the stateless revision, as the HTTP host does.
    ///   - makeClient: The App Store Connect client the tools use.
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` for an unrecognised
    ///   `ASC_CONFIRM_WRITES` value.
    static func makeServer(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        monitor: StatusMonitor? = nil, http: Bool = false, makeClient: @escaping CITools.ClientProvider = CITools.defaultClient
    ) async throws -> Server {
        let server = Server(
            info: info,
            instructions: ServerInstructions.text,
            capabilities: .init(
                completions: .init(),
                prompts: .init(listChanged: false),
                resources: .init(subscribe: monitor?.allowed.isEmpty == false, listChanged: false),
                tools: .init(listChanged: false)
            ),
            configuration: [
                .strict,
                .protocolVersions(http ? Version.stateless : Server.Configuration.default.protocolVersions),
                .cacheHints([
                    ListTools.name: .init(timeToLive: .seconds(300), scope: .private),
                    ListResources.name: .init(timeToLive: .seconds(300), scope: .private),
                    ListPrompts.name: .init(timeToLive: .seconds(1800), scope: .private),
                    ListResourceTemplates.name: .init(timeToLive: .seconds(1800), scope: .private),
                ]),
            ]
        )

        await monitor?.register(on: server)
        await AppCompletions.register(on: server, makeClient: makeClient)
        let local = LocalSummary.available(enabled: environment["ASC_ENABLE_LOCAL_MODEL"] == "1")
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: CITools.all + (local ? [LocalSummary.tool] : []))
        }

        await server.setHandler(for: ListResources.self) { _, _ in
            .init(resources: ServerResources.resources)
        }

        await server.setHandler(for: ListResourceTemplates.self) { _, _ in
            .init(templates: ServerResources.templates)
        }

        await server.setHandler(for: ReadResource.self) { params, _ in
            try await ServerResources.read(uri: params.uri, makeClient: makeClient)
        }
        await server.setHandler(for: ListPrompts.self) { _, _ in
            .init(prompts: ServerPrompts.all)
        }

        await server.setHandler(for: GetPrompt.self) { params, _ in
            try ServerPrompts.get(name: params.name, arguments: params.arguments ?? [:])
        }

        await server.serveTasks(
            with: TaskManager(configuration: [
                .maximumActiveTasks(4), .defaultTimeToLive(.seconds(600)), .maximumTimeToLive(.seconds(600)),
            ]))
        let confirm = try WriteTools.confirmationRequired(environment)
        let confirmations = WriteTools.isEnabled() && confirm ? WriteConfirmation() : nil
        await server.setHandler(for: CallTool.self) { params, context in
            // A name this server has never served is a protocol error; a write tool that is
            // switched off still answers with a tool error naming the variable that enables it.
            guard CITools.isKnown(params.name) || (local && params.name == LocalSummary.tool.name) else {
                throw MCPError.invalidParams("Unknown tool: \(params.name)")
            }
            do {
                if local, params.name == LocalSummary.tool.name { return try await LocalSummary.summarize(params) }
                if let confirmations, WriteTools.specsByName[params.name] != nil,
                    let response = try await confirmations.check(params, supported: context.clientCapabilities?.elicitation != nil)
                {
                    return response
                }
                if ToolSpec.backgroundTools.contains(params.name) {
                    return try await context.runAsTask { task in
                        try await ToolArguments.$task.withValue(task) {
                            try await runTool(params, makeClient: makeClient)
                        }
                    }
                }
                return try await runTool(params, makeClient: makeClient)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .error(error.localizedDescription)
            }
        }

        let skills = try embeddedSkills.map { name, text in
            try SkillPackage(path: name, files: ["SKILL.md": Data(text.utf8)])
        }
        await server.serveSkills(skills, listsInResources: false)
        try await server.serveAppResources([ReportView.resource()], listsInResources: false)
        return server
    }

    private static func runTool(_ params: CallTool.Parameters, makeClient: @escaping CITools.ClientProvider) async throws -> CallTool.Result
    {
        do {
            return try await CITools.call(name: params.name, arguments: params.arguments ?? [:], makeClient: makeClient)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as any AppStoreConnectError {
            try Task.checkCancellation()
            return .init(content: [.text("App Store Connect error: \(error.localizedDescription)")], isError: true)
        } catch {
            try Task.checkCancellation()
            return .init(content: [.text("Error: \(error.localizedDescription)")], isError: true)
        }
    }

    static let usage = """
        app-store-connect-mcp — MCP server for the App Store Connect read API
        (Xcode Cloud, App Store versions and builds, TestFlight, diagnostics, reports).

        USAGE:
          app-store-connect-mcp             Start the MCP server on stdio (default).
          app-store-connect-mcp --version   Print the version and exit.
          app-store-connect-mcp --help      Print this help and exit.

        Credentials are read from the environment: ASC_KEY_ID, ASC_ISSUER_ID, and
        either ASC_PRIVATE_KEY (raw PEM) or ASC_PRIVATE_KEY_PATH.

        Optional environment:
          ASC_VENDOR_NUMBER        Default vendor number for sales reports.
          ASC_ENABLE_WRITES        1, true or yes advertises the write tools (start or
                                   re-run an Xcode Cloud build, update release notes,
                                   submit for review, ...). Unset, every tool is read-only.
          ASC_CONFIRM_WRITES       1, true or yes asks the client to confirm each write
                                   through form elicitation; 0, false, no or empty leave
                                   it off. Any other value stops startup.
          ASC_WATCH_URIS           Up to four comma-separated build, submission-status or
                                   TestFlight resource URIs to poll every five minutes
                                   while a client is subscribed to them.
          ASC_ENABLE_LOCAL_MODEL   1 offers asc_summarize_on_device when Apple's
                                   on-device model is available.

        Local HTTP (read-only; set ASC_HTTP_PORT to serve http://127.0.0.1:PORT/mcp
        instead of stdio, protocol revision 2026-07-28 only):
          ASC_HTTP_PORT                   Port 1024-65535.
          ASC_OAUTH_ISSUER                HTTPS issuer of the access tokens.
          ASC_OAUTH_INTROSPECTION_URL     HTTPS RFC 7662 introspection endpoint.
          ASC_OAUTH_INTROSPECTION_BASIC   Base64 client credentials for introspection.
          ASC_OAUTH_SUBJECT               The token subject allowed to connect.
        HTTP mode refuses ASC_ENABLE_WRITES, ASC_WATCH_URIS and ASC_ENABLE_LOCAL_MODEL.

        The API key must be a Team key with Developer, App Manager, or Admin access
        — the Xcode Cloud (ci*) endpoints return 403 for finance/sales/support/
        marketing-only keys, while the App Store metadata tools still work. Signed
        tokens carry aud "appstoreconnect-v1" (handled by AppStoreConnectKit); a
        missing/wrong aud is the usual cause of a 401.
        """
}

enum ASCMCPVersion {
    // x-release-please-start-version
    static let current = "0.7.1"
    // x-release-please-end
}

/// How the process was invoked: serve the MCP server (default) or print info and exit.
enum CLIMode: Equatable {
    case serve
    case version
    case help

    /// Maps a raw `CommandLine.arguments` vector (including argv[0]) to a mode.
    /// Only the first argument after the executable name is considered.
    init(arguments: [String]) {
        switch arguments.dropFirst().first {
        case "--version", "-v": self = .version
        case "--help", "-h": self = .help
        default: self = .serve
        }
    }
}
