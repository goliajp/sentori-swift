import Foundation

/// The values flags carry and conditions compare. Values of different
/// types are never equal: `1` is not `true`, and `"1"` is not `1`.
enum SentoriFlagScalar: Equatable {
    case bool(Bool)
    case int(Int)
    case string(SentoriFlagText)

    enum ValueType: String { case bool, int, string }

    init?(_ json: SentoriFlagJSON) {
        switch json {
        case .bool(let value): self = .bool(value)
        case .int(let value): self = .int(value)
        case .string(let value): self = .string(value)
        case .null, .otherNumber, .array, .object: return nil
        }
    }

    var valueType: ValueType {
        switch self {
        case .bool: return .bool
        case .int: return .int
        case .string: return .string
        }
    }
}

/// The comparable part of a version string: its first four numeric
/// segments, missing ones zero. `v6.1-beta` and `6.1.0.0` are equal.
struct SentoriFlagVersion: Equatable, Comparable {
    private static let maxDigits = 18
    private let segments: [UInt64]

    /// `nil` when there is no leading digit run, or when one of the
    /// first four has more than 18 digits.
    init?(_ text: String) {
        var rest = Substring(text).utf8
        if rest.first == UInt8(ascii: "v") { rest = rest.dropFirst() }
        var segments: [UInt64] = [0, 0, 0, 0]
        for index in segments.indices {
            let digits = rest.prefix { (0x30...0x39).contains($0) }
            if digits.isEmpty, index > 0 { break }
            guard !digits.isEmpty, digits.count <= Self.maxDigits else { return nil }
            segments[index] = digits.reduce(0) { $0 * 10 + UInt64($1 - 0x30) }
            rest = rest[digits.endIndex...]
            guard rest.first == UInt8(ascii: ".") else { break }
            rest = rest.dropFirst()
        }
        self.segments = segments
    }

    static func < (left: Self, right: Self) -> Bool {
        left.segments.lexicographicallyPrecedes(right.segments)
    }
}

/// How a leaf compares its attribute. Every test except `exists: false`
/// fails on an attribute the device does not have, `isNot` included.
enum SentoriFlagTest {
    enum Order { case gte, gt, lte, lt }

    case equal(SentoriFlagScalar)
    case notEqual(SentoriFlagScalar)
    case oneOf([SentoriFlagScalar])
    case exists(Bool)
    case prefix(SentoriFlagText)
    /// An unreadable literal is kept as `nil` and never matches.
    case version(Order, SentoriFlagVersion?)
}

indirect enum SentoriFlagCondition {
    enum Attribute {
        case appVersion
        case context(SentoriFlagText)
    }

    case all([SentoriFlagCondition])
    case any([SentoriFlagCondition])
    case not(SentoriFlagCondition)
    case leaf(Attribute, SentoriFlagTest)
}

struct SentoriFlagRule {
    let id: SentoriFlagText
    let when: SentoriFlagCondition?
    let variant: SentoriFlagText
    let value: SentoriFlagScalar
}

struct SentoriActiveFlag {
    let valueType: SentoriFlagScalar.ValueType
    let rules: [SentoriFlagRule]
}

/// The causes this version knows. The public type is open, this one is
/// closed so that a new cause has to be given a reason to compile.
enum SentoriFlagOutcome {
    case rule, noRule, expired, needsSubject, needsSchema, killed, held
    case notReady, noCache, unknownFlag, typeMismatch

    var cause: SentoriFlagCause {
        switch self {
        case .rule: return .rule
        case .noRule: return .noRule
        case .expired: return .expired
        case .needsSubject: return .needsSubject
        case .needsSchema: return .needsSchema
        case .killed: return .killed
        case .held: return .held
        case .notReady: return .notReady
        case .noCache: return .noCache
        case .unknownFlag: return .unknownFlag
        case .typeMismatch: return .typeMismatch
        }
    }

    var errorCode: SentoriFlagErrorCode? {
        switch self {
        case .notReady, .noCache: return .providerNotReady
        case .unknownFlag: return .flagNotFound
        case .typeMismatch: return .typeMismatch
        case .rule, .noRule, .expired, .needsSubject, .needsSchema, .killed, .held: return nil
        }
    }

    func reason(unconditional: Bool) -> SentoriFlagReason {
        switch self {
        case .rule: return unconditional ? .static : .targetingMatch
        case .noRule, .expired, .needsSubject, .needsSchema: return .default
        case .killed, .held: return .disabled
        case .notReady, .noCache, .unknownFlag, .typeMismatch: return .error
        }
    }
}

enum SentoriFlagEntry {
    case active(SentoriActiveFlag)
    /// The flag gives the compiled value, for this reason.
    case withheld(SentoriFlagOutcome)
}

/// Why a device drops a whole response and keeps what it had.
enum SentoriFlagDiscard: Error {
    case tooLarge
    case unreadable
    case newerSchema
}

/// A response a device has accepted.
///
/// Unknown fields are ignored. A flag that uses anything unknown gives
/// the compiled value and says so, and no other flag notices.
struct SentoriFlagRuleset {
    static let schema = 1
    static let maxResponseBytes = 64 * 1024

    let version: Int
    let flags: [SentoriFlagText: SentoriFlagEntry]
    /// Seconds from `issuedAt` to `expiresAt`, when both can be read.
    let leaseSeconds: TimeInterval?
    /// Id and generation of the instance that answered, `id/generation`.
    let instance: SentoriFlagText?

    static func parse(_ body: Data) -> Result<Self, SentoriFlagDiscard> {
        guard body.count <= maxResponseBytes else { return .failure(.tooLarge) }
        guard let json = SentoriFlagJSON.parse(body) else { return .failure(.unreadable) }
        return parse(json)
    }

