import XCTest

@testable import Sentori

/// Events a send failed for are on disk until the server has answered for
/// them, whatever happens to the process in between.
///
/// `SentoriSpillTest.kt` makes the same assertions.
final class SentoriSpillTests: XCTestCase {
    private let main = SentoriConfig(
        token: "st_main", ingestUrl: "http://127.0.0.1:9", release: "app@1.0.0", environment: "test")
    private let other = SentoriConfig(
        token: "st_other", ingestUrl: "http://127.0.0.1:9", release: "app@1.0.0", environment: "test")
    /// The ids of every envelope, written on the worker and read once it is idle.
    private var sent: [[String]] = []

    override func setUp() {
        super.setUp()
        SentoriTransport.__resetForTests()
        SentoriConfig.__resetForTests()
        launch()
    }

    override func tearDown() {
        SentoriTransport.__resetForTests()
        SentoriConfig.__resetForTests()
        super.tearDown()
    }

    /// `outcome` is 0 for accepted, 1 for refused, 2 for failed.
    private func launch(_ outcome: Int = 0, onSend: (([String]) -> Void)? = nil) {
        SentoriTransport.__resetForTests()
        SentoriConfig.set(main)
        sent = []
        SentoriTransport.forcedOutcomeForTests = outcome
        SentoriTransport.onSendForTests = { [unowned self] events in
            let ids = events.map { $0["id"] as! String }
            sent.append(ids)
            onSend?(ids)
        }
    }

    private func save(_ ids: [String], for config: SentoriConfig? = nil) {
        let rows = ids.map { ["id": $0, SentoriConfig.routeKey: (config ?? main).routeID] }
        XCTAssertEqual(SentoriSpill.append(rows), 0)
    }

    private func ids(_ range: ClosedRange<Int>) -> [String] { range.map { "e\($0)" } }

    private var saved: [String] { SentoriSpill.read().map { $0["id"] as! String } }

    /// Every resend step puts at most two blocks behind the one it is.
    private func settle() {
        for _ in 0..<40 {
            let done = expectation(description: "the worker got here")
            SentoriTransport.background { done.fulfill() }
            wait(for: [done], timeout: 60)
        }
    }

    func testAProcessThatEndsBeforeTheAnswerLosesNothing() {
        for catalog in [false, true] {
            var onDisk: [[String: Any]] = []
            launch { _ in onDisk = SentoriSpill.read() }
            if catalog { SentoriConfig.register([main, other], legacy: main) }
            save(ids(1...3))
            SentoriTransport.start()
            settle()
            XCTAssertEqual(onDisk.map { $0["id"] as? String }, ids(1...3), "all a killed process leaves behind")

            launch()
            XCTAssertEqual(SentoriSpill.append(onDisk), 0)
            SentoriTransport.start()
            settle()
            XCTAssertEqual(sent, [ids(1...3)])
            XCTAssertEqual(saved, [])
        }
    }

    func testARefusalIsAnAnswer() {
        launch(1)
        save(ids(1...150))
        SentoriTransport.start()
        settle()
        XCTAssertEqual(sent, [ids(1...100), ids(101...150)])
        XCTAssertEqual(saved, [])
    }

    func testAFailedResendKeepsWhatWasSavedAndTriesOneBatch() {
        launch(2)
        save(ids(1...250))
        SentoriTransport.start()
        SentoriTransport.start()
        settle()
        XCTAssertEqual(sent, Array(repeating: ids(1...100), count: 3), "three attempts, however much is saved")
        XCTAssertEqual(saved, ids(1...250))

        SentoriTransport.forcedOutcomeForTests = 0
        sent = []
        SentoriTransport.start()
        SentoriTransport.start()
        settle()
        XCTAssertEqual(sent, [ids(1...100), ids(101...200), ids(201...250)], "each once and in order")
        XCTAssertEqual(saved, [])
    }

