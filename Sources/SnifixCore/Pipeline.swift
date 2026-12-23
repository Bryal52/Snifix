import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOSSL
import NIOTLS
import NIOHTTP2

enum ProxyPipeline {
    /// HTTP server handlers for a client connection: the proxy port itself or a decrypted tunnel.
    static func installHTTP(on channel: Channel, engine: ProxyEngine, scheme: String,
                            target: (host: String, port: Int)?, client: ClientInfo, pool: UpstreamPool? = nil) throws {
        let ops = channel.pipeline.syncOperations
        try ops.addHandler(HTTPResponseEncoder(configuration: .manualFraming), name: "http-enc")
        try ops.addHandler(ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), name: "http-dec")
        try ops.addHandler(ExchangeHandler(engine: engine, scheme: scheme, target: target, client: client, pool: pool), name: "exchange")
    }

    /// Decrypted tunnel: after the TLS handshake the client picks HTTP/2 or HTTP/1.1 (ALPN).
    static func installNegotiated(on channel: Channel, engine: ProxyEngine, target: (host: String, port: Int), client: ClientInfo) throws {
        // Requests of one tunnel share upstream connections, also across HTTP/2 streams
        let pool = UpstreamPool(eventLoop: channel.eventLoop, engine: engine, remoteClient: !client.isLocal)
        channel.closeFuture.whenComplete { _ in pool.closeAll() }
        try channel.pipeline.syncOperations.addHandler(ApplicationProtocolNegotiationHandler { alpn, channel in
            if case .negotiated("h2") = alpn {
                return channel.configureHTTP2Pipeline(mode: .server, initialLocalSettings: h2Settings,
                                                      targetWindowSize: h2WindowSize, inboundStreamInitializer: { stream in
                    stream.eventLoop.makeCompletedFuture {
                        let ops = stream.pipeline.syncOperations
                        try ops.addHandler(HTTP2FramePayloadToHTTP1ServerCodec())
                        try ops.addHandler(ExchangeHandler(engine: engine, scheme: "https", target: target, client: client,
                                                           pool: pool, http2: true))
                    }
                }).map { _ in }
            }
            return channel.eventLoop.makeCompletedFuture {
                try installHTTP(on: channel, engine: engine, scheme: "https", target: target, client: client, pool: pool)
            }
        })
    }
}

