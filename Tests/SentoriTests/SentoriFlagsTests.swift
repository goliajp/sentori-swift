import XCTest

@testable import Sentori

/// The snapshot in memory: when it is ready, what stays pinned, and who
/// hears about a flag that is withdrawn.
final class SentoriFlagsTests: XCTestCase {
    private let clock = FlagClock()
    private let key = "live.preconnect"

    private func granted(_ rules: String = FlagFixture.on, version: Int = 41) throws -> SentoriFlagState.Phase {
        try phase([FlagFixture.flag(key, rules: rules)], version: version)
    }

    private func phase(_ flags: [String], version: Int = 41, seconds: TimeInterval = 100) throws
        -> SentoriFlagState.Phase
    {
        .ready(
            FlagFixture.snapshot(
                try FlagFixture.ruleset(flags, version: version), seconds: seconds, clock: clock.reading))
    }

    /// Host callbacks run in order on one queue, so this one comes last.
    private func drain(_ state: SentoriFlagState) {
        let done = expectation(description: "earlier callbacks ran")
        state.move(to: .noCache)
        state.onReady { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    override func tearDown() {
        SentoriFlags.engine = SentoriFlagEngine()
        SentoriConfig.__resetForTests()
        SentoriScope.clear()
        super.tearDown()
    }

    func testThePublicSurface() throws {
        Sentori.context(["plan": "pro"])
        let ready = expectation(description: "onReady")
        SentoriFlags.onReady { ready.fulfill() }
        SentoriFlags.start()
        XCTAssertEqual(SentoriFlags.peek(key, safe: false).cause, .notReady)
        SentoriConfig.set(FlagRig.config(""))
        SentoriFlags.engine.configChanged()
        wait(for: [ready], timeout: 10)
        XCTAssertEqual(SentoriFlags.peek(key, safe: false).cause, .noCache)
        let late = expectation(description: "onReady after loading")
        SentoriFlags.onReady { late.fulfill() }
        wait(for: [late], timeout: 10)

        func adopt(_ flag: String) throws {
            SentoriFlags.engine.state.move(to: .ready(FlagFixture.snapshot(try FlagFixture.ruleset([flag]))))
        }
        try adopt(FlagFixture.flag(key, rules: FlagFixture.when(#"{"context":"plan","is":"pro"}"#)))
        XCTAssertTrue(SentoriFlags.bool(key, safe: false))
        XCTAssertEqual(SentoriFlags.peek(key, safe: "compiled").value, "compiled")
        XCTAssertEqual(SentoriFlags.peek(key, safe: 7).cause, .typeMismatch)

        let killed = expectation(description: "observer")
        SentoriFlags.observe(key) { cause in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(cause, .killed)
            killed.fulfill()
        }
        try adopt(FlagFixture.flag(key, rules: "", state: "killed"))
        wait(for: [killed], timeout: 10)
        XCTAssertFalse(SentoriFlags.bool(key, safe: false))
    }

    func testAHostCanSwitchOverACause() {
        func name(_ cause: SentoriFlagCause) -> String {
            switch cause {
            case .killed, .held: return "off"
            case .noCache: return "early"
            default: return "other"
            }
        }
        XCTAssertEqual(name(.killed), "off")
        XCTAssertEqual(name(FlagFixture.state().peek(key, safe: false).cause), "other")
        XCTAssertEqual(name(SentoriFlagCause(rawValue: "from_a_later_version")), "other")
    }

    func testTheGroupOfTheConfigIsAContextValue() {
        let config = { SentoriConfig(token: "t", ingestUrl: "https://x", release: "a@1", environment: "e", group: $0) }
        Sentori.context(["group": "host"])
        XCTAssertEqual(Sentori.ambientContext(config(nil))["group"] as? String, "host")
        XCTAssertEqual(Sentori.ambientContext(config("p"))["group"] as? String, "p")
    }

    func testTheFirstAnswerHoldsForTheVisit() throws {
        let state = FlagFixture.state(clock: clock.reading)
        state.move(to: try granted())
        let first = state.peek(key, safe: false)
        XCTAssertTrue(first.value)

        state.move(to: try granted(FlagFixture.off, version: 42))
        let pinned = state.peek(key, safe: false)
        XCTAssertTrue(pinned.value)
        XCTAssertEqual(pinned.rulesetVersion, 41, "the version the value was pinned at")
        XCTAssertTrue(first.handle.isValid)

        state.endVisit()
        let next = state.peek(key, safe: true)
        XCTAssertFalse(next.value)
        XCTAssertEqual(next.rulesetVersion, 42)
        XCTAssertTrue(first.handle.isValid, "the end of a visit withdraws nothing")
    }

    func testAVisitOutlivesFiveMinutesInTheBackgroundAndNoMore() throws {
        for (seconds, version) in [(299.0, 41), (300.0, 42)] {
            let state = FlagFixture.state(clock: clock.reading)
            state.move(to: try phase([FlagFixture.flag(key, rules: FlagFixture.on)], seconds: 1_000))
            XCTAssertEqual(state.peek(key, safe: false).rulesetVersion, 41)
            state.leave(at: SentoriFlagMoment(clock.reading))
            clock.pass(seconds)
            state.move(to: try phase([FlagFixture.flag(key, rules: FlagFixture.on)], version: 42, seconds: 1_000))
            // before the return is announced, as a view that appears first would read
            XCTAssertEqual(state.peek(key, safe: false).rulesetVersion, version, "\(seconds) s away")
            state.comeBack()
            clock.pass(600)
            XCTAssertEqual(state.peek(key, safe: false).rulesetVersion, version)
        }
    }

    func testNoMatchIsPinnedTooAndGivesTheCallersValue() throws {
        let state = FlagFixture.state(clock: clock.reading)
        state.move(to: try granted(""))
        XCTAssertEqual(state.peek(key, safe: false).cause, .noRule)
        state.move(to: try granted(version: 42))
        XCTAssertFalse(state.peek(key, safe: false).value)
        XCTAssertTrue(state.peek(key, safe: true).value)
    }

    func testAKillBreaksThePinAndAGrantAfterItAppliesAtOnce() throws {
        let state = FlagFixture.state(clock: clock.reading)
        state.move(to: try granted())
        let first = state.peek(key, safe: false)
        for withheld in ["killed", "held"] {
            state.move(to: try phase([FlagFixture.flag(key, rules: "", state: withheld)]))
            XCTAssertEqual(state.peek(key, safe: false).cause.rawValue, withheld)
            XCTAssertFalse(first.handle.isValid)
        }
        state.move(to: try granted(version: 43))
        let again = state.peek(key, safe: false)
        XCTAssertTrue(again.value)
        XCTAssertEqual(again.rulesetVersion, 43)
        XCTAssertTrue(again.handle.isValid)
        XCTAssertFalse(first.handle.isValid, "a new grant does not revive an old handle")
    }

    func testReadsFromManyThreadsAgree() throws {
        let state = FlagFixture.state(clock: clock.reading)
        let phases = [
            try granted(), try phase([FlagFixture.flag(key, rules: "", state: "killed")]),
        ]
        DispatchQueue.concurrentPerform(iterations: 4_000) { i in
            if i % 40 == 0 { state.move(to: phases[(i / 40) % 2]) }
            let answer = state.peek(key, safe: false)
            XCTAssertEqual(answer.value, answer.cause == .rule)
        }
        state.move(to: phases[1])
        XCTAssertEqual(state.peek(key, safe: false).cause, .killed)
    }

    func testTheLeaseEndsOnWhicheverClockWentFurther() throws {
        for (wall, continuous, over) in [
            (99.0, 99.0, false), (100, 0, true), (0, 100, true), (-5_000, 99, false), (-5_000, 100, true),
        ] {
            let state = FlagFixture.state(clock: clock.reading)
            state.move(to: try granted())
            XCTAssertTrue(state.peek(key, safe: false).value)
            clock.wall += wall
            clock.continuous += continuous
            let cause = state.peek(key, safe: false).cause
            XCTAssertEqual(cause, over ? .expired : .rule, "\(wall) \(continuous)")
        }
    }

    func testTheEndOfTheLeaseIsFinalUntilANewResponse() throws {
        let state = FlagFixture.state(clock: clock.reading)
        state.move(to: try granted())
        let first = state.peek(key, safe: false)
        clock.wall += 200
        state.checkLease()
        XCTAssertFalse(first.handle.isValid)
        clock.wall -= 200
        XCTAssertEqual(state.peek(key, safe: false).cause, .expired)
        state.move(to: try granted())
        XCTAssertTrue(state.peek(key, safe: false).value)
        state.move(to: try phase([FlagFixture.flag(key, rules: FlagFixture.on)], seconds: 0))
        XCTAssertEqual(state.peek(key, safe: false).cause, .expired)
    }

    func testObserversHearAWithdrawalOnce() throws {
        let state = FlagFixture.state(clock: clock.reading)
        let log = FlagLog()
        _ = state.observe(key) { log.add($0.rawValue) }
        _ = state.observe("another") { _ in log.add("another") }
        state.observe(key) { _ in log.add("cancelled") }.cancel()

        let killed = try phase([FlagFixture.flag(key, rules: "", state: "killed")])
        state.move(to: killed)
        state.move(to: try granted())
        state.move(to: try granted(FlagFixture.off))
        state.move(to: killed)
        state.move(to: killed)
        state.move(to: try granted())
        clock.wall += 200
        XCTAssertEqual(state.peek(key, safe: false).cause, .expired)
        state.checkLease()
        state.move(to: try granted())
        state.move(to: .notReady)
        state.move(to: try granted())
        state.move(to: try phase([]))
        drain(state)
        XCTAssertEqual(log.all, ["killed", "expired", "not_ready", "unknown_flag"])
    }

    func testAnObserverMayCallBackIntoFlags() throws {
        let state = FlagFixture.state(clock: clock.reading)
        state.move(to: try granted())
        let done = expectation(description: "observer")
        _ = state.observe(key) { [key] _ in
            XCTAssertFalse(state.peek(key, safe: false).value)
            state.observe(key) { _ in }.cancel()
            done.fulfill()
        }
        state.move(to: .noCache)
        wait(for: [done], timeout: 10)
    }
}
