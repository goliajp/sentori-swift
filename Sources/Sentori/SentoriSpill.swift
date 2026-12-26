import Foundation

/// Events whose send failed, on disk until the server has answered for
/// them. Only the transport's worker writes the file, so what is read there
/// is still what the file holds when it is written back.
enum SentoriSpill {
    private static let maxEvents = 1000

    /// The server refuses a batch of more than 200 events or 2 MB, and a
    /// refused batch is gone.
    private static let batchEvents = 100
    private static let batchBytes = 1 << 20

    private static var url: URL? {
        if SentoriTransport.spillDisabledForTests { return nil }
        guard
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first
        else { return nil }
        let sentori = dir.appendingPathComponent("sentori", isDirectory: true)
        try? FileManager.default.createDirectory(at: sentori, withIntermediateDirectories: true)
        return sentori.appendingPathComponent("pending-events.json")
    }

    static var exists: Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    static func read() -> [[String: Any]] {
        guard let url, let data = try? Data(contentsOf: url),
            let all = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return all
    }

    /// Returns how many events were lost: the oldest over the limit, or
    /// `events` when the disk is full.
    static func append(_ events: [[String: Any]]) -> Int {
        guard !events.isEmpty else { return 0 }
        let all = read() + events
        // Newest wins: the file has to stop growing on a device that is
        // offline for a week.
        return replace(with: Array(all.suffix(maxEvents))) ? max(all.count - maxEvents, 0) : events.count
    }

    /// The first of `events` that go out together. One that is too large on
    /// its own still goes: the server answers for it.
    static func batch(of events: [[String: Any]], where belongs: (Int) -> Bool) -> Set<Int> {
        var batch: Set<Int> = []
        var bytes = 0
        for index in events.indices where belongs(index) {
            bytes += (try? JSONSerialization.data(withJSONObject: events[index]).count) ?? 0
            if !batch.isEmpty, bytes > batchBytes { break }
            batch.insert(index)
            if batch.count == batchEvents { break }
        }
        return batch
    }

    /// `false` when the file is as it was.
    static func replace(with events: [[String: Any]]) -> Bool {
        guard let url else { return false }
        do {
            guard !events.isEmpty else {
                try FileManager.default.removeItem(at: url)
                return true
            }
            // A NaN would terminate the app while writing the file whose
            // whole job is to survive a failure: `try` does not catch an
            // Objective-C exception. Only the rows that need it: scrubbing
            // one that was read from the file turns `true` into 1.
            let safe = events.map { JSONSerialization.isValidJSONObject($0) ? $0 : SentoriTransport.scrubbed($0) }
            guard JSONSerialization.isValidJSONObject(safe) else { return false }
            try JSONSerialization.data(withJSONObject: safe).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
