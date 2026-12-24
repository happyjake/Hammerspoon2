//
//  FetchServerTransport.swift
//  Hammerspoon 2
//
//  Fork-only. The network side of hs.httpserver.serve(): one listener, bound to the address it
//  was asked for, and its connections, with HTTP/1.1 keep-alive.
//
//  Everything here runs on the transport's own serial queue, never on the main actor, so a busy
//  script delays the answers but not the reading and writing. That is why these types are
//  `nonisolated` and `@unchecked Sendable`: their mutable state is only touched on that queue.
//  A parsed request leaves through `onRequest`, and its answer comes back through the closure
//  passed with it, which may be called from any thread.
//

import Foundation
import Network

nonisolated final class FetchServerTransport: @unchecked Sendable {
    /// Sends the bytes of a response. Safe to call from any thread.
    typealias Respond = @Sendable (Data) -> Void
    /// Receives a parsed request, the address it came from, and how to answer it. Called on the
    /// transport's queue.
    typealias RequestHandler = @Sendable (FetchServerRequest, String, @escaping Respond) -> Void

    private let listener: NWListener
    private let queue = DispatchQueue(label: "net.tenshu.Hammerspoon-2.httpserver.serve", qos: .userInitiated)
    private let maxBodyBytes: Int
    private let onRequest: RequestHandler
    private let onFailure: @Sendable (String) -> Void

    // Touched only on `queue`
    private var connections: [ObjectIdentifier: FetchServerConnection] = [:]
    private var idleTimeout: TimeInterval
    private var isReady = false
    private var isStopped = false

    /// - Parameters:
    ///   - address: The IP address to listen on. `0.0.0.0` listens on every interface.
    ///   - port: The port to listen on. 0 lets the system choose one.
    ///   - maxBodyBytes: The largest request body accepted. A larger one is answered with 413.
    ///   - idleTimeout: How long a connection is kept open between requests, in seconds
    ///   - onRequest: Called on the transport's queue with each request
    ///   - onFailure: Called on the transport's queue if the listener fails, e.g. because the
    ///     port is taken. The system reports that after `start()`, not from this initialiser.
    init(address: String, port: UInt16, maxBodyBytes: Int, idleTimeout: TimeInterval = 60,
         onRequest: @escaping RequestHandler, onFailure: @escaping @Sendable (String) -> Void) throws {
        self.maxBodyBytes = maxBodyBytes
        self.idleTimeout = idleTimeout
        self.onRequest = onRequest
        self.onFailure = onFailure

        let port = NWEndpoint.Port(rawValue: port) ?? .any
        let parameters = NWParameters.tcp
        if address == "0.0.0.0" {
            listener = try NWListener(using: parameters, on: port)
        } else {
            // Listens on this address only. The port travels in requiredLocalEndpoint: passing
            // it through `on:` as well is rejected with EINVAL.
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: port)
            listener = try NWListener(using: parameters)
        }
    }

    func start() {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.isReady = true
            case .failed(let error):
                self?.isReady = false
                self?.onFailure("\(error)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }
        listener.start(queue: queue)
    }

    /// Stops listening and closes every connection. Safe to call more than once.
    func stop() {
        queue.async {
            guard !self.isStopped else { return }
            self.isStopped = true
            self.isReady = false
            self.listener.cancel()
            for connection in self.connections.values {
                connection.close()
            }
            self.connections.removeAll()
        }
    }

    // MARK: - Connections (on `queue`)

    private func accept(_ connection: NWConnection) {
        guard !isStopped else {
            connection.cancel()
            return
        }
        let accepted = FetchServerConnection(connection: connection, transport: self, queue: queue,
                                             maxBodyBytes: maxBodyBytes, idleTimeout: idleTimeout)
        #if DEBUG
        accepted.willSendFinalMessageForTesting = gracefulCloseObserverForTesting
        #endif
        connections[ObjectIdentifier(accepted)] = accepted
        accepted.start()
    }

    fileprivate func connectionDidClose(_ connection: FetchServerConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
    }

    fileprivate func dispatch(_ request: FetchServerRequest, from remoteAddress: String, respond: @escaping Respond) {
        onRequest(request, remoteAddress, respond)
    }

    // MARK: - Test hooks

    #if DEBUG
    // For the tests, which watch connections come and go. Not reachable from JavaScript.
    private var gracefulCloseObserverForTesting: (@Sendable (NWConnection) -> Void)?

    var connectionCountForTesting: Int { queue.sync { connections.count } }

    /// The port being listened on, once the listener is ready
    var listeningPortForTesting: UInt16? { queue.sync { isReady ? listener.port?.rawValue : nil } }

    /// Changes how long connections accepted from now on are kept open between requests
    func setIdleTimeoutForTesting(_ timeout: TimeInterval) {
        queue.sync { idleTimeout = timeout }
    }

    /// Calls `observer` on the transport's queue when an idle connection is about to be closed
    func observeGracefulCloseForTesting(_ observer: @escaping @Sendable (NWConnection) -> Void) {
        queue.sync { gracefulCloseObserverForTesting = observer }
    }
    #endif
}

