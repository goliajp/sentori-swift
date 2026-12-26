import XCTest

@testable import Sentori

/// How long an answer grants, and what a renewal changes.
final class SentoriFlagLeaseTests: XCTestCase {
    private let minute: TimeInterval = 60
    private let hour: TimeInterval = 3600
    private var rig: FlagRig!

    override func setUp() {
        super.setUp()
        rig = FlagRig()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: rig.directory)
        rig = nil
        SentoriConfig.__resetForTests()
        super.tearDown()
    }

    private func log(_ key: String = FlagRig.key) -> FlagLog {
        let log = FlagLog()
        _ = rig.state.observe(key) { log.add($0.rawValue) }
        return log
    }

    private func expect(_ log: FlagLog, _ entries: [String], line: UInt = #line) {
        let done = expectation(description: "earlier callbacks ran")
        rig.state.onReady { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(log.all, entries, line: line)
    }

    /// An app suspended with the answer in its socket reads it hours later.
    func testALeaseCountsFromTheRequest() {
        rig.open()
        rig.clock.pass(3 * hour)
        rig.reply(FlagRig.granted(hours: 1))
        XCTAssertEqual(rig.peek().cause, .expired)
        XCTAssertFalse(rig.peek().value)
        XCTAssertEqual(rig.sent.map(\.etag), [nil, "\"g7-p41\""], "asked again at once")
        rig.reply(FlagRig.unchanged(hours: 1))
        XCTAssertTrue(rig.peek().value)
        XCTAssertEqual(rig.sent.count, 2)

        rig.pass(45 * minute)
        XCTAssertEqual(rig.sent.count, 3)
        rig.clock.pass(3 * hour)
        rig.reply(FlagRig.unchanged(hours: 1))
        XCTAssertEqual(rig.peek().cause, .expired, "a 304 is no better")
        XCTAssertEqual(rig.sent.count, 4)

        rig.clock.pass(3 * hour)
        rig.reply(FlagRig.granted(version: 42, hours: 1))
        XCTAssertEqual(rig.peek().rulesetVersion, 42)
        XCTAssertEqual(rig.sent.count, 4, "no loop")
        rig.pass(15 * minute - 1)
        XCTAssertEqual(rig.sent.count, 4)
        rig.pass(1)
        XCTAssertEqual(rig.sent.count, 5, "a failure like any other")
    }

    /// Waking up, the app can read the answer before or after it is told
    /// that it is active.
    func testAnAppSuspendedWithItsRequestOutAsksAgainWhenItIsBack() {
        for activeFirst in [true, false] {
            rig = FlagRig()
            rig.open()
            rig.background()
            rig.clock.pass(3 * hour)
            if activeFirst { rig.foreground() }
            rig.reply(FlagRig.granted(hours: 1))
            XCTAssertEqual(rig.peek().cause, .expired)
            if !activeFirst {
                XCTAssertEqual(rig.sent.count, 1, "nothing is sent from the background")
                rig.foreground()
            }
            XCTAssertEqual(rig.sent.map(\.etag), [nil, "\"g7-p41\""])
            rig.reply(FlagRig.unchanged(hours: 1))
            XCTAssertTrue(rig.peek().value)
            try? FileManager.default.removeItem(at: rig.directory)
        }
    }

    func testALateAnswerGrantsOnlyWhatIsLeft() {
        rig.open()
        let heard = log()
        rig.clock.pass(40 * minute)
        rig.reply(FlagRig.granted(hours: 1))
        XCTAssertTrue(rig.peek().value)
        rig.pass(20 * minute - 1)
        XCTAssertTrue(rig.peek().value)
        rig.pass(1)
        XCTAssertEqual(rig.peek().cause, .expired)
        expect(heard, ["expired"])
    }

    func testA304ReplacesTheLeaseAlsoWithAShorterOne() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        let heard = log()
        rig.answer = { FlagRig.unchanged(hours: 1) }
        rig.background()
        rig.pass(2 * hour)
        rig.foreground()
        rig.answer = nil
        rig.pass(59 * minute)
        XCTAssertTrue(rig.peek().value)
        rig.pass(minute)
        XCTAssertEqual(rig.peek().cause, .expired)
        expect(heard, ["expired"])
        rig.launch()
        rig.open()
        XCTAssertEqual(rig.peek().cause, .expired, "the shorter lease was stored")
    }

    func testA304WithoutALeaseChangesNothing() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        rig.answer = { FlagRig.http(304) }
        rig.pass(18 * hour + 15 * minute)
        XCTAssertEqual(rig.sent.map(\.etag), [nil, "\"g7-p41\"", "\"g7-p41\""], "retried like a failure")
        XCTAssertTrue(rig.peek().value)
        rig.answer = { [rig] in rig!.sent.last?.etag == nil ? FlagRig.granted() : FlagRig.http(304) }
        rig.pass(7 * hour)
        XCTAssertNil(rig.sent.last?.etag, "without a lease only a full response helps")
        XCTAssertTrue(rig.peek().value)
    }

    func testTheEndOfTheLeaseReachesObserversWithoutANetworkCall() {
        rig.answer = { FlagRig.granted(hours: 1) }
        rig.open()
        let handle = rig.peek().handle
        let heard = log()
        rig.answer = nil
        rig.pass(hour - 1)
        XCTAssertTrue(handle.isValid)
        let asked = rig.sent.count
        rig.pass(1)
        XCTAssertFalse(handle.isValid)
        expect(heard, ["expired"])
        XCTAssertEqual(rig.sent.count, asked)
    }
}
