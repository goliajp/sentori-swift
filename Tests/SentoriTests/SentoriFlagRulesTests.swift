import XCTest

@testable import Sentori

/// What the shared vectors cannot carry: the size limit, bodies that
/// platform JSON readers disagree about, and values a host hands over.
final class SentoriFlagRulesTests: XCTestCase {

    func testDiscardsABodyOverTheLimitAndKeepsOneAtIt() {
        let flag = FlagFixture.flag("a", rules: FlagFixture.on)
        var body = FlagFixture.body([flag])
        body.append(Data(repeating: 0x20, count: 64 * 1024 - body.count))
        XCTAssertEqual(body.count, 65_536)
        guard case .success(let ruleset) = SentoriFlagRuleset.parse(body) else {
            return XCTFail("a body of exactly 64 KB was discarded")
        }
        XCTAssertEqual(ruleset.flags.count, 1)

        body.append(0x20)
        guard case .failure(.tooLarge) = SentoriFlagRuleset.parse(body) else {
            return XCTFail("a body of 64 KB and one byte was not discarded as too large")
        }
    }

    func testNamesWhyAResponseIsDiscarded() {
        let newer = Data(#"{"schemaVersion":2,"rulesetVersion":1,"flags":[]}"#.utf8)
        guard case .failure(.newerSchema) = SentoriFlagRuleset.parse(newer) else {
            return XCTFail("newer schema")
        }
        for body in [
            #"{"rulesetVersion":1,"flags":[]}"#,
            #"{"schemaVersion":1,"flags":[]}"#,
            #"{"schemaVersion":1.0,"rulesetVersion":1,"flags":[]}"#,
            #"{"schemaVersion":1,"rulesetVersion":true,"flags":[]}"#,
            #"{"schemaVersion":1,"rulesetVersion":9223372036854775808,"flags":[]}"#,
        ] {
            guard case .failure(.unreadable) = SentoriFlagRuleset.parse(Data(body.utf8)) else {
                XCTFail(body)
                continue
            }
        }
    }

    func testReadsTheLease() throws {
        func lease(_ issued: String, _ expires: String) throws -> TimeInterval? {
            let body = """
                {"schemaVersion":1,"rulesetVersion":1,"flags":[],"issuedAt":\(issued),"expiresAt":\(expires)}
                """
            return try SentoriFlagRuleset.parse(Data(body.utf8)).get().leaseSeconds
        }
        XCTAssertEqual(try lease(#""2026-12-24T03:00:00Z""#, #""2026-12-25T03:00:00Z""#), 86_400)
        let fraction = try lease(#""2026-12-24T03:00:00.250Z""#, #""2026-12-24T04:00:00.250000Z""#)
        XCTAssertEqual(try XCTUnwrap(fraction), 3_600, accuracy: 0.001)
        XCTAssertNil(try lease("null", #""2026-12-25T03:00:00Z""#))
        XCTAssertNil(try lease(#""soon""#, #""2026-12-25T03:00:00Z""#))
    }

    private func json(_ text: String) -> SentoriFlagJSON? { .parse(Data(text.utf8)) }

    func testNumbersKeepTheirType() {
        func isOther(_ text: String) -> Bool {
            if case .otherNumber? = json(text) { return true }
            return false
        }
        XCTAssertEqual(json("1")?.int, 1)
        XCTAssertNil(json("1")?.bool)
        XCTAssertEqual(json("true")?.bool, true)
        XCTAssertNil(json("true")?.int)
        XCTAssertEqual(json("-9223372036854775808")?.int, Int.min)
        XCTAssertEqual(json("9223372036854775807")?.int, Int.max)
        for text in ["1.0", "1e2", "-0", "9223372036854775808", "-9223372036854775809", "1E-9"] {
            XCTAssertTrue(isOther(text), text)
        }
    }

    func testRefusesWhatTheServerRefuses() {
        for text in [
            "", " ", "01", "-", "+1", ".5", "1.", "1e", "1e999", "NaN", "tru", "nulll", "1 2",
            "[1,]", "[1", "{\"a\":1,}", "{\"a\"}", "{a:1}", "'a'", "\"a", "\"\t\"", #""\x""#,
            #""\u12""#, #""\ud800""#, #""\ud800A""#, #""\udc00""#, "\u{feff}1", "/**/1",
        ] {
            XCTAssertNil(json(text), text)
        }
        XCTAssertNil(SentoriFlagJSON.parse(Data([0x22, 0xff, 0x22])), "malformed UTF-8")
        XCTAssertNil(SentoriFlagJSON.parse(Data([0x22, 0xed, 0xa0, 0x80, 0x22])), "a surrogate in UTF-8")
        let nest = { String(repeating: "[", count: $0) + String(repeating: "]", count: $0) }
        XCTAssertNotNil(json(nest(127)))
        XCTAssertNil(json(nest(128)))
    }

    func testReadsStringsByteForByte() {
        XCTAssertEqual(json(#""a\"\\\/\b\f\n\r\t\u00e9\ud83d\ude00é""#)?.text,
                       SentoriFlagText("a\"\\/\u{08}\u{0c}\n\r\t\u{e9}\u{1F600}\u{e9}"))
        XCTAssertEqual(json(#"{"a":1,"a":2}"#)?.object?["a"]?.int, 2, "the last of two equal keys")
        let both = json("{\"\u{e9}\":1,\"e\u{301}\":2}")?.object
        XCTAssertEqual(both?.count, 2)
        XCTAssertEqual(both?["\u{e9}"]?.int, 1)
    }

    private func matches(_ condition: String, _ context: [String: Any]) throws -> Bool {
        let flag = FlagFixture.flag("a", rules: FlagFixture.when(condition))
        guard case .active(let active)? = try FlagFixture.ruleset([flag]).flags["a"] else {
            XCTFail("\(condition) was not understood")
            return false
        }
        return active.match(SentoriFlagDevice(app: SentoriFlagApp(version: nil), context: context)) != nil
    }

    func testHostNumbersAndBooleansStayApart() throws {
        let isOne = #"{"context":"v","is":1}"#
        let isTrue = #"{"context":"v","is":true}"#
        let one: [Any] = [1, Int8(1), Int64(1), UInt(1), NSNumber(value: 1), Optional(1) as Any]
        for value in one {
            XCTAssertTrue(try matches(isOne, ["v": value]), "\(type(of: value))")
            XCTAssertFalse(try matches(isTrue, ["v": value]), "\(type(of: value))")
        }
        for value in [true, NSNumber(value: true)] as [Any] {
            XCTAssertTrue(try matches(isTrue, ["v": value]))
            XCTAssertFalse(try matches(isOne, ["v": value]))
        }
        for value in [1.0, Float(1), NSNumber(value: 1.0), Decimal(1), "1", UInt64.max] as [Any] {
            XCTAssertFalse(try matches(isOne, ["v": value]), "\(type(of: value))")
            XCTAssertTrue(try matches(#"{"context":"v","isNot":1}"#, ["v": value]), "\(type(of: value))")
        }
    }

    func testNilCountsAsNotSet() throws {
        let unset = #"{"context":"v","exists":false}"#
        for value in [NSNull(), Optional<String>.none as Any, Optional<Int>.none as Any] {
            XCTAssertTrue(try matches(unset, ["v": value]))
        }
        for value in ["", 0, false, Date(), ["a"], ["a": 1]] as [Any] {
            XCTAssertFalse(try matches(unset, ["v": value]), "\(value)")
        }
    }

    func testTextComparesByBytes() throws {
        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift calls them equal, which is the trap")
        let isComposed = "{\"context\":\"v\",\"is\":\"\(composed)\"}"
        XCTAssertTrue(try matches(isComposed, ["v": composed]))
        XCTAssertTrue(try matches(isComposed, ["v": NSString(string: composed)]))
        XCTAssertFalse(try matches(isComposed, ["v": decomposed]))
        XCTAssertFalse(try matches("{\"context\":\"v\",\"prefix\":\"cafe\"}", ["v": composed]))
        XCTAssertTrue(try matches("{\"context\":\"v\",\"prefix\":\"cafe\"}", ["v": decomposed]))
        let keyed = "{\"context\":\"\(composed)\",\"exists\":true}"
        XCTAssertTrue(try matches(keyed, [composed: 1]))
        XCTAssertFalse(try matches(keyed, [decomposed: 1]))
    }

    func testAFlagKeyComparesByBytes() throws {
        let state = FlagFixture.state()
        let ruleset = try FlagFixture.ruleset([FlagFixture.flag("K", rules: FlagFixture.on)])
        state.move(to: .ready(FlagFixture.snapshot(ruleset)))
        XCTAssertEqual(state.peek("K", safe: false).cause, .rule)
        XCTAssertEqual(state.peek("\u{212a}", safe: false).cause, .unknownFlag, "the kelvin sign")
    }
}
