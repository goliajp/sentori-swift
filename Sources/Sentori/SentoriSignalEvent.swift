import CryptoKit
import Darwin
import Foundation

/// The last launch's signal record, as the event the shipper sends.
extension SentoriSignalHandler {

    /// The same record always gets the same id, so a second pass over it
    /// replaces the first file rather than reporting another crash. The
    /// load addresses in the image map differ from launch to launch, which
    /// keeps two crashes in the same place apart.
    static func eventId(for record: Data, images: Data?) -> String {
        var hash = SHA256()
        hash.update(data: record)
        if let images { hash.update(data: images) }
        var b = Array(hash.finalize().prefix(16))
        b[6] = (b[6] & 0x0f) | 0x80
        b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString.lowercased()
    }

    /// The shape `SentoriPendingCrash.toWire` reads.
    static func crashEvent(
        signal: Int32,
        addresses: [NSNumber],
        images: [LoadedImage],
        release: String,
        environment: String
    ) -> [String: Any] {
        [
            "id": Sentori.newEventId(),
            "kind": "error",
            "timestamp": Sentori.iso8601(Date()),
            "platform": "ios",
            "release": release,
            "environment": environment,
            "error": [
                "type": name(of: signal),
                "message": message(for: signal),
                "stack": frames(for: addresses, in: images),
            ],
        ]
    }

    /// Frames the server can symbolicate: an image UUID and an offset
    /// within it. No function name — `dladdr` cannot answer for a
    /// process that is gone, and a name it invented would be worse
    /// than the blank the dSYM fills in.
    static func frames(for addresses: [NSNumber], in images: [LoadedImage]) -> [[String: Any]] {
        addresses.map { boxed in
            let address = boxed.uint64Value
            var frame: [String: Any] = [
                "function": "<unresolved>",
                "file": "<unknown>",
                "line": 0,
                "inApp": true,
                "addr": address,
            ]
            guard let image = attribute(address, in: images) else { return frame }
            frame["file"] = image.name
            frame["imageBase"] = image.base
            frame["imageUuid"] = image.uuid
            frame["inApp"] = SentoriStack.isApp(image.name)
            return frame
        }
    }

    /// The name a dashboard groups on, so two force-unwraps in the
    /// same place are one issue.
    static func name(of signal: Int32) -> String {
        switch signal {
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGFPE: return "SIGFPE"
        case SIGTRAP: return "SIGTRAP"
        case SIGABRT: return "SIGABRT"
        default: return "SIG\(signal)"
        }
    }

    /// Said in the terms the person reading it thinks in. "SIGTRAP"
    /// means nothing to an app developer; "a Swift runtime check
    /// failed" is the sentence that starts the investigation.
    static func message(for signal: Int32) -> String {
        switch signal {
        case SIGTRAP:
            return "a Swift runtime check failed — a force-unwrapped nil, an index out of range, or an overflowing operation"
        case SIGSEGV: return "bad memory access"
        case SIGBUS: return "misaligned or unmapped memory access"
        case SIGILL: return "illegal instruction"
        case SIGFPE: return "arithmetic fault"
        case SIGABRT: return "the process aborted — a fatalError, a precondition, or a failed C assert"
        default: return "the process was killed by signal \(signal)"
        }
    }
}
