import Network
import XCTest

@testable import Sentori

/// The request on a real socket, and what the system's HTTP client makes
/// of the answers.
final class SentoriFlagFetcherTests: XCTestCase {
    /// Answers every connection with the same bytes and keeps the requests.
    private final class Server: @unchecked Sendable {
        let requests = FlagLog()
        private let listener: NWListener
        private let queue = DispatchQueue(label: "flag-test-server")

        init(_ response: String) throws {
            listener = try NWListener(using: .tcp, on: .any)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { [requests, queue] connection in
                connection.start(queue: queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                    requests.add(String(decoding: data ?? Data(), as: UTF8.self))
                    connection.send(
                        content: Data(response.utf8),
                        completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            listener.start(queue: queue)
            guard ready.wait(timeout: .now() + 10) == .success else { throw POSIXError(.ETIMEDOUT) }
        }

        var url: String { "http://127.0.0.1:\(listener.port!.rawValue)" }
        func stop() { listener.cancel() }
    }

    private func ask(_ response: String, etag: String? = nil) throws -> (SentoriFlagAnswer, String) {
        let server = try Server(response)
        defer { server.stop() }
        let config = SentoriConfig(
            token: "st_a", ingestUrl: server.url, release: "a@1", environment: "a+b &c", group: "é/1")
        let scope = try XCTUnwrap(SentoriFlagScope(config))
        let done = expectation(description: "answered")
        var answer = SentoriFlagAnswer.deadToken
        SentoriFlagFetcher.send(scope, etag: etag) {
            answer = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        return (answer, server.requests.all.first ?? "")
    }

    private func response(_ status: String, _ headers: String = "", _ body: String = "") -> String {
        "HTTP/1.1 \(status)\r\n\(headers)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    func testAsksTheWayTheProtocolSays() throws {
        let body = String(decoding: FlagFixture.body([]), as: UTF8.self)
        let tag = "W/\"019e2b7c-g7-k38-p41-8c1f\""
        let (answer, request) = try ask(response("200 OK", "ETag: \(tag)\r\n", body), etag: "\"any, tag\"")
        guard case .fresh(_, let ruleset, let etag, let seconds) = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(ruleset.version, 41)
        XCTAssertEqual(etag, tag)
        XCTAssertEqual(seconds, 86_400)
        XCTAssertTrue(
            request.hasPrefix(
                "GET /v1/flags?environment=a%2Bb%20%26c&platform=ios&schema=1&group=%C3%A9/1 HTTP/1.1\r\n"),
            request)
        for header in [
            "authorization: bearer st_a", "if-none-match: \"any, tag\"",
            "sentori-sdk: swift/\(SentoriVersion.current)", "accept-encoding: gzip",
        ] { XCTAssertTrue(request.lowercased().contains(header), "\(header) in \(request)") }
    }

    func testSeesA304ItselfAndItsLease() throws {
        let lease = "instance=019e/7; version=41; issued=2026-12-24T03:00:00Z; expires=2026-12-24T04:00:00Z; authorized=none"
        let (answer, _) = try ask(response("304 Not Modified", "Sentori-Flags-Lease: \(lease)\r\n"), etag: "\"a\"")
        guard case .unchanged(.lease(let instance, 41, 3_600)) = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(instance, "019e/7")
        guard case .unchanged(.absent) = try ask(response("304 Not Modified"), etag: "\"a\"").0 else {
            return XCTFail("no lease header")
        }
    }

    func testTellsSentorisOwn401FromAnyOther() throws {
        let ours = response("401 Unauthorized", "", #"{"error":"unauthorized","hint":"x"}"#)
        guard case .deadToken = try ask(ours).0 else { return XCTFail("ours") }
        let portal = response("401 Unauthorized", "WWW-Authenticate: Basic realm=\"x\"\r\n", "unauthorized")
        guard case .failed = try ask(portal).0 else { return XCTFail("a portal") }
    }

    func testABrokenConnectionIsAFailure() throws {
        guard case .failed = try ask("HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n{\"schema").0 else {
            return XCTFail("cut off")
        }
        guard case .failed = try ask("").0 else { return XCTFail("closed") }
    }
}
