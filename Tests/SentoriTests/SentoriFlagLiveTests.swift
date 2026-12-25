#if canImport(UIKit)
    import UIKit
#endif
import XCTest

@testable import Sentori

/// Flags from a running server, changed while the device watches.
///
/// `scripts/ios-live-ingest.sh` starts the server and a control process
/// and writes where they are. Under that script a missing server fails;
/// a plain run of the package has none and skips. Hours pass on the
/// rig's clock, every request and answer is real.
final class SentoriFlagLiveTests: XCTestCase {
    private struct Traffic: Decodable {
        let up: Int
        let down: Int
    }

    private let hour: TimeInterval = 3600
    private var server: [String: String] = [:]
    private var environment = ""
    private var rig: FlagRig!
    private var renewals = 0

    override func setUpWithError() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/live-server.json")
        let found = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode([String: String].self, from: $0)
        }
        guard let found, found["control"] != nil else {
            guard ProcessInfo.processInfo.environment["SENTORI_LIVE"] == nil else {
                throw XCTestError(.failureWhileWaiting, userInfo: [NSLocalizedDescriptionKey: "no server at \(file.path)"])
            }
            throw XCTSkip("no \(file.path): run scripts/ios-live-ingest.sh")
        }
        server = found
        environment = "live-\(UUID().uuidString.lowercased().prefix(8))"
        rig = FlagRig()
        rig.network = { [unowned self] in fetch($0, $1) }
    }

    override func tearDown() {
        if let rig { try? FileManager.default.removeItem(at: rig.directory) }
        rig = nil
        SentoriConfig.__resetForTests()
        super.tearDown()
    }

    private func fetch(_ scope: SentoriFlagScope, _ etag: String?) -> SentoriFlagAnswer {
        let done = DispatchSemaphore(value: 0)
        var answer = SentoriFlagAnswer.failed(SentoriFlagFailure())
        SentoriFlagFetcher.send(scope, etag: etag) {
            answer = $0
            done.signal()
        }
        done.wait()
        if case .unchanged(.lease) = answer { renewals += 1 }
        return answer
    }

    @discardableResult
    private func control(_ step: String, _ arguments: [String: Any] = [:]) throws -> Traffic {
        var request = URLRequest(url: URL(string: "\(server["control"]!)/\(step)")!, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(
            withJSONObject: arguments.merging(["environment": environment]) { given, _ in given })
        var result = (Data(), 0)
        let done = expectation(description: step)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            result = (data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 130)
        XCTAssertEqual(result.1, 200, "\(step): \(String(decoding: result.0, as: UTF8.self))")
        return try JSONDecoder().decode(Traffic.self, from: result.0)
    }

    private func config(token: String? = nil, environment: String? = nil, group: String? = nil, base: String? = nil)
        -> SentoriConfig
    {
        SentoriConfig(
            token: token ?? server["token"]!, ingestUrl: base ?? server["base"]!, release: "swift@1",
            environment: environment ?? self.environment, group: group)
    }

    private func open(_ config: SentoriConfig) {
        rig.launch(config)
        rig.open()
    }

    private func observe() -> FlagLog {
        let log = FlagLog()
        _ = rig.state.observe(FlagRig.key) { log.add($0.rawValue) }
        return log
    }

    private func expect(_ log: FlagLog, _ entries: [String], line: UInt = #line) {
        let done = expectation(description: "earlier callbacks ran")
        rig.state.onReady { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(log.all, entries, line: line)
    }

    func testAGrantAKillAndItsRepeal() throws {
        try control("grant")
        open(config())
        let granted = rig.peek()
        XCTAssertTrue(granted.value, granted.cause.rawValue)
        let heard = observe()
        try control("kill")
        rig.pass(18 * hour)
        XCTAssertEqual(rig.peek().cause, .killed)
        XCTAssertFalse(rig.peek().value)
        XCTAssertFalse(granted.handle.isValid)
        expect(heard, ["killed"])
        try control("unkill")
        rig.pass(18 * hour)
        XCTAssertTrue(rig.peek().value)
        XCTAssertEqual(rig.sent.count, 3)
    }

    func testA304RenewsTheLeaseAndCanShortenIt() throws {
        try control("grant")
        open(config())
        rig.pass(18 * hour)
        rig.pass(12 * hour)
        XCTAssertTrue(rig.peek().value, "30 hours into a lease of 24")
        let heard = observe()
        try control("lease", ["seconds": 3600])
        rig.pass(6 * hour)
        XCTAssertEqual(rig.sent.count, 3)
        XCTAssertEqual(renewals, 2)
        rig.network = { _, _ in .failed(SentoriFlagFailure()) }
        rig.pass(hour - 1)
        XCTAssertTrue(rig.peek().value)
        rig.pass(1)
        XCTAssertEqual(rig.peek().cause, .expired)
        expect(heard, ["expired"])
    }

    func testTakesTheLowerVersionOfARestoredServer() throws {
        try control("grant")
        try control("kill")
        try control("unkill")
        open(config())
        let before = try XCTUnwrap(rig.peek().rulesetVersion)
        try control("restore")
        rig.pass(18 * hour)
        rig.state.endVisit()
        XCTAssertEqual(rig.peek().cause, .held)
        XCTAssertLessThan(try XCTUnwrap(rig.peek().rulesetVersion), before)
    }

    func testRefusals() throws {
        try control("grant")
        open(config())
        XCTAssertEqual(rig.files.count, 1)

        rig.change(to: config(group: "p"))
        XCTAssertTrue(rig.peek().value)
        XCTAssertEqual(rig.files.count, 2)
        rig.change(to: config(environment: "\(environment)x"))
        XCTAssertEqual(rig.peek().cause, .held, "an environment nobody configured")
        let asked = rig.sent.count
        rig.change(to: config(environment: ""))
        XCTAssertEqual(rig.peek().cause, .noCache)
        XCTAssertEqual(rig.sent.count, asked)

        rig.change(to: config(token: "st_nobody"))
        rig.pass(3 * hour)
        XCTAssertEqual(rig.sent.count, asked + 1, "a dead token is not asked about again")
        XCTAssertEqual(rig.peek().cause, .noCache)
        for (token, environment) in [(server["api"]!, self.environment), (server["token"]!, String(repeating: "e", count: 129))] {
            let before = rig.sent.count
            rig.change(to: config(token: token, environment: environment))
            rig.pass(15 * 60)
            XCTAssertEqual(rig.sent.count, before + 2, "403 and 400 are retried")
        }
    }

    /// The public calls, the real timers and the system's notifications.
    func testThePublicPath() throws {
        try control("grant")
        SentoriLifecycle.__resetForTests()
        SentoriTransport.__resetForTests()
        let engine = SentoriFlagEngine(
            timing: SentoriFlagTiming(jitter: { 0 }), store: SentoriFlagStore(locate: { [rig] in rig!.directory }))
        SentoriFlags.engine = engine
        defer {
            engine.enteredBackground()
            SentoriFlags.engine = SentoriFlagEngine()
            SentoriLifecycle.__resetForTests()
            SentoriTransport.__resetForTests()
        }
        SentoriFlags.start()
        Sentori.start(config())
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let end = Date().addingTimeInterval(20)
        while !SentoriFlags.peek(FlagRig.key, safe: false).value, Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(SentoriFlags.bool(FlagRig.key, safe: false))
    }

    /// What one device sends and receives in a day, without TLS.
    func testAScriptedDay() throws {
        try control("grant", ["flags": 30])
        let device = config(base: server["proxy"]!)
        var total = (requests: 0, up: 0, down: 0)
        func phase(_ name: String, online: Bool = true, _ run: () -> Void) throws -> Int {
            try control("network", ["online": online])
            let before = rig.sent.count
            run()
            let traffic = try control("traffic")
            let requests = rig.sent.count - before
            total = (total.requests + requests, total.up + traffic.up, total.down + traffic.down)
            print("flag traffic: \(name): \(requests) requests, \(traffic.up) bytes up, \(traffic.down) bytes down")
            return requests
        }
        let first = try phase("60 minutes in the foreground") {
            open(device)
            rig.pass(hour)
            rig.background()
        }
        let pushes = try phase("ten background launches by push") {
            for _ in 0..<10 {
                rig.launch(device)
                rig.engine.start()
                rig.pass(hour / 2)
            }
        }
        let failing = try phase("one hour of failing network", online: false) {
            open(device)
            rig.pass(hour)
            rig.background()
        }
        let hold = try phase("8 hours in the foreground") {
            rig.pass(60)
            rig.foreground()
            rig.pass(8 * hour)
            rig.background()
        }
        print("flag traffic: the day: \(total.requests) requests, \(total.up) bytes up, \(total.down) bytes down")
        XCTAssertEqual([first, pushes, failing, hold], [1, 0, 3, 1])
        XCTAssertTrue(rig.peek().value)
        XCTAssertGreaterThan(total.down, 0)
        XCTAssertLessThan(total.up + total.down, 20 * 1024)
    }
}