    /// The resend goes on for the other destination, so the file is
    /// rewritten after the new event was added to it.
    func testAnEventThatFailsDuringTheResendIsSavedToo() {
        launch { ids in
            if ids == self.ids(1...100) {
                SentoriTransport.enqueue(["id": "new"])
                SentoriTransport.flush()
            }
            SentoriTransport.forcedOutcomeForTests = ids == ["new"] ? 2 : 0
        }
        SentoriConfig.register([main, other], legacy: main)
        save(ids(1...150))
        save(["o1"], for: other)
        SentoriTransport.start()
        settle()
        XCTAssertEqual(sent, [ids(1...100), ["new"], ["new"], ["new"], ["o1"]])
        XCTAssertEqual(saved, ids(101...150) + ["new"])
    }

    /// The server refuses a request over 2 MB whatever is in it.
    func testLargeEventsGoOutInSmallerBatches() {
        let rows = (1...5).map { ["id": "e\($0)", "note": String(repeating: "x", count: $0 == 3 ? 3_000_000 : 400_000)] }
        XCTAssertEqual(SentoriSpill.append(rows), 0)
        SentoriTransport.start()
        settle()
        XCTAssertEqual(sent, [ids(1...2), ids(3...3), ids(4...5)])
        XCTAssertEqual(saved, [])
    }

    func testNewEventsWaitForOneSavedBatchAtMost() {
        launch { ids in
            guard ids.first == "e1" else { return }
            SentoriTransport.enqueue(["id": "during"])
            SentoriTransport.flush()
        }
        save(ids(1...250))
        let started = DispatchSemaphore(value: 0)
        SentoriTransport.background { started.wait() }
        SentoriTransport.start()
        SentoriTransport.enqueue(["id": "before"])
        started.signal()
        settle()
        XCTAssertEqual(sent, [["before"], ids(1...100), ["during"], ids(101...200), ids(201...250)])
    }

    func testADestinationThatIsAwayDoesNotHoldUpAnother() {
        launch { ids in SentoriTransport.forcedOutcomeForTests = ids[0].hasPrefix("e") ? 2 : 0 }
        SentoriConfig.register([main, other], legacy: main)
        XCTAssertEqual(SentoriSpill.append([["id": "e0"]]), 0, "from before events had a destination")
        save(ids(1...150))
        save(["o1", "o2"], for: other)
        SentoriTransport.start()
        settle()
        XCTAssertEqual(sent, Array(repeating: ids(0...99), count: 3) + [["o1", "o2"]])
        XCTAssertEqual(saved, ids(0...150))
    }

    func testRewritingTheFileChangesNothingInIt() throws {
        XCTAssertEqual(SentoriSpill.append([["id": "a", "inApp": true, "line": 12]]), 0)
        XCTAssertEqual(SentoriSpill.append([["id": "b", "ratio": Double.nan]]), 0)
        let rows = SentoriSpill.read()
        let first = try JSONSerialization.data(withJSONObject: rows[0], options: .sortedKeys)
        XCTAssertEqual(String(decoding: first, as: UTF8.self), #"{"id":"a","inApp":true,"line":12}"#)
        XCTAssertEqual(rows[1]["ratio"] as? String, "NaN")
    }

    func testKeepsTheNewestThousand() {
        launch(2)
        save(ids(1...1000))
        SentoriTransport.enqueue(["id": "new"])
        SentoriTransport.start()
        settle()
        XCTAssertEqual(saved, ids(2...1000) + ["new"])
        XCTAssertEqual(SentoriTransport.__peekDropped(), 1)
    }

    func testAFileThatCannotBeRewrittenIsNotSentAgainAndAgain() throws {
        launch()
        save(ids(1...150))
        let support = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let path = support.appendingPathComponent("sentori").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        SentoriTransport.start()
        settle()
        XCTAssertEqual(sent, [ids(1...100)])
        XCTAssertEqual(saved, ids(1...150))
    }
}
