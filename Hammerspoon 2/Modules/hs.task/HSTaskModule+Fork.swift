//
//  HSTaskModule+Fork.swift
//  Hammerspoon 2
//
//  Fork-only additions to hs.task.
//

import Foundation
import JavaScriptCore

@objc protocol HSTaskModuleForkAPI: JSExport {
    /// Run a command and wait for it, returning what it wrote to its standard output.
    ///
    /// This blocks JavaScript until the command exits, so use it only for commands that finish
    /// at once (`ps`, `hostname`, `openssl rand`), where the answer is needed before the next
    /// line runs. Use `hs.task.runAsync()` for everything else. The command's standard error
    /// is discarded, and its standard input is empty.
    ///
    /// - Parameter launchPath: The full path to the executable to run
    /// - Parameter arguments: The arguments to pass to the executable
    /// - Returns: What the command wrote to its standard output, or `null` if it could not be started or its output is not UTF-8
    /// - Example:
    /// ```js
    /// const out = hs.task.runSync("/bin/ps", ["-axo", "pid,rss,comm"])
    /// ```
    @objc func runSync(_ launchPath: String, _ arguments: JSArray<String>) -> String?
}

extension HSTaskModule: HSTaskModuleForkAPI {
    func runSync(_ launchPath: String, _ arguments: JSArray<String>) -> String? {
        guard let arguments = convertJSArguments("hs.task.runSync()", {
            try arguments.toArray(of: String.self, named: "arguments")
        }) else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        // Not Process.waitUntilExit(), which runs the run loop while it waits, so timers and other
        // callbacks would run JavaScript in the middle of this call. Process calls its
        // terminationHandler off the main thread, so it can end the wait below.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            AKError("hs.task.runSync(): Failed to start \(launchPath): \(error.localizedDescription)")
            return nil
        }

        // Reads until everything that holds the pipe has closed it, which for a plain command
        // is when it exits. The pipe is closed here, not left for the collector.
        let reading = output.fileHandleForReading
        let data = (try? reading.readToEnd()) ?? Data()
        try? reading.close()
        exited.wait()
        return String(data: data, encoding: .utf8)
    }
}
