import Foundation

/// The app's version, parsed once because every version condition of
/// every read asks for it.
struct SentoriFlagApp {
    fileprivate let text: SentoriFlagText?
    fileprivate let version: SentoriFlagVersion?

    /// Takes `CFBundleShortVersionString`.
    init(version: String?) {
        text = version.map { SentoriFlagText($0) }
        self.version = version.flatMap { SentoriFlagVersion($0) }
    }
}

/// What the device knows about itself at the moment of a read.
struct SentoriFlagDevice {
    var app: SentoriFlagApp
    /// What the host has set. A null value counts as not set.
    var context: [String: Any]

    fileprivate enum Attribute {
        case unset
        case scalar(SentoriFlagScalar)
        /// Set, to something no flag value can equal.
        case other
    }

    fileprivate func read(_ attribute: SentoriFlagCondition.Attribute) -> Attribute {
        switch attribute {
        case .appVersion:
            return app.text.map { .scalar(.string($0)) } ?? .unset
        case .context(let key):
            // the dictionary finds canonically equivalent keys too
            guard let index = context.index(forKey: key.string),
                  SentoriFlagText(context[index].key) == key
            else { return .unset }
            return Self.attribute(context[index].value)
        }
    }

    private static func attribute(_ value: Any) -> Attribute {
        if let text = value as? String { return .scalar(.string(SentoriFlagText(text))) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .scalar(.bool(number.boolValue)) }
            if CFNumberIsFloatType(number) { return .other }
            return Int(exactly: number).map { .scalar(.int($0)) } ?? .other
        }
        if value is NSNull || (value as? OptionalValue)?.isNil == true { return .unset }
        return .other
    }
}

/// Finds a Swift `nil` inside an `Any`.
private protocol OptionalValue { var isNil: Bool { get } }
extension Optional: OptionalValue { fileprivate var isNil: Bool { self == nil } }

extension SentoriFlagRuleset {
    /// What the response says about a flag before any rule is read.
    func lookup(_ key: SentoriFlagText, leaseOver: Bool) -> SentoriFlagEntry {
        guard let entry = flags[key] else { return .withheld(.unknownFlag) }
        return leaseOver ? .withheld(.expired) : entry
    }
}

extension SentoriActiveFlag {
    /// The first rule that holds.
    func match(_ device: SentoriFlagDevice) -> SentoriFlagRule? {
        rules.first { $0.when?.holds(device) ?? true }
    }
}

private extension SentoriFlagCondition {
    func holds(_ device: SentoriFlagDevice) -> Bool {
        switch self {
        case .all(let items): return items.allSatisfy { $0.holds(device) }
        case .any(let items): return items.contains { $0.holds(device) }
        case .not(let inner): return !inner.holds(device)
        case .leaf(.appVersion, .version(let order, let literal)):
            return order.holds(device.app.version, literal)
        case .leaf(let attribute, let test): return test.passes(device.read(attribute))
        }
    }
}

private extension SentoriFlagTest {
    func passes(_ attribute: SentoriFlagDevice.Attribute) -> Bool {
        let value: SentoriFlagScalar?
        switch attribute {
        case .unset:
            if case .exists(false) = self { return true }
            return false
        case .scalar(let scalar): value = scalar
        case .other: value = nil
        }
        switch self {
        case .equal(let literal): return value == literal
        case .notEqual(let literal): return value != literal
        case .oneOf(let literals): return literals.contains { $0 == value }
        case .exists(let wanted): return wanted
        case .prefix(let prefix):
            guard case .string(let text)? = value else { return false }
            return text.hasPrefix(prefix)
        case .version(let order, let literal):
            guard case .string(let text)? = value else { return false }
            return order.holds(SentoriFlagVersion(text.string), literal)
        }
    }
}

private extension SentoriFlagTest.Order {
    /// False when either side cannot be read as a version.
    func holds(_ have: SentoriFlagVersion?, _ want: SentoriFlagVersion?) -> Bool {
        guard let have, let want else { return false }
        switch self {
        case .gte: return have >= want
        case .gt: return have > want
        case .lte: return have <= want
        case .lt: return have < want
        }
    }
}
