//
//  HSFetchServerTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. hs.httpserver.serve(), through real connections: each test starts a server from
//  JavaScript on a free loopback port, and requests it with URLSession, or over a bare TCP
//  connection where the test is about the connection itself.
//

import Testing
import Foundation
import JavaScriptCore
import Network
import Synchronization
@testable import Hammerspoon_2

@Suite("hs.httpserver.serve tests", .serialized)
@MainActor
struct HSFetchServerTests {
    private typealias Support = FetchServerTestSupport

    init() async {
        await JSTestHarness.drainMainActorQueue()
    }

    private func json(_ reply: Support.Reply) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: reply.data) as? [String: Any])
    }

    // MARK: - What a handler returns

    @Test("A handler's new Response(...) is sent with its status, headers and body")
    func testNewResponse() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => request.pathname === '/empty'
                ? new Response(null, { status: 204 })
                : new Response('hello ' + request.pathname, { status: 201, headers: { 'X-Answer': 'forty-two' } })
            """)

        let reply = try await Support.request("http://127.0.0.1:\(port)/world")
        #expect(reply.status == 201)
        #expect(reply.body == "hello /world")
        #expect(reply.header("X-Answer") == "forty-two")
        #expect(reply.header("Content-Type") == "text/plain; charset=UTF-8")
        #expect(reply.header("Content-Length") == "12")
        #expect(reply.header("Date") != nil)

        let empty = try await Support.request("http://127.0.0.1:\(port)/empty")
        #expect(empty.status == 204)
        #expect(empty.data.isEmpty)
        #expect(empty.header("Content-Type") == nil)
        #expect(!harness.hasException)
    }

    @Test("A handler's Response.json(...) is sent as JSON, with the status it was given")
    func testResponseJSON() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => request.pathname === '/default'
                ? Response.json({ ok: true })
                : Response.json({ error: 'nope', path: request.pathname }, { status: 403 })
            """)

        let refused = try await Support.request("http://127.0.0.1:\(port)/secret")
        #expect(refused.status == 403)
        #expect(refused.header("Content-Type") == "application/json")
        let payload = try json(refused)
        #expect(payload["error"] as? String == "nope")
        #expect(payload["path"] as? String == "/secret")

        let plain = try await Support.request("http://127.0.0.1:\(port)/default")
        #expect(plain.status == 200)
        #expect(plain.body == #"{"ok":true}"#)
        #expect(!harness.hasException)
    }

    @Test("An async handler, or one that returns a Promise, is answered when it settles")
    func testAsyncHandler() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => {
                if (request.pathname === '/promise') {
                    return new Promise((resolve) => hs.timer.doAfter(0.1, () => resolve(Response.json({ promised: true }))))
                }
                return (async () => {
                    const body = await request.text()
                    await new Promise((resolve) => hs.timer.doAfter(0.1, resolve))
                    return new Response('late ' + body, { status: 202 })
                })()
            }
            """)

        let late = try await Support.request("http://127.0.0.1:\(port)/async", method: "POST", body: Data("payload".utf8))
        #expect(late.status == 202)
        #expect(late.body == "late payload")

        let promised = try await Support.request("http://127.0.0.1:\(port)/promise")
        #expect(promised.status == 200)
        #expect(promised.body == #"{"promised":true}"#)
        #expect(!harness.hasException)
    }

    // MARK: - What a handler is given

    @Test("The request has the method, path, query, sender, headers and body")
    func testRequestFields() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: """
            async (request) => {
                const body = await request.text()
                let second
                try { await request.text(); second = 'read twice' } catch (error) { second = error.name }
                return Response.json({
                    method: request.method,
                    pathname: request.pathname,
                    search: request.search,
                    remoteAddress: request.remoteAddress,
                    custom: request.headers.get('x-custom'),
                    customInAnotherCase: request.headers.get('X-CUSTOM'),
                    missing: request.headers.get('x-missing'),
                    host: request.headers.get('host'),
                    body, second,
                })
            }
            """)

        let text = "héllo 世界 🎉"
        let reply = try await Support.request("http://127.0.0.1:\(port)/some/path?a=1&b=two%20words", method: "POST",
                                              headers: ["X-Custom": "yes"], body: Data(text.utf8))
        #expect(reply.status == 200)
        let seen = try json(reply)
        #expect(seen["method"] as? String == "POST")
        #expect(seen["pathname"] as? String == "/some/path")
        #expect(seen["search"] as? String == "a=1&b=two%20words")
        #expect(seen["remoteAddress"] as? String == "127.0.0.1")
        #expect(seen["custom"] as? String == "yes")
        #expect(seen["customInAnotherCase"] as? String == "yes")
        #expect(seen["missing"] is NSNull)
        #expect(seen["host"] as? String == "127.0.0.1:\(port)")
        #expect(seen["body"] as? String == text)
        #expect(seen["second"] as? String == "TypeError")

        let bare = try json(try await Support.request("http://127.0.0.1:\(port)/"))
        #expect(bare["method"] as? String == "GET")
        #expect(bare["pathname"] as? String == "/")
        #expect(bare["search"] as? String == "")
        #expect(bare["body"] as? String == "")
        #expect(!harness.hasException)
    }

    @Test("A body that is not ASCII is sent as UTF-8, with its length in bytes")
    func testNonASCIIBody() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: "() => new Response('héllo 世界 🎉')")

        let reply = try await Support.request("http://127.0.0.1:\(port)/")
        #expect(reply.body == "héllo 世界 🎉")
        #expect(reply.header("Content-Length") == "\(Data("héllo 世界 🎉".utf8).count)")
    }

    // MARK: - Handlers that fail

    @Test("A handler that throws is answered with 500, and the server goes on serving")
    func testThrowingHandler() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => {
                if (request.pathname === '/throw') throw new Error('boom')
                return new Response('fine')
            }
            """)

        let thrown = try await Support.request("http://127.0.0.1:\(port)/throw")
        #expect(thrown.status == 500)
        #expect(thrown.body == "fetch threw")

        let after = try await Support.request("http://127.0.0.1:\(port)/")
        #expect(after.status == 200)
        #expect(after.body == "fine")
    }

    @Test("A handler that returns something other than a Response is answered with 500", arguments: [
        ("undefined", "fetch returned no Response"),
        ("null", "fetch returned no Response"),
        ("'text'", "fetch returned non-Response"),
        ("42", "fetch returned non-Response"),
        ("({ status: 200 })", "fetch returned non-Response"),
        ("Promise.resolve(undefined)", "fetch returned no Response"),
        ("Promise.reject(new Error('no'))", "fetch rejected"),
        ("(async () => { throw new Error('later') })()", "fetch rejected"),
        ("({ status: 99, text: () => 'x' })", "fetch returned a Response with an invalid status"),
        ("Response.error()", "fetch returned a Response with an invalid status"),
        ("({ status: 200, text: () => Promise.reject(new Error('gone')) })", "fetch returned a Response whose body could not be read"),
        ("({ status: 200, text: () => { throw new Error('gone') } })", "fetch returned a Response that could not be read"),
    ])
    func testNonResponse(answer: String, expected: String) async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => request.pathname === '/good' ? new Response('good') : \(answer)
            """)

        // The request would time out, and throw here, if the server never answered
        let reply = try await Support.request("http://127.0.0.1:\(port)/bad")
        #expect(reply.status == 500)
        #expect(reply.body == expected)

        let good = try await Support.request("http://127.0.0.1:\(port)/good")
        #expect(good.status == 200)
        #expect(good.body == "good")
    }

    @Test("A Response whose body the handler has already read is answered with 500")
    func testUsedResponse() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, handler: """
            async () => {
                const response = new Response('read already')
                await response.text()
                return response
            }
            """)

        let reply = try await Support.request("http://127.0.0.1:\(port)/")
        #expect(reply.status == 500)
    }

    @Test("Serving adds nothing to the global scope, and leaves Response and Headers as they were")
    func testNoGlobalsAdded() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        harness.eval("""
            var globalsBefore = Object.getOwnPropertyNames(globalThis).sort().join();
            var responseBefore = Response, headersBefore = Headers;
            """)
        let (_, port) = try await Support.serve(harness, handler: "() => new Response('ok')")
        #expect(try await Support.request("http://127.0.0.1:\(port)/").body == "ok")

        // `server` is the variable the server was put in
        #expect(harness.evalString("""
            Object.getOwnPropertyNames(globalThis).filter((name) => !globalsBefore.split(',').includes(name)).join()
            """) == "server")
        harness.expectTrue("Response === responseBefore && Headers === headersBefore")
        harness.expectTrue("new Response('x') instanceof responseBefore")
    }

    // MARK: - Where it listens

    @Test("A server on 127.0.0.1 cannot be reached through this Mac's other addresses")
    func testLoopbackBinding() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, loopbackPort) = try await Support.serve(harness, as: "loopback", options: "hostname: '127.0.0.1',",
                                                        handler: "() => new Response('loopback')")
        let (_, defaultPort) = try await Support.serve(harness, as: "byDefault", handler: "() => new Response('default')")
        let (_, everywherePort) = try await Support.serve(harness, as: "everywhere", options: "hostname: '0.0.0.0',",
                                                          handler: "() => new Response('everywhere')")

        // The address to try: one of this Mac's own, through which the server on every
        // interface does answer. Without that, a refusal below would prove nothing.
        var reachable: String?
        for address in try Support.nonLoopbackAddresses() {
            if let reply = try? await Support.request("http://\(address):\(everywherePort)/"), reply.body == "everywhere" {
                reachable = address
                break
            }
        }
        let address = try #require(reachable, "This Mac has no address besides loopback that a server on 0.0.0.0 answers on, so the binding cannot be tested")

        #expect(try await Support.request("http://127.0.0.1:\(loopbackPort)/").body == "loopback")
        #expect(try await Support.request("http://127.0.0.1:\(defaultPort)/").body == "default")
        #expect(try await Support.request("http://127.0.0.1:\(everywherePort)/").body == "everywhere")

        #expect(await Support.isRefused("http://\(address):\(loopbackPort)/"), "The server on 127.0.0.1 answered on \(address)")
        #expect(await Support.isRefused("http://\(address):\(defaultPort)/"), "The server with no hostname answered on \(address)")
    }

    @Test("serve() refuses options it cannot use")
    func testServeValidation() throws {
        let harness = try Support.makeHarness()
        harness.eval("""
            var handler = () => new Response('ok');
            var refused = [
                [undefined, 'options object required'],
                ['text', 'options object required'],
                [{ fetch: handler }, "'port' is required"],
                [{ port: 0, fetch: handler }, "'port' must be 1..65535"],
                [{ port: 65536, fetch: handler }, "'port' must be 1..65535"],
                [{ port: 20000.5, fetch: handler }, "'port' must be 1..65535"],
                [{ port: 'http', fetch: handler }, "'port' must be 1..65535"],
                [{ port: 20000 }, "'fetch' callback required"],
                [{ port: 20000, fetch: 'handler' }, "'fetch' callback required"],
                [{ port: 20000, hostname: 'example.com', fetch: handler }, "'hostname' must be an IP address"],
            ].map(([options, expected]) => {
                try {
                    const server = hs.httpserver.serve(options);
                    if (server) server.stop();
                    return 'no error';
                } catch (error) {
                    return error.message.includes('hs.httpserver.serve: ' + expected) ? 'refused' : error.message;
                }
            });
            """)
        #expect(harness.evalString("refused.join()") == Array(repeating: "refused", count: 10).joined(separator: ","))
        #expect(harness.evalString("typeof hs.httpserver.create") == "function")
    }

    @Test("A request body larger than maxBodyBytes is answered with 413")
    func testMaxBodyBytes() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, options: "maxBodyBytes: 16,",
                                                handler: "async (request) => new Response(String((await request.text()).length))")

        let fits = try await Support.request("http://127.0.0.1:\(port)/", method: "POST", body: Data(repeating: 120, count: 16))
        #expect(fits.status == 200)
        #expect(fits.body == "16")

        // Refused on its length alone, so the body is never sent here: a server that closes with
        // bytes unread resets the connection, and the client may then never see the 413.
        try await withClient(port: port) { client in
            try await client.send("POST / HTTP/1.1\r\nContent-Length: 17\r\n\r\n")
            let response = try await client.response()
            #expect(response.status == 413)
            #expect(response.header("Connection") == "close")
            try await client.expectGracefulEOF()
        }
    }

    // MARK: - Stopping

    @Test("stop() stops listening, and can be called again")
    func testStop() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (server, port) = try await Support.serve(harness, handler: "() => new Response('up')")
        #expect(try await Support.request("http://127.0.0.1:\(port)/").body == "up")
        #expect(harness.evalString("String(server)") == "<HSFetchServer: 127.0.0.1:\(port), listening>")

        harness.eval("server.stop(); server.stop()")
        #expect(!harness.hasException)
        #expect(harness.evalString("String(server)") == "<HSFetchServer: 127.0.0.1:\(port), stopped>")
        #expect(server.transportForTesting == nil)
        #expect(await Support.becomesRefused("http://127.0.0.1:\(port)/"), "The server still accepts connections after stop()")
    }

    @Test("Module shutdown stops every server, and serve() then refuses to start another")
    func testModuleShutdown() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (server, port) = try await Support.serve(harness, handler: "() => new Response('up')")
        #expect(try await Support.request("http://127.0.0.1:\(port)/").body == "up")

        let module = try #require(harness.evalValue("hs.httpserver")?.toObjectOf(HSHTTPServerModule.self) as? HSHTTPServerModule)
        module.shutdown()
        #expect(server.transportForTesting == nil)
        #expect(await Support.becomesRefused("http://127.0.0.1:\(port)/"), "The server still accepts connections after shutdown")

        harness.eval("""
            var afterShutdown;
            try { hs.httpserver.serve({ port: \(port), fetch: () => new Response('late') }); afterShutdown = 'started' }
            catch (error) { afterShutdown = error.message }
            """)
        #expect(harness.evalString("afterShutdown") == "hs.httpserver.serve: the module has been shut down")
        #expect(await Support.isRefused("http://127.0.0.1:\(port)/"))
    }

    @Test("A server on a port that is taken stops itself, and the one that has the port goes on")
    func testPortTaken() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await Support.serve(harness, as: "first", handler: "() => new Response('first')")

        harness.eval("var second = hs.httpserver.serve({ port: \(port), fetch: () => new Response('second') })")
        #expect(!harness.hasException, "serve() reports a taken port later, not by throwing")
        let second = try #require(harness.evalValue("second")?.toObjectOf(HSFetchServer.self) as? HSFetchServer)
        #expect(await harness.waitForAsync(timeout: 5) { second.transportForTesting == nil }, "The second server is still up")
        #expect(harness.evalString("String(second)") == "<HSFetchServer: 127.0.0.1:\(port), stopped>")
        #expect(try await Support.request("http://127.0.0.1:\(port)/").body == "first")
    }

    // MARK: - Connections

    /// A client that is closed if the test takes too long, so a failure cannot hang the run
    private func withClient(port: UInt16, _ body: (RawHTTPClient) async throws -> Void) async throws {
        let client = RawHTTPClient(port: port)
        let watchdog = Task { @MainActor in
            try await Task.sleep(for: .seconds(20))
            client.close()
        }
        defer {
            watchdog.cancel()
            client.close()
        }
        try await client.connect()
        try await body(client)
    }

    private func expectNoConnections(_ transport: FetchServerTransport, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<300 where transport.connectionCountForTesting != 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(transport.connectionCountForTesting == 0, sourceLocation: sourceLocation)
    }

    /// A server that echoes the path, whose connections expire after `idleTimeout` seconds
    private func serveForConnections(_ harness: JSTestHarness, idleTimeout: Double,
                                     handler: String = "(request) => new Response(request.pathname)") async throws
        -> (transport: FetchServerTransport, port: UInt16) {
        let (server, port) = try await Support.serve(harness, handler: handler)
        let transport = try #require(server.transportForTesting)
        transport.setIdleTimeoutForTesting(idleTimeout)
        return (transport, port)
    }

    @Test("A connection is reused for the next request, then closed once it has been idle")
    func testReuseThenIdleExpiry() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (transport, port) = try await serveForConnections(harness, idleTimeout: 0.5)

        try await withClient(port: port) { client in
            try await client.send("GET /first HTTP/1.1\r\n\r\n")
            #expect(try await client.body() == "/first")
            try await Task.sleep(for: .milliseconds(50))
            try await client.send("GET /second HTTP/1.1\r\n\r\n")
            #expect(try await client.body() == "/second")
            #expect(transport.connectionCountForTesting == 1)

            let start = ContinuousClock.now
            try await client.expectGracefulEOF()
            #expect(start.duration(to: .now) >= .milliseconds(300), "The connection was closed before it had been idle")
        }
        await expectNoConnections(transport)
    }

    @Test("Stopping while an idle connection is being closed still cancels the connection")
    func testStopDuringGracefulClose() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (transport, port) = try await serveForConnections(harness, idleTimeout: 0.1)

        let cancelled = Mutex(false)
        let observed = Mutex<NWConnection?>(nil)
        defer { observed.withLock { $0?.cancel() } }
        transport.observeGracefulCloseForTesting { [weak transport] connection in
            // The connection itself is kept, so its cancellation is seen whatever the server
            // has done with its own record of it.
            observed.withLock { $0 = connection }
            let previous = connection.stateUpdateHandler
            connection.stateUpdateHandler = { state in
                previous?(state)
                if case .cancelled = state {
                    cancelled.withLock { $0 = true }
                }
            }
            // The idle timer has fired, on the transport's queue. Stopping here queues the stop
            // ahead of the completion of the final message.
            transport?.stop()
        }

        try await withClient(port: port) { client in
            try await client.send("GET / HTTP/1.1\r\n\r\n")
            #expect(try await client.body() == "/")
            // The client keeps its side open: the server closing its side alone would only show
            // that the final message was sent, not that the connection was cancelled.
            #expect(await harness.waitForAsync(timeout: 5) { cancelled.withLock { $0 } }, "The connection was never cancelled")
            #expect(transport.connectionCountForTesting == 0)
        }
    }

    @Test("Pipelined requests are answered in order, the second only after a slow first")
    func testPipelinedRequestsStayOrdered() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (transport, port) = try await serveForConnections(harness, idleTimeout: 0.1, handler: """
            (request) => request.pathname === '/slow'
                ? new Promise((resolve) => hs.timer.doAfter(0.4, () => resolve(new Response('slow'))))
                : new Response('fast')
            """)

        try await withClient(port: port) { client in
            try await client.send("GET /warmup HTTP/1.1\r\n\r\n")
            #expect(try await client.body() == "fast")
            try await client.send("GET /slow HTTP/1.1\r\n\r\nGET /fast HTTP/1.1\r\n\r\n")
            #expect(try await client.body() == "slow")
            #expect(try await client.body() == "fast")
            try await client.expectGracefulEOF()
        }
        await expectNoConnections(transport)
    }

    @Test("A request that arrives in pieces does not expire while it is being read")
    func testFragmentedRequestDoesNotExpire() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (transport, port) = try await serveForConnections(harness, idleTimeout: 0.2,
                                                              handler: "async (request) => new Response(await request.text())")

        try await withClient(port: port) { client in
            try await client.send("GET / HTTP/1.1\r\n\r\n")
            _ = try await client.body()
            try await client.send("POST /fragmented HTTP/1.1\r\nContent-Length: 3\r\n\r\na")
            try await Task.sleep(for: .milliseconds(500))
            #expect(transport.connectionCountForTesting == 1)
            try await client.send("bc")
            #expect(try await client.body() == "abc")
            try await client.expectGracefulEOF()
        }
    }

    @Test("A large response is written in full before the idle connection is closed")
    func testLargeResponseBeforeIdleClose() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (_, port) = try await serveForConnections(harness, idleTimeout: 0.1, handler: """
            (request) => new Response(request.pathname === '/large' ? 'x'.repeat(8388608) : 'ok')
            """)

        try await withClient(port: port) { client in
            try await client.send("GET / HTTP/1.1\r\n\r\n")
            _ = try await client.body()
            try await client.send("GET /large HTTP/1.1\r\n\r\n")
            // Nothing is read for longer than the timeout, so the server cannot finish writing
            try await Task.sleep(for: .milliseconds(400))
            let body = try await client.body()
            #expect(body.utf8.count == 8 * 1024 * 1024)
            #expect(body.utf8.allSatisfy { $0 == UInt8(ascii: "x") })
            try await client.expectGracefulEOF()
        }
    }

    @Test("A request that cannot be parsed is answered with its error, and the connection is closed")
    func testUnparseableRequest() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (transport, port) = try await serveForConnections(harness, idleTimeout: 60)

        try await withClient(port: port) { client in
            try await client.send("NONSENSE\r\n\r\n")
            let response = try await client.response()
            #expect(response.status == 400)
            #expect(response.header("Connection") == "close")
            try await client.expectGracefulEOF()
        }
        try await withClient(port: port) { client in
            try await client.send("GET / HTTP/2.0\r\n\r\n")
            #expect(try await client.response().status == 505)
            try await client.expectGracefulEOF()
        }
        try await withClient(port: port) { client in
            try await client.send("POST / HTTP/1.1\r\nContent-Length: many\r\n\r\n")
            #expect(try await client.response().status == 400)
            try await client.expectGracefulEOF()
        }
        // A connection is not kept open for a client that asked for it to be closed
        try await withClient(port: port) { client in
            try await client.send("get /close HTTP/1.1\r\nConnection: close\r\n\r\n")
            #expect(try await client.body() == "/close")
            try await client.expectGracefulEOF()
        }
        await expectNoConnections(transport)
    }

    @Test("Ten connections that each uploaded a large body hold none of it afterwards")
    func testLargeUploadsAreReleased() async throws {
        let harness = try Support.makeHarness()
        defer { withExtendedLifetime(harness) {} }
        let (transport, port) = try await serveForConnections(harness, idleTimeout: 60, handler: "() => new Response('ok')")

        var clients: [RawHTTPClient] = []
        let watchdog = Task { @MainActor in
            try await Task.sleep(for: .seconds(60))
            transport.stop()
        }
        defer {
            watchdog.cancel()
            for client in clients {
                client.close()
            }
        }
        // JavaScriptCore and Network.framework are warmed up before the baseline is taken
        for _ in 0..<10 {
            let client = RawHTTPClient(port: port)
            clients.append(client)
            try await client.connect()
            try await client.send("GET / HTTP/1.1\r\n\r\n")
            _ = try await client.body()
        }
        harness.collectGarbage()
        let baseline = allocatedBytes()

        for client in clients {
            try await client.send("POST /large HTTP/1.1\r\nContent-Length: 8388608\r\n\r\n")
            try await client.send(Data(repeating: 120, count: 8 * 1024 * 1024))
            #expect(try await client.body() == "ok")
        }
        harness.collectGarbage()
        #expect(transport.connectionCountForTesting == 10)
        let held = allocatedBytes() - baseline
        #expect(held < 16 * 1024 * 1024, "\(held / 1024 / 1024) MiB still allocated after 80 MiB of uploads")

        for client in clients {
            try await client.send("GET /small HTTP/1.1\r\n\r\n")
            #expect(try await client.body() == "ok")
        }
    }

    private func allocatedBytes() -> Int {
        var statistics = malloc_statistics_t()
        unsafe malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }
}
