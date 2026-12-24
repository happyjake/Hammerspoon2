//
//  HSHTTPRequestForkTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. hs.http.request(), against a server each test starts itself on loopback with
//  hs.httpserver.serve(). No request leaves this Mac.
//

import Testing
import Foundation
import JavaScriptCore
@testable import Hammerspoon_2

@Suite("hs.http.request tests", .serialized)
@MainActor
struct HSHTTPRequestForkTests {
    private typealias Support = FetchServerTestSupport

    init() async {
        await JSTestHarness.drainMainActorQueue()
    }

    /// A harness with hs.http as well as the server modules, and the hs.http module itself
    private func makeHarness() throws -> (harness: JSTestHarness, module: HSHTTPModule) {
        let harness = try Support.makeHarness()
        let module = HSHTTPModule(engineID: UUID())
        harness.loadModule(module, as: "http")
        return (harness, module)
    }

    /// Waits until the script has set the global `done`
    private func finished(_ harness: JSTestHarness, timeout: TimeInterval = 10) async -> Bool {
        await harness.waitForAsync(timeout: timeout) { harness.evalBool("globalThis.done === true") == true }
    }

    private func temporaryPath(_ name: String) -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("hs-http-\(UUID().uuidString)-\(name)").path
    }

    // MARK: - Results

    @Test("request() reports the status, body and headers of the response")
    func testRoundTrip() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => new Response('pong ' + request.method + ' ' + request.pathname + '?' + request.search,
                                      { status: 200, headers: { 'X-Echo': 'abc' } })
            """)
        harness.eval("""
            var handle = hs.http.request({ url: 'http://127.0.0.1:\(port)/ping?x=1' }, (error, result) => {
                globalThis.error = error; globalThis.result = result; globalThis.done = true;
            });
            var calledBackAtOnce = globalThis.done === true;
            """)
        #expect(!harness.hasException)
        #expect(harness.evalString("typeof handle.cancel") == "function")
        #expect(harness.evalBool("calledBackAtOnce") == false)
        #expect(harness.evalString("String(handle)") == "<HSHTTPRequestHandle: GET http://127.0.0.1:\(port)/ping, in flight>")

        #expect(await finished(harness), "The request never finished")
        harness.expectTrue("error === null")
        #expect(harness.evalInt("result.status") == 200)
        #expect(harness.evalString("result.body") == "pong GET /ping?x=1")
        #expect(harness.evalString("result.headers['X-Echo'] || result.headers['x-echo']") == "abc")
        #expect(harness.evalString("Object.keys(result).sort().join()") == "body,headers,status")
        #expect(harness.evalString("String(handle)") == "<HSHTTPRequestHandle: GET http://127.0.0.1:\(port)/ping, finished>")
        // Cancelling a finished request does nothing
        harness.eval("globalThis.done = false; handle.cancel()")
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.evalBool("done") == false)
        #expect(!harness.hasException)
    }

    @Test("request() sends the method, headers and body it is given")
    func testMethodHeadersAndBody() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: """
            async (request) => Response.json({
                method: request.method, token: request.headers.get('x-token'), number: request.headers.get('x-number'),
                body: await request.text(),
            })
            """)
        harness.eval("""
            hs.http.request({
                url: 'http://127.0.0.1:\(port)/submit', method: 'put', headers: { 'X-Token': 'secret', 'X-Number': 7 },
                body: 'héllo 世界', directConnection: true,
            }, (error, result) => { globalThis.error = error; globalThis.seen = result && JSON.parse(result.body); globalThis.done = true; });
            """)
        #expect(await finished(harness), "The request never finished")
        harness.expectTrue("error === null")
        #expect(harness.evalString("seen.method") == "PUT")
        #expect(harness.evalString("seen.token") == "secret")
        #expect(harness.evalString("seen.number") == "7")
        #expect(harness.evalString("seen.body") == "héllo 世界")
    }

    @Test("A status of 400 or above is a result, not an error")
    func testErrorStatusIsAResult() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: "() => new Response('nope', { status: 404 })")
        harness.eval("""
            hs.http.request({ url: 'http://127.0.0.1:\(port)/missing' }, (error, result) => {
                globalThis.error = error; globalThis.result = result; globalThis.done = true;
            });
            """)
        #expect(await finished(harness), "The request never finished")
        harness.expectTrue("error === null")
        #expect(harness.evalInt("result.status") == 404)
        #expect(harness.evalString("result.body") == "nope")
    }

    // vibecast's GitHub store called the old fork's `hs.http.get(url, { headers, timeout })`.
    // Upstream's `get` takes the headers themselves, so that call has to change: this is what
    // each way of writing it does.
    @Test("A GET with headers: what upstream's get() takes, and the same through request()")
    func testGetWithHeaders() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => new Response(request.headers.get('if-none-match') || 'no validator',
                                      { status: 200, headers: { Link: '<next>; rel="last"' } })
            """)
        harness.eval("""
            var url = 'http://127.0.0.1:\(port)/user/repos?sort=pushed';
            var headers = { 'If-None-Match': '"abc"', Accept: 'application/vnd.github+json' };
            var oldShape;
            try { hs.http.get(url, { headers, timeout: 15 }); oldShape = 'accepted' } catch (error) { oldShape = error.message }
            var settled = 0;
            hs.http.get(url, headers).then((result) => { globalThis.viaGet = result; settled += 1 });
            new Promise((resolve, reject) => {
                hs.http.request({ url, headers, timeout: 15 }, (error, result) => (error ? reject(new Error(error)) : resolve(result)));
            }).then((result) => { globalThis.viaRequest = result; settled += 1 });
            """)
        #expect(harness.evalString("oldShape")?.hasPrefix("hs.http.get(): headers must be an object whose values are strings") == true)
        #expect(await harness.waitForAsync(timeout: 10) { harness.evalInt("settled") == 2 }, "The requests never finished")
        for result in ["viaGet", "viaRequest"] {
            #expect(harness.evalInt("\(result).status") == 200)
            #expect(harness.evalString("\(result).body") == #""abc""#)
            #expect(harness.evalString("\(result).headers.Link || \(result).headers.link") == #"<next>; rel="last""#)
        }
    }

    // MARK: - Files

    @Test("bodyFile sends a file as the request body, in place of body")
    func testBodyFile() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: """
            async (request) => {
                const body = await request.text()
                return new Response(request.method + ' ' + body.length + ' ' + body.slice(0, 12) + body.slice(-4))
            }
            """)
        let source = temporaryPath("upload.txt")
        defer { try? FileManager.default.removeItem(atPath: source) }
        try Data(("file contents" + String(repeating: "z", count: 300_000) + "end.").utf8).write(to: URL(fileURLWithPath: source))

        harness.eval("""
            hs.http.request({ url: 'http://127.0.0.1:\(port)/upload', method: 'POST', bodyFile: '\(source)', body: 'not this' },
                (error, result) => { globalThis.error = error; globalThis.result = result; globalThis.done = true; });
            """)
        #expect(await finished(harness), "The upload never finished")
        harness.expectTrue("error === null")
        #expect(harness.evalString("result.body") == "POST 300017 file contentend.")
    }

    @Test("saveTo writes the response body to a file, and the result has no body")
    func testSaveTo() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: "() => new Response('FILE-CONTENTS-123')")
        let folder = temporaryPath("folder")
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // In a folder that does not exist yet
        let destination = folder + "/nested/download.bin"

        harness.eval("""
            hs.http.request({ url: 'http://127.0.0.1:\(port)/file', saveTo: '\(destination)' }, (error, result) => {
                globalThis.error = error; globalThis.result = result; globalThis.done = true;
            });
            """)
        #expect(await finished(harness), "The download never finished")
        harness.expectTrue("error === null")
        #expect(harness.evalInt("result.status") == 200)
        #expect(harness.evalString("typeof result.body") == "undefined")
        #expect(try String(contentsOfFile: destination, encoding: .utf8) == "FILE-CONTENTS-123")

        // A second download replaces the file
        try Data("older, longer contents that must go".utf8).write(to: URL(fileURLWithPath: destination))
        harness.eval("""
            globalThis.done = false;
            hs.http.request({ url: 'http://127.0.0.1:\(port)/file', saveTo: '\(destination)' }, (error, result) => {
                globalThis.error = error; globalThis.done = true;
            });
            """)
        #expect(await finished(harness), "The second download never finished")
        harness.expectTrue("error === null")
        #expect(try String(contentsOfFile: destination, encoding: .utf8) == "FILE-CONTENTS-123")
    }

    @Test("saveTo writes nothing when the status is 400 or above", arguments: [false, true])
    func testSaveToWithErrorStatus(destinationExists: Bool) async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => new Response('an error page', { status: request.pathname === '/gone' ? 410 : 200 })
            """)
        let destination = temporaryPath("download.bin")
        defer { try? FileManager.default.removeItem(atPath: destination) }
        if destinationExists {
            try Data("the file from last time".utf8).write(to: URL(fileURLWithPath: destination))
        }

        harness.eval("""
            hs.http.request({ url: 'http://127.0.0.1:\(port)/gone', saveTo: '\(destination)' }, (error, result) => {
                globalThis.error = error; globalThis.result = result; globalThis.done = true;
            });
            """)
        #expect(await finished(harness), "The download never finished")
        harness.expectTrue("error === null")
        #expect(harness.evalInt("result.status") == 410)
        if destinationExists {
            #expect(try String(contentsOfFile: destination, encoding: .utf8) == "the file from last time")
        } else {
            #expect(!FileManager.default.fileExists(atPath: destination))
        }

        // The same request does write the file when the status is 200
        harness.eval("""
            globalThis.done = false;
            hs.http.request({ url: 'http://127.0.0.1:\(port)/here', saveTo: '\(destination)' }, (error, result) => {
                globalThis.error = error; globalThis.done = true;
            });
            """)
        #expect(await finished(harness), "The second download never finished")
        #expect(try String(contentsOfFile: destination, encoding: .utf8) == "an error page")
    }

    // MARK: - Ending early

    @Test("cancel() ends a request in flight with the error 'cancelled'")
    func testCancel() async throws {
        let (harness, _) = try makeHarness()
        // Never answers
        let (_, port) = try await Support.serve(harness, handler: "() => new Promise(() => {})")
        harness.eval("""
            var calls = 0;
            var handle = hs.http.request({ url: 'http://127.0.0.1:\(port)/hang', timeout: 30 }, (error, result) => {
                calls += 1; globalThis.error = error; globalThis.result = result; globalThis.done = true;
            });
            hs.timer.doAfter(0.3, () => handle.cancel());
            """)
        #expect(await finished(harness, timeout: 5), "cancel() did not end the request")
        #expect(harness.evalString("error") == "cancelled")
        harness.expectTrue("result === null")
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.evalInt("calls") == 1)
    }

    @Test("A request the server does not answer within its timeout fails with the system's error")
    func testTimeout() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: "() => new Promise(() => {})")
        let start = ContinuousClock.now
        harness.eval("""
            hs.http.request({ url: 'http://127.0.0.1:\(port)/hang', timeout: 1 }, (error, result) => {
                globalThis.error = error; globalThis.result = result; globalThis.done = true;
            });
            """)
        #expect(await finished(harness, timeout: 8), "The request did not time out")
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(900) && elapsed < .seconds(6), "Timed out after \(elapsed), not 1 second")
        // The system's own words, on a Mac set to English. vibecast takes any error that is not
        // one of its "never connected" texts to mean that the request may have arrived.
        #expect(harness.evalString("error") == "The request timed out.")
        harness.expectTrue("result === null")
    }

    @Test("A connection that is refused fails with the system's error")
    func testRefusedConnection() async throws {
        let (harness, _) = try makeHarness()
        // A port that was free a moment ago, with nothing listening on it now
        let (_, port) = try await Support.serve(harness, handler: "() => new Response('up')")
        harness.eval("server.stop()")
        #expect(await Support.becomesRefused("http://127.0.0.1:\(port)/"))

        harness.eval("""
            hs.http.request({ url: 'http://127.0.0.1:\(port)/' }, (error, result) => {
                globalThis.error = error; globalThis.result = result; globalThis.done = true;
            });
            """)
        #expect(await finished(harness), "The request never finished")
        // vibecast looks for "could not connect" in this text to know that nothing was sent
        #expect(harness.evalString("error") == "Could not connect to the server.")
        harness.expectTrue("result === null")
    }

    @Test("Options that cannot be used fail at once, through the callback")
    func testInvalidOptions() throws {
        let (harness, _) = try makeHarness()
        harness.eval("""
            var failures = [
                undefined, 'http://127.0.0.1:1/', {}, { url: '' }, { url: null },
                { url: 'http://127.0.0.1:1/', method: 'POST', bodyFile: '/nonexistent/upload.bin' },
            ].map((options) => {
                let seen = 'no callback';
                const handle = hs.http.request(options, (error, result) => { seen = result === null ? error : 'a result' });
                handle.cancel();
                return seen;
            });
            var withoutCallback = typeof hs.http.request({ url: '' }).cancel;
            """)
        #expect(!harness.hasException)
        #expect(harness.evalString("failures.join('|')") == [
            "hs.http.request: an options object is required",
            "hs.http.request: an options object is required",
            "hs.http.request: missing or invalid 'url'",
            "hs.http.request: missing or invalid 'url'",
            "hs.http.request: missing or invalid 'url'",
            "hs.http.request: cannot read bodyFile '/nonexistent/upload.bin'",
        ].joined(separator: "|"))
        #expect(harness.evalString("withoutCallback") == "function")
    }

    // MARK: - Shutdown

    @Test("Shutdown ends a request in flight without calling back, and a request after it fails cleanly")
    func testShutdown() async throws {
        let (harness, module) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: """
            (request) => request.pathname === '/hang' ? new Promise(() => {}) : new Response('up')
            """)
        // Both sessions have been used, so both exist to be invalidated
        harness.eval("""
            var finishedBefore = 0;
            hs.http.request({ url: 'http://127.0.0.1:\(port)/' }, () => { finishedBefore += 1 });
            hs.http.request({ url: 'http://127.0.0.1:\(port)/', directConnection: true }, () => { finishedBefore += 1 });
            """)
        #expect(await harness.waitForAsync(timeout: 10) { harness.evalInt("finishedBefore") == 2 })

        harness.eval("""
            var calledBack = false;
            var hanging = hs.http.request({ url: 'http://127.0.0.1:\(port)/hang' }, () => { calledBack = true });
            """)
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.evalString("String(hanging)")?.hasSuffix("in flight>") == true)

        module.shutdown()
        #expect(harness.evalString("String(hanging)")?.hasSuffix("finished>") == true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(harness.evalBool("calledBack") == false)

        // A task made on an invalidated URLSession raises an Objective-C exception, which
        // would end the test run here
        harness.eval("""
            var late = [];
            for (const directConnection of [false, true]) {
                const handle = hs.http.request({ url: 'http://127.0.0.1:\(port)/', directConnection }, (error, result) => { late.push(error) });
                handle.cancel();
            }
            """)
        #expect(!harness.hasException)
        #expect(harness.evalString("late.join('|')") == "hs.http: module has been shut down|hs.http: module has been shut down")
    }

    @Test("A request stays alive until it finishes, though nothing in JavaScript holds it")
    func testUnreferencedRequestFinishes() async throws {
        let (harness, _) = try makeHarness()
        let (_, port) = try await Support.serve(harness, handler: """
            () => new Promise((resolve) => hs.timer.doAfter(0.5, () => resolve(new Response('late'))))
            """)
        autoreleasepool {
            _ = harness.eval("""
                hs.http.request({ url: 'http://127.0.0.1:\(port)/' }, (error, result) => {
                    globalThis.body = result && result.body; globalThis.done = true;
                });
                void 0
                """)
        }
        harness.collectGarbage()
        #expect(await finished(harness), "The callback of a request nothing referenced was never called")
        #expect(harness.evalString("body") == "late")
    }
}
