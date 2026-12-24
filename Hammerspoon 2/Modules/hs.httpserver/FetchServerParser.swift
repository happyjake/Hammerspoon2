//
//  FetchServerParser.swift
//  Hammerspoon 2
//
//  Fork-only. The HTTP/1.1 request parser behind hs.httpserver.serve(). Streaming: feed bytes
//  with `append(_:)`, then read `state`. Handles Content-Length and chunked bodies, and rejects
//  folded headers (RFC 7230 §3.2.4).
//

import Foundation

/// Where a `FetchServerParser` is in the request it's reading
nonisolated enum FetchServerParserState: Sendable {
    case awaitingRequestLine
    case awaitingHeaders
    /// Content-Length body, with this many bytes still to come
    case awaitingBody(remaining: Int)
    case awaitingChunkSize
    case awaitingChunkData(remaining: Int)
    case awaitingChunkTrailerCRLF
    case awaitingChunkedTrailers
    case complete
    /// The request cannot be parsed. `status` is the HTTP status to answer with.
    case error(status: Int, message: String)
}

/// One request, as it came off the wire
nonisolated struct FetchServerRequest: Sendable {
    let method: String
    /// The request target, as sent: a path, with its query if it has one
    let target: String
    /// `"HTTP/1.0"` or `"HTTP/1.1"`
    let httpVersion: String
    let headers: [(name: String, value: String)]
    let body: Data

    /// The value of the first header with this name, compared without regard to case
    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

nonisolated final class FetchServerParser {
    private static let crlf = Data([0x0D, 0x0A])
    /// The longest request line or header line that's waited for. A line can be longer than
    /// this if it arrives whole, but nothing is buffered without limit while its end is awaited.
    private static let maxPendingLineBytes = 64 * 1024

    private var buffer = Data()
    private(set) var state: FetchServerParserState = .awaitingRequestLine

    // The request being read
    private var method = ""
    private var target = ""
    private var httpVersion = ""
    private var headers: [(name: String, value: String)] = []
    private var body = Data()

    let maxHeaderBytes: Int
    let maxBodyBytes: Int

    init(maxHeaderBytes: Int = 8 * 1024, maxBodyBytes: Int = 32 * 1024 * 1024) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
    }

    /// Forgets the request being read and everything buffered
    func reset() {
        buffer = Data()
        resetRequest()
    }

    /// Whether bytes of a following (pipelined) request have already arrived
    var hasBufferedBytes: Bool { !buffer.isEmpty }

    private func resetRequest() {
        state = .awaitingRequestLine
        method = ""
        target = ""
        httpVersion = ""
        headers = []
        body = Data()
    }

    /// Feeds bytes in, and reads as far as they go. Does nothing once a request is complete or
    /// has failed: take the request first.
    func append(_ data: Data) {
        if case .error = state { return }
        if case .complete = state { return }
        buffer.append(data)
        run()
    }

    /// The request, if one is complete. Its storage is released here. Bytes of a following
    /// request are kept: call `append(_:)`, with empty data if there's nothing new, to read them.
    func takeIfComplete() -> FetchServerRequest? {
        guard case .complete = state else { return nil }
        let request = FetchServerRequest(method: method, target: target, httpVersion: httpVersion,
                                         headers: headers, body: body)
        // What's left of the buffer can share the allocation a large body arrived in. Copying
        // the unread bytes into storage of their own lets that allocation go.
        buffer = buffer.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return Data() }
            return unsafe Data(bytes: base, count: bytes.count)
        }
        resetRequest()
        return request
    }

    private func run() {
        while true {
            switch state {
            case .awaitingRequestLine:
                guard let line = takeLine() else { return }
                if line.isEmpty { continue }   // a CRLF before the request line is allowed (RFC 7230 §3.5)
                guard parseRequestLine(line) else { return }
                state = .awaitingHeaders

            case .awaitingHeaders:
                guard let line = takeLine() else { return }
                if line.isEmpty {
                    guard decideBodyFraming() else { return }
                    continue
                }
                if line.first == 0x20 || line.first == 0x09 {
                    state = .error(status: 400, message: "obsolete line folding")
                    return
                }
                guard parseHeaderLine(line) else { return }
                if headersByteCount() > maxHeaderBytes {
                    state = .error(status: 431, message: "headers too large")
                    return
                }

            case .awaitingBody(let remaining):
                let take = min(remaining, buffer.count)
                if take == 0 { return }
                body.append(buffer.prefix(take))
                buffer.removeFirst(take)
                state = remaining == take ? .complete : .awaitingBody(remaining: remaining - take)

            case .awaitingChunkSize:
                guard let line = takeLine() else { return }
                // HEX [; chunk-ext], and the extensions are ignored
                guard let text = String(data: line, encoding: .ascii),
                      let size = Int((text.split(separator: ";").first ?? "").trimmingCharacters(in: .whitespaces), radix: 16),
                      size >= 0 else {
                    state = .error(status: 400, message: "bad chunk size")
                    return
                }
                if size == 0 {
                    state = .awaitingChunkedTrailers
                } else if size > maxBodyBytes - body.count {
                    state = .error(status: 413, message: "body too large")
                    return
                } else {
                    state = .awaitingChunkData(remaining: size)
                }

            case .awaitingChunkData(let remaining):
                let take = min(remaining, buffer.count)
                if take == 0 { return }
                body.append(buffer.prefix(take))
                buffer.removeFirst(take)
                state = remaining == take ? .awaitingChunkTrailerCRLF : .awaitingChunkData(remaining: remaining - take)

            case .awaitingChunkTrailerCRLF:
                guard let line = takeLine() else { return }
                guard line.isEmpty else {
                    state = .error(status: 400, message: "expected CRLF after chunk data")
                    return
                }
                state = .awaitingChunkSize

            case .awaitingChunkedTrailers:
                // Trailer headers are read and ignored
                guard let line = takeLine() else { return }
                if line.isEmpty {
                    state = .complete
                }

            case .complete, .error:
                return
            }
        }
    }

    // MARK: - Helpers

    /// Takes one CRLF-terminated line off the buffer, if a whole one is there
    private func takeLine() -> Data? {
        guard let end = buffer.range(of: Self.crlf) else {
            if buffer.count > Self.maxPendingLineBytes {
                state = .error(status: 431, message: "line too long")
            }
            return nil
        }
        let line = Data(buffer[buffer.startIndex..<end.lowerBound])
        buffer.removeSubrange(buffer.startIndex..<end.upperBound)
        return line
    }

    private func parseRequestLine(_ line: Data) -> Bool {
        guard let text = String(data: line, encoding: .utf8) else {
            state = .error(status: 400, message: "non-utf8 request line")
            return false
        }
        let parts = text.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            state = .error(status: 400, message: "malformed request line")
            return false
        }
        method = String(parts[0])
        target = String(parts[1])
        httpVersion = String(parts[2])
        guard httpVersion == "HTTP/1.0" || httpVersion == "HTTP/1.1" else {
            state = .error(status: 505, message: "unsupported HTTP version")
            return false
        }
        guard !method.isEmpty, !target.isEmpty else {
            state = .error(status: 400, message: "empty method/target")
            return false
        }
        return true
    }

    private func parseHeaderLine(_ line: Data) -> Bool {
        guard let text = String(data: line, encoding: .utf8) else {
            state = .error(status: 400, message: "non-utf8 header")
            return false
        }
        guard let colon = text.firstIndex(of: ":") else {
            state = .error(status: 400, message: "missing colon")
            return false
        }
        let name = text[..<colon].trimmingCharacters(in: .whitespaces)
        let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            state = .error(status: 400, message: "empty header name")
            return false
        }
        headers.append((name, value))
        if headers.count > 100 {
            state = .error(status: 431, message: "too many headers")
            return false
        }
        return true
    }

    private func headersByteCount() -> Int {
        headers.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 }
    }

    private func decideBodyFraming() -> Bool {
        func value(of name: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let contentLength = value(of: "content-length")
        let transferEncoding = value(of: "transfer-encoding")
        if contentLength != nil, transferEncoding != nil {
            state = .error(status: 400, message: "both content-length and transfer-encoding")
            return false
        }
        if let transferEncoding, transferEncoding.lowercased().contains("chunked") {
            state = .awaitingChunkSize
            return true
        }
        if let contentLength {
            // A length that cannot be read would leave the body to be taken for the next request
            guard let length = Int(contentLength.trimmingCharacters(in: .whitespaces)), length >= 0 else {
                state = .error(status: 400, message: "bad content-length")
                return false
            }
            if length > maxBodyBytes {
                state = .error(status: 413, message: "body too large")
                return false
            }
            state = length == 0 ? .complete : .awaitingBody(remaining: length)
            return true
        }
        // No framing means no body
        state = .complete
        return true
    }
}
