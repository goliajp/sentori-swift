import Foundation

/// Feature flags, read synchronously from memory.
///
///     Sentori.start(config)
///     SentoriFlags.start()
///
///     let flag = SentoriFlags.peek("live.preconnect", safe: false)
///     if flag.value { preconnect() }
///
/// `safe` is the value compiled into the app. It is the answer whenever
/// nothing else decides: before the cache is loaded, offline for longer
/// than the lease, for a killed flag and for a flag nobody defined.
///
/// Read a flag where its value is used, not at process start. A read
/// before `onReady` gives the compiled value with the cause `notReady`,
/// and a later one may give the granted value.
public enum SentoriFlags {
    /// Replaced by tests.
    static var engine = SentoriFlagEngine()
    private static var state: SentoriFlagState { engine.state }

    /// Opt in. Returns at once and reads nothing on the calling thread;
    /// without this call no file is read and no request is made. It may
    /// come before or after `Sentori.start`; flags are ready after both.
    ///
    /// Requests are made only while the app is in the foreground, and
    /// none for a config with an empty `environment`: every read then
    /// gives the compiled value with the cause `noCache`.
    public static func start() { engine.start() }

    /// Read a boolean flag. The first answer rules give holds until the
    /// visit ends, or until the flag is killed or held or its lease ends.
    public static func peek(_ key: String, safe: Bool) -> SentoriFlagEvaluation<Bool> {
        state.peek(key, safe: safe)
    }

    /// Read an integer flag.
    public static func peek(_ key: String, safe: Int) -> SentoriFlagEvaluation<Int> {
        state.peek(key, safe: safe)
    }

    /// Read a string flag.
    public static func peek(_ key: String, safe: String) -> SentoriFlagEvaluation<String> {
        state.peek(key, safe: safe)
    }

    /// The value alone.
    public static func bool(_ key: String, safe: Bool) -> Bool {
        peek(key, safe: safe).value
    }

    /// Run `block` on a background queue once the cache is loaded, at
    /// once if it already is. It does not mean the network answered.
    public static func onReady(_ block: @escaping @Sendable () -> Void) {
        state.onReady(block)
    }

    /// Run `changed` on a background queue when rules stop deciding this
    /// flag: it was killed or held, its lease ended, it left the
    /// response, or the environment or destination changed. The argument
    /// is the cause a read would give at that moment.
    ///
    /// Observing goes on until `cancel()`. Dropping the result does not
    /// stop it.
    @discardableResult
    public static func observe(
        _ key: String, _ changed: @escaping @Sendable (SentoriFlagCause) -> Void
    ) -> SentoriFlagObservation {
        state.observe(key, changed)
    }
}

/// The answer to one read.
public struct SentoriFlagEvaluation<Value: Sendable>: Sendable {
    /// The variant's value, or the compiled one the host passed.
    public let value: Value
    /// The variant, when a rule matched.
    public let variant: String?
    public let reason: SentoriFlagReason
    public let errorCode: SentoriFlagErrorCode?
    /// Why, more precisely than `reason`.
    public let cause: SentoriFlagCause
    /// The rule that matched.
    public let ruleId: String?
    /// Version of the ruleset the answer came from.
    public let rulesetVersion: Int?
    public let handle: SentoriFlagHandle
}

/// OpenFeature evaluation reasons. Later versions add more, so a
/// `switch` needs a `default`.
public struct SentoriFlagReason: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// A rule without a condition.
    public static let `static` = Self(rawValue: "STATIC")
    /// A rule whose condition held.
    public static let targetingMatch = Self(rawValue: "TARGETING_MATCH")
    /// No rule gave a value.
    public static let `default` = Self(rawValue: "DEFAULT")
    /// The flag is switched off.
    public static let disabled = Self(rawValue: "DISABLED")
    /// The read could not be answered.
    public static let error = Self(rawValue: "ERROR")
}

/// OpenFeature error codes. Later versions add more, so a `switch`
/// needs a `default`.
public struct SentoriFlagErrorCode: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let providerNotReady = Self(rawValue: "PROVIDER_NOT_READY")
    public static let flagNotFound = Self(rawValue: "FLAG_NOT_FOUND")
    public static let typeMismatch = Self(rawValue: "TYPE_MISMATCH")
}

/// Why a read gave the value it gave. Later versions add more causes,
/// so a `switch` needs a `default`.
public struct SentoriFlagCause: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// A rule matched.
    public static let rule = Self(rawValue: "rule")
    /// No rule matched.
    public static let noRule = Self(rawValue: "no_rule")
    /// The lease is over.
    public static let expired = Self(rawValue: "expired")
    /// The flag needs a verified subject.
    public static let needsSubject = Self(rawValue: "needs_subject")
    /// The flag needs a newer SDK.
    public static let needsSchema = Self(rawValue: "needs_schema")
    /// The flag is killed.
    public static let killed = Self(rawValue: "killed")
    /// The server is not serving this environment's rules for now.
    public static let held = Self(rawValue: "held")
    /// The cache is not loaded.
    public static let notReady = Self(rawValue: "not_ready")
    /// There is no cache.
    public static let noCache = Self(rawValue: "no_cache")
    /// The response has no such flag.
    public static let unknownFlag = Self(rawValue: "unknown_flag")
    /// The host asked for another type than the flag has.
    public static let typeMismatch = Self(rawValue: "type_mismatch")
}

/// Stands for the value one read gave.
public final class SentoriFlagHandle: Sendable {
    /// `nil` for a read that rules did not decide.
    private let grant: SentoriFlagGrant?

    init(grant: SentoriFlagGrant?) { self.grant = grant }

    /// Whether the value still stands. False once the flag is killed or
    /// held, its lease ends or the scope changes, and always false for
    /// a read that rules did not decide.
    public var isValid: Bool { grant?.isLive ?? false }
}

/// A registration made with `SentoriFlags.observe`.
public final class SentoriFlagObservation: Sendable {
    private let stop: @Sendable () -> Void

    init(stop: @escaping @Sendable () -> Void) { self.stop = stop }

    /// Stop observing. A call already running is not interrupted.
    public func cancel() { stop() }
}