/// Reads requests from a client, runs them through the rules and writes the responses back.
final class ExchangeHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let engine: ProxyEngine
    private let scheme: String
    private let target: (host: String, port: Int)?
    private let client: ClientInfo
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    /// Requests waiting their turn, with the bytes each one holds of the shared body budget.
    private var queue: [(HTTPRequestHead, ByteBuffer, Int)] = []
    private var busy = false
    private var context: ChannelHandlerContext?
    private var pool: UpstreamPool?
    private var tooLarge = false
    /// All connections together already hold the body budget; this request is answered with 503.
    private var overBudget = false
    /// Budget bytes of the body being received, and of everything this handler holds (queued, processing, being sent).
    private var receiving = 0
    private var held = 0
    private var finished = false
    /// Closes the exchange when its body stops arriving, so the budget it holds comes back.
    private var bodyStall: Scheduled<Void>?
    /// Other devices have their own share of the transfer budget; this computer uses the whole budget.
    private var device: String? { client.isLocal ? nil : client.address }
    /// The client was refused at the request head; the rest of that request is dropped unread.
    private var refused = false
    private var idleTask: Scheduled<Void>?
    private let ownsPool: Bool
    /// One HTTP/2 stream: no Connection headers, no CONNECT or upgrades.
    private let http2: Bool

    init(engine: ProxyEngine, scheme: String, target: (host: String, port: Int)?, client: ClientInfo,
         pool: UpstreamPool? = nil, http2: Bool = false) {
        self.engine = engine; self.scheme = scheme; self.target = target; self.client = client
        self.pool = pool; ownsPool = pool == nil; self.http2 = http2
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if pool == nil { pool = UpstreamPool(eventLoop: context.eventLoop, engine: engine, remoteClient: !client.isLocal) }
        // A client that opens a connection and never sends a request (slowloris) is dropped
        armIdle(seconds: ProxyLimits.headerTimeout)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        idleTask?.cancel()
        self.context = nil
        bodyStall?.cancel()
        finished = true
        ProxyLimits.release(held, device: device)
        held = 0; receiving = 0
    }

    private func take(_ n: Int) -> Bool {
        guard ProxyLimits.reserve(n, device: device) else { return false }
        held += n
        return true
    }

    private func giveBack(_ n: Int) {
        guard !finished else { return }
        ProxyLimits.release(n, device: device)
        held -= n
    }

    /// Re-armed with every piece of the body: a body that stops arriving closes the connection (or the HTTP/2 stream).
    private func armBodyStall(_ context: ChannelHandlerContext) {
        bodyStall?.cancel()
        bodyStall = context.eventLoop.scheduleTask(in: .seconds(ProxyLimits.bodyStallTimeout)) { [weak self] in
            guard let self, self.head != nil else { return }
            self.context?.close(promise: nil)
        }
    }

    private func dropBody() {
        body.clear()
        giveBack(receiving)
        receiving = 0
    }

    /// Closes the connection if no request arrives in time; HTTP/2 streams are managed by their connection.
    private func armIdle(seconds: Int64) {
        guard !http2, let context else { return }
        idleTask?.cancel()
        idleTask = context.eventLoop.scheduleTask(in: .seconds(seconds)) { [weak self] in
            guard let self, !self.busy, self.head == nil, self.queue.isEmpty else { return }
            self.context?.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if ownsPool { pool?.closeAll() }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let h):
            idleTask?.cancel()
            head = h
            dropBody()
            armBodyStall(context)
            tooLarge = false
            overBudget = false
            refused = false
            // Checked before any body is read, so a device that is not allowed cannot fill the memory
            if target == nil && !engine.allows(client, userAgent: h.headers.first(name: "user-agent")) {
                refused = true
                refuse(context: context, head: h, ProxyLimits.refusal(ProxyLimits.notAllowed))
                return
            }
            if !http2 && h.headers[canonicalForm: "expect"].contains(where: { $0.lowercased() == "100-continue" }) {
                context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(version: h.version, status: .continue))), promise: nil)
            }
        case .body(var chunk):
            armBodyStall(context)
            if refused || tooLarge || overBudget { return }
            // Past the limit the rest is dropped and the request is answered with 413
            if body.readableBytes + chunk.readableBytes > ProxyLimits.maxBody { tooLarge = true; dropBody(); return }
            // Past the budget of all connections together: dropped too, answered with 503
            guard take(chunk.readableBytes) else { overBudget = true; dropBody(); return }
            receiving += chunk.readableBytes
            body.writeBuffer(&chunk)
        case .end:
            bodyStall?.cancel()
            guard let h = head else { return }
            head = nil
            if refused { return }
            if h.method == .CONNECT && target == nil {
                let host = String(h.uri.split(separator: ":").dropLast().joined(separator: ":"))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                if !ProxyLimits.isValidHost(host) {
                    refuse(context: context, head: h, ProxyLimits.refusal("invalid host name.", status: 400))
                    return
                }
                if !client.isLocal && ProxyLimits.isLoopback(host) {
                    refuse(context: context, head: h, ProxyLimits.refusal("other devices cannot reach this computer's localhost."))
                    return
                }
                beginTunnel(context: context, head: h)
                return
            }
            if tooLarge {
                refuse(context: context, head: h, ProxyLimits.refusal("the request body is larger than 256 MB.", status: 413))
                return
            }
            if overBudget {
                let message = ProxyLimits.deviceFull(device) ? ProxyLimits.deviceBusy : ProxyLimits.busy
                refuse(context: context, head: h, ProxyLimits.refusal(message, status: 503))
                return
            }
            queue.append((h, body, receiving))
            body = ByteBuffer()
            receiving = 0
            processNext()
        }
    }

    private func processNext() {
        guard !busy, !queue.isEmpty, let context else { return }
        busy = true
        let (h, b, size) = queue.removeFirst()
        handle(context: context, head: h, body: b).whenComplete { [weak self] _ in
            guard let self else { return }
            self.giveBack(size)
            self.busy = false
            self.processNext()
            if !self.busy { self.armIdle(seconds: ProxyLimits.keepAliveTimeout) }
        }
    }

    private func refuse(context: ChannelHandlerContext, head: HTTPRequestHead, _ response: ResponseData) {
        _ = write(response, head: head, close: true, context: context)
    }

    // MARK: CONNECT

    private func beginTunnel(context: ChannelHandlerContext, head: HTTPRequestHead) {
        let parts = head.uri.split(separator: ":")
        let host = parts.count > 1 ? parts.dropLast().joined(separator: ":").trimmingCharacters(in: CharacterSet(charactersIn: "[]")) : head.uri
        let port = parts.count > 1 ? Int(parts.last!) ?? 443 : 443
        let pipeline = context.pipeline
        let channel = context.channel
        let sniffer = TunnelSniffer(engine: engine, host: host, port: port, client: client)
        pipeline.addHandler(sniffer).flatMap {
            pipeline.removeHandler(name: "http-enc")
        }.flatMap {
            channel.writeAndFlush(ByteBuffer(string: "HTTP/1.1 200 Connection established\r\n\r\n"))
        }.flatMap {
            pipeline.removeHandler(context: context)
        }.flatMap {
            // Bytes the client sent right after CONNECT go on to the sniffer
            pipeline.removeHandler(name: "http-dec")
        }.whenFailure { _ in channel.close(promise: nil) }
    }

    // MARK: Requests

    private func handle(context: ChannelHandlerContext, head: HTTPRequestHead, body: ByteBuffer) -> EventLoopFuture<Void> {
        let eventLoop = context.eventLoop
        guard var request = makeRequest(head: head, body: body, context: context) else {
            return write(LocalEndpoints.badRequest(), head: head, close: true, context: context)
        }
        let direct = target == nil && head.uri.hasPrefix("/")
        if let local = LocalEndpoints.response(for: request, engine: engine, localAddress: context.channel.localAddress, direct: direct) {
            return write(local, head: head, close: false, context: context)
        }
        if let h = target?.host, request.host != h { request.host = h }
        // Inside a decrypted tunnel the client was already checked at CONNECT
        if target == nil && !engine.allows(client, userAgent: request.headers["User-Agent"]) {
            return write(ProxyLimits.refusal(ProxyLimits.notAllowed), head: head, close: true, context: context)
        }
        if !client.isLocal && ProxyLimits.isLoopback(request.host) {
            return write(ProxyLimits.refusal("other devices cannot reach this computer's localhost."), head: head, close: true, context: context)
        }

        if !http2 && head.headers[canonicalForm: "upgrade"].contains(where: { $0.lowercased() == "websocket" }) {
            WebSocketBridge.start(context: context, head: head, request: request, engine: engine, client: client,
                                  isSSL: scheme == "https")
            return eventLoop.makeSucceededVoidFuture()
        }

        let recorder = engine.makeRecorder(request: request, client: client, isSSL: scheme == "https")
        let pool = self.pool!
        let engine = self.engine
        let outcome = eventLoop.makeFutureWithTask {
            await engine.process(request, recorder: recorder) { req in
                try await eventLoop.flatSubmit { pool.send(req) }.get()
            }
        }
        return outcome.flatMap { [weak self] result in
            // The app already gave up (closed the connection): say so instead of showing the flow as delivered
            guard let self, let ctx = self.context, ctx.channel.isActive else {
                if case .respond = result { recorder?.fail(Delivery.appStoppedWaiting) }
                return eventLoop.makeSucceededVoidFuture()
            }
            switch result {
            case .respond(let response, let close):
                let done = self.write(response, head: head, close: close, context: ctx)
                done.whenFailure { _ in recorder?.fail(Delivery.appStoppedWaiting) }
                return done
            case .drop:
                ctx.close(promise: nil)
                return eventLoop.makeSucceededVoidFuture()
            }
        }
    }

    private func makeRequest(head: HTTPRequestHead, body: ByteBuffer, context: ChannelHandlerContext) -> RequestData? {
        let headers = head.headers.map { HTTPHeader($0.name, $0.value) }
        let data = Data(body.readableBytesView)
        let method = head.method.rawValue
        if let target {
            var r = RequestData(method: method, scheme: scheme, host: target.host, port: target.port,
                                path: head.uri, headers: headers, body: data)
            if head.version.major == 2 { r.version = "HTTP/2" }
            return r
        }
        if head.uri.hasPrefix("/") {
            // Origin-form request sent straight to the proxy port (cert page, PAC file)
            let hostHeader = head.headers.first(name: "host") ?? "localhost"
            let hp = hostHeader.split(separator: ":")
            return RequestData(method: method, scheme: "http", host: String(hp.first ?? "localhost"),
                               port: hp.count > 1 ? Int(hp[1]) ?? 80 : 80, path: head.uri, headers: headers, body: data)
        }
        guard let c = URLComponents(string: head.uri), let s = c.scheme?.lowercased(), let h = c.host else { return nil }
        var path = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        if let q = c.percentEncodedQuery { path += "?" + q }
        return RequestData(method: method, scheme: s, host: h, port: c.port ?? (s == "https" ? 443 : 80),
                           path: path, headers: headers, body: data)
    }

    private func write(_ response: ResponseData, head: HTTPRequestHead, close: Bool, context: ChannelHandlerContext) -> EventLoopFuture<Void> {
        var headers = HTTPHeaders()
        for h in response.headers where !hopByHop.contains(h.name.lowercased()) && h.name.lowercased() != "content-length" && WireText.isToken(h.name) {
            headers.add(name: h.name, value: WireText.value(h.value))
        }
        let noBody = head.method == .HEAD || response.statusCode == 204 || response.statusCode == 304 || response.statusCode < 200
        if head.method == .HEAD {
            headers.replaceOrAdd(name: "Content-Length", value: WireText.value(response.headers["Content-Length"] ?? "0"))
        } else if !noBody {
            headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.count)")
        }
        let keepAlive = http2 || (head.isKeepAlive && !close)
        if !keepAlive { headers.replaceOrAdd(name: "Connection", value: "close") }
        let status = HTTPResponseStatus(statusCode: response.statusCode, reasonPhrase: WireText.value(response.reason))
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: status, headers: headers))), promise: nil)
        if !noBody && !response.body.isEmpty {
            context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: response.body)))), promise: nil)
        }
        // Trailers only exist for HTTP/2 clients here: HTTP/1.1 responses are sent with Content-Length
        var trailers: HTTPHeaders?
        if http2, let t = response.trailers, !t.isEmpty {
            trailers = HTTPHeaders(t.filter { WireText.isToken($0.name) }.map { ($0.name, WireText.value($0.value)) })
        }
        // The body counts against the shared budget until it has left (a client that reads slowly keeps holding it)
        let size = noBody || finished ? 0 : response.body.count
        ProxyLimits.hold(size, device: device)
        held += size
        let done = context.writeAndFlush(wrapOutboundOut(.end(trailers)))
        // A client that stops reading is dropped: 30 s plus the time 256 KB/s needs for the body
        let channel = context.channel
        let stall = context.eventLoop.scheduleTask(in: .seconds(ProxyLimits.bodyStallTimeout + Int64(size / 262_144))) {
            channel.close(promise: nil)
        }
        done.whenComplete { [weak self] _ in stall.cancel(); self?.giveBack(size) }
        if !keepAlive { done.whenComplete { _ in context.close(promise: nil) } }
        return done
    }
}

