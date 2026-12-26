import Foundation

/// The crash that killed the app, sent on the next launch.
///
/// `SentoriCrashHandler` writes one JSON file per crash from inside an
/// `NSUncaughtExceptionHandler`, where almost nothing is safe to do —
/// so it writes a flat, older shape and gets out. Something has to
/// read those files, convert them to the wire format and enqueue
/// them, and until now nothing in this package did: the crash handler
/// filled a directory nobody emptied.
///
/// React Native has had this since the beginning, in
/// `sdk/react-native/src/native-pending.ts`. This is the same
/// conversion, so a crash from a Swift app and a crash from an RN app
/// arrive identical — the dashboard cannot tell which SDK sent one and
/// should not have to.
///
/// A file stays on disk until the server has answered for it. A launch
/// that dies before then leaves it for the next one, and the event id in
/// the file keeps a resend from counting twice.
enum SentoriPendingCrash {

    /// Crash files carry screenshots, so a device that stays offline
    /// needs a ceiling on how many it keeps.
    static let maxFiles = 50

    /// Drain, convert, enqueue. Called once by `Sentori.start`.
    static func ship() {
        guard let dir = SentoriCrashHandler.pendingDirectory() else { return }
        let files = retained(in: dir)
        guard !files.isEmpty else { return }
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let destination = SentoriConfig.destination(raw[SentoriConfig.routeKey] as? String) else { continue }
            enqueue(raw, destination: destination, file: file)
        }
        SentoriTransport.flush()
    }

    /// The newest `maxFiles`; older ones are deleted and counted as lost.
    private static func retained(in dir: URL) -> [URL] {
        let crashedAt = { (url: URL) -> String in
            let raw = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            return raw?["timestamp"] as? String ?? ""
        }
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
        guard files.count > maxFiles else { return files }
        let newest = files.map { (url: $0, at: crashedAt($0)) }.sorted { $0.at > $1.at }.map(\.url)
        for stale in newest[maxFiles...] { try? FileManager.default.removeItem(at: stale) }
        SentoriTransport.countDropped(newest.count - maxFiles)
        return Array(newest[..<maxFiles])
    }

    private static func enqueue(_ raw: [String: Any], destination: SentoriConfig, file: URL) {
        var wire = toWire(raw)
        wire[SentoriConfig.routeKey] = destination.routeID
        let blobs = (raw["_pendingAttachments"] as? [[String: Any]] ?? []).filter {
            SentoriAttachment.known.contains($0["kind"] as? String ?? "") && $0["base64"] is String
        }
        guard let id = wire["id"] as? String else { return }
        wire["_sentoriCrashFile"] = true
        let upload = {
            for blob in blobs {
                guard let kind = blob["kind"] as? String, let data = blob["base64"] as? String else { continue }
                SentoriAttachment.upload(eventId: id, kind: kind, base64: data,
                    mediaType: blob["mediaType"] as? String ?? "application/octet-stream",
                    source: blob["source"] as? String ?? "ios", destination: destination) { settled in
                    if settled { SentoriTransport.background { acknowledge(kind, file: file) } }
                }
            }
        }
        if raw["_sentoriEventAccepted"] as? Bool == true {
            if blobs.isEmpty { try? FileManager.default.removeItem(at: file) }
            upload()
            return
        }
        // A refusal is final for a fixed destination: resending the same
        // bytes would fail the same way, and take its batch down with it.
        let refused = SentoriConfig.hasDestinationCatalog
            ? nil : { () -> Void in try? FileManager.default.removeItem(at: file) }
        SentoriTransport.afterDelivery(of: [id], refused: refused) {
            if blobs.isEmpty {
                try? FileManager.default.removeItem(at: file)
                return
            }
            var accepted = raw
            accepted["_sentoriEventAccepted"] = true
            accepted["_pendingAttachments"] = blobs
            accepted[SentoriConfig.routeKey] = destination.routeID
            if let data = try? JSONSerialization.data(withJSONObject: accepted) {
                try? data.write(to: file, options: .atomic)
            }
            upload()
        }
        SentoriTransport.enqueue(wire)
    }

    // Called on the transport worker. Only outstanding parts survive a restart.
    private static func acknowledge(_ kind: String, file: URL) {
        guard let data = try? Data(contentsOf: file),
              var raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blobs = raw["_pendingAttachments"] as? [[String: Any]] else { return }
        let remaining = blobs.filter { $0["kind"] as? String != kind }
        if remaining.isEmpty { try? FileManager.default.removeItem(at: file); return }
        raw["_pendingAttachments"] = remaining
        if let bytes = try? JSONSerialization.data(withJSONObject: raw) {
            try? bytes.write(to: file, options: .atomic)
        }
    }

    /// The flat on-disk shape into the nested wire one. Mirrors
    /// `toWire` in `native-pending.ts` field for field.
    static func toWire(_ raw: [String: Any]) -> [String: Any] {
        let rawError = raw["error"] as? [String: Any] ?? [:]
        let frames = (rawError["stack"] as? [[String: Any]] ?? []).map { f -> [String: Any] in
            var out: [String: Any] = [:]
            if let file = f["file"] as? String { out["file"] = file }
            if let fn = f["function"] as? String { out["function"] = fn }
            if let line = f["line"] as? Int { out["line"] = line }
            if let inApp = f["inApp"] as? Bool { out["inApp"] = inApp }
            // The three the server symbolicates from. This mapping
            // listed four fields and dropped these, so every native
            // crash arrived as a list of function names the crash
            // handler had already failed to resolve — the addresses
            // and the image identity were collected at the moment of
            // death and thrown away one step later, and the dSYM they
            // exist to be matched against was never reachable.
            if let addr = f["addr"] { out["addr"] = addr }
            if let base = f["imageBase"] { out["imageBase"] = base }
            if let uuid = f["imageUuid"] as? String { out["imageUuid"] = uuid }
            return out
        }

        var payload: [String: Any] = [
            "error": [
                // A crash with no type is still a crash. The default
                // names what it is rather than leaving the issue title
                // empty.
                "type": rawError["type"] as? String ?? "NativeCrash",
                "message": rawError["message"] as? String ?? "",
                "stack": frames,
            ],
            // Tells the dashboard this arrived from the grave rather
            // than from a caught error, which is the difference between
            // "the app died" and "the app noticed".
            "nativeCrash": true,
        ]
        if let source = (raw["tags"] as? [String: Any])?["source"] as? String {
            payload["stackSource"] = source
            if source == "sentori.hangWatchdog.no-sampler" {
                payload["missingStackReason"] = "main_thread_sample_unavailable"
                var error = payload["error"] as? [String: Any] ?? [:]
                error["stack"] = [] as [[String: Any]]
                payload["error"] = error
            }
        }
        if let group = raw["group"] as? String { payload["context"] = ["group": group] }
        if let device = raw["device"] as? [String: Any] { payload["device"] = device }
        if let app = raw["app"] as? [String: Any] { payload["app"] = app }

        return [
            "id": raw["id"] as? String ?? Sentori.newEventId(),
            "kind": "error",
            // The file says `timestamp`; the wire says `occurredAt`.
            // Keeping the crash's own time matters — it is the moment
            // the app died, not the moment the next launch noticed.
            "occurredAt": raw["timestamp"] as? String ?? Sentori.iso8601(Date()),
            "platform": raw["platform"] as? String == "android" ? "android" : "ios",
            "release": raw["release"] as? String ?? "",
            "environment": raw["environment"] as? String ?? "",
            "payload": payload,
        ]
    }
}
