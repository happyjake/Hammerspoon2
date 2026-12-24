//
//  HSHTTPRequestHandle.swift
//  Hammerspoon 2
//
//  Fork-only. What hs.http.request() returns: the request while it is in flight, so that it
//  can be cancelled. A long poll has to end when its window closes or its connection is
//  reconfigured, and a Promise cannot say that.
//

import Foundation
import JavaScriptCore

/// A request started by `hs.http.request()`. Keep it if the request may have to be cancelled.
@objc protocol HSHTTPRequestHandleAPI: HSTypeAPI, JSExport {
    /// Cancel the request. Its callback is called with the error `"cancelled"`. Cancelling a
    /// request that has already finished does nothing.
    /// - Example:
    /// ```js
    /// const poll = hs.http.request({ url: "http://127.0.0.1:8473/clip?wait=25000" }, (error, result) => {})
    /// poll.cancel()
    /// ```
    @objc func cancel()
}

/// What a finished request is reported as. Built off the main actor, where URLSession calls
/// back, so it holds values only.
nonisolated struct HSHTTPRequestOutcome: Sendable {
    var error: String?
    var status = 0
    var headers: [String: String] = [:]
    /// The response body as text. nil when it was saved to a file.
    var body: String?

    /// The `(error, result)` the request's callback is called with
    var callbackArguments: [Any] {
        if let error {
            return [error, NSNull()]
        }
        var result: [String: Any] = ["status": status, "headers": headers]
        if let body {
            result["body"] = body
        }
        return [NSNull(), result]
    }
}

@_documentation(visibility: private)
@MainActor
@objc class HSHTTPRequestHandle: NSObject, HSHTTPRequestHandleAPI, HSTrackedObject {
    @objc var typeName = "HSHTTPRequestHandle"

    /// The method and the URL without its query, for `toString()`
    private let summary: String
    private var callback: JSCallback?
    private weak var tracker: HSObjectTracker<HSHTTPRequestHandle>?

    // A request in flight is active: it stays alive with its callback until it has finished,
    // even if the user dropped the handle.
    private var task: URLSessionTask? {
        didSet {
            tracker?.setActive(self, task != nil, finishesOnItsOwn: true)
        }
    }

    init(summary: String, callback: JSFunction?, tracker: HSObjectTracker<HSHTTPRequestHandle>?) {
        self.summary = summary
        self.tracker = tracker
        super.init()
        self.callback = callback.flatMap { JSCallback(value: $0, owner: self, silentOnUndefined: true) }
    }

    isolated deinit {
        destroy()
        AKGarbage("deinit of HSHTTPRequestHandle: \(summary)")
    }

    @objc func toString() -> String {
        "<\(typeName): \(summary), \(task == nil ? "finished" : "in flight")>"
    }

    nonisolated override var description: String {
        MainActor.assumeIsolated { toString() }
    }

    /// Starts `task`, whose completion must call `finish(_:)`
    func begin(_ task: URLSessionTask) {
        self.task = task
        task.resume()
    }

    /// Reports the request's outcome to its callback, once.
    func finish(_ outcome: HSHTTPRequestOutcome) {
        // Destroyed by module shutdown, which reports nothing
        guard task != nil else { return }

        // The request is over before the callback runs, whatever the callback does, so it is
        // made inactive first, with the function held here.
        let function = callback?.value
        task = nil
        callback?.detach(from: self)
        callback = nil
        function?.callSafely(withArguments: outcome.callbackArguments, context: "hs.http.request callback")
    }

    @objc func cancel() {
        // URLSession then completes the task with NSURLErrorCancelled, which is reported as "cancelled"
        task?.cancel()
    }

    func destroy() {
        task?.cancel()
        task = nil
        callback?.detach(from: self)
        callback = nil
    }
}
