import Foundation

/// Text that is equal only when its UTF-8 bytes are.
///
/// `String` compares by canonical equivalence, so a composed and a
/// decomposed `é` are one dictionary key and U+212A KELVIN SIGN is `K`.
/// The server compares bytes, and a device that did not would match
/// rules the console says it does not.
struct SentoriFlagText: Hashable, ExpressibleByStringLiteral, Sendable {
    let string: String

    init(_ string: String) {
        var string = string
        string.makeContiguousUTF8()
        self.string = string
    }

    init(stringLiteral value: String) { self.init(value) }

    static func == (left: Self, right: Self) -> Bool {
        left.withBytes { left in
            right.withBytes { left.count == $0.count && memcmp(left.baseAddress, $0.baseAddress, $0.count) == 0 }
        }
    }

    func hash(into hasher: inout Hasher) {
        withBytes { hasher.combine(bytes: $0) }
        hasher.combine(UInt8(0xff))
    }

    func hasPrefix(_ prefix: Self) -> Bool {
        withBytes { own in
            prefix.withBytes { own.count >= $0.count && own.prefix($0.count).elementsEqual($0) }
        }
    }

    private func withBytes<T>(_ body: (UnsafeRawBufferPointer) -> T) -> T {
        var string = string
        return string.withUTF8 { body(UnsafeRawBufferPointer($0)) }
    }
}

/// A JSON document in which `1`, `1.0` and `true` stay three things.
///
/// `JSONSerialization` hands all three back as `NSNumber`, keeps the
/// first of two equal keys where the server keeps the last, and accepts
/// trailing commas and a byte order mark. Every SDK has to read a
/// response the way the server's own reader does, on every OS version.
enum SentoriFlagJSON {
    case null
    case bool(Bool)
    case int(Int)
    /// A fraction, an exponent, `-0`, or a whole number `Int` cannot hold.
    case otherNumber
    case string(SentoriFlagText)
    case array([SentoriFlagJSON])
    case object([SentoriFlagText: SentoriFlagJSON])

    /// `nil` for anything that is not one well-formed document.
    static func parse(_ body: Data) -> Self? {
        let bytes = [UInt8](body)
        // decoding repairs malformed UTF-8, so only valid input survives it unchanged
        guard String(decoding: bytes, as: UTF8.self).utf8.elementsEqual(bytes) else { return nil }
        var reader = Reader(bytes: bytes)
        return try? reader.document()
    }

    var bool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var int: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    var text: SentoriFlagText? {
        if case .string(let value) = self { return value }
        return nil
    }

    var array: [Self]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var object: [SentoriFlagText: Self]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

private struct Malformed: Error {}

private struct Reader {
    /// The nesting the server's reader refuses.
    private static let refusedDepth = 128

    let bytes: [UInt8]
    private var at = 0
    private var depth = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    private var next: UInt8? { at < bytes.count ? bytes[at] : nil }

    mutating func document() throws -> SentoriFlagJSON {
        let value = try value()
        skipSpace()
        guard next == nil else { throw Malformed() }
        return value
    }

    private mutating func skipSpace() {
        while let byte = next, byte == 0x20 || byte == 0x0a || byte == 0x0d || byte == 0x09 { at += 1 }
    }

    /// Step over `byte` when it comes next.
    private mutating func take(_ byte: UInt8) -> Bool {
        guard next == byte else { return false }
        at += 1
        return true
    }

    private mutating func value() throws -> SentoriFlagJSON {
        skipSpace()
        switch next {
        case UInt8(ascii: "{"): return .object(try nested { try $0.members() })
        case UInt8(ascii: "["): return .array(try nested { try $0.items() })
        case UInt8(ascii: "\""): return .string(SentoriFlagText(try string()))
        case UInt8(ascii: "t"): return try word("true", .bool(true))
        case UInt8(ascii: "f"): return try word("false", .bool(false))
        case UInt8(ascii: "n"): return try word("null", .null)
        default: return try number()
        }
    }

    private mutating func word(_ text: StaticString, _ value: SentoriFlagJSON) throws -> SentoriFlagJSON {
        let end = at + text.utf8CodeUnitCount
        guard end <= bytes.count, bytes[at..<end].elementsEqual("\(text)".utf8) else { throw Malformed() }
        at = end
        return value
    }

