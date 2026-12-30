import Foundation

/// Matches a URL against `Experiment.urlPatterns`. Port of `isURLTargeted` in the JS SDK.
///
/// A rule that can't be evaluated (invalid regex, unknown type, unparseable URL) doesn't match.
enum UrlTargeting {
    /// Stands in for `*` while a pattern is parsed as a URL, as `*` isn't valid everywhere in one.
    private static let wildcard = "_____"
    private static let urlBase = WhatwgURL.parse("https://_")
    private static let patternBase = WhatwgURL.parse("https://" + wildcard)

    /// How long the slow regexes of one experiment may run in total. Evaluation holds the SDK's lock,
    /// and a pattern that backtracks catastrophically on some URL would otherwise block it.
    private static let regexTimeLimit: TimeInterval = 0.25

    /// Whether no exclude rule matches `url` and either an include rule matches or there are none.
    /// Empty `targets` target nothing.
    static func isTargeted(url: String, targets: [UrlTarget]) -> Bool {
        guard !targets.isEmpty else { return false }
        let actual = WhatwgURL.parse(url, base: urlBase)
        let deadline = Date().addingTimeInterval(regexTimeLimit)
        var hasIncludeRules = false
        var isIncluded = false

        for target in targets {
            let isMatch = actual.map { matches($0, target, deadline: deadline) } ?? false
            if target.include {
                hasIncludeRules = true
                if isMatch { isIncluded = true }
            } else if isMatch {
                return false
            }
        }
        return isIncluded || !hasIncludeRules
    }

    private static func matches(_ actual: WhatwgURL, _ target: UrlTarget, deadline: Date) -> Bool {
        switch target.type {
        case .simple:
            return matchesSimple(actual, target.pattern)
        case .regex:
            guard let regex = JSRegex.compile(target.pattern) else {
                logger.warning("Invalid regex in URL targeting: \(target.pattern)")
                return false
            }
            let href = actual.href
            return find(regex, in: href, deadline: deadline)
                || find(regex, in: String(href.dropFirst(actual.origin.count)), deadline: deadline)
        case .unknown:
            return false
        }
    }

    private static func find(_ regex: NSRegularExpression, in text: String, deadline: Date) -> Bool {
        var found = false
        let range = NSRange(text.startIndex..., in: text)
        regex.enumerateMatches(in: text, options: .reportProgress, range: range) { match, flags, stop in
            if match != nil {
                found = true
                stop.pointee = true
            } else if flags.contains(.progress), Date() > deadline {
                // Only a slow match reports progress, so a quick one still finishes after the deadline
                logger.warning("URL targeting regex took too long and was skipped: \(regex.pattern)")
                stop.pointee = true
            }
        }
        return found
    }

    // MARK: - Simple patterns

    private static func matchesSimple(_ actual: WhatwgURL, _ pattern: String) -> Bool {
        let normalized = addingSchemeIfHost(pattern).replacingOccurrences(of: "*", with: wildcard)
        guard let expected = WhatwgURL.parse(normalized, base: patternBase) else { return false }

        guard matchesPart(actual.host, expected.host), matchesPath(actual.pathname, expected.pathname) else {
            return false
        }
        // The hash only counts when the pattern has one
        if !expected.hash.isEmpty, !matchesPart(actual.hash, expected.hash) { return false }

        let actualParams = actual.searchParams
        return expected.searchParams.allSatisfy { param in
            matchesPart(actualParams.first { Common.sameCodeUnits($0.name, param.name) }?.value ?? "", param.value)
        }
    }

    /// `example.com/a` starts with a host, so it needs a scheme to not be parsed as a relative path.
    private static func addingSchemeIfHost(_ pattern: String) -> String {
        let prefix = pattern.prefix { !":/?".contains($0) }
        return prefix.contains(".") ? "https://" + pattern : pattern
    }

    /// One leading and one trailing slash are optional on both sides.
    private static func matchesPath(_ actual: String, _ pattern: String) -> Bool {
        var expected = Substring(pattern)
        if expected.hasPrefix("/") { expected = expected.dropFirst() }
        if expected.hasSuffix("/") { expected = expected.dropLast() }

        var candidates = [Substring(actual)]
        if actual.hasPrefix("/") { candidates.append(actual.dropFirst()) }
        candidates += candidates.filter { $0.hasSuffix("/") }.map { $0.dropLast() }
        return candidates.contains { matchesPart(String($0), String(expected)) }
    }

    /// Case-insensitive match of the whole string, with wildcards. Never backtracks further than the
    /// last wildcard, so the cost is bounded by the product of the lengths.
    private static func matchesPart(_ actual: String, _ pattern: String) -> Bool {
        // nil is a wildcard
        var expected: [Unicode.Scalar?] = []
        for (index, literal) in pattern.components(separatedBy: wildcard).enumerated() {
            if index > 0 { expected.append(nil) }
            expected += literal.unicodeScalars.map(foldCase)
        }
        let text = actual.unicodeScalars.map(foldCase)

        var textIndex = 0
        var patternIndex = 0
        var lastWildcard: (patternIndex: Int, textIndex: Int)?
        while textIndex < text.count {
            if patternIndex < expected.count, expected[patternIndex] == nil {
                lastWildcard = (patternIndex, textIndex)
                patternIndex += 1
            } else if patternIndex < expected.count, expected[patternIndex] == text[textIndex] {
                patternIndex += 1
                textIndex += 1
            } else if let last = lastWildcard {
                lastWildcard = (last.patternIndex, last.textIndex + 1)
                patternIndex = last.patternIndex + 1
                textIndex = last.textIndex + 1
            } else {
                return false
            }
        }
        return expected[patternIndex...].allSatisfy { $0 == nil }
    }

    /// Case folding of a JS regex with the `i` flag: the uppercase form, when it is one character and
    /// doesn't turn a non-ASCII character into an ASCII one.
    private static func foldCase(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let upper = scalar.properties.uppercaseMapping.unicodeScalars
        guard upper.count == 1, let folded = upper.first, scalar.isASCII || !folded.isASCII else { return scalar }
        return folded
    }
}
