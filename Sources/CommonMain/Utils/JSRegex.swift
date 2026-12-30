import Foundation

/// Rewrites a JavaScript regular expression (without flags) for `NSRegularExpression`, whose ICU
/// syntax reads some valid JavaScript patterns differently or rejects them:
/// - `[`, `&&` and `--` inside a class are literals in JS, set syntax in ICU
/// - `{` and `}` outside a quantifier are literals in JS, errors in ICU
/// - `\h`, `\p`, `\Q` and other letters without a meaning in JS are that letter
/// - `[]` never matches and `[^]` matches any character
/// - a reference to a group that took no part in the match is empty in JS, but fails in ICU
/// - `a++`, `(?>a)`, `(?#a)` and other syntax that only ICU has is invalid
///
/// Not covered: lookbehinds that have unbounded length or contain references, quantifiers directly
/// after a lookahead, and group names that are escaped or used twice. JS also clears the groups inside
/// a repeated group before each repetition, while here they keep their last match.
struct JSRegex {
    private struct Group {
        /// Set for capturing groups.
        var number: Int?
        var closing = ")"
        var isLookbehind = false
    }

    private let input: [Unicode.Scalar]
    private var index = 0
    private var output = ""

    // Read before translating, as a reference can come before its group
    private var groupCount = 0
    /// Keyed by scalars, as Swift strings that JS tells apart can be equal.
    private var groupNames: [[Unicode.Scalar]: Int] = [:]
    private var hasReferences = false

    private var openGroups: [Group] = []
    private var openedCount = 0

    /// - Returns: `nil` when the pattern is invalid.
    static func compile(_ pattern: String) -> NSRegularExpression? {
        // Foundation rejects an empty pattern; in JS it matches everything
        guard !pattern.isEmpty else { return try? NSRegularExpression(pattern: "(?:)") }
        var translator = JSRegex(input: Array(pattern.unicodeScalars))
        guard translator.scanGroups(), translator.translate() else { return nil }
        return try? NSRegularExpression(pattern: translator.output)
    }

    private init(input: [Unicode.Scalar]) {
        self.input = input
    }

    private mutating func translate() -> Bool {
        var canRepeat = false
        while index < input.count {
            if let end = quantifierEnd() {
                guard canRepeat else { return false }
                output += string(input[index..<end])
                index = end
                canRepeat = false
                continue
            }

            canRepeat = true
            switch input[index] {
            case "\\":
                guard let escape = readEscape(inClass: false) else { return false }
                output += escape.text
                canRepeat = escape.text != "\\b" && escape.text != "\\B"
            case "[":
                guard translateClass() else { return false }
            case "(":
                guard openGroup() else { return false }
                canRepeat = false
            case ")":
                guard let group = openGroups.popLast() else { return false }
                output += group.closing
                index += 1
                canRepeat = !group.isLookbehind
            case "{", "}":
                output += "\\\(input[index])"
                index += 1
            default:
                canRepeat = !"^$|".unicodeScalars.contains(input[index])
                output.unicodeScalars.append(input[index])
                index += 1
            }
        }
        return openGroups.isEmpty
    }

    // MARK: - Quantifiers

    /// The index after a quantifier that starts at `index`, including the `?` that makes it lazy.
    private func quantifierEnd() -> Int? {
        let end: Int
        switch input[index] {
        case "*", "+", "?":
            end = index + 1
        case "{":
            guard let bracesEnd = bracesEnd() else { return nil }
            end = bracesEnd
        default:
            return nil
        }
        return end < input.count && input[end] == "?" ? end + 1 : end
    }

    /// The index after a `{n}`, `{n,}` or `{n,m}` that starts at `index`.
    private func bracesEnd() -> Int? {
        var end = index + 1
        guard isDigit(end) else { return nil }
        while isDigit(end) { end += 1 }
        if end < input.count, input[end] == "," {
            end += 1
            while isDigit(end) { end += 1 }
        }
        return end < input.count && input[end] == "}" ? end + 1 : nil
    }

    private func isDigit(_ position: Int) -> Bool {
        position < input.count && ("0"..."9").contains(input[position])
    }

    // MARK: - Groups

