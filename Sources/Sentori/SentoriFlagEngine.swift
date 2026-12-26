import Foundation

#if canImport(UIKit)
    import UIKit
#endif

/// When to ask, in seconds.
struct SentoriFlagTiming {
    /// Older than this at the process's first foreground: ask.
    var staleAtLaunch: TimeInterval = 15 * 60
    /// Older than this at a later return to the foreground: ask.
    var staleOnReturn: TimeInterval = 60 * 60
    /// After each failure in a row; the last one repeats.
    var retries: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60]
    var retryNotFound: TimeInterval = 60 * 60
    /// Spreads devices that wake up together.
    var jitter: () -> TimeInterval = { .random(in: 0...10) }
}

/// Runs `block` on the queue after a delay; the result cancels it.
typealias SentoriFlagSchedule = (TimeInterval, DispatchQueue, @escaping () -> Void) -> () -> Void

/// Decides when to read the cache and when to ask the server.
///
/// Everything from `scope` on belongs to `queue`. Nothing is sent from
/// the background, and no timer runs there.
final class SentoriFlagEngine: @unchecked Sendable {
    typealias Send = (SentoriFlagScope, String?, @escaping (SentoriFlagAnswer) -> Void) -> Void

    private struct Failure {
        let at: SentoriFlagMoment
        /// How long the next request waits, also after a return to the foreground.
        let wait: TimeInterval
    }

    let state: SentoriFlagState
    let queue = DispatchQueue(label: "jp.golia.sentori.flags", qos: .utility)
    private let clock: SentoriFlagClock
    private let timing: SentoriFlagTiming
    private let store: SentoriFlagStore
    private let send: Send
    private let schedule: SentoriFlagSchedule
    private let readAppVersion: () -> String?
    private let watch: (SentoriFlagEngine) -> Void

    private let lock = NSLock()
    private var started = false
    private var configured = false
    private var wanted: SentoriFlagScope?

    private var scope: SentoriFlagScope?
    /// 0 until the host has configured Sentori.
    private var scopeNumber = 0
    private var record: SentoriFlagRecord?
    private var cacheUnreadable = false
    private var deadRoute: String?
    private var foreground = false
    private var launched = false
    private var failure: Failure?
    private var failuresInARow = 0
    private var requests = 0
    private var inFlight: Int?
    private var cancelRequest: (() -> Void)?
    private var cancelLeaseEnd: (() -> Void)?

