import XCTest

@testable import Sentori

/// When the device asks, and what each answer does to what it holds.
final class SentoriFlagEngineTests: XCTestCase {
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

    func testStartTouchesNoFileOnTheCallingThread() throws {
        rig.answer = { FlagRig.granted() }
        rig.open()
        let log = FlagLog()
        let note = { (what: String) in log.add(what + (Thread.isMainThread ? " on main" : " off main")) }
        let engine = SentoriFlagEngine(
            state: SentoriFlagState(clock: rig.clock.reading, readContext: { [:] }), clock: rig.clock.reading,
            store: SentoriFlagStore(locate: { [rig] in
                note("directory")
                return rig!.directory
            }),
            send: { _, _, _ in note("request") },
            readAppVersion: {
                note("bundle")
                return "6.1"
            }, watch: { _ in })

        // with its queue stopped, whatever start did itself would show
        engine.queue.suspend()
        engine.start()
        engine.start()
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(log.all, [])
        let early = engine.state.peek(FlagRig.key, safe: false)
        XCTAssertEqual(early.cause, .notReady)
        XCTAssertFalse(early.value)
        let ready = expectation(description: "onReady")
        engine.state.onReady {
            XCTAssertTrue(engine.state.peek(FlagRig.key, safe: false).value, "the early read was pinned")
            ready.fulfill()
        }
        engine.queue.resume()
        wait(for: [ready], timeout: 10)
        XCTAssertEqual(log.all.first, "bundle off main")
        XCTAssertEqual(Set(log.all), ["bundle off main", "directory off main"])
    }

