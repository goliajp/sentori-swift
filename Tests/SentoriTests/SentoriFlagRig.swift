import XCTest

@testable import Sentori

/// A real engine, state and cache directory in a world where time and
/// the network do what a test says.
final class FlagRig {
    struct Sent: Equatable {
        let at: TimeInterval
        let etag: String?
        let environment: String
        let group: String?
    }

    private struct Timer {
        let id: Int
        let due: TimeInterval
        let block: () -> Void
    }

    static let key = "live.preconnect"
    static let instance = "019e2b7c-0000-7000-8000-000000000001"
    static let deadBody = Data(#"{"error":"unauthorized"}"#.utf8)

    let clock = FlagClock()
    let directory = FlagRig.newDirectory()
    private(set) var sent: [Sent] = []
    /// Answers every request; without one they wait for `reply`.
    var answer: (() -> SentoriFlagAnswer)?
    private var unanswered: [(SentoriFlagAnswer) -> Void] = []
    /// Asks somebody real instead, while the rig's time stands still.
    var network: ((SentoriFlagScope, String?) -> SentoriFlagAnswer)?
    private(set) var engine: SentoriFlagEngine!
    private var timers: [Timer] = []
    private var timerCount = 0
    private var began: TimeInterval = 0

    var state: SentoriFlagState { engine.state }
    var pendingTimers: Int { timers.count }
    /// Seconds since the first launch at which each request went out.
    var times: [TimeInterval] { sent.map(\.at) }

    init() {
        began = clock.continuous
        launch()
    }

    static func newDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("flags-\(UUID().uuidString)")
    }

    static func config(_ environment: String = "production", token: String = "st_a", group: String? = nil)
        -> SentoriConfig
    {
        SentoriConfig(
            token: token, ingestUrl: "https://flags.invalid", release: "a@1", environment: environment,
            group: group)
    }

    /// A new process: memory is gone, the files are not.
    func launch(_ config: SentoriConfig = FlagRig.config()) {
        SentoriConfig.__resetForTests()
        SentoriConfig.set(config)
        timers = []
        engine = SentoriFlagEngine(
            state: SentoriFlagState(clock: clock.reading, readContext: { [:] }),
            clock: clock.reading,
            timing: SentoriFlagTiming(jitter: { 0 }),
            store: SentoriFlagStore(locate: { [directory] in directory }),
            send: { [unowned self] scope, etag, done in
                sent.append(
                    Sent(
                        at: clock.continuous - began, etag: etag, environment: scope.environment,
                        group: scope.group))
                if let network { done(network(scope, etag)) } else if let answer { done(answer()) } else { unanswered.append(done) }
            },
            schedule: { [unowned self] delay, _, block in
                timerCount += 1
                let id = timerCount
                timers.append(Timer(id: id, due: clock.continuous + delay, block: block))
                return { [unowned self] in timers.removeAll { $0.id == id } }
            },
            readAppVersion: { "6.1" }, watch: { _ in })
    }

    /// Start, and bring the app to the foreground.
    func open() {
        engine.start()
        engine.becameActive()
        settle()
    }

    /// Answer the oldest request that is still waiting.
    func reply(_ answer: SentoriFlagAnswer) {
        unanswered.removeFirst()(answer)
        settle()
    }

    func background() {
        engine.enteredBackground()
        settle()
    }

    func foreground() {
        engine.becameActive()
        settle()
    }

    func change(to config: SentoriConfig) {
        SentoriConfig.set(config)
        engine.configChanged()
        settle()
    }

    /// Let time pass, running every timer when it is due.
    func pass(_ seconds: TimeInterval) {
        settle()
        let end = clock.continuous + seconds
        while let next = timers.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) {
            timers.removeAll { $0.id == next.id }
            clock.pass(max(0, next.due - clock.continuous))
            engine.queue.sync(execute: next.block)
            settle()
        }
        clock.pass(end - clock.continuous)
    }

    /// Work on the queue, and what that puts on the queue: requests that
    /// are due now and their answers.
    func settle() {
        repeat {
            for _ in 0..<4 { engine.queue.sync {} }
            guard let due = timers.first(where: { $0.due <= clock.continuous }) else { return }
            timers.removeAll { $0.id == due.id }
            engine.queue.sync(execute: due.block)
        } while true
    }

    func peek() -> SentoriFlagEvaluation<Bool> { state.peek(Self.key, safe: false) }

    var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".json") }
    }

    /// What the real reader makes of an HTTP response.
    static func http(_ status: Int, _ headers: [String: String] = [:], _ body: Data = Data()) -> SentoriFlagAnswer {
        let url = URL(string: "https://flags.invalid")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        return SentoriFlagFetcher.answer(response, body)
    }

    static func granted(
        version: Int = 41, generation: Int = 7, hours: Int = 24, state: String = "active"
    ) -> SentoriFlagAnswer {
        let issued = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 0))
        let expires = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(hours) * 3600))
        let body = """
            {"schemaVersion":1,"rulesetVersion":\(version),"issuedAt":"\(issued)","expiresAt":"\(expires)",\
            "instance":{"id":"\(instance)","generation":\(generation)},\
            "flags":[\(FlagFixture.flag(key, rules: FlagFixture.on, state: state))]}
            """
        return http(200, ["ETag": "\"g\(generation)-p\(version)\""], Data(body.utf8))
    }

    static func unchanged(version: Int = 41, generation: Int = 7, hours: Int = 24) -> SentoriFlagAnswer {
        let expires = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(hours) * 3600))
        return http(304, [
            "Sentori-Flags-Lease": "instance=\(instance)/\(generation); version=\(version); "
                + "issued=1970-01-01T00:00:00Z; expires=\(expires); authorized=none"
        ])
    }
}