    /// Counts the capturing groups, reads their names and looks for references.
    private mutating func scanGroups() -> Bool {
        var inClass = false
        var position = 0
        while position < input.count {
            switch input[position] {
            case "\\":
                position += 1
                if !inClass, position < input.count, "123456789k".unicodeScalars.contains(input[position]) {
                    hasReferences = true
                }
            case "[":
                inClass = true
            case "]":
                inClass = false
            case "(" where !inClass && isNamedGroup(position):
                guard let name = groupName(position + 2), groupNames[name] == nil else { return false }
                groupCount += 1
                groupNames[name] = groupCount
            case "(" where !inClass && !hasPrefix("(?", position):
                groupCount += 1
            default:
                break
            }
            position += 1
        }
        return true
    }

    private mutating func openGroup() -> Bool {
        for prefix in ["(?:", "(?=", "(?!", "(?<=", "(?<!"] where hasPrefix(prefix, index) {
            openGroups.append(Group(isLookbehind: prefix.hasPrefix("(?<")))
            output += prefix
            index += prefix.count
            return true
        }

        // Named groups become numbered ones, as ICU only takes ASCII letters and digits in a name
        if isNamedGroup(index) {
            guard let name = groupName(index + 2) else { return false }
            index += name.count + 4
        } else if hasPrefix("(?", index) {
            return translateModifiers()
        } else {
            index += 1
        }
        openedCount += 1
        // The empty group is only there to tell whether this one took part in the match
        openGroups.append(Group(number: openedCount, closing: hasReferences ? "))" : ")"))
        output += hasReferences ? "(()(?:" : "("
        return true
    }

    /// `(?i-s:`. ICU has more flags, and also takes them without a group: `(?i)`.
    private mutating func translateModifiers() -> Bool {
        guard let end = input[index...].firstIndex(of: ":") else { return false }
        let modifiers = input[(index + 2)..<end]
        guard modifiers.allSatisfy({ "ims-".unicodeScalars.contains($0) }),
              Set(modifiers).count == modifiers.count, modifiers != ["-"] else { return false }
        openGroups.append(Group())
        output += string(input[index...end])
        index = end + 1
        return true
    }

    private func reference(to number: Int) -> String? {
        // ICU matches lookbehinds forwards and JS backwards, so the group may not be read yet
        guard !openGroups.contains(where: \.isLookbehind) else { return nil }
        // JS clears a group before entering it, so it is empty until it closes
        guard number <= openedCount, !openGroups.contains(where: { $0.number == number }) else { return "(?:)" }
        // Every group has become two: itself and its empty one
        return "(?:\\\(2 * number - 1)|(?!\\\(2 * number)))"
    }

    private func isNamedGroup(_ position: Int) -> Bool {
        hasPrefix("(?<", position) && !hasPrefix("(?<=", position) && !hasPrefix("(?<!", position)
    }

    /// The name in a `<name>` that starts at `position`.
    private func groupName(_ position: Int) -> [Unicode.Scalar]? {
        guard hasPrefix("<", position), let end = input[position...].firstIndex(of: ">") else { return nil }
        let name = Array(input[(position + 1)..<end])
        guard let first = name.first, first.properties.isIDStart || "$_".unicodeScalars.contains(first),
              name.allSatisfy({ $0.properties.isIDContinue || "$\u{200C}\u{200D}".unicodeScalars.contains($0) })
        else { return nil }
        return name
    }

    private func hasPrefix(_ prefix: String, _ position: Int) -> Bool {
        input[position...].starts(with: prefix.unicodeScalars)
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
        case "0"..."9":
            return readNumber(inClass: inClass)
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
            // A reference, but only when the pattern has named groups
            guard !groupNames.isEmpty else { return ("k", false) }
            guard !inClass, let name = groupName(index), let number = groupNames[name] else { return nil }
            index += name.count + 2
            return reference(to: number).map { ($0, false) }
        default:
            return (literal(escaped), false)
        }
    }

    /// The rest of an escape whose first digit has been read: a reference when there is such a group,
    /// otherwise an octal character code, or the digit itself for 8 and 9.
    private mutating func readNumber(inClass: Bool) -> (text: String, isSet: Bool)? {
        let start = index - 1
        var end = index
        while isDigit(end) { end += 1 }
        if !inClass, input[start] != "0", let number = Int(string(input[start..<end])), number <= groupCount {
            index = end
            return reference(to: number).map { ($0, false) }
        }

        var code: UInt32 = 0
        end = start
        while end < start + 3, end < input.count, ("0"..."7").contains(input[end]) {
            let next = code * 8 + input[end].value - 48
            guard next <= 255 else { break }
            code = next
            end += 1
        }
        guard end > start else { return (literal(input[start]), false) }
        index = end
        return ("\\x{\(String(code, radix: 16))}", false)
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
