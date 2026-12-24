//
//  ForkJSCall.swift
//  Hammerspoon 2
//
//  Fork-only. `JSValue.callSafely(withArguments:context:)`, the way the fork's own modules call
//  a JavaScript callback from native code that no JavaScript is waiting on (an event tap, a
//  socket, a serial port). An exception the callback throws is logged with the name of the
//  native call site and cleared; it never reaches another caller.
//
//  Upstream modules use `JSCallback` and `JSContext.callCapturingException` instead. Use those
//  for a callback that runs inside a native call JavaScript made, where the exception belongs
//  to that caller.
//

import Foundation
import JavaScriptCore

/// Render a JavaScript exception as `[tag] Name: message`, then where it was thrown and its stack.
@_documentation(visibility: private)
nonisolated func formatJSException(_ exception: JSValue, context: String? = nil) -> String {
    func text(_ key: String) -> String? {
        guard let value = exception.objectForKeyedSubscript(key), !value.isUndefined, !value.isNull,
              let string = value.toString(), !string.isEmpty else { return nil }
        return string
    }
    let name = text("name") ?? "Error"
    let message = text("message") ?? exception.toString() ?? "(no message)"

    var head = context.map { "[\($0)] " } ?? ""
    head += "\(name): \(message)"

    if let source = text("sourceURL") {
        head += "\n    at \(source)"
        if let line = exception.objectForKeyedSubscript("line"), !line.isUndefined, !line.isNull {
            head += ":\(line.toInt32())"
            if let column = exception.objectForKeyedSubscript("column"), !column.isUndefined, !column.isNull {
                head += ":\(column.toInt32())"
            }
        }
    }
    if let stack = text("stack") {
        let frames = stack.split(separator: "\n", omittingEmptySubsequences: true).map { "    \($0)" }
        head += "\n" + frames.joined(separator: "\n")
    }
    return head
}

extension JSValue {
    /// Call a JavaScript function and trap any exception it throws.
    ///
    /// - Parameters:
    ///   - args: The arguments to pass
    ///   - callerContext: The native call site, to tag the log line with (e.g. `hs.ble onNotify`)
    /// - Returns: The function's result, or nil when it threw. The exception is logged with
    ///   `AKError` and cleared from the context.
    ///
    /// `nonisolated` like the `JSValue.call(withArguments:)` it wraps: several call sites are
    /// nonisolated closure types (notification observers, event monitors), and a `JSValue`
    /// cannot be carried into a `@MainActor` closure from them. JavaScript only ever runs on the
    /// main thread, so the one hop to the main actor (for the log) carries a `String` alone.
    @discardableResult
    nonisolated func callSafely(withArguments args: [Any], context callerContext: String) -> JSValue? {
        let result = self.call(withArguments: args)
        if let context = self.context, let exception = context.exception, !exception.isUndefined {
            let message = "JSException: " + formatJSException(exception, context: callerContext)
            context.exception = nil
            MainActor.assumeIsolated { AKError(message) }
            return nil
        }
        return result
    }
}
