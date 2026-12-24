//
//  HSHTTPModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only addition to hs.http: request(), for what the Promise methods cannot do. It can be
//  cancelled, takes a timeout, says why it failed, can bypass the system proxy, and streams a
//  request body from a file or a response body to one.
//
//  URLSession calls back on a background queue. Only values cross from there to the main actor,
//  where the JavaScript callback is called.
//

import Foundation
import JavaScriptCore

@objc protocol HSHTTPModuleForkAPI: JSExport {
    /// Start an HTTP request that can be cancelled, and report its result to a callback.
    ///
    /// Unlike `hs.http.get()` and the other Promise methods, this takes a timeout, reports why a
    /// request failed, can leave the system proxy out, and can send a file as the request body
    /// or save the response body to a file without holding either in memory. Nothing is cached.
    ///
    /// - Parameter options: What to request
    ///   - url: {string} The URL to request
    ///   - method?: {string} The HTTP method. Defaults to `"GET"`
    ///   - headers?: {Record<string, string>} Request headers
    ///   - timeout?: {number} How long to wait for the server, in seconds. Defaults to 30
    ///   - body?: {string} The request body
    ///   - bodyFile?: {string} The path of a file to send as the request body, in place of `body`. `~` is expanded
    ///   - saveTo?: {string} A path to save the response body to, creating its folder if need be. `~` is expanded. The result then has no `body`, and nothing is written if the status is 400 or above
    ///   - directConnection?: {boolean} `true` to connect directly even when the system has a proxy set, for an address the proxy cannot reach, such as a loopback SSH tunnel. Defaults to `false`
    /// - Parameter callback?: {(error: string | null, result: {status: number, headers: Record<string, string>, body?: string} | null) => void} Called once, when the request has finished. `error` is `"cancelled"` for a cancelled request, and otherwise the system's description of what went wrong. A response with an error status is a result, not an error
    /// - Returns: The request, which can be cancelled
    /// - Example:
    /// ```js
    /// const poll = hs.http.request({ url: "http://127.0.0.1:8473/clip?wait=25000", timeout: 30 }, (error, result) => {
    ///     if (!error) console.log(result.status + " " + result.body)
    /// })
    /// // later
    /// poll.cancel()
    /// ```
    @objc(request::)
    func request(_ options: JSValue, _ callback: JSFunction?) -> HSHTTPRequestHandle
}

extension HSHTTPModule: HSHTTPModuleForkAPI {
    private static let requestClients = ForkModuleStates<HSHTTPModule, HSHTTPRequestClient>()

    private var requestClient: HSHTTPRequestClient {
        Self.requestClients.state(of: self) { HSHTTPRequestClient() }
    }

    func request(_ options: JSValue, _ callback: JSFunction?) -> HSHTTPRequestHandle {
        requestClient.request(options, callback)
    }

    /// Ends the requests in flight. Called by `shutdown()`.
    func shutdownRequests() {
        requestClient.shutdown()
    }
}

/// The sessions and the requests in flight behind one hs.http module's `request()`
@MainActor
final class HSHTTPRequestClient {
    // Made when first used. `direct` leaves the system proxy out.
    private var session: URLSession?
    private var directSession: URLSession?
    private let handles = HSObjectTracker<HSHTTPRequestHandle>()
    private var isShutDown = false

    func shutdown() {
        isShutDown = true
        // Cancels each request without calling its callback
        handles.shutdown()
        session?.invalidateAndCancel()
        directSession?.invalidateAndCancel()
        session = nil
        directSession = nil
    }

