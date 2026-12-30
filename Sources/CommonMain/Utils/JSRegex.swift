import Foundation

/// Rewrites a JavaScript regular expression (without flags) for `NSRegularExpression`, whose ICU
/// syntax reads some valid JavaScript patterns differently or rejects them:
/// - `[`, `&&` and `--` inside a class are literals in JS, set syntax in ICU
/// - `{` and `}` outside a quantifier are literals in JS, errors in ICU
/// - `\h`, `\p`, `\Q` and other letters without a meaning in JS are that letter
/// - `[]` never matches and `[^]` matches any character
///
/// Not covered, as ICU doesn't support them: lookbehinds of unbounded length and quantifiers directly
/// after a lookahead. Octal escapes aren't either.
struct JSRegex {
    private let input: [Unicode.Scalar]
    private var index = 0
    private var output = ""

    /// - Returns: `nil` when the pattern is invalid.
    static func compile(_ pattern: String) -> NSRegularExpression? {
        // Foundation rejects an empty pattern; in JS it matches everything
        guard !pattern.isEmpty else { return try? NSRegularExpression(pattern: "(?:)") }
        var translator = JSRegex(input: Array(pattern.unicodeScalars))
        guard translator.translate() else { return nil }
        return try? NSRegularExpression(pattern: translator.output)
    }

    private init(input: [Unicode.Scalar]) {
        self.input = input
    }

    private mutating func translate() -> Bool {
        while index < input.count {
            switch input[index] {
            case "\\":
                guard let escape = readEscape(inClass: false) else { return false }
                output += escape.text
            case "[":
                guard translateClass() else { return false }
            case "{":
                if let end = quantifierEnd() {
                    output += string(input[index..<end])
                    index = end
                } else {
                    output += "\\{"
                    index += 1
                }
            case "}":
                output += "\\}"
                index += 1
            default:
                output.unicodeScalars.append(input[index])
                index += 1
            }
        }
        return true
    }

    /// The index after a `{n}`, `{n,}` or `{n,m}` that starts at `index`.
    private func quantifierEnd() -> Int? {
        var end = index + 1
        let isDigit: (Int) -> Bool = { $0 < input.count && ("0"..."9").contains(input[$0]) }
        guard isDigit(end) else { return nil }
        while isDigit(end) { end += 1 }
        if end < input.count, input[end] == "," {
            end += 1
            while isDigit(end) { end += 1 }
        }
        return end < input.count && input[end] == "}" ? end + 1 : nil
    }

    // MARK: - Classes

    /// Writes every literal escaped, so none of them can form ICU set syntax.
    private mutating func translateClass() -> Bool {
        index += 1
        var isNegated = false
        if index < input.count, input[index] == "^" {
            isNegated = true
            index += 1
        }
        if index < input.count, input[index] == "]" {
            index += 1
            output += isNegated ? "[\\s\\S]" : "[^\\s\\S]"
            return true
        }

        output += isNegated ? "[^" : "["
        while index < input.count, input[index] != "]" {
            guard let start = readClassAtom() else { return false }
            output += start.text
            // `a-z` is a range, but the dash is a literal at the end or next to a set like `\w`
            guard index + 1 < input.count, input[index] == "-", input[index + 1] != "]" else { continue }
            index += 1
            guard let end = readClassAtom() else { return false }
            output += (start.isSet || end.isSet ? "\\-" : "-") + end.text
        }
        guard index < input.count else { return false }
        output += "]"
        index += 1
        return true
    }

    private mutating func readClassAtom() -> (text: String, isSet: Bool)? {
        if input[index] == "\\" { return readEscape(inClass: true) }
        defer { index += 1 }
        return (literal(input[index]), false)
    }

    // MARK: - Escapes

    private mutating func readEscape(inClass: Bool) -> (text: String, isSet: Bool)? {
        // A pattern can't end with a lone backslash
        guard index + 1 < input.count else { return nil }
        let escaped = input[index + 1]
        index += 2

        switch escaped {
        case "d", "D", "w", "W", "s", "S":
            return ("\\\(escaped)", true)
        case "f", "n", "r", "t":
            return ("\\\(escaped)", false)
        case "b":
            return (inClass ? "\\x08" : "\\b", false)
        case "B":
            return (inClass ? "B" : "\\B", false)
        case "v":
            return ("\\x0B", false)
        case "0":
            return ("\\x00", false)
        case "1"..."9":
            return ("\\\(escaped)", false)
        case "x", "u":
            let end = index + (escaped == "x" ? 2 : 4)
            guard end <= input.count, input[index..<end].allSatisfy(\.properties.isASCIIHexDigit) else {
                return (literal(escaped), false)
            }
            defer { index = end }
            return ("\\\(escaped)" + string(input[index..<end]), false)
        case "c":
            // `\cJ` is a control character; otherwise the backslash is a literal
            guard index < input.count, isASCIILetter(input[index]) else {
                index -= 1
                return ("\\\\", false)
            }
            defer { index += 1 }
            return ("\\c\(input[index])", false)
        case "k":
            // A reference to a named group, when the pattern has any
            return (!inClass && string(input[...]).contains("(?<") && index < input.count && input[index] == "<"
                ? "\\k" : "k", false)
        default:
            return (literal(escaped), false)
        }
    }

    private func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    /// ICU gives an escaped letter or digit a meaning, and takes any other escaped ASCII character
    /// as it is.
    private func literal(_ scalar: Unicode.Scalar) -> String {
        let needsEscape = scalar.isASCII && !isASCIILetter(scalar) && !("0"..."9").contains(scalar)
        return (needsEscape ? "\\" : "") + String(Character(scalar))
    }

    private func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
}
