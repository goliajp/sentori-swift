import XCTest

@testable import Sentori

/// This evaluator and the server's reference must give the same answers.
///
/// The vectors come out of `core/crates/flag-rules`. They are read here
/// with `JSONSerialization`, not with the reader under test, so a fault
/// in that reader cannot hide itself.
final class SentoriFlagVectorsTests: XCTestCase {

    private func fixture() throws -> NSDictionary {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("fixtures/flag-vectors.json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let json = try JSONSerialization.jsonObject(with: Data(contentsOf: candidate))
                return try XCTUnwrap(json as? NSDictionary)
            }
            dir = dir.deletingLastPathComponent()
        }
        XCTFail("flag-vectors.json is not above \(#filePath) — the mirror did not carry it")
        return [:]
    }

    private func list(_ parent: NSDictionary, _ key: String) throws -> [NSDictionary] {
        try XCTUnwrap(parent[key] as? [NSDictionary], key)
    }

    func testEveryCase() throws {
        let fixture = try fixture()
        XCTAssertEqual(fixture["requestedSchema"] as? Int, SentoriFlagRuleset.schema)
        var ran: [String: Int] = [:]
        for group in try list(fixture, "groups") {
            let name = try XCTUnwrap(group["name"] as? String)
            let body = try JSONSerialization.data(withJSONObject: XCTUnwrap(group["response"]))
            let ruleset = try SentoriFlagRuleset.parse(body).get()
            for item in try list(group, "cases") {
                let at = "\(name) / \(item["name"] ?? "")"
                let expected = try canonical(XCTUnwrap(item["expect"]))
                let answers = try answers(item, ruleset)
                XCTAssertEqual(try canonical(answers.first), expected, at)
                XCTAssertEqual(try canonical(answers.again), expected, "\(at), read again")
                ran[name, default: 0] += 1
            }
        }
        XCTAssertGreaterThanOrEqual(ran["newer server"] ?? 0, 22, "the forward-compatibility group")
        XCTAssertGreaterThanOrEqual(ran["app version"] ?? 0, 40, "the version group")
        XCTAssertEqual(ran.count, 7)
        XCTAssertGreaterThanOrEqual(ran.values.reduce(0, +), 195, "\(ran)")
    }

    /// Every constant is spelled as the vectors spell it, and the
    /// vectors use no value that has no constant.
    func testConstantsCarryTheVectorsStrings() throws {
        var used: [String: Set<String>] = [:]
        for group in try list(fixture(), "groups") {
            for item in try list(group, "cases") {
                let expected = try XCTUnwrap(item["expect"] as? NSDictionary)
                for field in ["cause", "reason", "errorCode"] {
                    if let value = expected[field] as? String { used[field, default: []].insert(value) }
                }
            }
        }
        let causes: [String: SentoriFlagCause] = [
            "rule": .rule, "no_rule": .noRule, "expired": .expired, "needs_subject": .needsSubject,
            "needs_schema": .needsSchema, "killed": .killed, "held": .held, "not_ready": .notReady,
            "no_cache": .noCache, "unknown_flag": .unknownFlag, "type_mismatch": .typeMismatch,
        ]
        let reasons: [String: SentoriFlagReason] = [
            "STATIC": .static, "TARGETING_MATCH": .targetingMatch, "DEFAULT": .default,
            "DISABLED": .disabled, "ERROR": .error,
        ]
        let codes: [String: SentoriFlagErrorCode] = [
            "PROVIDER_NOT_READY": .providerNotReady, "FLAG_NOT_FOUND": .flagNotFound,
            "TYPE_MISMATCH": .typeMismatch,
        ]
        XCTAssertEqual(causes.mapValues(\.rawValue), same(used["cause"]))
        XCTAssertEqual(reasons.mapValues(\.rawValue), same(used["reason"]))
        XCTAssertEqual(codes.mapValues(\.rawValue), same(used["errorCode"]))
    }

    private func same(_ values: Set<String>?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (values ?? []).map { ($0, $0) })
    }

    func testEveryVersionPair() throws {
        let pairs = try list(fixture(), "versions")
        XCTAssertGreaterThanOrEqual(pairs.count, 30)
        for pair in pairs {
            let left = try XCTUnwrap(pair["left"] as? String)
            let right = try XCTUnwrap(pair["right"] as? String)
            var order: String?
            if let l = SentoriFlagVersion(left), let r = SentoriFlagVersion(right) {
                order = l < r ? "less" : l > r ? "greater" : "equal"
            }
            XCTAssertEqual(order, pair["order"] as? String, "\(left) against \(right)")
        }
    }

    func testEveryResponse() throws {
        let responses = try list(fixture(), "responses")
        XCTAssertGreaterThanOrEqual(responses.count, 9)
        for response in responses {
            let body = Data(try XCTUnwrap(response["body"] as? String).utf8)
            let accepted = (try? SentoriFlagRuleset.parse(body).get()) != nil
            XCTAssertEqual(accepted, response["accepted"] as? Bool, "\(response["name"] ?? "")")
        }
    }

    /// Two reads in one visit: the second comes from the pin.
    private func answers(
        _ item: NSDictionary, _ ruleset: SentoriFlagRuleset
    ) throws -> (first: [String: Any], again: [String: Any]) {
        let device = try XCTUnwrap(item["device"] as? NSDictionary)
        let context = try XCTUnwrap(device["context"] as? [String: Any])
        let cache = try XCTUnwrap(item["cache"] as? String)
        let state = FlagFixture.state(
            appVersion: device["appVersion"] as? String, context: context)
        switch cache {
        case "ready", "lease_ended":
            let seconds: TimeInterval = cache == "ready" ? 86_400 : 0
            state.move(to: .ready(FlagFixture.snapshot(ruleset, seconds: seconds)))
        case "no_cache": state.move(to: .noCache)
        case "not_ready": break
        default: XCTFail("unknown cache state \(cache)")
        }
        let key = try XCTUnwrap(item["key"] as? String)
        let safe = try XCTUnwrap(item["safe"])
        func read() throws -> [String: Any] {
            if let text = safe as? String { return record(state.peek(key, safe: text)) }
            let number = try XCTUnwrap(safe as? NSNumber)
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return record(state.peek(key, safe: number.intValue))
            }
            return record(state.peek(key, safe: number.boolValue))
        }
        return (try read(), try read())
    }

    private func record<V>(_ answer: SentoriFlagEvaluation<V>) -> [String: Any] {
        [
            "value": answer.value,
            "variant": answer.variant ?? NSNull(),
            "reason": answer.reason.rawValue,
            "errorCode": answer.errorCode?.rawValue ?? NSNull(),
            "cause": answer.cause.rawValue,
            "ruleId": answer.ruleId ?? NSNull(),
            "rulesetVersion": answer.rulesetVersion ?? NSNull(),
        ]
    }

    /// Text, because `NSNumber` calls `1` and `true` equal.
    private func canonical(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
        return String(decoding: data, as: UTF8.self)
    }
}
