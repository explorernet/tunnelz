import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// Localhost endpoint for MCP's "Streamable HTTP" transport, reduced to what agents need:
/// one POST per JSON-RPC message, answered with plain JSON (no SSE stream).
nonisolated final class MCPHTTPServer: @unchecked Sendable {
    /// Returns the JSON-RPC response, or nil for a notification (answered with 202).
    typealias Handler = @Sendable (Data) async -> Data?

    private let group = MultiThreadedEventLoopGroup.singleton
    private var channel: Channel?

    func start(port: Int, token: String, handler: @escaping Handler) throws {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(MCPHTTPHandler(port: port, token: token, handler: handler))
                }
            }
        channel = try bootstrap.bind(host: "127.0.0.1", port: port).wait()
    }

    func stop() {
        channel?.close(promise: nil)
        channel = nil
    }
}

nonisolated private final class MCPHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private static let maxBodyBytes = 4 * 1_048_576

    private let port: Int
    private let token: String
    private let handler: MCPHTTPServer.Handler
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var isTooLarge = false

    init(port: Int, token: String, handler: @escaping MCPHTTPServer.Handler) {
        self.port = port
        self.token = token
        self.handler = handler
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            body.clear()
            isTooLarge = false
        case .body(var buffer):
            guard body.readableBytes + buffer.readableBytes <= Self.maxBodyBytes else {
                isTooLarge = true
                return
            }
            body.writeBuffer(&buffer)
        case .end:
            guard let head else { return }
            self.head = nil
            if isTooLarge {
                respond(context: context, head: head, status: .payloadTooLarge)
            } else if let status = rejection(for: head) {
                respond(context: context, head: head, status: status)
            } else {
                dispatch(context: context, head: head, request: Data(body.readableBytesView))
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func dispatch(context: ChannelHandlerContext, head: HTTPRequestHead, request: Data) {
        let eventLoop = context.eventLoop
        let bound = NIOLoopBound((self, context), eventLoop: eventLoop)
        let handler = handler
        Task {
            let response = await handler(request)
            eventLoop.execute {
                let (this, context) = bound.value
                if let response {
                    this.respond(context: context, head: head, status: .ok, json: response)
                } else {
                    this.respond(context: context, head: head, status: .accepted)
                }
            }
        }
    }

    /// Only this Mac's agents get in: right path and method, a localhost Host (blocks DNS
    /// rebinding), no foreign browser Origin, and the bearer token from Settings.
    private func rejection(for head: HTTPRequestHead) -> HTTPResponseStatus? {
        guard head.uri.split(separator: "?").first == "/mcp" else { return .notFound }
        guard head.method == .POST else { return .methodNotAllowed }
        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = head.headers.first(name: "host"), allowedHosts.contains(host.lowercased()) else {
            return .forbidden
        }
        if let origin = head.headers.first(name: "origin")?.lowercased(),
           !allowedHosts.contains(where: { origin == "http://\($0)" }) {
            return .forbidden
        }
        guard head.headers.first(name: "authorization") == "Bearer \(token)" else { return .unauthorized }
        return nil
    }

    private func respond(context: ChannelHandlerContext, head: HTTPRequestHead, status: HTTPResponseStatus, json: Data? = nil) {
        var headers = HTTPHeaders()
        headers.add(name: "content-length", value: String(json?.count ?? 0))
        if json != nil {
            headers.add(name: "content-type", value: "application/json")
        }
        if status == .methodNotAllowed {
            headers.add(name: "allow", value: "POST")
        }
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: status, headers: headers))), promise: nil)
        if let json {
            context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: json)))), promise: nil)
        }
        let keepAlive = head.isKeepAlive
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            if !keepAlive { channel.close(promise: nil) }
        }
    }
}
