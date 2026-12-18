import Foundation
import MCP
import NIOCore
import NIOHTTP1
import NIOPosix

struct HTTPHost: Sendable {
    static let info = Implementation(
        name: "io.github.shipitswifty/app-store-connect-mcp", version: ASCMCPVersion.current, title: "App Store Connect")
    let card: ServerCardResponder
    let access: HTTPAccess
    let transport: StatelessHTTPServerTransport
    let metadata: ProtectedResourceMetadataResponder

    init(access: HTTPAccess) throws {
        card = try ServerCardResponder(
            card: ServerCard(
                info: Self.info, endpoint: access.endpoint, protocolVersions: Version.stateless,
                description: "Read App Store Connect and Xcode Cloud status through a local OAuth-protected server."),
            endpointPath: "/mcp")
        self.access = access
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

    func run() async throws {
        let server = try await AppStoreConnectMCP.makeServer(http: true)
        try await server.start(transport: transport)
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMapThrowing {
                    try channel.pipeline.syncOperations.addHandler(HTTPConnection(host: self))
                }
            }
        do {
            let listener = try await bootstrap.bind(host: "127.0.0.1", port: access.port).get()
            try await listener.closeFuture.get()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}

private final class HTTPConnection: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let host: HTTPHost
    private var head: HTTPRequestHead?
    private var body = Data()
    private var response: Task<Void, Never>?

    init(host: HTTPHost) { self.host = host }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard response == nil else { return }
        switch unwrapInboundIn(data) {
        case .head(let incoming):
            head = incoming
        case .body(let buffer):
            guard body.count + buffer.readableBytes <= 4_194_304 else {
                respond(context, request: nil)
                return
            }
            body.append(contentsOf: buffer.readableBytesView)
        case .end:
            guard let head else { return }
            let request = MCP.HTTPRequest(
                method: head.method.rawValue, headerFields: head.headers.map { ($0.name, $0.value) },
                body: body.isEmpty ? nil : body, path: String(head.uri.prefix { $0 != "?" }))
            respond(context, request: request)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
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
