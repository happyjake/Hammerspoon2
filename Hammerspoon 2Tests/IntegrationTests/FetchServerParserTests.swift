//
//  FetchServerParserTests.swift
//  Hammerspoon 2Tests
//
//  Fork-only. The request parser behind hs.httpserver.serve(), on its own.
//

import Testing
import Foundation
@testable import Hammerspoon_2

@Suite("hs.httpserver.serve request parser tests", .serialized)
struct FetchServerParserTests {
    private func status(of parser: FetchServerParser) -> Int? {
        if case .error(let status, _) = parser.state {
            return status
        }
        return nil
    }

    private func allocatedBytes() -> Int {
        var statistics = malloc_statistics_t()
        unsafe malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }

    @Test("A request is read with its method, target, headers and body")
    func testSimpleRequest() throws {
        let parser = FetchServerParser()
        parser.append(Data("POST /path?q=1 HTTP/1.1\r\nHost: localhost\r\nX-Two:  spaced  \r\nContent-Length: 5\r\n\r\nhello".utf8))
        let request = try #require(parser.takeIfComplete())
        #expect(request.method == "POST")
        #expect(request.target == "/path?q=1")
        #expect(request.httpVersion == "HTTP/1.1")
        #expect(request.header("host") == "localhost")
        #expect(request.header("X-TWO") == "spaced")
        #expect(request.header("missing") == nil)
        #expect(request.body == Data("hello".utf8))
        #expect(!parser.hasBufferedBytes)
        #expect(parser.takeIfComplete() == nil)
    }

    @Test("A large body, then a pipelined request that arrives in two pieces")
    func testLargeBodyThenFragmentedPipelinedRequest() throws {
        let parser = FetchServerParser()
        var bytes = Data("POST /large HTTP/1.1\r\nContent-Length: 8388608\r\n\r\n".utf8)
        bytes.append(Data(repeating: 120, count: 8 * 1024 * 1024))
        bytes.append(Data("POST /small HTTP/1.1\r\nContent-Length: 3\r\n\r\na".utf8))
        parser.append(bytes)
        let large = try #require(parser.takeIfComplete())
        #expect(large.body.count == 8 * 1024 * 1024)
        #expect(parser.hasBufferedBytes)
        parser.append(Data("bc".utf8))
        let small = try #require(parser.takeIfComplete())
        #expect(small.target == "/small")
        #expect(small.body == Data("abc".utf8))
    }

    @Test("A chunked body that arrives a byte at a time, and the requests after it")
    func testFragmentedChunkedBodyKeepsNextRequest() throws {
        let parser = FetchServerParser()
        let bytes = Data(("POST /chunked HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n" +
            "3\r\nabc\r\n2;extension=1\r\nde\r\n0\r\nX-Trailer: yes\r\n\r\n").utf8)
        for byte in bytes {
            parser.append(Data([byte]))
        }
        #expect(try #require(parser.takeIfComplete()).body == Data("abcde".utf8))
        parser.append(Data("GET /one HTTP/1.1\r\n\r\nGET /two HTTP/1.1\r\n\r\n".utf8))
        #expect(try #require(parser.takeIfComplete()).target == "/one")
        parser.append(Data())
        #expect(try #require(parser.takeIfComplete()).target == "/two")
    }

    @Test("A parser that has given up a large request holds none of it")
    func testCompletedParsersReleaseLargeBodies() throws {
        let parsers = (0..<10).map { _ in FetchServerParser() }
        let baseline = allocatedBytes()
        for parser in parsers {
            autoreleasepool {
                var bytes = Data("POST / HTTP/1.1\r\nContent-Length: 8388608\r\n\r\n".utf8)
                bytes.append(Data(repeating: 120, count: 8 * 1024 * 1024))
                bytes.append(Data("GET /next HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
                parser.append(bytes)
            }
        }
        // The same measurement does see the bodies while the parsers hold them
        #expect(allocatedBytes() - baseline > 70 * 1024 * 1024)
        for parser in parsers {
            autoreleasepool {
                #expect(parser.takeIfComplete()?.body.count == 8 * 1024 * 1024)
            }
        }
        #expect(allocatedBytes() - baseline < 8 * 1024 * 1024)
        for parser in parsers {
            parser.append(Data())
            #expect(try #require(parser.takeIfComplete()).target == "/next")
        }
    }

    @Test("Requests that cannot be parsed are refused with the right status", arguments: [
        ("NONSENSE\r\n\r\n", 400),
        ("GET / HTTP/2.0\r\n\r\n", 505),
        ("GET / HTTP/1.1\r\nNo colon here\r\n\r\n", 400),
        ("GET / HTTP/1.1\r\nHost: a\r\n folded\r\n\r\n", 400),
        ("POST / HTTP/1.1\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n", 400),
        ("POST / HTTP/1.1\r\nContent-Length: many\r\n\r\n", 400),
        ("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", 400),
        ("POST / HTTP/1.1\r\nContent-Length: 33554433\r\n\r\n", 413),
        ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", 400),
        ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\n", 400),
        // A chunk size that would overflow when added to what has been read
        ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nx\r\n7fffffffffffffff\r\n", 413),
        ("GET / HTTP/1.1\r\nX-Large: \(String(repeating: "x", count: 9000))\r\n\r\n", 431),
    ])
    func testRefusedRequests(request: String, expected: Int) {
        let parser = FetchServerParser()
        parser.append(Data(request.utf8))
        #expect(status(of: parser) == expected)
        #expect(parser.takeIfComplete() == nil)
    }

    @Test("A line that never ends is refused, not buffered without limit")
    func testEndlessLine() {
        let parser = FetchServerParser()
        parser.append(Data("GET /".utf8))
        for _ in 0..<16 {
            parser.append(Data(repeating: 120, count: 8 * 1024))
            if status(of: parser) != nil { break }
        }
        #expect(status(of: parser) == 431)

        // A long line that arrives whole is read
        let whole = FetchServerParser()
        let target = "/" + String(repeating: "y", count: 100_000)
        whole.append(Data("GET \(target) HTTP/1.1\r\n\r\n".utf8))
        #expect(whole.takeIfComplete()?.target == target)
    }
}