    func testDoesNothingUntilStarted() {
        rig.engine.becameActive()
        rig.change(to: FlagRig.config("staging"))
        rig.pass(2 * hour)
        XCTAssertEqual(rig.peek().cause, .notReady)
        XCTAssertEqual(rig.sent, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.directory.path))
    }

    func testMakesNoRequestInTheBackground() {
        rig.answer = { FlagRig.granted() }
        rig.engine.start()
        rig.pass(30 * hour)
        XCTAssertEqual(rig.sent, [])
        XCTAssertEqual(rig.peek().cause, .noCache)
        rig.foreground()
        XCTAssertEqual(rig.sent.count, 1)
        XCTAssertTrue(rig.peek().value)
        rig.background()
        XCTAssertEqual(rig.pendingTimers, 0)
        rig.pass(30 * hour)
        XCTAssertEqual(rig.sent.count, 1)
    }

    func testAsksAtLaunchWhenTheCacheIsOlderThanFifteenMinutes() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        for (away, asks) in [(15 * minute, 1), (15 * minute + 1, 2)] {
            rig.background()
            rig.launch()
            rig.pass(away)
            rig.open()
            XCTAssertTrue(rig.peek().value)
            XCTAssertEqual(rig.sent.count, asks, "\(away)")
        }
        XCTAssertEqual(rig.sent.last?.etag, "\"g7-p41\"")
    }

    func testAsksOnReturnWhenTheCacheIsOlderThanAnHour() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        rig.background()
        rig.pass(hour)
        rig.foreground()
        XCTAssertEqual(rig.sent.count, 1)
        rig.background()
        rig.pass(1)
        rig.foreground()
        XCTAssertEqual(rig.sent.count, 2)
    }

    func testRenewsOncePerLeaseInTheForeground() {
        rig.answer = { [rig] in rig!.sent.count == 1 ? FlagRig.granted() : FlagRig.unchanged() }
        rig.open()
        rig.pass(40 * hour)
        XCTAssertEqual(rig.times, [0, 18 * hour, 36 * hour])
        XCTAssertTrue(rig.peek().value)
    }

    func testAFailedRenewalIsRetriedAndTheLeaseEndIsKept() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        let heard = log()
        rig.answer = { FlagRig.http(503) }
        rig.pass(20 * hour)
        XCTAssertEqual(rig.times, [0, 18 * hour, 18.25 * hour, 18.75 * hour, 19.75 * hour])
        XCTAssertTrue(rig.peek().value)
        rig.pass(4 * hour)
        XCTAssertEqual(rig.peek().cause, .expired)
        expect(heard, ["expired"])
        rig.answer = { FlagRig.granted() }
        rig.pass(hour)
        XCTAssertTrue(rig.peek().value)
        XCTAssertEqual(rig.pendingTimers, 2, "renewal and lease end")
    }

    func testRetriesAfterFifteenThenThirtyThenEverySixtyMinutes() {
        rig.open()
        rig.engine.queue.sync {}
        XCTAssertEqual(rig.times, [0], "the first request is on its way")
        rig = FlagRig()
        rig.answer = { .failed(SentoriFlagFailure()) }
        rig.open()
        rig.pass(3 * hour)
        XCTAssertEqual(rig.times, [0, 15 * minute, 45 * minute, 105 * minute, 165 * minute])
        rig.background()
        rig.pass(10 * hour)
        XCTAssertEqual(rig.sent.count, 5)
        XCTAssertEqual(rig.pendingTimers, 0)
    }

    func testAReturnAfterAFailureWaitsForFifteenMinutes() {
        rig.answer = { FlagRig.http(500) }
        rig.open()
        rig.background()
        rig.pass(5 * minute)
        rig.foreground()
        XCTAssertEqual(rig.times, [0])
        rig.background()
        rig.pass(10 * minute)
        rig.foreground()
        XCTAssertEqual(rig.times, [0, 15 * minute])
        rig.background()
        rig.pass(5 * minute)
        rig.foreground()
        rig.pass(10 * minute)
        XCTAssertEqual(rig.times, [0, 15 * minute, 30 * minute], "staying after an early return")
    }

    func testA404KeepsTheCacheAndIsRetriedEveryHour() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        rig.answer = { FlagRig.http(404, [:], Data(#"{"error":"not_found"}"#.utf8)) }
        rig.background()
        rig.pass(2 * hour)
        rig.foreground()
        rig.pass(2 * hour)
        XCTAssertEqual(rig.times, [0, 2 * hour, 3 * hour, 4 * hour])
        rig.background()
        rig.pass(20 * minute)
        rig.foreground()
        XCTAssertEqual(rig.sent.count, 4)
        XCTAssertTrue(rig.peek().value)
        XCTAssertEqual(rig.files.count, 1)
    }

    func testRetryAfterComesBeforeTheRetrySequence() {
        rig.answer = { FlagRig.http(429, ["Retry-After": "600"]) }
        rig.open()
        rig.pass(24 * minute)
        XCTAssertEqual(rig.sent.count, 1)
        rig.pass(minute)
        XCTAssertEqual(rig.times, [0, 25 * minute])
    }

    func testOnlySentorisOwn401IsADeadToken() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        let heard = log()
        for body in ["", "<html>", #"{"error":"login"}"#, #"{"message":"unauthorized"}"#] {
            rig.answer = { FlagRig.http(401, [:], Data(body.utf8)) }
            rig.background()
            rig.pass(61 * minute)
            rig.foreground()
            XCTAssertTrue(rig.peek().value, body)
            XCTAssertEqual(rig.files.count, 1)
        }
        XCTAssertEqual(rig.sent.count, 5)

        rig.answer = { FlagRig.http(401, [:], FlagRig.deadBody) }
        rig.pass(hour)
        XCTAssertEqual(rig.peek().cause, .noCache)
        XCTAssertEqual(rig.files, [])
        expect(heard, ["no_cache"])
        let count = rig.sent.count
        rig.pass(5 * hour)
        rig.background()
        rig.pass(5 * hour)
        rig.foreground()
        rig.change(to: FlagRig.config("staging"))
        XCTAssertEqual(rig.sent.count, count, "the same token in another environment is as dead")
        rig.answer = { FlagRig.granted() }
        rig.change(to: FlagRig.config(token: "st_b"))
        XCTAssertEqual(rig.sent.count, count + 1)
        XCTAssertTrue(rig.peek().value)
    }

    func testEveryOtherRefusalKeepsTheCache() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        let unreadable = Data(#"{"schemaVersion":1,"rulesetVersion":50,"flags":[]}"#.utf8)
        let answers = [
            FlagRig.http(400), FlagRig.http(403), FlagRig.http(500), FlagRig.http(503),
            FlagRig.http(204), FlagRig.http(200, [:], Data("<html>".utf8)),
            FlagRig.http(200, ["ETag": "\"x\""], unreadable), FlagRig.granted(version: 50, hours: 0),
        ]
        for answer in answers {
            let before = rig.sent.count
            rig.answer = { answer }
            rig.background()
            rig.pass(61 * minute)
            rig.foreground()
            XCTAssertEqual(rig.sent.count, before + 1)
            XCTAssertEqual(rig.sent.last?.etag, "\"g7-p41\"")
            XCTAssertEqual(rig.peek().rulesetVersion, 41)
        }
        rig.pass(24 * hour)
        XCTAssertEqual(rig.peek().cause, .expired, "the old lease goes on as it was")
    }

    func testTakesALowerVersionFromAnotherGeneration() {
        rig.answer = { FlagRig.granted(version: 42) }
        rig.open()
        rig.answer = { FlagRig.granted(version: 41, generation: 8) }
        rig.pass(18 * hour)
        rig.state.endVisit()
        XCTAssertEqual(rig.peek().rulesetVersion, 41)
        rig.answer = { FlagRig.unchanged(version: 41, generation: 8) }
        rig.pass(18 * hour)
        XCTAssertEqual(rig.sent.last?.etag, "\"g8-p41\"")
        XCTAssertEqual(rig.sent.count, 3)
    }

    func testA304AboutSomethingElseIsFollowedByAFullRequest() {
        for wrong in [
            FlagRig.unchanged(version: 40), FlagRig.unchanged(generation: 6),
            FlagRig.http(304, ["Sentori-Flags-Lease": "version=41"]),
        ] {
            rig = FlagRig()
            rig.answer = { FlagRig.granted() }
            rig.open()
            rig.answer = { [rig] in rig!.sent.last?.etag == nil ? FlagRig.granted(version: 43) : wrong }
            rig.pass(18 * hour)
            XCTAssertEqual(rig.sent.map(\.etag), [nil, "\"g7-p41\"", nil])
            rig.state.endVisit()
            XCTAssertEqual(rig.peek().rulesetVersion, 43)
        }
    }

    func testAKillReachesObserversAndTheNextRead() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        XCTAssertTrue(rig.peek().value)
        let heard = log()
        rig.answer = { FlagRig.granted(version: 42, state: "killed") }
        rig.pass(18 * hour)
        XCTAssertEqual(rig.peek().cause, .killed)
        expect(heard, ["killed"])
        rig.launch()
        rig.engine.start()
        rig.settle()
        XCTAssertEqual(rig.peek().cause, .killed, "and is stored")
    }

    func testEachScopeHasItsOwnCache() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        let handle = rig.peek().handle
        let heard = log()
        rig.answer = nil
        SentoriConfig.set(FlagRig.config(group: "p"))
        rig.engine.queue.suspend()
        rig.engine.configChanged()
        XCTAssertFalse(handle.isValid, "at once, not when the queue gets to it")
        XCTAssertEqual(rig.peek().cause, .notReady)
        rig.engine.queue.resume()
        rig.settle()
        XCTAssertEqual(rig.peek().cause, .noCache)
        expect(heard, ["not_ready"])
        XCTAssertEqual(rig.sent.last?.group, "p")
        XCTAssertNil(rig.sent.last?.etag)
        XCTAssertEqual(rig.sent.count, 2, "a change of scope asks at once")
        rig.change(to: FlagRig.config(group: "p"))
        XCTAssertEqual(rig.sent.count, 2, "no change")
        rig.answer = { FlagRig.granted(version: 7) }
        rig.change(to: FlagRig.config("staging"))
        XCTAssertEqual(rig.peek().rulesetVersion, 7)
        XCTAssertEqual(rig.files.count, 2)
        rig.answer = nil
        rig.change(to: FlagRig.config())
        XCTAssertEqual(rig.peek().rulesetVersion, 41, "back to the first scope's cache")
    }

    func testAnAnswerForAScopeThatWasLeftIsIgnored() {
        rig.open()
        rig.change(to: FlagRig.config("staging"))
        XCTAssertEqual(rig.sent.map(\.environment), ["production", "staging"])
        rig.reply(FlagRig.granted())
        XCTAssertEqual(rig.peek().cause, .noCache)
        XCTAssertEqual(rig.files, [])
        rig.reply(FlagRig.granted())
        XCTAssertTrue(rig.peek().value)
    }

    func testAnAnswerInTheBackgroundCountsAndPlansNothing() {
        let other = FlagRig.unchanged(generation: 6)
        for (late, granted) in [(FlagRig.granted(), true), (FlagRig.http(500), false), (other, false)] {
            rig = FlagRig()
            rig.open()
            rig.background()
            rig.reply(late)
            XCTAssertEqual(rig.peek().value, granted)
            XCTAssertEqual(rig.pendingTimers, 0)
            rig.pass(30 * hour)
            XCTAssertEqual(rig.sent.count, 1)
        }
        rig = FlagRig()
        rig.open()
        rig.reply(FlagRig.granted())
        rig.pass(18 * hour)
        rig.background()
        rig.reply(other)
        XCTAssertEqual(rig.sent.count, 2, "asking for everything waits for the foreground")
        rig.pass(61 * minute)
        rig.foreground()
        XCTAssertEqual(rig.sent.count, 3)
        XCTAssertNil(rig.sent.last?.etag)
    }

    func testReadyWaitsForTheConfigWhenFlagsStartFirst() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        SentoriConfig.__resetForTests()
        let engine = SentoriFlagEngine(
            state: SentoriFlagState(clock: rig.clock.reading, readContext: { [:] }), clock: rig.clock.reading,
            timing: SentoriFlagTiming(jitter: { 0 }),
            store: SentoriFlagStore(locate: { [rig] in rig!.directory }),
            send: { _, _, _ in XCTFail("the cache is new") }, watch: { _ in })
        let ready = expectation(description: "onReady")
        engine.state.onReady {
            XCTAssertTrue(engine.state.peek(FlagRig.key, safe: false).value)
            ready.fulfill()
        }
        engine.start()
        engine.becameActive()
        engine.queue.sync {}
        XCTAssertEqual(engine.state.peek(FlagRig.key, safe: false).cause, .notReady)
        SentoriConfig.set(FlagRig.config())
        engine.configChanged()
        wait(for: [ready], timeout: 10)
        Thread.sleep(forTimeInterval: 0.05)
        engine.queue.sync {}
    }

    func testWithoutAnEnvironmentNothingIsAsked() {
        rig.answer = { FlagRig.granted() }
        rig.launch(FlagRig.config(""))
        rig.open()
        rig.pass(48 * hour)
        XCTAssertEqual(rig.sent, [])
        XCTAssertEqual(rig.peek().cause, .noCache)
        rig.change(to: FlagRig.config())
        XCTAssertTrue(rig.peek().value)
    }

    func testAnUnreadableCacheIsLeftAloneAndReadAtTheNextForeground() throws {
        rig.answer = { FlagRig.granted() }
        rig.open()
        let file = rig.directory.appendingPathComponent(try XCTUnwrap(rig.files.first))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        rig.answer = nil
        rig.launch()
        rig.engine.start()
        rig.settle()
        XCTAssertEqual(rig.peek().cause, .noCache)
        XCTAssertEqual(rig.files.count, 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        rig.foreground()
        XCTAssertTrue(rig.peek().value)
    }

    func testAReadBeforeTheCacheIsLoadedIsNotPinned() {
        rig.answer = { FlagRig.granted() }
        rig.open()
        rig.launch()
        XCTAssertEqual(rig.peek().cause, .notReady)
        let ready = expectation(description: "onReady")
        rig.state.onReady { [state = rig.state] in
            XCTAssertTrue(state.peek(FlagRig.key, safe: false).value)
            ready.fulfill()
        }
        rig.engine.start()
        wait(for: [ready], timeout: 10)
    }
}
