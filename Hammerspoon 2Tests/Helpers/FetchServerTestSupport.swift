//
//  FetchServerTestSupport.swift
//  Hammerspoon 2Tests
//
//  Fork-only. What the hs.httpserver.serve() and hs.http.request() tests share: a harness with
//  the globals a real context has, a server on a free loopback port, and two clients. Nothing
//  here talks to anything but this Mac.
//

import Foundation
import JavaScriptCore
import JavaScriptCoreExtras
import Network
import Testing
@testable import Hammerspoon_2

@MainActor
enum FetchServerTestSupport {
    enum Failure: Error, CustomStringConvertible {
        case notStarted(String)
        case noFreePort
        case notHTTP

        var description: String {
            switch self {
            case .notStarted(let reason): return "hs.httpserver.serve() did not start a server: \(reason)"
            case .noFreePort: return "No free port was found for a test server"
            case .notHTTP: return "The reply was not an HTTP response"
            }
        }
    }

    // MARK: - Harness and server

    /// A harness with hs.httpserver and hs.timer loaded, and the fetch globals (`Response`,
    /// `Headers` and the rest) that JSEngine installs in every real context.
    static func makeHarness() throws -> JSTestHarness {
        let harness = JSTestHarness()
        try harness.context.install([.fetch(session: .shared)])
        harness.loadModule(HSHTTPServerModule.self, as: "httpserver")
        harness.loadModule(HSTimerModule.self, as: "timer")
        return harness
    }

    /// Runs `var <name> = hs.httpserver.serve({ port, <options> fetch: <handler> })` on a free
    /// port, and waits until it's listening.
    ///
    /// The port is a random one between 20000 and 40000, so never one the running app uses
    /// (43760 to 43762). If it turns out to be taken, another is tried.
    /// - Parameters:
    ///   - name: The global variable to put the server in
    ///   - options: More options, as JavaScript source ending in a comma, e.g. `"hostname: '0.0.0.0',"`
    ///   - handler: The `fetch` function, as JavaScript source
    static func serve(_ harness: JSTestHarness, as name: String = "server", options: String = "",
                      handler: String) async throws -> (server: HSFetchServer, port: UInt16) {
        for _ in 0..<10 {
            let port = UInt16.random(in: 20000..<40000)
            harness.eval("var \(name) = hs.httpserver.serve({ port: \(port), \(options) fetch: \(handler) })")
            guard !harness.hasException,
                  let server = harness.evalValue(name)?.toObjectOf(HSFetchServer.self) as? HSFetchServer else {
                throw Failure.notStarted(harness.exceptionMessage ?? "no server was returned")
            }
            // Until it's listening, or has stopped itself because the port was taken
            for _ in 0..<500 {
                guard let transport = server.transportForTesting else { break }
                if transport.listeningPortForTesting == port {
                    return (server, port)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            server.stop()
        }
        throw Failure.noFreePort
    }

    // MARK: - URLSession client

    /// Connects straight to the server: this Mac may have a system proxy set
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesSOCKSEnable as String: 0,
        ]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // A request the server never answers fails the test, well before the test plan's limit
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration)
    }()

    struct Reply {
        let response: HTTPURLResponse
        let data: Data

        var status: Int { response.statusCode }
        var body: String { String(decoding: data, as: UTF8.self) }

        func header(_ name: String) -> String? {
            response.value(forHTTPHeaderField: name)
        }
    }

    static func request(_ url: String, method: String = "GET", headers: [String: String] = [:],
                        body: Data? = nil) async throws -> Reply {
        var request = URLRequest(url: try #require(URL(string: url)))
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw Failure.notHTTP }
        return Reply(response: response, data: data)
    }

    /// Whether a request to `url` fails because nothing accepts the connection
    static func isRefused(_ url: String) async -> Bool {
        do {
            _ = try await request(url)
            return false
        } catch let error as URLError {
            return error.code == .cannotConnectToHost
        } catch {
            return false
        }
    }

    /// Waits, for up to five seconds, until a request to `url` is refused
    static func becomesRefused(_ url: String) async -> Bool {
        for _ in 0..<50 {
            if await isRefused(url) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// This Mac's IPv4 addresses other than loopback, as `ifconfig` lists them
    static func nonLoopbackAddresses() throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        process.arguments = ["-a", "inet"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var addresses: [String] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            // "	inet 192.0.2.7 netmask 0xffffff00 broadcast 192.0.2.255"
            let words = line.split(separator: " ")
            guard words.count >= 2, words[0].hasSuffix("inet") else { continue }
            let address = String(words[1])
            if !address.hasPrefix("127.") {
                addresses.append(address)
            }
        }
        return addresses
    }
}

// MARK: - Raw TCP client

/// An HTTP client over a bare TCP connection, so that the tests can see what URLSession hides:
/// whether a connection is reused, what order pipelined responses come back in, and when the
/// server closes.
@MainActor
final class RawHTTPClient {
    struct Response {
        let status: Int
        /// The status line and headers
        let head: String
        let body: String

        func header(_ name: String) -> String? {
            let prefix = name.lowercased() + ":"
            return head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix(prefix) }
                .map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
        }
    }

    enum Failure: Error { case unexpectedEOF, invalidResponse(String), closedByTheTest }

    private let connection: NWConnection
    private var buffered = Data()
    private var ended = false
    private var closed = false

    init(port: UInt16) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error), .waiting(let error):
                    connection.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    connection.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: .main)
        }
    }

    func close() {
        closed = true
        connection.cancel()
    }

    func send(_ bytes: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func send(_ text: String) async throws {
        try await send(Data(text.utf8))
    }

    private func receive() async throws {
        guard !ended else { throw Failure.unexpectedEOF }
        let (data, complete): (Data?, Bool) = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, complete))
                }
            }
        }
        // A read that ends because the test gave up and closed the connection says nothing about
        // the server, and must not be taken for the server closing it
        guard !closed else { throw Failure.closedByTheTest }
        if let data {
            buffered.append(data)
        }
        ended = complete
    }

    /// The next response on the connection, whatever its status
    func response() async throws -> Response {
        let separator = Data("\r\n\r\n".utf8)
        var headEnd = buffered.range(of: separator)
        while headEnd == nil {
            try await receive()
            headEnd = buffered.range(of: separator)
        }
        guard let headEnd else { throw Failure.unexpectedEOF }
        let head = String(decoding: buffered[..<headEnd.lowerBound], as: UTF8.self)
        let statusLine = head.components(separatedBy: "\r\n").first ?? ""
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "HTTP/1.1", let status = Int(parts[1]) else {
            throw Failure.invalidResponse(statusLine)
        }
        let parsed = Response(status: status, head: head, body: "")
        guard let length = parsed.header("content-length").flatMap({ Int($0) }) else {
            throw Failure.invalidResponse("no Content-Length in: \(head)")
        }
        let headBytes = buffered.distance(from: buffered.startIndex, to: headEnd.upperBound)
        while buffered.count < headBytes + length {
            try await receive()
        }
        let body = String(decoding: buffered.dropFirst(headBytes).prefix(length), as: UTF8.self)
        buffered = Data(buffered.dropFirst(headBytes + length))
        return Response(status: status, head: head, body: body)
    }

    /// The body of the next response, which must have status 200
    func body() async throws -> String {
        let response = try await response()
        guard response.status == 200 else { throw Failure.invalidResponse(response.head) }
        return response.body
    }

    /// Waits for the server to close the connection, having sent nothing more
    func expectGracefulEOF(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        while !ended {
            try await receive()
        }
        #expect(buffered.isEmpty, "Unexpected bytes after the last response", sourceLocation: sourceLocation)
    }
}
