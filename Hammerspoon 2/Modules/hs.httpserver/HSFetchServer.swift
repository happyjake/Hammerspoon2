//
//  HSFetchServer.swift
//  Hammerspoon 2
//
//  Fork-only. The server hs.httpserver.serve() returns. The network side is
//  FetchServerTransport, on its own queue. This is the JavaScript side, on the main actor: it
//  hands each request to the user's `fetch` function and turns what that returns into a response.
//
//  The request and the response are not native classes. The response is the standard `Response`
//  that every context already has (with `fetch`, `Headers` and the rest), and it only gives its
//  body through a Promise, so a small JavaScript function, `driverSource` below, does the
//  adapting: it builds the request as a plain object, calls the handler, waits for the Response
//  and its body, and passes the parts to a native function. Nothing is added to the global scope.
//

import Foundation
import JavaScriptCore

/// An HTTP server started by `hs.httpserver.serve()`. It keeps running, whether or not you keep
/// this object, until it is stopped or the config is reloaded.
@objc protocol HSFetchServerAPI: HSTypeAPI, JSExport {
    /// Stop the server and close its connections. Stopping a server that has already stopped
    /// does nothing.
    /// - Example:
    /// ```js
    /// const server = hs.httpserver.serve({ port: 9876, fetch: () => new Response("hi") })
    /// server.stop()
    /// ```
    @objc func stop()
}

/// Why a server could not be started
struct HSFetchServerError: Error {
    let message: String
}

@_documentation(visibility: private)
@MainActor
@objc class HSFetchServer: NSObject, HSFetchServerAPI, HSTrackedObject {
    @objc var typeName = "HSFetchServer"

    private let address: String
    private let port: Int
    private weak var tracker: HSObjectTracker<HSFetchServer>?
    /// The function `driverSource` made for this server's handler
    private var dispatcher: JSCallback?
    /// How to answer each request the handler has not answered yet
    private var responders: [Int: FetchServerTransport.Respond] = [:]
    private var lastRequestID = 0

    // A listening server is active: it stays alive with its handler until it's stopped, even if
    // the user dropped their reference to it.
    private var transport: FetchServerTransport? {
        didSet {
            tracker?.setActive(self, transport != nil)
        }
    }

    init(address: String, port: Int, tracker: HSObjectTracker<HSFetchServer>) {
        self.address = address
        self.port = port
        self.tracker = tracker
        super.init()
    }

    isolated deinit {
        destroy()
        AKGarbage("deinit of HSFetchServer: \(address):\(port)")
    }