    func request(_ options: JSValue, _ callback: JSFunction?) -> HSHTTPRequestHandle {
        // A failure before anything is sent is reported at once, before request() returns
        func failed(_ message: String) -> HSHTTPRequestHandle {
            if let callback, callback.isFunction {
                callback.call(withArguments: HSHTTPRequestOutcome(error: message).callbackArguments)
            }
            return HSHTTPRequestHandle(summary: "not sent", callback: nil, tracker: nil)
        }

        // A request can arrive after shutdown(), from a callback that outlived a reload. The
        // sessions are invalidated by then, and a task made on an invalidated URLSession raises
        // an Objective-C exception that Swift cannot catch, which ends the process.
        guard !isShutDown else {
            return failed("hs.http: module has been shut down")
        }
        guard options.isObject else {
            return failed("hs.http.request: an options object is required")
        }
        guard let urlString = Self.string(options, "url"), !urlString.isEmpty, let url = URL(string: urlString) else {
            return failed("hs.http.request: missing or invalid 'url'")
        }

        var request = URLRequest(url: url)
        request.httpMethod = (Self.string(options, "method") ?? "GET").uppercased()
        if let timeout = options.forProperty("timeout"), timeout.isNumber, timeout.toDouble() > 0 {
            request.timeoutInterval = timeout.toDouble()
        } else {
            request.timeoutInterval = 30
        }
        if let headers = options.forProperty("headers"), headers.isObject {
            for name in headers.enumerableKeys {
                if let value = Self.string(headers, name) {
                    request.setValue(value, forHTTPHeaderField: name)
                }
            }
        }

        let bodyFile = Self.string(options, "bodyFile").map { ($0 as NSString).expandingTildeInPath }
        // URLSession raises an Objective-C exception for an upload from a file it cannot read
        if let bodyFile, !FileManager.default.isReadableFile(atPath: bodyFile) {
            return failed("hs.http.request: cannot read bodyFile '\(bodyFile)'")
        }
        let saveTo = Self.string(options, "saveTo")
        let direct = options.forProperty("directConnection")?.toBool() ?? false
        let session = session(direct: direct)

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        components?.user = nil
        components?.password = nil
        let summary = "\(request.httpMethod ?? "GET") \(components?.string ?? urlString)"
        let handle = HSHTTPRequestHandle(summary: summary, callback: callback, tracker: handles)
        handles.add(handle)

        // Runs on URLSession's queue. Nothing there holds the handle strongly, so its last
        // reference is never dropped off the main actor.
        let report: @Sendable (HSHTTPRequestOutcome) -> Void = { [weak handle] outcome in
            Task { @MainActor [weak handle] in
                handle?.finish(outcome)
            }
        }

        let task: URLSessionTask
        if let bodyFile {
            task = session.uploadTask(with: request, fromFile: URL(fileURLWithPath: bodyFile)) { data, response, error in
                report(HSHTTPRequestOutcome.make(data: data, response: response, error: error, downloaded: nil, saveTo: saveTo))
            }
        } else {
            if let body = Self.string(options, "body") {
                request.httpBody = Data(body.utf8)
            }
            if let saveTo {
                task = session.downloadTask(with: request) { file, response, error in
                    // The downloaded file is deleted when this returns, so it is moved here
                    report(HSHTTPRequestOutcome.make(data: nil, response: response, error: error, downloaded: file, saveTo: saveTo))
                }
            } else {
                task = session.dataTask(with: request) { data, response, error in
                    report(HSHTTPRequestOutcome.make(data: data, response: response, error: error, downloaded: nil, saveTo: nil))
                }
            }
        }

        handle.begin(task)
        return handle
    }

    private func session(direct: Bool) -> URLSession {
        if let existing = direct ? directSession : session {
            return existing
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        if direct {
            // A system proxy would intercept a loopback address. An empty dictionary means "use
            // the system's settings" on some macOS versions, so each kind is turned off by name.
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: 0,
                kCFNetworkProxiesHTTPSEnable as String: 0,
                kCFNetworkProxiesSOCKSEnable as String: 0,
            ]
        }
        let made = URLSession(configuration: configuration)
        if direct {
            directSession = made
        } else {
            session = made
        }
        return made
    }

    /// The string value of an option, or nil if it's missing, `undefined` or `null`
    private static func string(_ options: JSValue, _ key: String) -> String? {
        guard let value = options.forProperty(key), !value.isUndefined, !value.isNull else { return nil }
        return value.toString()
    }
}

nonisolated extension HSHTTPRequestOutcome {
    /// Turns what URLSession reported into an outcome, writing the body to `saveTo` if asked.
    /// Runs on URLSession's queue.
    /// - Parameters:
    ///   - data: The response body, from a data or upload task
    ///   - downloaded: The file the body was downloaded to, from a download task
    ///   - saveTo: Where the caller wants the body saved
    static func make(data: Data?, response: URLResponse?, error: Error?, downloaded: URL?, saveTo: String?) -> HSHTTPRequestOutcome {
        if let error = error as NSError? {
            return HSHTTPRequestOutcome(error: error.code == NSURLErrorCancelled ? "cancelled" : error.localizedDescription)
        }

        var outcome = HSHTTPRequestOutcome()
        if let http = response as? HTTPURLResponse {
            outcome.status = http.statusCode
            for (name, value) in http.allHeaderFields {
                outcome.headers["\(name)"] = "\(value)"
            }
        }

        // An error status comes with an error page for a body, which must not replace the file
        // the caller asked for. The status is the answer.
        let isErrorStatus = outcome.status >= 400
        let fileManager = FileManager.default
        let destination = saveTo.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }

        if let downloaded {
            guard !isErrorStatus, let destination else {
                try? fileManager.removeItem(at: downloaded)
                return outcome
            }
            do {
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: downloaded, to: destination)
            } catch {
                outcome.error = "saveTo failed: \(error.localizedDescription)"
            }
            return outcome
        }

        guard let data else {
            outcome.body = ""
            return outcome
        }
        if let destination, !isErrorStatus {
            do {
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
                try data.write(to: destination)
            } catch {
                outcome.error = "saveTo failed: \(error.localizedDescription)"
            }
        } else {
            outcome.body = String(data: data, encoding: .utf8) ?? ""
        }
        return outcome
    }
}