// MARK: - Connection

/// One accepted connection. Reads requests one at a time, hands each to the transport, and
/// writes the answer before it reads the next.
nonisolated final class FetchServerConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let parser: FetchServerParser
    private weak var transport: FetchServerTransport?
    private let remoteAddress: String
    private let idleTimeout: TimeInterval

    private enum Phase { case reading, responding, idle, closing }
    private var phase: Phase = .reading
    private var inputEnded = false
    private var idleTimer: DispatchSourceTimer?
    private var timerGeneration: UInt64 = 0

    #if DEBUG
    var willSendFinalMessageForTesting: (@Sendable (NWConnection) -> Void)?
    #endif

    init(connection: NWConnection, transport: FetchServerTransport, queue: DispatchQueue,
         maxBodyBytes: Int, idleTimeout: TimeInterval) {
        self.connection = connection
        self.transport = transport
        self.queue = queue
        self.parser = FetchServerParser(maxBodyBytes: maxBodyBytes)
        self.idleTimeout = idleTimeout
        self.remoteAddress = Self.describe(connection.endpoint)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receive()
            case .failed, .cancelled:
                self?.cleanup()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func close() {
        if phase != .closing {
            phase = .closing
            cancelIdleTimer()
            parser.reset()
        }
        // Cancels even while the final message of a graceful close is still being sent: the
        // transport may let go of this connection before that send completes and cancels.
        connection.cancel()
    }

    private func cleanup() {
        phase = .closing
        cancelIdleTimer()
        parser.reset()
        transport?.connectionDidClose(self)
    }

    // MARK: - Idle expiry

    private func cancelIdleTimer() {
        timerGeneration &+= 1
        idleTimer?.cancel()
        idleTimer = nil
    }

    // Only the time between a finished response and the next request counts. Reading a request,
    // waiting for the handler and writing a response never expire.
    private func armIdleTimer() {
        cancelIdleTimer()
        guard phase == .idle else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let generation = timerGeneration
        timer.schedule(deadline: .now() + idleTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, self.phase == .idle, self.timerGeneration == generation else { return }
            self.phase = .closing
            self.cancelIdleTimer()
            self.parser.reset()
            #if DEBUG
            self.willSendFinalMessageForTesting?(self.connection)
            #endif
            // A final message sends FIN after every response byte. The connection is cancelled
            // only once Network.framework has processed that.
            self.connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                 completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
            })
        }
        idleTimer = timer
        timer.resume()
    }

    // MARK: - Receive

    private func receive() {
        guard phase == .reading || phase == .idle else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.phase != .closing else { return }
            if error != nil {
                self.close()
                return
            }
            self.inputEnded = isComplete
            if let data, !data.isEmpty {
                self.cancelIdleTimer()
                self.phase = .reading
                self.parser.append(data)
                self.handleParsedRequest()
            }
            guard self.phase == .reading || self.phase == .idle else { return }
            if isComplete {
                self.close()
                return
            }
            self.receive()
        }
    }

    private func handleParsedRequest() {
        if case .error(let status, let message) = parser.state {
            phase = .responding
            let response = FetchServerResponse.plainText(status: status, body: "\(status) \(message)", closing: true)
            connection.send(content: response, completion: .contentProcessed { [weak self] _ in
                self?.close()
            })
            return
        }
        guard let request = parser.takeIfComplete() else { return }
        phase = .responding

        let keepAlive = Self.shouldKeepAlive(version: request.httpVersion, connectionHeader: request.header("connection"))
        let queue = self.queue
        transport?.dispatch(request, from: remoteAddress) { [weak self] response in
            queue.async { [weak self] in
                self?.send(response, keepAlive: keepAlive)
            }
        }
    }

    private static func shouldKeepAlive(version: String, connectionHeader: String?) -> Bool {
        let connection = connectionHeader?.lowercased() ?? ""
        if version == "HTTP/1.0" {
            return connection.contains("keep-alive")
        }
        return !connection.contains("close")
    }

    // MARK: - Send

    private func send(_ response: Data, keepAlive: Bool) {
        guard phase == .responding else { return }
        connection.send(content: response, completion: .contentProcessed { [weak self] error in
            guard let self, self.phase == .responding else { return }
            if error != nil || !keepAlive {
                self.close()
                return
            }

            if self.parser.hasBufferedBytes {
                // The next request has already arrived (pipelining). It was neither read nor
                // handled until this response had been written.
                self.phase = .reading
                self.parser.append(Data())
                self.handleParsedRequest()
                guard self.phase == .reading else { return }
            } else {
                self.phase = .idle
                self.armIdleTimer()
            }
            if self.inputEnded {
                self.close()
                return
            }
            self.receive()
        })
    }

    private static func describe(_ endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "\(endpoint)" }
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return "\(address)"
        case .name(let name, _): return name
        @unknown default: return "\(host)"
        }
    }
}

