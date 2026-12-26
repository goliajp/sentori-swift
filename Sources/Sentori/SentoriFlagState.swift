import Foundation

/// Permission to use the values rules gave for one flag, shared by
/// every handle handed out under it.
final class SentoriFlagGrant: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true

    var isLive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return live
    }

    func end() {
        lock.lock()
        live = false
        lock.unlock()
    }
}

protocol SentoriFlagValue: Sendable {
    var flagScalar: SentoriFlagScalar { get }
    init?(flagScalar: SentoriFlagScalar)
}

/// The snapshot in memory, the values pinned to this visit, and who
/// wants to hear about a change. Host code never runs under the lock.
final class SentoriFlagState: @unchecked Sendable {
    enum Phase {
        case notReady
        case noCache
        case ready(SentoriFlagSnapshot)
    }

    private struct Pin {
        let rule: SentoriFlagRule?
        let version: Int
        let handle: SentoriFlagHandle
    }

    private struct Observer {
        let id: UInt64
        let changed: @Sendable (SentoriFlagCause) -> Void
    }

    private typealias Delivery = @Sendable () -> Void

    private static let visitOutlivesForeground: TimeInterval = 5 * 60
    private static let undecided = SentoriFlagHandle(grant: nil)

    private let callbacks = DispatchQueue(label: "jp.golia.sentori.flags.callbacks", qos: .utility)
    private let clock: SentoriFlagClock
    private let readContext: () -> [String: Any]

    private let lock = NSLock()
    private var app = SentoriFlagApp(version: nil)
    private var phase = Phase.notReady
    private var scope = 0
    /// When the app went to the background, until the visit is over.
    private var away: SentoriFlagMoment?
    private var leaseOver = false
    private var pins: [SentoriFlagText: Pin] = [:]
    private var grants: [SentoriFlagText: SentoriFlagGrant] = [:]
    private var observers: [SentoriFlagText: [Observer]] = [:]
    private var nextObserver: UInt64 = 0
    private var waiting: [Delivery] = []

    init(
        clock: SentoriFlagClock = .system,
        readContext: @escaping () -> [String: Any] = {
            Sentori.ambientContext(SentoriConfig.current)
        }
    ) {
        self.clock = clock
        self.readContext = readContext
    }

    func setAppVersion(_ version: String?) {
        let app = SentoriFlagApp(version: version)
        locked { self.app = app }
    }

    func peek<V: SentoriFlagValue>(_ key: String, safe: V) -> SentoriFlagEvaluation<V> {
        let name = SentoriFlagText(key)
        lock.lock()
        guard case .ready(let snapshot) = phase else {
            let outcome = outcome(name)
            lock.unlock()
            return compiled(safe, outcome, nil)
        }
        let deliveries = noticeLeaseEnd()
        noticeVisitEnd()
        let entry = snapshot.ruleset.lookup(name, leaseOver: leaseOver)
        let pin = pins[name]
        let app = app
        lock.unlock()
        deliver(deliveries)

        let version = snapshot.ruleset.version
        let type = safe.flagScalar.valueType
        switch entry {
        case .withheld(let outcome):
            return compiled(safe, outcome, version)
        case .active(let flag) where flag.valueType != type:
            return compiled(safe, .typeMismatch, version)
        case .active(let flag):
            if let pin, let answer = answer(pin, safe) { return answer }
            let rule = flag.match(SentoriFlagDevice(app: app, context: readContext()))
            guard let made = self.pin(name, rule, snapshot, type) else { return peek(key, safe: safe) }
            return answer(made, safe) ?? compiled(safe, .typeMismatch, version)
        }
    }

    /// Pin what the rules gave, unless another thread was first. `nil`
    /// when the snapshot the rules came from is no longer in force.
    private func pin(
        _ name: SentoriFlagText, _ rule: SentoriFlagRule?, _ snapshot: SentoriFlagSnapshot,
        _ type: SentoriFlagScalar.ValueType
    ) -> Pin? {
        locked {
            guard case .ready(let current) = phase, current === snapshot, !leaseOver else { return nil }
            if let pin = pins[name], pin.rule?.value.valueType ?? type == type { return pin }
            let grant = grants[name] ?? SentoriFlagGrant()
            grants[name] = grant
            let pin = Pin(
                rule: rule, version: snapshot.ruleset.version, handle: SentoriFlagHandle(grant: grant))
            pins[name] = pin
            return pin
        }
    }

    /// `nil` when the pinned value is of another type than `safe`.
    private func answer<V: SentoriFlagValue>(_ pin: Pin, _ safe: V) -> SentoriFlagEvaluation<V>? {
        guard let rule = pin.rule else { return compiled(safe, .noRule, pin.version, pin.handle) }
        guard let value = V(flagScalar: rule.value) else { return nil }
        return SentoriFlagEvaluation(
            value: value, variant: rule.variant.string,
            reason: SentoriFlagOutcome.rule.reason(unconditional: rule.when == nil), errorCode: nil,
            cause: .rule, ruleId: rule.id.string, rulesetVersion: pin.version, handle: pin.handle)
    }

