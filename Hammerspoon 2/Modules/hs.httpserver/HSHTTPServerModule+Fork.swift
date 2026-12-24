//
//  HSHTTPServerModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only addition to hs.httpserver: serve(), a server that listens on the address it is
//  asked for (by default only on loopback) and answers each request with what one `fetch`
//  function returns. See HSFetchServer.swift.
//

import Foundation
import JavaScriptCore
import Network

/// - Typedef HSFetchServerRequest: A request, as passed to the `fetch` function of `hs.httpserver.serve()`
///   - method: {string} The HTTP method, in upper case
///   - pathname: {string} The path that was requested, without the query
///   - search: {string} The query, without its `?`. Empty if there is none
///   - remoteAddress: {string} The IP address the request came from
///   - headers: {{get: (name: string) => string | null}} The request headers, as a standard `Headers`
///   - text: {() => Promise<string>} Gives the request body. It can be read once
/// - Typedef HSFetchServerResponse: What the `fetch` function of `hs.httpserver.serve()` answers with: a standard `Response`, as made by `new Response(body, { status, headers })` or `Response.json(value, { status })`. These are the members that are read
///   - status: {number} The HTTP status
///   - statusText?: {string} The reason phrase. The standard one for the status is sent if this is empty
///   - headers?: {{forEach: (callback: (value: string, name: string) => void) => void}} The response headers, as a standard `Headers`
///   - text: {() => Promise<string>} Gives the response body, which is sent as UTF-8. A body that is not text cannot be sent
@objc protocol HSHTTPServerModuleForkAPI: JSExport {
    /// Start an HTTP server that answers each request with what a function returns.
    ///
    /// Unlike a server made with `hs.httpserver.create()`, this one listens only on the address
    /// it is given, and by default that is `127.0.0.1`, which nothing outside this Mac can reach.
    /// Connections are kept open between requests, and closed after 60 seconds without one.
    ///
    /// A request is answered with status 500 if `fetch` throws, or returns something that is
    /// not a `Response`, or a Promise that is rejected.
    ///
    /// - Parameter options: How to serve
    ///   - port: {number} The port to listen on, from 1 to 65535. If the port is taken, the system reports it after this returns: the error is logged and the server stops
    ///   - fetch: {(request: HSFetchServerRequest) => HSFetchServerResponse | Promise<HSFetchServerResponse>} Called with each request. Returns the response, or a Promise for it
    ///   - hostname?: {string} The IP address to listen on. Defaults to `"127.0.0.1"`. `"0.0.0.0"` listens on every interface
    ///   - maxBodyBytes?: {number} The largest request body to accept, in bytes. A larger one is answered with status 413. Defaults to 32 MiB
    /// - Returns: The server, which is running
    /// - Example:
    /// ```js
    /// const server = hs.httpserver.serve({
    ///     port: 9876,
    ///     fetch: async (request) => {
    ///         if (request.method !== "POST") return new Response(null, { status: 405 })
    ///         const body = await request.text()
    ///         return Response.json({ path: request.pathname, length: body.length })
    ///     },
    /// })
    /// ```
    @objc func serve(_ options: JSValue) -> HSFetchServer?
}

/// The servers one hs.httpserver module's `serve()` has started
@MainActor
final class HSFetchServerRegistry {
    let servers = HSObjectTracker<HSFetchServer>()
    private(set) var isShutDown = false

    func shutdown() {
        isShutDown = true
        servers.shutdown()
    }
}

extension HSHTTPServerModule: HSHTTPServerModuleForkAPI {
    private static let fetchServerRegistries = ForkModuleStates<HSHTTPServerModule, HSFetchServerRegistry>()

    private var fetchServerRegistry: HSFetchServerRegistry {
        Self.fetchServerRegistries.state(of: self) { HSFetchServerRegistry() }
    }

    /// Stops the servers `serve()` started. Called by `shutdown()`.
    func shutdownFetchServers() {
        fetchServerRegistry.shutdown()
    }

    func serve(_ options: JSValue) -> HSFetchServer? {
        func fail(_ message: String) -> HSFetchServer? {
            let message = "hs.httpserver.serve: \(message)"
            if let context = JSContext.current() {
                context.exception = JSValue(newErrorFromMessage: message, in: context)
            } else {
                AKError(message)
            }
            return nil
        }
        func option(_ name: String) -> JSValue? {
            guard let value = options.forProperty(name), !value.isUndefined, !value.isNull else { return nil }
            return value
        }

        let registry = fetchServerRegistry
        // A server started after shutdown would outlive the reload that shut the module down
        guard !registry.isShutDown else {
            return fail("the module has been shut down")
        }
        guard options.isObject else {
            return fail("options object required")
        }
        guard let portOption = option("port") else {
            return fail("'port' is required")
        }
        let port = portOption.toDouble()
        guard port >= 1, port <= 65535, port == port.rounded() else {
            return fail("'port' must be 1..65535")
        }
        guard let handler = option("fetch"), handler.isFunction else {
            return fail("'fetch' callback required")
        }

        var address = "127.0.0.1"
        if let hostname = option("hostname")?.toString(), !hostname.isEmpty {
            address = hostname == "localhost" ? "127.0.0.1" : hostname
        }
        // Only an address says which interfaces are listened on. A name would be looked up, and
        // a server meant for loopback must never end up on another interface.
        guard IPv4Address(address) != nil || IPv6Address(address) != nil else {
            return fail("'hostname' must be an IP address, such as '127.0.0.1', or '0.0.0.0' for every interface")
        }

        var maxBodyBytes = 32 * 1024 * 1024
        if let limit = option("maxBodyBytes")?.toDouble(), limit >= 1, limit <= Double(Int32.max) {
            maxBodyBytes = Int(limit)
        }

        let server = HSFetchServer(address: address, port: Int(port), tracker: registry.servers)
        registry.servers.add(server)
        do {
            try server.start(handler: handler, maxBodyBytes: maxBodyBytes)
        } catch {
            return fail((error as? HSFetchServerError)?.message ?? error.localizedDescription)
        }
        return server
    }
}