    @objc func toString() -> String {
        "<\(typeName): \(address):\(port), \(transport == nil ? "stopped" : "listening")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    // MARK: - Lifecycle

    /// Starts listening, and handing each request to `handler`.
    /// - Parameters:
    ///   - handler: The user's `fetch` function
    ///   - maxBodyBytes: The largest request body to accept
    /// - Throws: `HSFetchServerError` if the listener cannot be made. A port that is already
    ///   taken is not known here: the system reports it later, and the server then stops itself.
    func start(handler: JSFunction, maxBodyBytes: Int) throws {
        guard let context = handler.context,
              let headers = context.objectForKeyedSubscript("Headers"), headers.isFunction else {
            throw HSFetchServerError(message: "this JavaScript context has no Headers and Response")
        }

        let respond: @convention(block) (JSValue, JSValue, JSValue, JSValue, JSValue) -> Void = { [weak self] id, status, statusText, headers, body in
            MainActor.assumeIsolated {
                self?.respond(to: Int(id.toInt32()), status: Int(status.toInt32()), statusText: statusText.toString() ?? "",
                              headers: headers.toArray() as? [String] ?? [], body: body.toString() ?? "")
            }
        }
        let report: @convention(block) (JSValue) -> Void = { message in
            MainActor.assumeIsolated {
                AKError("hs.httpserver: \(message.toString() ?? "a request failed")")
            }
        }
        guard let makeDispatcher = context.evaluateScript(Self.driverSource), makeDispatcher.isFunction,
              let function = makeDispatcher.call(withArguments: [
                  handler, headers, JSValue(object: respond, in: context) as Any, JSValue(object: report, in: context) as Any,
              ]),
              let dispatcher = JSCallback(value: function, owner: self) else {
            throw HSFetchServerError(message: "the request handler could not be set up")
        }

        let transport: FetchServerTransport
        do {
            transport = try FetchServerTransport(
                address: address, port: UInt16(clamping: port), maxBodyBytes: maxBodyBytes,
                onRequest: { [weak self] request, remoteAddress, respond in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.handle(request, from: remoteAddress, respond: respond)
                        }
                    }
                },
                onFailure: { [weak self] reason in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.listenerFailed(reason)
                        }
                    }
                })
        } catch {
            dispatcher.detach(from: self)
            throw HSFetchServerError(message: "bind failed: \(error.localizedDescription)")
        }

        self.dispatcher = dispatcher
        self.transport = transport
        transport.start()
        AKDebug("hs.httpserver: serving on \(address):\(port)")
    }

    @objc func stop() {
        destroy()
    }

    func destroy() {
        transport?.stop()
        transport = nil
        // The connections these would have answered are closed with the listener
        responders.removeAll()
        dispatcher?.detach(from: self)
        dispatcher = nil
    }

    private func listenerFailed(_ reason: String) {
        guard transport != nil else { return }
        AKError("hs.httpserver: the server on \(address):\(port) has stopped: \(reason)")
        destroy()
    }

    // MARK: - Requests

    private func handle(_ request: FetchServerRequest, from remoteAddress: String, respond: @escaping FetchServerTransport.Respond) {
        // Stopped since the request was read: its connection has been closed
        guard transport != nil, let function = dispatcher?.value else { return }

        lastRequestID += 1
        let id = lastRequestID
        responders[id] = respond

        let target = request.target
        let query = target.firstIndex(of: "?")
        let pathname = query.map { String(target[..<$0]) } ?? target
        let search = query.map { String(target[target.index(after: $0)...]) } ?? ""
        let headers = request.headers.flatMap { [$0.name, $0.value] }
        let body = String(data: request.body, encoding: .utf8) ?? ""

        // The driver answers every request itself, whatever the handler does, and then returns
        // true. Anything else means the driver itself could not run.
        let handled = function.call(withArguments: [id, request.method.uppercased(), pathname, search, remoteAddress, headers, body])
        if handled?.isBoolean != true || handled?.toBool() != true {
            AKError("hs.httpserver: the handler for \(request.method) \(pathname) could not be called")
            self.respond(to: id, status: 500, statusText: "", headers: ["content-type", "text/plain;charset=UTF-8"],
                         body: "fetch could not be called")
        }
    }

    /// Sends the response to a request. Does nothing if it has been answered already, or the
    /// server has stopped.
    /// - Parameter headers: Names and values in turn
    private func respond(to id: Int, status: Int, statusText: String, headers: [String], body: String) {
        guard let responder = responders.removeValue(forKey: id) else { return }
        let pairs = stride(from: 0, to: headers.count - 1, by: 2).map { (name: headers[$0], value: headers[$0 + 1]) }
        responder(FetchServerResponse.serialize(status: status, statusText: statusText, headers: pairs, body: Data(body.utf8)))
    }

    // Called with (handler, Headers, respond, report). Returns the function `handle` calls for
    // each request. The handler's answer must have what a standard Response has: `status`,
    // optionally `statusText` and `headers`, and `text()`, which gives the body.
    private static let driverSource = """
        (function (handler, Headers, respond, report) {
            function describe(reason) {
                try {
                    return reason && reason.stack ? String(reason) + "\\n" + reason.stack : String(reason);
                } catch (_) {
                    return "(a value that cannot be shown)";
                }
            }

            function fail(id, message, reason) {
                report(reason === undefined ? message : message + ": " + describe(reason));
                respond(id, 500, "", ["content-type", "text/plain;charset=UTF-8"], message);
            }

            function send(id, response) {
                if (response === undefined || response === null) {
                    return fail(id, "fetch returned no Response");
                }
                if (typeof response !== "object" || typeof response.text !== "function") {
                    return fail(id, "fetch returned non-Response", response);
                }
                const status = Number(response.status);
                if (!Number.isInteger(status) || status < 100 || status > 999) {
                    return fail(id, "fetch returned a Response with an invalid status", response.status);
                }
                const statusText = typeof response.statusText === "string" ? response.statusText : "";
                const headers = [];
                if (response.headers && typeof response.headers.forEach === "function") {
                    response.headers.forEach((value, name) => { headers.push(String(name), String(value)); });
                }
                Promise.resolve(response.text()).then(
                    (body) => respond(id, status, statusText, headers, body === undefined || body === null ? "" : String(body)),
                    (reason) => fail(id, "fetch returned a Response whose body could not be read", reason),
                );
            }

            return function (id, method, pathname, search, remoteAddress, headerList, body) {
                let answer;
                try {
                    const headers = new Headers();
                    for (let i = 0; i + 1 < headerList.length; i += 2) {
                        headers.append(headerList[i], headerList[i + 1]);
                    }
                    let bodyUsed = false;
                    answer = handler({
                        method, pathname, search, remoteAddress, headers,
                        text() {
                            if (bodyUsed) {
                                return Promise.reject(new TypeError("body already used"));
                            }
                            bodyUsed = true;
                            return Promise.resolve(body);
                        },
                    });
                } catch (reason) {
                    fail(id, "fetch threw", reason);
                    return true;
                }
                Promise.resolve(answer)
                    .then((response) => send(id, response), (reason) => fail(id, "fetch rejected", reason))
                    .catch((reason) => fail(id, "fetch returned a Response that could not be read", reason));
                return true;
            };
        })
        """

    // MARK: - Test hooks

    #if DEBUG
    /// The listener, for the tests, which watch its connections. nil once stopped.
    var transportForTesting: FetchServerTransport? { transport }
    #endif
}
