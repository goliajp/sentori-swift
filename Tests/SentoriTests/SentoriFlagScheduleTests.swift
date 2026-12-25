#if canImport(UIKit)
    import UIKit
#endif
import XCTest

@testable import Sentori

/// Every trigger once on the real timers and the real clock, with the
/// waits cut short.
final class SentoriFlagScheduleTests: XCTestCase {
    private let directory = FlagRig.newDirectory()
    private let sent = FlagLog()
    private var engine: SentoriFlagEngine!

    override func tearDown() {
        engine.enteredBackground()
        engine.queue.sync {}
        engine = nil
        try? FileManager.default.removeItem(at: directory)
        SentoriConfig.__resetForTests()
        super.tearDown()
    }

    private func launch(_ answer: @escaping (Int) -> SentoriFlagAnswer) {
        SentoriConfig.set(FlagRig.config())
        var timing = SentoriFlagTiming()
        timing.staleAtLaunch = 0.2
        timing.staleOnReturn = 0.4
        timing.retries = [0.5, 3, 6]
        timing.jitter = { 0.02 }
        engine = SentoriFlagEngine(
            state: SentoriFlagState(readContext: { [:] }), timing: timing,
            store: SentoriFlagStore(locate: { [directory] in directory }),
            send: { [sent] scope, _, done in
                sent.add(scope.environment)
                done(answer(sent.all.count))
            }, watch: { _ in })
    }

    private func open() {
        engine.start()
        engine.becameActive()
    }

    private func wait(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    /// Returns once the last answer has been taken in: ages count from there.
    private func waitForRequests(_ count: Int, line: UInt = #line) {
        let end = Date().addingTimeInterval(10)
        while sent.all.count < count, Date() < end { wait(0.01) }
        // the request itself, then its answer
        for _ in 0..<2 { engine.queue.sync {} }
        XCTAssertEqual(sent.all.count, count, line: line)
    }

    private func grant(_ seconds: TimeInterval) -> SentoriFlagAnswer {
        guard case .fresh(let body, let ruleset, let etag, _) = FlagRig.granted() else { fatalError() }
        return .fresh(body: body, ruleset, etag: etag, seconds: seconds)
    }

    func testLaunchAndReturn() {
        launch { [self] _ in grant(100) }
        open()
        waitForRequests(1)
        engine.enteredBackground()
        wait(0.5)
        engine.becameActive()
        waitForRequests(2)
        engine.enteredBackground()
        engine.queue.sync {}

        launch { [self] _ in grant(100) }
        wait(0.3)
        open()
        waitForRequests(3)
    }

    func testRenewal() {
        launch { [self] in $0 == 1 ? grant(0.8) : grant(100) }
        open()
        waitForRequests(2)
        XCTAssertTrue(engine.state.peek(FlagRig.key, safe: false).value)
    }

    func testRetryAndReturnAfterAFailure() {
        launch { _ in .failed(SentoriFlagFailure()) }
        open()
        waitForRequests(2)
        engine.enteredBackground()
        wait(1)
        waitForRequests(2)
        engine.becameActive()
        waitForRequests(3)
    }

    func testAChangeOfScope() {
        launch { [self] _ in grant(100) }
        open()
        waitForRequests(1)
        SentoriConfig.set(FlagRig.config("staging"))
        engine.configChanged()
        waitForRequests(2)
        XCTAssertEqual(sent.all, ["production", "staging"])
    }

    func testTheEndOfTheLease() {
        launch { [self] in $0 == 1 ? grant(0.5) : .failed(SentoriFlagFailure()) }
        let expired = expectation(description: "observer")
        _ = engine.state.observe(FlagRig.key) {
            XCTAssertEqual($0, .expired)
            expired.fulfill()
        }
        open()
        wait(for: [expired], timeout: 10)
    }

    #if canImport(UIKit)
        /// The notifications of the system reach the engine and nothing
        /// else has to be called.
        func testFollowsTheApp() {
            SentoriLifecycle.__resetForTests()
            defer { SentoriLifecycle.__resetForTests() }
            SentoriLifecycle.register()
            launch { [self] _ in grant(100) }
            SentoriLifecycle.listen { [engine] event in
                event == .active ? engine!.becameActive() : engine!.enteredBackground()
            }
            engine.start()
            wait(0.2)
            XCTAssertEqual(sent.all, [])
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            waitForRequests(1)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            wait(0.5)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            waitForRequests(2)
        }
    #endif
}