    private mutating func nested<T>(_ read: (inout Self) throws -> T) throws -> T {
        at += 1
        depth += 1
        guard depth < Self.refusedDepth else { throw Malformed() }
        let value = try read(&self)
        depth -= 1
        return value
    }

    private mutating func items() throws -> [SentoriFlagJSON] {
        var out: [SentoriFlagJSON] = []
        skipSpace()
        if take(UInt8(ascii: "]")) { return out }
        while true {
            out.append(try value())
            skipSpace()
            if take(UInt8(ascii: "]")) { return out }
            guard take(UInt8(ascii: ",")) else { throw Malformed() }
        }
    }

    private mutating func members() throws -> [SentoriFlagText: SentoriFlagJSON] {
        var out: [SentoriFlagText: SentoriFlagJSON] = [:]
        skipSpace()
        if take(UInt8(ascii: "}")) { return out }
        while true {
            skipSpace()
            let name = SentoriFlagText(try string())
            skipSpace()
            guard take(UInt8(ascii: ":")) else { throw Malformed() }
            out[name] = try value()
            skipSpace()
            if take(UInt8(ascii: "}")) { return out }
            guard take(UInt8(ascii: ",")) else { throw Malformed() }
        }
    }

    private mutating func number() throws -> SentoriFlagJSON {
        let start = at
        let negative = take(UInt8(ascii: "-"))
        if take(UInt8(ascii: "0")) {
            guard !isDigit(next) else { throw Malformed() }
        } else {
            try digits()
        }
        var whole = true
        if take(UInt8(ascii: ".")) {
            whole = false
            try digits()
        }
        if take(UInt8(ascii: "e")) || take(UInt8(ascii: "E")) {
            whole = false
            if !take(UInt8(ascii: "+")) { _ = take(UInt8(ascii: "-")) }
            try digits()
        }
        let text = String(decoding: bytes[start..<at], as: UTF8.self)
        if whole, let value = Int(text), !(negative && value == 0) { return .int(value) }
        // the server refuses a document with a number no double can hold
        guard strtod(text, nil).isFinite else { throw Malformed() }
        return .otherNumber
    }

    private func isDigit(_ byte: UInt8?) -> Bool {
        byte.map { (0x30...0x39).contains($0) } ?? false
    }

    private mutating func digits() throws {
        guard isDigit(next) else { throw Malformed() }
        while isDigit(next) { at += 1 }
    }

    private mutating func string() throws -> String {
        guard take(UInt8(ascii: "\"")) else { throw Malformed() }
        var out: [UInt8] = []
        var copied = at
        while let byte = next {
            switch byte {
            case UInt8(ascii: "\""):
                out += bytes[copied..<at]
                at += 1
                return String(decoding: out, as: UTF8.self)
            case UInt8(ascii: "\\"):
                out += bytes[copied..<at]
                at += 1
                out += String(try escape()).utf8
                copied = at
            case 0..<0x20:
                throw Malformed()
            default:
                at += 1
            }
        }
        throw Malformed()
    }

    private mutating func escape() throws -> Unicode.Scalar {
        guard let byte = next else { throw Malformed() }
        at += 1
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): return Unicode.Scalar(byte)
        case UInt8(ascii: "b"): return "\u{08}"
        case UInt8(ascii: "f"): return "\u{0c}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"): return try unicodeEscape()
        default: throw Malformed()
        }
    }

    private mutating func unicodeEscape() throws -> Unicode.Scalar {
        var code = try hexUnit()
        if (0xd800..<0xdc00).contains(code) {
            guard take(UInt8(ascii: "\\")), take(UInt8(ascii: "u")) else { throw Malformed() }
            let low = try hexUnit()
            guard (0xdc00..<0xe000).contains(low) else { throw Malformed() }
            code = 0x10000 + (code - 0xd800) << 10 + (low - 0xdc00)
        }
        guard let scalar = Unicode.Scalar(code) else { throw Malformed() }
        return scalar
    }

    private mutating func hexUnit() throws -> UInt32 {
        var code: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = next, let digit = Character(Unicode.Scalar(byte)).hexDigitValue else {
                throw Malformed()
            }
            code = code << 4 + UInt32(digit)
            at += 1
        }
        return code
    }
}
