import XCTest

@testable import Sentori

/// The crash that killed the app has to survive the app.
///
/// `SentoriCrashHandler` wrote one JSON file per crash and nothing in
/// this package read them: the directory filled up and no crash was
/// ever sent. These cover the conversion from that on-disk shape to
/// the wire, which is where a field goes missing quietly.
final class SentoriPendingCrashTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SentoriTransport.__resetForTests()
        SentoriConfig.__resetForTests()
        SentoriCrashHandler.setConfig([:])
        // The pending directory is one place on disk shared by every
        // test in the process, and `SentoriCrashHandlerTests` writes
        // there too. Without this, one test drains another's crash and
        // asserts on the wrong exception — which is what happened the
        // first time these two suites ran together.
        _ = SentoriCrashHandler.consumePending()
    }

    override func tearDown() {
        SentoriTransport.__resetForTests()
        SentoriConfig.__resetForTests()
        super.tearDown()
    }

    private let onDisk: [String: Any] = [
        "id": "019ff080-2aeb-7e30-aba1-4431b296d120",
        "timestamp": "2026-08-11T09:00:00.000Z",
        "kind": "error",
        "platform": "ios",
        "release": "com.example@1.4.0+220",
        "environment": "production",
        "device": ["os": "ios", "osVersion": "18.2", "model": "iPhone16,2"],
        "app": ["version": "1.4.0"],
        "error": [
            "type": "NSInvalidArgumentException",
            "message": "boom",
            "stack": [
                ["function": "-[Foo bar]", "file": "Foo.m", "line": 42, "inApp": true],
                ["function": "main"],
            ],
        ],
    ]

    func testEveryFieldSurvivesTheConversion() throws {
        let wire = SentoriPendingCrash.toWire(onDisk)

        XCTAssertEqual(wire["id"] as? String, "019ff080-2aeb-7e30-aba1-4431b296d120")
        XCTAssertEqual(wire["kind"] as? String, "error")
        XCTAssertEqual(wire["platform"] as? String, "ios")
        XCTAssertEqual(wire["release"] as? String, "com.example@1.4.0+220")
        XCTAssertEqual(wire["environment"] as? String, "production")

        // The file says `timestamp`, the wire says `occurredAt`, and
        // the value is the moment the app died — not the moment the
        // next launch noticed. Losing that would put every crash at
        // the time of the following start-up.
        XCTAssertEqual(wire["occurredAt"] as? String, "2026-08-11T09:00:00.000Z")

        let payload = try XCTUnwrap(wire["payload"] as? [String: Any])
        let error = try XCTUnwrap(payload["error"] as? [String: Any])
        XCTAssertEqual(error["type"] as? String, "NSInvalidArgumentException")
        XCTAssertEqual(error["message"] as? String, "boom")

        let stack = try XCTUnwrap(error["stack"] as? [[String: Any]])
        XCTAssertEqual(stack.count, 2)
        XCTAssertEqual(stack[0]["function"] as? String, "-[Foo bar]")
        XCTAssertEqual(stack[0]["line"] as? Int, 42)
        XCTAssertEqual(stack[0]["inApp"] as? Bool, true)
        // A frame with only a function keeps only a function rather
        // than gaining nulls the server would have to ignore.
        XCTAssertEqual(stack[1].count, 1)

        XCTAssertEqual((payload["device"] as? [String: Any])?["model"] as? String, "iPhone16,2")
        XCTAssertEqual((payload["app"] as? [String: Any])?["version"] as? String, "1.4.0")

        // The dashboard reads this to tell "the app died" from "the
        // app noticed".
        XCTAssertEqual(payload["nativeCrash"] as? Bool, true)
    }

    func testWatchdogThreadIsNeverReportedAsTheBlockedThread() throws {
        var legacy = onDisk
        legacy["tags"] = ["source": "sentori.hangWatchdog.no-sampler"]
        let payload = try XCTUnwrap(SentoriPendingCrash.toWire(legacy)["payload"] as? [String: Any])
        let error = try XCTUnwrap(payload["error"] as? [String: Any])
        XCTAssertEqual((error["stack"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(payload["missingStackReason"] as? String, "main_thread_sample_unavailable")
    }

    func testAMissingErrorStillProducesAReportableEvent() throws {
        // A crash file written mid-teardown can be missing anything.
        // Dropping the event would lose the only record that the app
        // died at all.
        let wire = SentoriPendingCrash.toWire(["platform": "ios"])
        let payload = try XCTUnwrap(wire["payload"] as? [String: Any])
        let error = try XCTUnwrap(payload["error"] as? [String: Any])

        XCTAssertEqual(error["type"] as? String, "NativeCrash", "names what it is")
        XCTAssertEqual(error["message"] as? String, "")
        XCTAssertEqual((error["stack"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((wire["id"] as? String)?.count, 36, "minted when the file had none")
        XCTAssertNotNil(wire["occurredAt"])
    }

    func testAndroidFilesKeepTheirPlatform() {
        // The same converter runs on both, and a crash filed as `ios`
        // would symbolicate against the wrong artifact.
        XCTAssertEqual(
            SentoriPendingCrash.toWire(["platform": "android"])["platform"] as? String,
            "android"
        )
        // Anything unrecognised is this platform rather than a value
        // the server has no column for.
        XCTAssertEqual(
            SentoriPendingCrash.toWire(["platform": "haiku"])["platform"] as? String,
            "ios"
        )
    }

    func testTheConvertedEventIsEncodable() throws {
        // It goes through `JSONSerialization` on the way out; a value
        // that cannot encode would lose the batch it rides in.
        XCTAssertTrue(JSONSerialization.isValidJSONObject(SentoriPendingCrash.toWire(onDisk)))
    }

    private let config = SentoriConfig(
        token: "st_test", ingestUrl: "http://127.0.0.1:9", release: "app@1.0.0", environment: "test")

    private func pendingFiles() -> [String] {
        guard let dir = SentoriCrashHandler.pendingDirectory() else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(60)
        while !condition() {
            if Date() > deadline { return XCTFail(what, line: line) }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    func testStartIsWhatDrainsThem() {
        // Through `Sentori.start`, not `ship` directly: a test of a
        // function nobody calls proves the function, not the feature.
        SentoriTransport.forcedOutcomeForTests = 0
        SentoriCrashHandler.persistForTesting(
            exception: NSException(name: .init("StartupDrain"), reason: "died", userInfo: nil))
        XCTAssertEqual(pendingFiles().count, 1)

        Sentori.start(config)

        waitUntil("start did not deliver the pending crash") { pendingFiles().isEmpty }
        XCTAssertGreaterThanOrEqual(SentoriTransport.__peekDelivered(), 1)
    }

    func testALaunchThatDiesBeforeTheServerAnswersLeavesTheCrashForTheNext() {
        SentoriConfig.set(config)
        SentoriTransport.forcedOutcomeForTests = 2
        SentoriTransport.start()
        SentoriCrashHandler.persistRawForTesting(onDisk)

        SentoriPendingCrash.ship()
        XCTAssertEqual(pendingFiles().count, 1, "the only copy left was in memory")

        // Everything in memory goes, as it does when the process is killed.
        SentoriTransport.__resetForTests()
        XCTAssertEqual(pendingFiles().count, 1)

        SentoriConfig.set(config)
        SentoriTransport.forcedOutcomeForTests = 0
        SentoriTransport.start()
        SentoriPendingCrash.ship()
        waitUntil("the next launch did not deliver it") { pendingFiles().isEmpty }
        XCTAssertEqual(SentoriTransport.__peekDelivered(), 1)
    }

    func testAFailedSendIsNotAlsoSpilled() {
        SentoriConfig.set(config)
        SentoriTransport.forcedOutcomeForTests = 2
        SentoriTransport.start()
        SentoriCrashHandler.persistRawForTesting(onDisk)
        SentoriTransport.enqueue(["id": "beside-the-crash", "kind": "error"])
        SentoriPendingCrash.ship()

        waitUntil("the batch never failed") {
            !SentoriTransport.__peekPersisted().isEmpty || SentoriTransport.__peekDropped() > 0
        }
        XCTAssertEqual(SentoriTransport.__peekDropped(), 0, "the spill file could not be written: is the disk full?")
        XCTAssertEqual(SentoriTransport.__peekPersisted().map { $0["id"] as? String }, ["beside-the-crash"])
        XCTAssertEqual(pendingFiles().count, 1)
    }

    /// What a full disk does: the event has nowhere to go and is counted,
    /// the crash is still in the file it was written to.
    func testASpillTheDiskRefusesIsCountedAndTheCrashIsKept() throws {
        SentoriConfig.set(config)
        SentoriTransport.forcedOutcomeForTests = 2
        SentoriTransport.start()
        XCTAssertEqual(SentoriTransport.__peekPersisted().count, 0, "creates the directory")
        let support = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let path = support.appendingPathComponent("sentori").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        SentoriCrashHandler.persistRawForTesting(onDisk)
        SentoriTransport.enqueue(["id": "beside-the-crash", "kind": "error"])
        SentoriPendingCrash.ship()

        waitUntil("the loss was not counted") { SentoriTransport.__peekDropped() > 0 }
        XCTAssertEqual(SentoriTransport.__peekDropped(), 1)
        XCTAssertEqual(SentoriTransport.__peekPersisted().count, 0)
        XCTAssertEqual(pendingFiles().count, 1)
    }

    func testARefusedCrashIsNotSentAgainEveryLaunch() {
        SentoriConfig.set(config)
        SentoriTransport.forcedOutcomeForTests = 1
        SentoriTransport.start()
        SentoriCrashHandler.persistRawForTesting(onDisk)
        SentoriPendingCrash.ship()
        waitUntil("a refused crash stayed on disk") { pendingFiles().isEmpty }
    }

    func testADeviceThatStaysOfflineKeepsABoundedNumberOfCrashes() {
        SentoriConfig.set(config)
        SentoriTransport.forcedOutcomeForTests = 2
        SentoriTransport.start()
        for _ in 0..<(SentoriPendingCrash.maxFiles + 5) { SentoriCrashHandler.persistRawForTesting(onDisk) }
        SentoriPendingCrash.ship()
        XCTAssertEqual(pendingFiles().count, SentoriPendingCrash.maxFiles)
    }
}
