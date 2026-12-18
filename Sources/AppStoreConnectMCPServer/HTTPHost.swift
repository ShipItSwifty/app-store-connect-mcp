import Foundation
import Logging
import MCP
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

/// The read-only loopback Streamable HTTP host behind `ASC_HTTP_PORT`.
///
/// It serves the stateless `2026-07-28` revision on `http://127.0.0.1:PORT/mcp`, behind
/// OAuth bearer tokens checked by introspection (``HTTPAccess``), plus the server card and
/// the protected-resource metadata a client needs to find the authorization server.
struct HTTPHost: Sendable {
    /// The most bytes of request body the host buffers before answering 413.
    static let maximumBodyBytes = 4 * 1024 * 1024

    let card: ServerCardResponder
    let access: HTTPAccess
    let transport: StatelessHTTPServerTransport
    let metadata: ProtectedResourceMetadataResponder
    let logger: Logger

    /// How long a client has to deliver a complete request, counted from when it connects.
    ///
    /// The deadline ends when the request has arrived, so a tool call that runs for minutes is
    /// never cut short; it only stops a connection that opens and then says nothing, or trickles.
    var requestTimeout: TimeAmount = .seconds(30)

    /// How many connections the host holds open at once; further ones are closed on arrival.
    var maximumConnections = 64

    init(access: HTTPAccess, logger: Logger = Logger(label: "app-store-connect-mcp")) throws {
        card = try ServerCardResponder(
            card: ServerCard(
                info: AppStoreConnectMCP.info, endpoint: access.endpoint, protocolVersions: Version.stateless,
                description: "Read App Store Connect and Xcode Cloud status through a local OAuth-protected server."),
            endpointPath: "/mcp")
        self.access = access
        self.logger = logger
        transport = StatelessHTTPServerTransport(validators: [
            OriginValidator.localhost(port: access.port), access.validator(),
            AcceptHeaderValidator(mode: .requiresJSON), ContentTypeValidator(), ProtocolVersionValidator(),
        ])
        metadata = ProtectedResourceMetadataResponder(
            metadata: .init(
                resource: access.endpoint.absoluteString, authorizationServers: [access.issuer.absoluteString],
                scopesSupported: [HTTPAccess.scope], bearerMethodsSupported: ["header"]))
    }

    func route(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        if let response = card.response(to: request) { return response }
        if let response = metadata.response(to: request) { return response }
        guard request.path == "/mcp" else { return .init(statusCode: 404, headers: [:], body: .empty) }
        return await transport.handleRequest(request)
    }

    /// Serves until the listener closes.
    func run(makeClient: @escaping CITools.ClientProvider = CITools.defaultClient) async throws {
        let server = try await AppStoreConnectMCP.makeServer(http: true, makeClient: makeClient)
        let listener = try await listen(server: server)
        logger.info("app-store-connect-mcp \(ASCMCPVersion.current) listening on \(access.endpoint.absoluteString) (read-only)")
        do {
            try await listener.closeFuture.get()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    /// Starts `server` on this host's transport and binds the loopback listener.
    ///
    /// Stops the server again when the port cannot be bound, so a failed start leaves nothing
    /// running. The caller owns the returned channel and the server's lifetime after a success.
    ///
    /// - Parameters:
    ///   - server: The MCP server to serve.
    ///   - limiter: Counts open connections; by default one allowing ``maximumConnections``.
    ///     Tests pass their own to wait for the host to admit or release a connection.
    func listen(server: Server, limiter: ConnectionLimiter? = nil) async throws -> Channel {
        try await server.start(transport: transport)
        let limiter = limiter ?? ConnectionLimiter(maximum: maximumConnections)
        do {
            return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    guard limiter.acquire() else {
                        return channel.eventLoop.makeFailedFuture(ConnectionLimitReached())
                    }
                    channel.closeFuture.whenComplete { _ in limiter.release() }
                    return channel.pipeline.configureHTTPServerPipeline().flatMapThrowing {
                        try channel.pipeline.syncOperations.addHandler(HTTPConnection(host: self))
                    }
                }
                .bind(host: "127.0.0.1", port: access.port).get()
        } catch {
            await server.stop()
            throw error
        }
    }
}

struct ConnectionLimitReached: Error {}

/// Counts open connections so the host can refuse the ones past its limit.
final class ConnectionLimiter: Sendable {
    private let count = Mutex(0)
    private let maximum: Int

    /// The connections admitted and not yet closed.
    var open: Int { count.withLock { $0 } }

    init(maximum: Int) {
        self.maximum = maximum
    }

    func acquire() -> Bool {
        count.withLock { count in
            guard count < maximum else { return false }
            count += 1
            return true
        }
    }

    func release() {
        count.withLock { $0 -= 1 }
    }
}

/// A request body that refuses to grow past ``HTTPHost/maximumBodyBytes``.
struct BoundedBody {
    private(set) var data = Data()

    /// Appends `chunk`, or returns `false` and keeps what it had when that would pass the limit.
    mutating func append(_ chunk: some Collection<UInt8>) -> Bool {
        guard chunk.count <= HTTPHost.maximumBodyBytes - data.count else { return false }
        data.append(contentsOf: chunk)
        return true
    }
}

private final class HTTPConnection: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let host: HTTPHost
    private var head: HTTPRequestHead?
    private var body = BoundedBody()
    private var response: Task<Void, Never>?
    private var deadline: Scheduled<Void>?

    init(host: HTTPHost) { self.host = host }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        deadline = context.eventLoop.scheduleTask(in: host.requestTimeout) {
            channel.close(promise: nil)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard response == nil else { return }
        switch unwrapInboundIn(data) {
        case .head(let incoming):
            head = incoming
        case .body(let buffer):
            guard body.append(buffer.readableBytesView) else {
                deadline?.cancel()
                respond(context, request: nil)
                return
            }
        case .end:
            guard let head else { return }
            deadline?.cancel()
            let request = MCP.HTTPRequest(
                method: head.method.rawValue, headerFields: head.headers.map { ($0.name, $0.value) },
                body: body.data.isEmpty ? nil : body.data, path: String(head.uri.prefix { $0 != "?" }))
            respond(context, request: request)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        deadline?.cancel()
        response?.cancel()
        context.fireChannelInactive()
    }

    private func respond(_ context: ChannelHandlerContext, request: MCP.HTTPRequest?) {
        let channel = context.channel
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        response = Task { [host] in
            defer { channel.close(promise: nil) }
            let result: MCP.HTTPResponse
            if let request {
                result = await host.route(request)
            } else {
                result = .init(statusCode: 413, headers: [:], body: .empty)
            }
            var headers = HTTPHeaders(result.headers.map { ($0.key, $0.value) })
            headers.replaceOrAdd(name: "Connection", value: "close")
            headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
            let head = HTTPResponseHead(version: .http1_1, status: .init(statusCode: result.statusCode), headers: headers)
            do {
                try await channel.eventLoop.flatSubmit {
                    bound.value.writeAndFlush(NIOAny(HTTPServerResponsePart.head(head)))
                }.get()
                let write: @Sendable (Data) async throws -> Void = { bytes in
                    try await channel.eventLoop.flatSubmit {
                        bound.value.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: bytes)))))
                    }.get()
                }
                switch result.body {
                case .empty: break
                case .data(let data): try await write(data)
                case .stream(let stream):
                    for try await chunk in stream { try await write(chunk) }
                }
                try await channel.eventLoop.flatSubmit {
                    bound.value.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)))
                }.get()
            } catch { return }
        }
    }
}
