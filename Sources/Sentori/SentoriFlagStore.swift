import CryptoKit
import Foundation

/// What a response depends on. Each scope has a cache of its own.
struct SentoriFlagScope: Equatable {
    static let platform = "ios"

    let route: String
    let ingestUrl: String
    let token: String
    let environment: String
    let group: String?

    /// `nil` without an environment: there is nothing to ask for.
    init?(_ config: SentoriConfig) {
        guard !config.environment.isEmpty else { return nil }
        route = config.routeID
        ingestUrl = config.ingestUrl
        token = config.token
        environment = config.environment
        group = config.group
    }

    /// The part of the flags is `public` and there is no subject.
    var fileName: String {
        let parts = [route, environment, Self.platform, group.map { "group=\($0)" } ?? "", "public", ""]
        return SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// The last accepted response of one scope.
struct SentoriFlagRecord {
    let body: Data
    let ruleset: SentoriFlagRuleset
    var etag: String?
    var lease: SentoriFlagLease

    var snapshot: SentoriFlagSnapshot { SentoriFlagSnapshot(ruleset: ruleset, lease: lease) }
}

/// One file per scope: some fields of our own, then the response body as
/// it came. Used on the flags queue only.
struct SentoriFlagStore {
    enum Cached {
        case none
        /// The file is there and the device does not let us read it yet.
        case unreadable
        case record(SentoriFlagRecord)
    }

    static let maxFiles = 4
    static let maxBytes = 64 * 1024
    private static let bodyMark = Data(#","body":"#.utf8)

    /// `nil` when the device has no such directory.
    var locate: () -> URL? = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("sentori/flags", isDirectory: true)
    }

    private var directory: URL? { locate() }

    func read(_ scope: SentoriFlagScope, _ clock: SentoriFlagClock) -> Cached {
        let name = scope.fileName
        guard let file = file(name) else { return .none }
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoSuchFile ? .none : .unreadable
        }
        guard let record = Self.decode(data, name, clock) else {
            try? FileManager.default.removeItem(at: file)
            return .none
        }
        markUsed(name)
        return .record(record)
    }

    /// A file that cannot be replaced is removed: what it grants may be
    /// what the new response withdrew.
    func write(_ record: SentoriFlagRecord, _ scope: SentoriFlagScope, _ clock: SentoriFlagClock) {
        guard let directory else { return }
        let name = scope.fileName
        do {
            let data = try Self.encode(record, name, clock)
            guard data.count <= Self.maxBytes else { return delete(scope) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent("\(name).json"), options: .atomic)
        } catch {
            return delete(scope)
        }
        evict(keeping: markUsed(name))
    }

    func delete(_ scope: SentoriFlagScope) {
        if let file = file(scope.fileName) { try? FileManager.default.removeItem(at: file) }
    }

    private func file(_ name: String) -> URL? { directory?.appendingPathComponent("\(name).json") }

    /// Names in order of use, latest first. File dates would need a
    /// declared reason in the privacy manifest.
    private var order: URL? { directory?.appendingPathComponent("order") }

    @discardableResult
    private func markUsed(_ name: String) -> [String] {
        guard let order else { return [name] }
        let before = (try? String(contentsOf: order, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        let after = Array(([name] + before.filter { $0 != name }).prefix(Self.maxFiles))
        if after != before {
            try? Data(after.joined(separator: "\n").utf8).write(to: order, options: .atomic)
        }
        return after
    }

    private func evict(keeping names: [String]) {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        for file in files where file.pathExtension == "json" {
            guard !names.contains(file.deletingPathExtension().lastPathComponent) else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func encode(
        _ record: SentoriFlagRecord, _ name: String, _ clock: SentoriFlagClock
    ) throws -> Data {
        var fields: [String: Any] = [
            "scope": name,
            "leaseMs": Int(record.lease.seconds * 1000),
            "wallMs": Int(record.lease.asked.wall * 1000),
            "continuousMs": Int(record.lease.asked.continuous * 1000),
        ]
        fields["etag"] = record.etag
        fields["boot"] = clock.boot()
        // the body goes in last and untouched, so it can be cut out again
        var data = try JSONSerialization.data(withJSONObject: fields).dropLast()
        data += bodyMark + record.body
        data.append(UInt8(ascii: "}"))
        return Data(data)
    }

    /// `nil` for a file this version did not write for this scope.
    private static func decode(_ data: Data, _ name: String, _ clock: SentoriFlagClock) -> SentoriFlagRecord? {
        guard data.count <= maxBytes,
              let fields = SentoriFlagJSON.parse(data)?.object,
              fields["scope"]?.text?.string == name,
              let lease = fields["leaseMs"]?.int,
              let wall = fields["wallMs"]?.int, let continuous = fields["continuousMs"]?.int,
              let json = fields["body"], case .success(let ruleset) = SentoriFlagRuleset.parse(json),
              let mark = data.range(of: bodyMark)
        else { return nil }
        let asked = SentoriFlagMoment(wall: Double(wall) / 1000, continuous: Double(continuous) / 1000)
        return SentoriFlagRecord(
            body: data[mark.upperBound..<data.endIndex - 1], ruleset: ruleset,
            etag: fields["etag"]?.text?.string,
            lease: SentoriFlagLease(
                seconds: Double(lease) / 1000,
                asked: asked.restored(boot: fields["boot"]?.text?.string, clock)))
    }
}