let hopByHop: Set<String> = ["connection", "keep-alive", "proxy-connection", "proxy-authorization",
                             "proxy-authenticate", "transfer-encoding", "te", "trailer", "upgrade"]

/// Looks at the first bytes inside a CONNECT tunnel: TLS gets decrypted, plain HTTP parsed, the rest relayed.
final class TunnelSniffer: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    private let engine: ProxyEngine
    private let host: String
    private let port: Int
    private let client: ClientInfo
    private var decided = false
    private var buffered: [ByteBuffer] = []
    private var firstByteTimeout: Scheduled<Void>?

    func handlerAdded(context: ChannelHandlerContext) {
        firstByteTimeout = context.eventLoop.scheduleTask(in: .seconds(ProxyLimits.headerTimeout)) { [weak self] in
            if self?.decided == false { context.close(promise: nil) }
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) { firstByteTimeout?.cancel() }

    init(engine: ProxyEngine, host: String, port: Int, client: ClientInfo) {
        self.engine = engine; self.host = host; self.port = port; self.client = client
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        if decided { buffered.append(buffer); return }
        guard let first = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self) else { return }
        decided = true
        let channel = context.channel
        let isTLS = first == 0x16
        if isTLS && engine.captures(client) && engine.shouldDecrypt(host: host, client: client.address) {
            do {
                let ssl = NIOSSLServerHandler(context: try engine.ca.serverContext(for: host, http2: engine.settings.http2))
                let observer = HandshakeObserver(engine: engine, host: host, port: port, client: client)
                try context.pipeline.syncOperations.addHandler(ssl, position: .after(self))
                try context.pipeline.syncOperations.addHandler(observer, position: .after(ssl))
                try ProxyPipeline.installNegotiated(on: channel, engine: engine, target: (host, port), client: client)
            } catch {
                context.close(promise: nil)
                return
            }
            context.fireChannelRead(data)
            context.pipeline.removeHandler(context: context, promise: nil)
        } else if !isTLS && looksLikeHTTP(buffer) {
            do {
                try ProxyPipeline.installHTTP(on: channel, engine: engine, scheme: "http", target: (host, port), client: client)
            } catch { context.close(promise: nil); return }
            context.fireChannelRead(data)
            context.pipeline.removeHandler(context: context, promise: nil)
        } else {
            buffered.append(buffer)
            startRelay(context: context)
        }
    }

    private func looksLikeHTTP(_ buffer: ByteBuffer) -> Bool {
        guard let s = buffer.getString(at: buffer.readerIndex, length: min(8, buffer.readableBytes)) else { return false }
        return ["GET ", "POST", "PUT ", "HEAD", "DELE", "PATC", "OPTI"].contains { s.hasPrefix($0) }
    }

    /// Opaque relay for traffic Snifix does not decrypt, shown as one tunnel flow.
    private func startRelay(context: ChannelHandlerContext) {
        let channel = context.channel
        channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in }
        let request = RequestData(method: "CONNECT", scheme: "https", host: host, port: port, path: "/", headers: [], body: Data())
        let recorder = engine.makeRecorder(request: request, client: client, isSSL: true)
        recorder?.update { $0.state = .tunnel }
        ClientBootstrap(group: context.eventLoop)
            .connectTimeout(.seconds(15))
            .connect(host: engine.connectAddress(for: host), port: port)
            .whenComplete { [self] result in
                switch result {
                case .failure(let error):
                    recorder?.fail(ProxyErrors.describe(error))
                    channel.close(promise: nil)
                case .success(let upstream):
                    if !client.isLocal && ProxyLimits.isForbidden(for: upstream.remoteAddress, proxyPort: engine.port) {
                        recorder?.fail(UpstreamError.blockedDestination.message)
                        upstream.close(promise: nil)
                        channel.close(promise: nil)
                        return
                    }
                    let toServer = RelayHandler(peer: upstream) { n in recorder?.update { $0.tunnelBytesUp += n } }
                    let toClient = RelayHandler(peer: channel) { n in recorder?.update { $0.tunnelBytesDown += n } }
                    toClient.onClose = { recorder?.update { $0.completedAt = Date() } }
                    _ = try? upstream.pipeline.syncOperations.addHandler(toClient)
                    for b in buffered { toServer.forward(b) }
                    buffered.removeAll()
                    context.pipeline.addHandler(toServer).whenSuccess {
                        context.pipeline.removeHandler(context: context, promise: nil)
                        channel.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in }
                    }
                }
            }
    }
}

