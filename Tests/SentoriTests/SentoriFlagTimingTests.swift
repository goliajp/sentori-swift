import XCTest

@testable import Sentori

/// A host reads flags on its main thread, so a read has a budget: 20 µs
/// for the first of a visit, 2 µs after that.
///
/// The budgets are about what ships, which is optimized. A debug build
/// runs the same rules several times slower, so there only the flag
/// with one condition per rule is held to them.
///
/// Medians, so that another process taking the core for a moment does
/// not decide the result.
final class SentoriFlagTimingTests: XCTestCase {
    private static let key = "timing.flag"

    /// Sixteen rules, one condition each, and only the last one holds.
    private func ordinaryFlag(_ key: String) -> String {
        let rules = (1...16).map { i in
            """
            {"id":"r\(i)","when":{"device":"appVersion","versionGte":"6.\(17 - i).26120101"},\
            "serve":{"variant":"on"}}
            """
        }
        return FlagFixture.flag(key, rules: rules.joined(separator: ","))
    }

    /// The same with four conditions each.
    private func heaviestFlag(_ key: String) -> String {
        let rules = (1...16).map { i in
            """
            {"id":"r\(i)","when":{"all":[{"device":"appVersion","versionGte":"6.0.26120101"},\
            {"context":"plan","in":["free","team","pro"]},{"not":{"context":"region","prefix":"eu-"}},\
            {"context":"seat","is":\(i)}]},"serve":{"variant":"on"}}
            """
        }
        return FlagFixture.flag(key, rules: rules.joined(separator: ","))
    }

    private func median(_ samples: [UInt64]) -> Double {
        Double(samples.sorted()[samples.count / 2]) / 1_000
    }

    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    /// Median microseconds of a first and of a later read.
    private func measure(_ flag: String) throws -> (first: Double, later: Double) {
        SentoriScope.clear()
        defer { SentoriScope.clear() }
        SentoriScope.patchContext(["plan": "pro", "region": "ap-1", "seat": 16])
        let state = SentoriFlagState()
        state.setAppVersion("6.1.26120101")
        state.move(to: .ready(FlagFixture.snapshot(try FlagFixture.ruleset([flag]))))
        XCTAssertEqual(state.peek(Self.key, safe: false).ruleId, "r16")

        var first: [UInt64] = []
        var later: [UInt64] = []
        for _ in 0..<2_000 {
            state.endVisit()
            let start = now()
            _ = state.peek(Self.key, safe: false)
            let pinned = now()
            for _ in 0..<10 { _ = state.peek(Self.key, safe: false) }
            let end = now()
            first.append(pinned - start)
            later.append((end - pinned) / 10)
        }
        return (median(first), median(later))
    }

    func testReadsStayWithinTheirBudgets() throws {
        let ordinary = try measure(ordinaryFlag(Self.key))
        let heaviest = try measure(heaviestFlag(Self.key))
        print("flag timing: ordinary \(ordinary), heaviest \(heaviest) µs")
        XCTAssertLessThanOrEqual(ordinary.first, 20)
        XCTAssertLessThanOrEqual(ordinary.later, 2)
        XCTAssertLessThanOrEqual(heaviest.later, 2)
        #if !DEBUG
            XCTAssertLessThanOrEqual(heaviest.first, 20)
        #endif
    }

    /// `start` runs in the host's launch path.
    func testStartReturnsAtOnce() {
        let samples = (0..<200).map { _ -> UInt64 in
            let engine = SentoriFlagEngine(
                readAppVersion: {
                    Thread.sleep(forTimeInterval: 0.001)
                    return nil
                })
            let start = now()
            engine.start()
            return now() - start
        }
        print("flag timing: start \(median(samples)) µs")
        XCTAssertLessThanOrEqual(median(samples), 100)
    }

    /// The largest response a device accepts, for the record.
    func testParsesTheLargestResponse() throws {
        var flags: [String] = []
        while FlagFixture.body(flags + [heaviestFlag("flag.\(flags.count)")]).count <= 64 * 1024 {
            flags.append(heaviestFlag("flag.\(flags.count)"))
        }
        let body = FlagFixture.body(flags)
        let samples = try (0..<20).map { _ -> UInt64 in
            let start = now()
            XCTAssertEqual(try SentoriFlagRuleset.parse(body).get().flags.count, flags.count)
            return now() - start
        }
        print("flag timing: parsed \(body.count) bytes, \(flags.count) flags in \(median(samples)) µs")
    }
}