    init(
        state: SentoriFlagState = SentoriFlagState(),
        clock: SentoriFlagClock = .system,
        timing: SentoriFlagTiming = SentoriFlagTiming(),
        store: SentoriFlagStore = SentoriFlagStore(),
        send: @escaping Send = SentoriFlagFetcher.send,
        schedule: @escaping SentoriFlagSchedule = SentoriFlagEngine.timer,
        readAppVersion: @escaping () -> String? = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        },
        watch: @escaping (SentoriFlagEngine) -> Void = { $0.watchApp() }
    ) {
        self.state = state
        self.clock = clock
        self.timing = timing
        self.store = store
        self.send = send
        self.schedule = schedule
        self.readAppVersion = readAppVersion
        self.watch = watch
    }

    static func timer(
        _ delay: TimeInterval, _ queue: DispatchQueue, _ block: @escaping () -> Void
    ) -> () -> Void {
        let item = DispatchWorkItem(block: block)
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        queue.async { [self] in
            // the bundle may read Info.plist from disk
            state.setAppVersion(readAppVersion())
        }
        follow(SentoriConfig.current)
        watch(self)
    }

    /// The host started Sentori, or changed its environment or
    /// destination. Values of the old scope are gone when this returns.
    func configChanged() {
        lock.lock()
        defer { lock.unlock() }
        guard started else { return }
        follow(SentoriConfig.current)
    }

    /// Called with the lock held. Before the host has configured Sentori
    /// there is no cache to look for, and reads stay `notReady`.
    private func follow(_ config: SentoriConfig?) {
        guard let config else { return }
        let next = SentoriFlagScope(config)
        guard !configured || next != wanted else { return }
        configured = true
        wanted = next
        let number = state.leaveScope()
        queue.async { [self] in
            let first = scopeNumber == 0
            enter(next, number)
            guard foreground else { return }
            if first { askIfDue() } else { request(after: 0) }
        }
    }

    /// Follow the app in and out of the foreground.
    func watchApp() {
        #if canImport(UIKit)
            SentoriLifecycle.listen { [weak self] event in
                guard let self else { return }
                switch event {
                case .active: becameActive()
                case .background: enteredBackground()
                }
            }
            // it may be active already, and then says so only now
            DispatchQueue.main.async { [weak self] in
                // an extension has no application and never a foreground
                guard !Bundle.main.bundlePath.hasSuffix(".appex"),
                      UIApplication.shared.applicationState == .active
                else { return }
                self?.becameActive()
            }
        #endif
    }

    func becameActive() {
        queue.async { [self] in
            guard !foreground else { return }
            foreground = true
            state.checkLease()
            state.comeBack()
            if cacheUnreadable { load() }
            watchLeaseEnd()
            askIfDue()
        }
    }

    func enteredBackground() {
        let left = SentoriFlagMoment(clock)
        queue.async { [self] in
            foreground = false
            failuresInARow = 0
            stopTimers()
            state.leave(at: left)
        }
    }

    private func enter(_ next: SentoriFlagScope?, _ number: Int) {
        stopTimers()
        inFlight = nil
        failure = nil
        failuresInARow = 0
        scope = next
        scopeNumber = number
        if next?.route != deadRoute { deadRoute = nil }
        load()
    }

    private func load() {
        record = nil
        cacheUnreadable = false
        if let scope {
            if deadRoute != nil { store.delete(scope) }
            switch store.read(scope, clock) {
            case .none: break
            case .unreadable: cacheUnreadable = true
            case .record(let found): record = found
            }
        }
        publish()
    }

    /// Show the state what is held now.
    private func publish() {
        state.move(to: record.map { .ready($0.snapshot) } ?? .noCache, in: scopeNumber)
        watchLeaseEnd()
    }

    private func stopTimers() {
        cancelRequest?()
        cancelRequest = nil
        cancelLeaseEnd?()
        cancelLeaseEnd = nil
    }

    private func watchLeaseEnd() {
        cancelLeaseEnd?()
        cancelLeaseEnd = nil
        guard foreground, let left = record?.lease.remaining(clock), left > 0 else { return }
        cancelLeaseEnd = schedule(left, queue) { [weak self] in
            self?.state.checkLease()
            self?.watchLeaseEnd()
        }
    }

    /// The app came to the foreground.
    private func askIfDue() {
        guard inFlight == nil, scope != nil else { return }
        defer { launched = true }
        if let failure {
            return request(after: max(0, failure.wait - failure.at.elapsed(clock)))
        }
        let limit = launched ? timing.staleOnReturn : timing.staleAtLaunch
        guard let age = record?.lease.asked.elapsed(clock), age <= limit else { return request(after: 0) }
        renewInTime()
    }

    /// Ask again when a quarter of the lease is left, but never sooner
    /// after an answer than after a failure.
    private func renewInTime() {
        guard let lease = record?.lease else { return }
        let due = max(lease.seconds * 0.75, timing.retries[0])
        request(after: max(0, due - lease.asked.elapsed(clock)))
    }

    /// One request is planned at a time; the latest plan counts.
    private func request(after delay: TimeInterval) {
        cancelRequest?()
        cancelRequest = nil
        guard foreground, let scope, scope.route != deadRoute else { return }
        cancelRequest = schedule(delay + timing.jitter(), queue) { [weak self] in self?.ask() }
    }

    /// `again` when the answer before this one came too late to use.
    private func ask(again: Bool = false) {
        cancelRequest = nil
        guard foreground, let scope, inFlight == nil else { return }
        requests += 1
        let number = requests
        inFlight = number
        let asked = SentoriFlagMoment(clock)
        send(scope, record?.etag) { [weak self] answer in
            self?.queue.async {
                // an answer for a scope that was left belongs to nobody
                guard let self, self.inFlight == number else { return }
                self.inFlight = nil
                self.receive(answer, scope, asked, again)
            }
        }
    }

    /// A lease counts from `asked`: the app can be suspended for hours
    /// between the server's answer and this call.
    private func receive(
        _ answer: SentoriFlagAnswer, _ scope: SentoriFlagScope, _ asked: SentoriFlagMoment, _ again: Bool
    ) {
        switch answer {
        case .fresh(let body, let ruleset, let etag, let seconds):
            let lease = SentoriFlagLease(seconds: seconds, asked: asked)
            accept(SentoriFlagRecord(body: body, ruleset: ruleset, etag: etag, lease: lease), scope, again)
        case .unchanged(.lease(let instance, let version, let seconds)):
            guard var renewed = record, renewed.ruleset.instance == instance, renewed.ruleset.version == version
            else { return askForEverything(again) }
            renewed.lease = SentoriFlagLease(seconds: seconds, asked: asked)
            accept(renewed, scope, again)
        case .unchanged(.unreadable):
            askForEverything(again)
        case .unchanged(.absent):
            // once the lease is over only a complete response can help
            guard let record, !record.lease.isOver(clock) else { return askForEverything(again) }
            fail(SentoriFlagFailure())
        case .deadToken:
            stopTimers()
            deadRoute = scope.route
            store.delete(scope)
            record = nil
            publish()
        case .failed(let failure):
            fail(failure)
        }
    }

    /// Rules whose lease is over already grant nothing, but they are the
    /// newest and their tag makes the next answer short. That one is asked
    /// for at once; a second in a row that is too late counts as a failure.
    private func accept(_ next: SentoriFlagRecord, _ scope: SentoriFlagScope, _ again: Bool) {
        record = next
        cacheUnreadable = false
        publish()
        store.write(next, scope, clock)
        if next.lease.isOver(clock) {
            return again ? fail(SentoriFlagFailure()) : ask(again: true)
        }
        failure = nil
        failuresInARow = 0
        renewInTime()
    }

    /// The 304 was about something else than what is held here. A request
    /// without a tag cannot get another one.
    private func askForEverything(_ again: Bool) {
        guard record?.etag != nil else { return fail(SentoriFlagFailure()) }
        record?.etag = nil
        ask(again: again)
    }

    private func fail(_ reason: SentoriFlagFailure) {
        let step = timing.retries[min(failuresInARow, timing.retries.count - 1)]
        failuresInARow += 1
        let first = reason.notFound ? timing.retryNotFound : timing.retries[0]
        failure = Failure(at: SentoriFlagMoment(clock), wait: reason.retryAfter + first)
        request(after: reason.retryAfter + (reason.notFound ? timing.retryNotFound : step))
    }
}
