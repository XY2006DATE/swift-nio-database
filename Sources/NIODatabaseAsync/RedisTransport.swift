import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// A single RESP2 connection. No write is ever replayed, including on disconnect.
final class RedisTransport: Sendable {
    private let channel: any Channel
    private let handler: RedisReplies

    private init(channel: any Channel, handler: RedisReplies) {
        self.channel = channel
        self.handler = handler
    }

    static func connect(_ config: DatabaseConfiguration,
                        onClose: @escaping @Sendable () -> Void) async throws -> RedisTransport {
        let tls = try config.tlsConfiguration.map { try NIOSSLContext(configuration: $0) }
        let literal = try? SocketAddress(ipAddress: config.host, port: config.port)
        let hostname = literal == nil ? config.host : nil
        // Every IPv4/IPv6 candidate gets independent TLS and response state.
        let transport = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(Int64(config.connectTimeout)))
            .connect(host: config.host, port: config.port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let tls {
                        try channel.pipeline.syncOperations.addHandler(
                            NIOSSLClientHandler(context: tls, serverHostname: hostname)
                        )
                    }
                    let handler = RedisReplies()
                    try channel.pipeline.syncOperations.addHandler(handler)
                    return RedisTransport(channel: channel, handler: handler)
                }
            }
        transport.channel.closeFuture.whenComplete { _ in onClose() }
        return transport
    }

    var isActive: Bool { channel.isActive }
    func close() { channel.close(promise: nil) }

    func request(_ arguments: [Data]) async throws -> RedisReply {
        try Task.checkCancellation()
        let payload = RedisCommand.encode(arguments)
        let promise = channel.eventLoop.makePromise(of: RedisReply.self)
        return try await withTaskCancellationHandler {
            channel.eventLoop.execute { [self] in
                handler.send(payload, channel: channel, promise: promise)
            }
            return try await promise.futureResult.get()
        } onCancel: { self.close() }
    }
}

/// All mutable state is confined to the channel event loop.
private final class RedisReplies: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private var pending: EventLoopPromise<RedisReply>?
    private var decoder = RedisDecoder()
    private var failure: DatabaseError?

    func send(_ payload: Data, channel: any Channel, promise: EventLoopPromise<RedisReply>) {
        channel.eventLoop.preconditionInEventLoop()
        if let failure { promise.fail(failure); return }
        guard channel.isActive else { promise.fail(DatabaseError.closed); return }
        guard pending == nil else { promise.fail(DatabaseError.busy); return }
        pending = promise
        channel.writeAndFlush(ByteBuffer(bytes: payload)).whenFailure { [self] error in
            fail(error)
            channel.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        do {
            guard let promise = pending else { throw DatabaseError.connectionFailed }
            if let reply = try decoder.append(unwrapInboundIn(data).readableBytesView) {
                decoder = RedisDecoder()
                pending = nil
                promise.succeed(reply)
            }
        } catch {
            fail(error)
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(DatabaseError.closed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error)
        context.close(promise: nil)
    }

    private func fail(_ error: Error) {
        guard failure == nil else { return }
        let reason: DatabaseError
        if error is NIOSSLError || error is NIOSSLExtraError { reason = .tlsFailed }
        else { reason = error as? DatabaseError ?? .connectionFailed }
        failure = reason
        let promise = pending
        pending = nil
        decoder = RedisDecoder()
        promise?.fail(reason)
    }
}