    static func parse(_ json: SentoriFlagJSON) -> Result<Self, SentoriFlagDiscard> {
        guard let root = json.object, let schema = root["schemaVersion"]?.int else {
            return .failure(.unreadable)
        }
        guard schema <= Self.schema else { return .failure(.newerSchema) }
        guard let version = root["rulesetVersion"]?.int, let list = root["flags"]?.array else {
            return .failure(.unreadable)
        }
        var flags: [SentoriFlagText: SentoriFlagEntry] = [:]
        for item in list {
            guard let flag = item.object, let key = flag["key"]?.text else { continue }
            flags[key] = entry(flag)
        }
        return .success(Self(
            version: version, flags: flags,
            leaseSeconds: seconds(from: root["issuedAt"]?.text?.string, to: root["expiresAt"]?.text?.string),
            instance: instance(root["instance"]?.object)))
    }

    private static func instance(_ fields: [SentoriFlagText: SentoriFlagJSON]?) -> SentoriFlagText? {
        guard let id = fields?["id"]?.text, let generation = fields?["generation"]?.int else { return nil }
        return SentoriFlagText("\(id.string)/\(generation)")
    }

    /// `nil` unless both are RFC 3339 times.
    static func seconds(from issued: String?, to expires: String?) -> TimeInterval? {
        guard let issued = issued.flatMap(date), let expires = expires.flatMap(date) else { return nil }
        return expires.timeIntervalSince(issued)
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: text)
    }
}

private typealias Fields = [SentoriFlagText: SentoriFlagJSON]

private func entry(_ flag: Fields) -> SentoriFlagEntry {
    if let needs = flag["needs"] {
        return .withheld(needs.text == "subject" ? .needsSubject : .needsSchema)
    }
    return known(flag) ?? .withheld(.needsSchema)
}

/// `nil` for anything this schema does not define.
private func known(_ flag: Fields) -> SentoriFlagEntry? {
    guard let kind = flag["kind"]?.text, kind == "kill" || kind == "release" else { return nil }
    if let onExpiry = flag["onExpiry"], onExpiry.text != "safe" { return nil }
    switch flag["state"]?.text {
    case "active": break
    case "killed": return .withheld(.killed)
    case "held": return .withheld(.held)
    default: return nil
    }
    guard let type = (flag["type"]?.text).flatMap({ SentoriFlagScalar.ValueType(rawValue: $0.string) }),
          let variants = flag["variants"]?.object,
          let rules = flag["rules"]?.array?.collect({ rule($0, variants, type) })
    else { return nil }
    return .active(SentoriActiveFlag(valueType: type, rules: rules))
}

private func rule(
    _ json: SentoriFlagJSON, _ variants: Fields, _ type: SentoriFlagScalar.ValueType
) -> SentoriFlagRule? {
    guard let fields = json.object, let id = fields["id"]?.text,
          let serve = fields["serve"]?.object, serve.count == 1,
          let variant = serve["variant"]?.text,
          let value = variants[variant].flatMap(SentoriFlagScalar.init), value.valueType == type
    else { return nil }
    var when: SentoriFlagCondition?
    if let json = fields["when"] {
        guard let condition = condition(json) else { return nil }
        when = condition
    }
    return SentoriFlagRule(id: id, when: when, variant: variant, value: value)
}

/// Every key says what the object means, so an unknown one makes the
/// whole condition unreadable. Skipping it could widen a match.
private func condition(_ json: SentoriFlagJSON) -> SentoriFlagCondition? {
    guard let fields = json.object else { return nil }
    if fields.count == 1 {
        if let all = fields["all"] { return all.array?.collect(condition).map { .all($0) } }
        if let any = fields["any"] { return any.array?.collect(condition).map { .any($0) } }
        if let not = fields["not"] { return condition(not).map { .not($0) } }
    }
    // one attribute and one operator
    guard fields.count == 2 else { return nil }
    let attribute: SentoriFlagCondition.Attribute
    let namespace: SentoriFlagText
    if let field = fields["device"] {
        guard field.text == "appVersion" else { return nil }
        (attribute, namespace) = (.appVersion, "device")
    } else if let key = fields["context"]?.text, !key.string.isEmpty {
        (attribute, namespace) = (.context(key), "context")
    } else {
        return nil
    }
    return fields.first { $0.key != namespace }
        .flatMap { test($0.key, $0.value) }
        .map { .leaf(attribute, $0) }
}

private func test(_ name: SentoriFlagText, _ operand: SentoriFlagJSON) -> SentoriFlagTest? {
    func version(_ order: SentoriFlagTest.Order) -> SentoriFlagTest? {
        operand.text.map { .version(order, SentoriFlagVersion($0.string)) }
    }
    switch name {
    case "is": return SentoriFlagScalar(operand).map { .equal($0) }
    case "isNot": return SentoriFlagScalar(operand).map { .notEqual($0) }
    case "in": return operand.array?.collect(SentoriFlagScalar.init).map { .oneOf($0) }
    case "exists": return operand.bool.map { .exists($0) }
    case "prefix": return operand.text.map { .prefix($0) }
    case "versionGte": return version(.gte)
    case "versionGt": return version(.gt)
    case "versionLte": return version(.lte)
    case "versionLt": return version(.lt)
    default: return nil
    }
}

private extension Array {
    /// Every element transformed, or `nil` when one cannot be.
    func collect<T>(_ transform: (Element) -> T?) -> [T]? {
        var out: [T] = []
        out.reserveCapacity(count)
        for element in self {
            guard let value = transform(element) else { return nil }
            out.append(value)
        }
        return out
    }
}
