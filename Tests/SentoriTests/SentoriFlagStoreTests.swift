import XCTest

@testable import Sentori

final class SentoriFlagStoreTests: XCTestCase {
    private let clock = FlagClock()
    private let directory = FlagRig.newDirectory()
    private lazy var store = SentoriFlagStore(locate: { [directory] in directory })

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func scope(_ environment: String = "production", group: String? = nil) throws -> SentoriFlagScope {
        try XCTUnwrap(SentoriFlagScope(FlagRig.config(environment, group: group)))
    }

    private func record(padding: Int = 0, seconds: TimeInterval = 100) throws -> SentoriFlagRecord {
        var body = FlagFixture.body([FlagFixture.flag("a \u{e9} \\\"", rules: FlagFixture.on)])
        body.append(Data(repeating: 0x20, count: padding))
        return SentoriFlagRecord(
            body: body, ruleset: try SentoriFlagRuleset.parse(body).get(), etag: "W/\"a,\"body\":b\"",
            lease: SentoriFlagLease(seconds: seconds, asked: SentoriFlagMoment(clock.reading)))
    }

    private func read(_ scope: SentoriFlagScope) -> SentoriFlagRecord? {
        if case .record(let found) = store.read(scope, clock.reading) { return found }
        return nil
    }

    private func file(_ scope: SentoriFlagScope) -> URL {
        directory.appendingPathComponent("\(scope.fileName).json")
    }

    func testGivesBackWhatItWasGiven() throws {
        let written = try record()
        store.write(written, try scope(), clock.reading)
        clock.pass(40)
        let found = try XCTUnwrap(read(try scope()))
        XCTAssertEqual(found.body, written.body)
        XCTAssertEqual(found.etag, written.etag)
        XCTAssertEqual(found.lease.remaining(clock.reading), 60, accuracy: 0.01)
        XCTAssertNil(read(try scope("staging")))
        XCTAssertNil(read(try scope(group: "p")))
        XCTAssertNil(read(try scope(group: "")))
    }

    func testCountsTheLeaseAcrossAReboot() throws {
        for (wall, continuous, boot, remaining) in [
            (40.0, 40.0, "boot-1", 60.0), (-500, 40, "boot-1", 60), (40, -400, "boot-2", 60),
            (40, 9_000, "boot-2", 60), (-1, 40, "boot-2", -Double.infinity), (40, 9_000, nil, 60),
        ] as [(Double, Double, String?, Double)] {
            let clock = self.clock
            (clock.wall, clock.continuous, clock.boot) = (1_000_000, 500, "boot-1")
            store.write(try record(), try scope(), clock.reading)
            clock.wall += wall
            clock.continuous += continuous
            clock.boot = boot
            let found = try XCTUnwrap(read(try scope()))
            XCTAssertEqual(
                found.lease.remaining(clock.reading), remaining, accuracy: 0.01, "\(wall) \(continuous)")
        }
    }

    func testDeletesWhatItCannotUse() throws {
        let scope = try scope()
        store.write(try record(), scope, clock.reading)
        let good = try Data(contentsOf: file(scope))
        let spaced = Data(good.dropLast() + Data(repeating: 0x20, count: 64 * 1024) + Data("}".utf8))
        let other = try self.scope("staging")
        for (name, bad) in [
            ("empty", Data()), ("cut", good.dropLast(20)), ("over size", spaced), ("list", Data("[]".utf8)),
        ] {
            try Data(bad).write(to: file(scope))
            XCTAssertNil(read(scope), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(scope).path), name)
        }
        try good.write(to: file(other))
        XCTAssertNil(read(other), "another scope's file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(other).path))
    }

    func testKeepsTheFourUsedLast() throws {
        let names = ["a", "b", "c", "d"]
        for name in names { store.write(try record(), try scope(name), clock.reading) }
        XCTAssertNotNil(read(try scope("a")))
        store.write(try record(), try scope("e"), clock.reading)
        XCTAssertNil(read(try scope("b")))
        for name in ["a", "c", "d", "e"] { XCTAssertNotNil(read(try scope(name)), name) }
    }

    /// Otherwise the next launch would bring back what the response withdrew.
    func testAResponseItCannotKeepRemovesTheOldOne() throws {
        let scope = try scope()
        store.write(try record(), scope, clock.reading)
        let padding = 64 * 1024 - (try record().body.count)
        store.write(try record(padding: padding), scope, clock.reading)
        XCTAssertNil(read(scope))
    }

    func testTheSystemClockNamesTheBoot() throws {
        let boot = try XCTUnwrap(SentoriFlagClock.system.boot())
        XCTAssertFalse(boot.isEmpty)
        XCTAssertEqual(boot, SentoriFlagClock.system.boot())
    }
}