    private func compiled<V: SentoriFlagValue>(
        _ safe: V, _ outcome: SentoriFlagOutcome, _ version: Int?,
        _ handle: SentoriFlagHandle = SentoriFlagState.undecided
    ) -> SentoriFlagEvaluation<V> {
        SentoriFlagEvaluation(
            value: safe, variant: nil, reason: outcome.reason(unconditional: false),
            errorCode: outcome.errorCode, cause: outcome.cause, ruleId: nil, rulesetVersion: version,
            handle: handle)
    }

    func onReady(_ block: @escaping @Sendable () -> Void) {
        let ready: Bool = locked {
            if case .notReady = phase {
                waiting.append(block)
                return false
            }
            return true
        }
        if ready { deliver([block]) }
    }

    func observe(
        _ key: String, _ changed: @escaping @Sendable (SentoriFlagCause) -> Void
    ) -> SentoriFlagObservation {
        let name = SentoriFlagText(key)
        let id: UInt64 = locked {
            nextObserver += 1
            observers[name, default: []].append(Observer(id: nextObserver, changed: changed))
            return nextObserver
        }
        return SentoriFlagObservation { [weak self] in
            self?.locked { self?.observers[name]?.removeAll { $0.id == id } }
        }
    }

    /// Forget everything about the current scope at once. The number
    /// returned names the next one.
    func leaveScope() -> Int {
        let next: Int = locked {
            scope += 1
            return scope
        }
        move(to: .notReady)
        return next
    }

    /// Replace what the device holds: a loaded cache, a new response, or
    /// `notReady` when the scope changed and its cache is not read yet.
    /// Ignored when it is about a scope that was left in the meantime.
    func move(to next: Phase, in expected: Int? = nil) {
        let deliveries: [Delivery] = locked {
            if let expected, expected != scope { return [] }
            var out = noticeLeaseEnd()
            out += change {
                phase = next
                leaseOver = false
                if case .ready(let snapshot) = next { leaseOver = snapshot.lease.isOver(clock) }
            }
            if case .notReady = next { return out }
            out += waiting
            waiting = []
            return out
        }
        deliver(deliveries)
    }

    /// End pins and handles, and call observers, if the lease is over.
    func checkLease() {
        deliver(locked { noticeLeaseEnd() })
    }

    /// The next read of every flag asks the rules again.
    func endVisit() {
        locked { pins = [:] }
    }

    /// The app went to the background. The visit goes on for a while.
    func leave(at moment: SentoriFlagMoment) {
        locked { away = moment }
    }

    func comeBack() {
        locked {
            noticeVisitEnd()
            away = nil
        }
    }

    private func noticeLeaseEnd() -> [Delivery] {
        guard case .ready(let snapshot) = phase, !leaseOver, snapshot.lease.isOver(clock) else { return [] }
        return change { leaseOver = true }
    }

    private func noticeVisitEnd() {
        guard let left = away, left.elapsed(clock) >= Self.visitOutlivesForeground else { return }
        pins = [:]
        away = nil
    }

    /// Apply a change and withdraw every flag that rules no longer decide.
    private func change(_ apply: () -> Void) -> [Delivery] {
        let served = Set(grants.keys).union(observers.keys).filter { outcome($0) == .rule }
        apply()
        var out: [Delivery] = []
        for name in served {
            let outcome = outcome(name)
            guard outcome != .rule else { continue }
            pins[name] = nil
            grants.removeValue(forKey: name)?.end()
            for observer in observers[name] ?? [] {
                out.append { [weak self] in self?.call(observer, name, outcome.cause) }
            }
        }
        return out
    }

    /// Why the flag is withheld, or `rule` when rules decide it.
    private func outcome(_ name: SentoriFlagText) -> SentoriFlagOutcome {
        switch phase {
        case .notReady: return .notReady
        case .noCache: return .noCache
        case .ready(let snapshot):
            if case .withheld(let outcome) = snapshot.ruleset.lookup(name, leaseOver: leaseOver) {
                return outcome
            }
            return .rule
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func deliver(_ deliveries: [Delivery]) {
        for delivery in deliveries { callbacks.async(execute: delivery) }
    }

    /// Skipped when the observer was cancelled in the meantime.
    private func call(_ observer: Observer, _ name: SentoriFlagText, _ cause: SentoriFlagCause) {
        let wanted = locked { observers[name]?.contains { $0.id == observer.id } ?? false }
        if wanted { observer.changed(cause) }
    }
}

extension Bool: SentoriFlagValue {
    var flagScalar: SentoriFlagScalar { .bool(self) }
    init?(flagScalar: SentoriFlagScalar) {
        guard case .bool(let value) = flagScalar else { return nil }
        self = value
    }
}

extension Int: SentoriFlagValue {
    var flagScalar: SentoriFlagScalar { .int(self) }
    init?(flagScalar: SentoriFlagScalar) {
        guard case .int(let value) = flagScalar else { return nil }
        self = value
    }
}

extension String: SentoriFlagValue {
    var flagScalar: SentoriFlagScalar { .string(SentoriFlagText(self)) }
    init?(flagScalar: SentoriFlagScalar) {
        guard case .string(let value) = flagScalar else { return nil }
        self = value.string
    }
}
