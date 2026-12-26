import Foundation

@testable import Sentori

/// What the flag tests build their devices from.
enum FlagFixture {
    /// A state whose app version is loaded and whose cache is not.
    static func state(
        appVersion: String? = nil, context: [String: Any] = [:],
        clock: SentoriFlagClock = .system
    ) -> SentoriFlagState {
        let state = SentoriFlagState(clock: clock, readContext: { context })
        state.setAppVersion(appVersion)
        return state
    }

    static func snapshot(
        _ ruleset: SentoriFlagRuleset, seconds: TimeInterval = 86_400,
        clock: SentoriFlagClock = .system
    ) -> SentoriFlagSnapshot {
        SentoriFlagSnapshot(
            ruleset: ruleset, lease: SentoriFlagLease(seconds: seconds, asked: SentoriFlagMoment(clock)))
    }

    static func body(_ flags: [String], version: Int = 41) -> Data {
        Data(
            """
            {"schemaVersion":1,"rulesetVersion":\(version),"issuedAt":"2026-12-24T03:00:00Z",\
            "expiresAt":"2026-12-25T03:00:00Z","flags":[\(flags.joined(separator: ","))]}
            """.utf8)
    }

    static func ruleset(_ flags: [String], version: Int = 41) throws -> SentoriFlagRuleset {
        try SentoriFlagRuleset.parse(body(flags, version: version)).get()
    }

    /// A boolean flag with these rules.
    static func flag(_ key: String, rules: String, state: String = "active") -> String {
        """
        {"key":"\(key)","kind":"kill","type":"bool","state":"\(state)",\
        "variants":{"on":true,"off":false},"onExpiry":"safe","rules":[\(rules)]}
        """
    }

    static let on = #"{"id":"r1","serve":{"variant":"on"}}"#
    static let off = #"{"id":"r2","serve":{"variant":"off"}}"#

    static func when(_ condition: String) -> String {
        #"{"id":"r1","when":\#(condition),"serve":{"variant":"on"}}"#
    }
}

final class FlagClock: @unchecked Sendable {
    var wall: TimeInterval = 1_000_000
    var continuous: TimeInterval = 500
    var boot: String? = "boot-1"

    var reading: SentoriFlagClock {
        SentoriFlagClock(wall: { self.wall }, continuous: { self.continuous }, boot: { self.boot })
    }

    func pass(_ seconds: TimeInterval) {
        wall += seconds
        continuous += seconds
    }
}

/// Collects what arrives on another queue.
final class FlagLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func add(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }
}
