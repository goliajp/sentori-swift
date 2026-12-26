import Foundation

/// What a request for flags came to.
enum SentoriFlagAnswer {
    /// A complete response with a lease.
    case fresh(body: Data, SentoriFlagRuleset, etag: String?, seconds: TimeInterval)
    /// `304`, with the new lease when the header could be read.
    case unchanged(SentoriFlagRenewal)
    /// The server does not know this token, or no longer.
    case deadToken
    /// Anything else. The device keeps what it has.
    case failed(SentoriFlagFailure)
}

enum SentoriFlagRenewal {
    case lease(instance: SentoriFlagText, version: Int, seconds: TimeInterval)
    case unreadable
    /// The header is missing, as behind a proxy that drops it.
    case absent
}

struct SentoriFlagFailure {
    /// An older server, which will not learn the route in 15 minutes.
    var notFound = false
    var retryAfter: TimeInterval = 0
}

enum SentoriFlagFetcher {
    static let timeout: TimeInterval = 15

    static func send(
        _ scope: SentoriFlagScope, etag: String?, _ done: @escaping (SentoriFlagAnswer) -> Void
    ) {
        guard let request = request(scope, etag: etag) else { return done(.failed(SentoriFlagFailure())) }
        URLSession.shared.dataTask(with: request) { data, response, error in
            guard error == nil, let response = response as? HTTPURLResponse else {
                return done(.failed(SentoriFlagFailure()))
            }
            done(answer(response, data ?? Data()))
        }.resume()
    }

    static func request(_ scope: SentoriFlagScope, etag: String?) -> URLRequest? {
        guard var url = URLComponents(string: "\(scope.ingestUrl)/v1/flags") else { return nil }
        url.queryItems = [
            URLQueryItem(name: "environment", value: scope.environment),
            URLQueryItem(name: "platform", value: SentoriFlagScope.platform),
            URLQueryItem(name: "schema", value: String(SentoriFlagRuleset.schema)),
        ]
        if let group = scope.group { url.queryItems?.append(URLQueryItem(name: "group", value: group)) }
        // a query leaves "+" alone and the server reads it as a space
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = url.url else { return nil }
        // a URL cache would answer a 304 with its own stored 200
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("Bearer \(scope.token)", forHTTPHeaderField: "Authorization")
        request.setValue("swift/\(SentoriVersion.current)", forHTTPHeaderField: "Sentori-Sdk")
        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        return request
    }

    static func answer(_ response: HTTPURLResponse, _ body: Data) -> SentoriFlagAnswer {
        switch response.statusCode {
        case 200:
            guard case .success(let ruleset) = SentoriFlagRuleset.parse(body),
                  let seconds = ruleset.leaseSeconds, seconds > 0
            else { return .failed(SentoriFlagFailure()) }
            return .fresh(
                body: body, ruleset, etag: response.value(forHTTPHeaderField: "ETag"), seconds: seconds)
        case 304:
            return .unchanged(renewal(response.value(forHTTPHeaderField: "Sentori-Flags-Lease")))
        case 401 where isOurs(body):
            return .deadToken
        case 404:
            return .failed(SentoriFlagFailure(notFound: true))
        case 429:
            let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) } ?? 0
            return .failed(SentoriFlagFailure(retryAfter: TimeInterval(max(wait, 0))))
        default:
            return .failed(SentoriFlagFailure())
        }
    }

    /// A proxy or a captive portal answers 401 too, and knows nothing
    /// about our tokens.
    private static func isOurs(_ body: Data) -> Bool {
        body.count <= SentoriFlagRuleset.maxResponseBytes
            && SentoriFlagJSON.parse(body)?.object?["error"]?.text == "unauthorized"
    }

    static func renewal(_ header: String?) -> SentoriFlagRenewal {
        guard let header else { return .absent }
        var fields: [String: String] = [:]
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { return .unreadable }
            fields[pair[0]] = pair[1]
        }
        guard let instance = fields["instance"], let version = fields["version"].flatMap({ Int($0) }),
              let seconds = SentoriFlagRuleset.seconds(from: fields["issued"], to: fields["expires"]),
              seconds > 0
        else { return .unreadable }
        return .lease(instance: SentoriFlagText(instance), version: version, seconds: seconds)
    }
}