// MARK: - Response bytes

/// Builds the bytes of an HTTP/1.1 response
nonisolated enum FetchServerResponse {
    /// - Parameters:
    ///   - status: The status code
    ///   - statusText: The reason phrase. The standard one for `status` is used if this is empty.
    ///   - headers: The headers. `Content-Length` is always set from `body`, and `Date` is added
    ///     if it's missing. A header that would break the framing is left out.
    ///   - body: The body
    static func serialize(status: Int, statusText: String, headers: [(name: String, value: String)], body: Data) -> Data {
        let reason = isSafe(statusText) && !statusText.isEmpty ? statusText : reasonPhrase(for: status)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        var hasDate = false
        for (name, value) in headers {
            let lowercased = name.lowercased()
            // The length is the body's, whatever the handler said, and nothing is sent chunked
            guard lowercased != "content-length", lowercased != "transfer-encoding" else { continue }
            guard !name.isEmpty, isSafe(name), isSafe(value), !name.contains(":"), !name.contains(" ") else { continue }
            if lowercased == "date" {
                hasDate = true
            }
            head += "\(titleCased(name)): \(value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        if !hasDate {
            head += "Date: \(httpDate())\r\n"
        }
        head += "\r\n"
        var bytes = Data(head.utf8)
        bytes.append(body)
        return bytes
    }

    /// A plain text response, as sent for a request that could not be parsed or handled
    /// - Parameter closing: Whether to tell the client that the connection is closed after it
    static func plainText(status: Int, body: String, closing: Bool = false) -> Data {
        var headers = [(name: "content-type", value: "text/plain;charset=UTF-8")]
        if closing {
            headers.append((name: "connection", value: "close"))
        }
        return serialize(status: status, statusText: "", headers: headers, body: Data(body.utf8))
    }

    /// Whether text can go in the head of a response without ending a line of it
    private static func isSafe(_ text: String) -> Bool {
        !text.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }

    private static func titleCased(_ name: String) -> String {
        name.split(separator: "-", omittingEmptySubsequences: false)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: "-")
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    private static func httpDate() -> String {
        httpDateFormatter.string(from: Date())
    }

    private static let reasonPhrases: [Int: String] = [
        100: "Continue", 200: "OK", 201: "Created", 202: "Accepted", 204: "No Content",
        301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified",
        307: "Temporary Redirect", 308: "Permanent Redirect",
        400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 408: "Request Timeout", 409: "Conflict", 413: "Payload Too Large",
        415: "Unsupported Media Type", 429: "Too Many Requests", 431: "Request Header Fields Too Large",
        500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway",
        503: "Service Unavailable", 505: "HTTP Version Not Supported",
    ]

    private static func reasonPhrase(for status: Int) -> String {
        reasonPhrases[status] ?? ""
    }
}