final class RelayHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    private let peer: Channel
    private let counter: (Int) -> Void
    var onClose: (() -> Void)?

    init(peer: Channel, counter: @escaping (Int) -> Void) {
        self.peer = peer; self.counter = counter
    }

    func forward(_ buffer: ByteBuffer) {
        counter(buffer.readableBytes)
        peer.writeAndFlush(buffer, promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        forward(unwrapInboundIn(data))
        Backpressure.pauseIfNeeded(reading: context.channel, writingTo: peer)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        Backpressure.resumeIfWritable(context.channel, reading: peer)
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose?()
        peer.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}

/// A fast sender and a slow receiver must not pile data up in Snifix: reading stops while the other side
/// cannot take more, and resumes once it drains.
enum Backpressure {
    static func pauseIfNeeded(reading channel: Channel, writingTo peer: Channel) {
        if !peer.isWritable { channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in } }
    }

    /// Called when `channel` (the peer of the reading side) became writable again.
    static func resumeIfWritable(_ channel: Channel, reading peer: Channel) {
        if channel.isWritable { peer.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in } }
    }
}

/// Reports clients that refuse the Snifix certificate (not installed, or certificate pinning).
final class HandshakeObserver: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny
    private let engine: ProxyEngine
    private let host: String
    private let port: Int
    private let client: ClientInfo
    private var done = false

    init(engine: ProxyEngine, host: String, port: Int, client: ClientInfo) {
        self.engine = engine; self.host = host; self.port = port; self.client = client
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let e = event as? TLSUserEvent, case .handshakeCompleted = e {
            done = true
            engine.markAccepted(client: client.address)
            context.fireUserInboundEventTriggered(event)
            context.pipeline.removeHandler(context: context, promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !done { report("\(error)") }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !done { report("closed") }
        context.fireChannelInactive()
    }

    private func report(_ detail: String) {
        guard !done else { return }
        done = true
        let (neverAccepted, hosts) = engine.markRejected(host: host, client: client)
        let request = RequestData(method: "CONNECT", scheme: "https", host: host, port: port, path: "/", headers: [], body: Data())
        let recorder = engine.makeRecorder(request: request, client: client, isSSL: true)
        let bypass = engine.settings.autoBypassPinned ? " Connections to this host are tunneled without decryption for now." : ""
        if neverAccepted && hosts >= 2 {
            recorder?.fail("The device does not trust the Snifix certificate. On iPhone: Settings → General → About → Certificate Trust Settings → turn on Snifix CA. On Android the app must allow user certificates.\(bypass)")
        } else if neverAccepted {
            recorder?.fail("The client rejected the Snifix certificate: it is not installed or not trusted on the device, or the app pins certificates.\(bypass)")
        } else {
            recorder?.fail("The client rejected the Snifix certificate although it trusts it for other hosts — the app pins certificates.\(bypass)")
        }
    }
}
