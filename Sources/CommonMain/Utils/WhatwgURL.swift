import Foundation

/// A URL parsed as the [WHATWG URL Standard](https://url.spec.whatwg.org/) describes, so URL
/// targeting sees the same `href`, `origin`, `host`, `pathname`, `hash` and search parameters as the
/// JS SDK, which uses the browser `URL` class. Foundation's `URL` keeps dot segments, default ports
/// and host case, and its parsing differs between OS versions.
///
/// Not modelled: Windows drive letters in `file:` URLs, and the full UTS #46 mapping of
/// internationalised domain names, which is approximated with NFKC, lowercasing and Punycode.
///
/// Works on UTF-8 bytes: every delimiter is ASCII, and non-ASCII text is percent-encoded per byte.
struct WhatwgURL {
    private typealias Bytes = [UInt8]

    private static let defaultPorts: [String: Int] = ["ftp": 21, "http": 80, "https": 443, "ws": 80, "wss": 443]

    private static let fragmentSet = Set(" \"<>`".utf8)
    private static let querySet = Set(" \"#<>".utf8)
    private static let specialQuerySet = querySet.union("'".utf8)
    private static let pathSet = querySet.union("?^`{}".utf8)
    private static let userinfoSet = pathSet.union("/:;=@[\\]|".utf8)
    /// Printable ASCII other than letters, digits, `*-._` and the space, which becomes `+`
    private static let formSet = Set("!\"#$%&'()+,/:;<=>?@[\\]^`{|}~".utf8)
    private static let forbiddenHost = Set("\0\t\n\r #/:<>?@[\\]^|".utf8)

    private var scheme: String
    private var username = ""
    private var password = ""
    /// `nil` when the URL has no authority, e.g. `mailto:a@b.c`.
    private var hostname: String?
    private var port: Int?
    /// As `URL.pathname`.
    private(set) var pathname = ""
    private var query: String?
    private var fragment: String?

    /// Parses `input`, resolving it against `base` when it is relative.
    /// - Returns: `nil` where `new URL(input, base)` would throw.
    static func parse(_ input: String, base: WhatwgURL? = nil) -> WhatwgURL? {
        let isControlOrSpace: (UInt8) -> Bool = { $0 <= 0x20 }
        let trimmed = input.utf8.drop(while: isControlOrSpace).reversed().drop(while: isControlOrSpace).reversed()
        let bytes = trimmed.filter { $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }

        guard let (scheme, rest) = splitScheme(bytes) else {
            guard let base, isSpecial(base.scheme) else { return nil }
            return parseRelative(bytes, base: base)
        }
        guard isSpecial(scheme) else { return parseNonSpecial(scheme, rest) }
        if scheme == "file" {
            if rest.count >= 2, isSlash(rest[0], special: true), isSlash(rest[1], special: true) {
                return parseAuthority(scheme, Bytes(rest.dropFirst(2)))
            }
            var url = WhatwgURL(scheme: scheme)
            url.hostname = ""
            url.setPathQueryAndFragment(rest)
            return url
        }
        if let base, base.scheme == scheme {
            return parseRelative(rest, base: base)
        }
        return parseAuthority(scheme, Bytes(rest.drop { isSlash($0, special: true) }))
    }

    private init(scheme: String) {
        self.scheme = scheme
    }

    // MARK: - Components

    /// As `URL.href`. Always ASCII.
    var href: String {
        var href = scheme + ":"
        if hostname != nil {
            href += "//"
            if !username.isEmpty || !password.isEmpty {
                href += username
                if !password.isEmpty { href += ":" + password }
                href += "@"
            }
            href += host
        } else if pathname.hasPrefix("//") {
            // Otherwise the path would read as a host
            href += "/."
        }
        href += pathname
        if let query { href += "?" + query }
        if let fragment { href += "#" + fragment }
        return href
    }

    /// As `URL.origin`: `"null"` for `file:` and non-special schemes.
    var origin: String {
        guard Self.isSpecial(scheme), scheme != "file" else { return "null" }
        return scheme + "://" + host
    }

    /// As `URL.host`: the hostname plus a non-default port.
    var host: String {
        guard let hostname else { return "" }
        return port.map { "\(hostname):\($0)" } ?? hostname
    }

    /// As `URL.hash`: empty when there is no fragment or it is empty, otherwise with `#`.
    var hash: String {
        guard let fragment, !fragment.isEmpty else { return "" }
        return "#" + fragment
    }

    /// As `URL.searchParams`: decoded name and value pairs, in order.
    var searchParams: [(name: String, value: String)] {
        guard let query else { return [] }
        return query.utf8.split(separator: UInt8(ascii: "&")).map { pair in
            let parts = pair.split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            return (Self.formDecode(parts[0]), parts.count > 1 ? Self.formDecode(parts[1]) : "")
        }
    }

    /// As changing `URL.searchParams`, which writes the whole query again, form-encoded.
    mutating func setSearchParams(_ params: [(name: String, value: String)]) {
        query = params.isEmpty ? nil : params
            .map { Self.formEncode($0.name) + "=" + Self.formEncode($0.value) }
            .joined(separator: "&")
    }

    // MARK: - Parsing

    private static func isSpecial(_ scheme: String) -> Bool {
        scheme == "file" || defaultPorts[scheme] != nil
    }

    private static func isSlash(_ byte: UInt8, special: Bool) -> Bool {
        byte == UInt8(ascii: "/") || (special && byte == UInt8(ascii: "\\"))
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        if isDigit(byte) { return byte - UInt8(ascii: "0") }
        let lower = byte | 0x20
        guard (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(lower) else { return nil }
        return lower - UInt8(ascii: "a") + 10
    }

    private static func string<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        String(decoding: Bytes(bytes), as: UTF8.self)
    }

    private static func splitScheme(_ bytes: Bytes) -> (scheme: String, rest: Bytes)? {
        guard let first = bytes.first, isLetter(first),
              let colon = bytes.firstIndex(of: UInt8(ascii: ":")) else { return nil }
        let name = bytes[..<colon]
        guard name.allSatisfy({ isLetter($0) || isDigit($0) || "+.-".utf8.contains($0) }) else { return nil }
        return (string(name).lowercased(), Bytes(bytes[(colon + 1)...]))
    }

    private static func parseRelative(_ input: Bytes, base: WhatwgURL) -> WhatwgURL? {
        var url = base
        url.fragment = nil

        if let first = input.first, isSlash(first, special: true) {
            if input.count > 1, isSlash(input[1], special: true) {
                return parseAuthority(base.scheme, Bytes(input.drop { isSlash($0, special: true) }))
            }
            url.setPathQueryAndFragment(input)
            return url
        }
        guard let first = input.first, first != UInt8(ascii: "?"), first != UInt8(ascii: "#") else {
            // Only a query or fragment (or nothing): the base path stays, and its query too unless replaced
            let baseQuery = base.query
            url.setQueryAndFragment(input[...])
            if input.first != UInt8(ascii: "?") { url.query = baseQuery }
            return url
        }
        let directory = base.pathname.utf8.reversed().drop { $0 != UInt8(ascii: "/") }.reversed()
        url.setPathQueryAndFragment(Bytes(directory) + input)
        return url
    }

    private static func parseNonSpecial(_ scheme: String, _ rest: Bytes) -> WhatwgURL? {
        if rest.starts(with: "//".utf8) {
            return parseAuthority(scheme, Bytes(rest.dropFirst(2)))
        }
        var url = WhatwgURL(scheme: scheme)
        if rest.first == UInt8(ascii: "/") {
            url.setPathQueryAndFragment(rest)
        } else {
            let end = rest.firstIndex { $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") } ?? rest.endIndex
            url.pathname = encode(rest[..<end], [])
            url.setQueryAndFragment(rest[end...])
        }
        return url
    }

    private static func parseAuthority(_ scheme: String, _ input: Bytes) -> WhatwgURL? {
        let special = isSpecial(scheme)
        let end = input.firstIndex {
            isSlash($0, special: special) || $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#")
        } ?? input.endIndex
        var authority = input[..<end]
        var url = WhatwgURL(scheme: scheme)

        let at = authority.lastIndex(of: UInt8(ascii: "@"))
        if let at {
            let credentials = authority[..<at]
            let colon = credentials.firstIndex(of: UInt8(ascii: ":"))
            url.username = encode(credentials[..<(colon ?? at)], userinfoSet)
            url.password = colon.map { encode(credentials[($0 + 1)...], userinfoSet) } ?? ""
            authority = authority[(at + 1)...]
        }

        // Colons inside an IPv6 literal don't start the port
        var rawHost = authority
        var inBrackets = false
        for index in authority.indices {
            let byte = authority[index]
            if byte == UInt8(ascii: "[") { inBrackets = true }
            if byte == UInt8(ascii: "]") { inBrackets = false }
            guard byte == UInt8(ascii: ":"), !inBrackets else { continue }

            rawHost = authority[..<index]
            var value: Int?
            for digit in authority[(index + 1)...] {
                guard isDigit(digit) else { return nil }
                let next = (value ?? 0) * 10 + Int(digit - UInt8(ascii: "0"))
                guard next <= 65535 else { return nil }
                value = next
            }
            url.port = value == defaultPorts[scheme] ? nil : value
            if rawHost.isEmpty, value != nil { return nil }
            break
        }

        if rawHost.isEmpty {
            if (special && scheme != "file") || at != nil { return nil }
            url.hostname = ""
        } else {
            guard let host = parseHost(rawHost, special: special) else { return nil }
            url.hostname = scheme == "file" && host == "localhost" ? "" : host
        }
        url.setPathQueryAndFragment(Bytes(input[end...]))
        return url
    }

    private mutating func setPathQueryAndFragment(_ input: Bytes) {
        let end = input.firstIndex { $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") } ?? input.endIndex
        pathname = normalizedPath(input[..<end])
        setQueryAndFragment(input[end...])
    }

    private mutating func setQueryAndFragment(_ input: ArraySlice<UInt8>) {
        let hash = input.firstIndex(of: UInt8(ascii: "#"))
        let beforeFragment = input[..<(hash ?? input.endIndex)]
        query = beforeFragment.first == UInt8(ascii: "?")
            ? Self.encode(beforeFragment.dropFirst(), Self.isSpecial(scheme) ? Self.specialQuerySet : Self.querySet)
            : nil
        fragment = hash.map { Self.encode(input[($0 + 1)...], Self.fragmentSet) }
    }

    /// Resolves dot segments and percent-encodes each segment.
    private func normalizedPath(_ rawPath: ArraySlice<UInt8>) -> String {
        let special = Self.isSpecial(scheme)
        guard let first = rawPath.first else { return special ? "/" : "" }

        let body = Self.isSlash(first, special: special) ? rawPath.dropFirst() : rawPath
        let segments = body.split(omittingEmptySubsequences: false) { Self.isSlash($0, special: special) }
        var output: [String] = []
        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            switch Self.string(segment).lowercased().replacingOccurrences(of: "%2e", with: ".") {
            case "..":
                _ = output.popLast()
                if isLast { output.append("") }
            case ".":
                if isLast { output.append("") }
            default:
                output.append(Self.encode(segment, Self.pathSet))
            }
        }
        if output.isEmpty { return special || hostname != nil ? "/" : "" }
        return output.map { "/" + $0 }.joined()
    }

    // MARK: - Hosts

    private static func parseHost(_ input: ArraySlice<UInt8>, special: Bool) -> String? {
        if input.first == UInt8(ascii: "[") {
            guard input.last == UInt8(ascii: "]") else { return nil }
            return canonicalIPv6(string(input.dropFirst().dropLast())).map { "[\($0)]" }
        }
        guard special else {
            return input.contains(where: forbiddenHost.contains) ? nil : encode(input, [])
        }
        guard let domain = asciiDomain(string(percentDecode(input))), !domain.isEmpty,
              !domain.utf8.contains(where: {
                  forbiddenHost.contains($0) || $0 <= 0x1F || $0 == 0x7F || $0 == UInt8(ascii: "%")
              }) else { return nil }

        var labels = domain.components(separatedBy: ".")
        if labels.count > 1, labels.last == "" { labels.removeLast() }
        guard let last = labels.last, isNumeric(last) else { return domain }
        return canonicalIPv4(labels)
    }

    private static func asciiDomain(_ domain: String) -> String? {
        if domain.utf8.allSatisfy({ $0 < 0x80 }) { return domain.lowercased() }

        // Soft hyphen, zero-width space, word joiner and BOM are ignored by UTS #46
        let ignored: Set<Unicode.Scalar> = ["\u{AD}", "\u{200B}", "\u{2060}", "\u{FEFF}"]
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: domain.unicodeScalars.filter { !ignored.contains($0) })
        let mapped = String(kept).precomposedStringWithCompatibilityMapping.lowercased()
            .precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{3002}", with: ".")

        var labels: [String] = []
        for label in mapped.components(separatedBy: ".") {
            if label.utf8.allSatisfy({ $0 < 0x80 }) {
                labels.append(label)
            } else {
                guard let encoded = punycode(label) else { return nil }
                labels.append("xn--" + encoded)
            }
        }
        return labels.joined(separator: ".")
    }

    /// The Punycode encoding of one domain label (RFC 3492).
    private static func punycode(_ label: String) -> String? {
        let scalars = label.unicodeScalars.map { Int($0.value) }
        var output = scalars.filter { $0 < 0x80 }.map { UInt8($0) }
        let basicCount = output.count
        var handled = basicCount
        if basicCount > 0 { output.append(UInt8(ascii: "-")) }

        var codePoint = 0x80
        var delta = 0
        var bias = 72
        while handled < scalars.count {
            guard let next = scalars.filter({ $0 >= codePoint }).min() else { return nil }
            let (step, overflow) = (next - codePoint).multipliedReportingOverflow(by: handled + 1)
            guard !overflow else { return nil }
            delta += step
            codePoint = next
            for scalar in scalars {
                if scalar < codePoint { delta += 1 }
                guard scalar == codePoint else { continue }
                var quotient = delta
                var k = 36
                while true {
                    let threshold = min(max(k - bias, 1), 26)
                    if quotient < threshold { break }
                    output.append(punycodeDigit(threshold + (quotient - threshold) % (36 - threshold)))
                    quotient = (quotient - threshold) / (36 - threshold)
                    k += 36
                }
                output.append(punycodeDigit(quotient))

                delta = handled == basicCount ? delta / 700 : delta / 2
                delta += delta / (handled + 1)
                k = 0
                while delta > 455 {
                    delta /= 35
                    k += 36
                }
                bias = k + 36 * delta / (delta + 38)
                delta = 0
                handled += 1
            }
            delta += 1
            codePoint += 1
        }
        return string(output)
    }

    private static func punycodeDigit(_ value: Int) -> UInt8 {
        UInt8(value < 26 ? value + 97 : value - 26 + 48)
    }

    /// Whether a last domain label makes the whole host an IPv4 address.
    private static func isNumeric(_ label: String) -> Bool {
        if !label.isEmpty, label.utf8.allSatisfy(isDigit) { return true }
        return label.hasPrefix("0x") && label.utf8.dropFirst(2).allSatisfy { hexValue($0) != nil }
    }

    private static func canonicalIPv4(_ labels: [String]) -> String? {
        guard labels.count <= 4 else { return nil }
        var address: UInt64 = 0
        for (index, label) in labels.enumerated() {
            guard let number = ipv4Number(label) else { return nil }
            if index == labels.count - 1 {
                guard number < UInt64(1) << (8 * UInt64(5 - labels.count)) else { return nil }
                address += number
            } else {
                guard number <= 255 else { return nil }
                address += number << (8 * UInt64(3 - index))
            }
        }
        return [24, 16, 8, 0].map { String((address >> UInt64($0)) & 0xFF) }.joined(separator: ".")
    }

    /// Decimal, `0x` hexadecimal or `0` octal. Values too large for an address give `nil`.
    private static func ipv4Number(_ label: String) -> UInt64? {
        guard !label.isEmpty else { return nil }
        var digits = Substring(label)
        var radix = 10
        if label.hasPrefix("0x") {
            digits = digits.dropFirst(2)
            radix = 16
        } else if label.count > 1, label.hasPrefix("0") {
            digits = digits.dropFirst()
            radix = 8
        }
        if digits.isEmpty { return 0 }
        // The integer initialiser also accepts a leading sign
        guard digits.utf8.allSatisfy({ hexValue($0) != nil }) else { return nil }
        return UInt64(digits, radix: radix)
    }

    private static func canonicalIPv6(_ input: String) -> String? {
        // inet_pton also accepts a zone id on some systems, which the URL Standard rejects
        guard input.utf8.allSatisfy({ hexValue($0) != nil || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ".") })
        else { return nil }
        var address = in6_addr()
        guard inet_pton(AF_INET6, input, &address) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &address) { Bytes($0) }
        let pieces = stride(from: 0, to: 16, by: 2).map { Int(bytes[$0]) << 8 | Int(bytes[$0 + 1]) }

        // The first longest run of two or more zero pieces becomes `::`
        var longest = 0..<1
        var index = 0
        while index < 8 {
            var end = index
            while end < 8, pieces[end] == 0 { end += 1 }
            if end - index > longest.count { longest = index..<end }
            index = max(end, index + 1)
        }
        let hex = pieces.map { String($0, radix: 16) }
        guard longest.count > 1 else { return hex.joined(separator: ":") }
        return hex[..<longest.lowerBound].joined(separator: ":") + "::"
            + hex[longest.upperBound...].joined(separator: ":")
    }

    // MARK: - Percent-encoding

    /// Percent-encodes controls, DEL, non-ASCII bytes and the bytes in `extra`. Existing escapes stay.
    private static func encode<S: Sequence>(_ bytes: S, _ extra: Set<UInt8>) -> String where S.Element == UInt8 {
        let hex = Bytes("0123456789ABCDEF".utf8)
        var output = Bytes()
        for byte in bytes {
            if byte > 0x1F, byte < 0x7F, !extra.contains(byte) {
                output.append(byte)
            } else {
                output += [UInt8(ascii: "%"), hex[Int(byte >> 4)], hex[Int(byte & 0xF)]]
            }
        }
        return string(output)
    }

    /// Decodes `%XX` escapes; a malformed escape is kept as it is.
    private static func percentDecode<S: Sequence>(_ input: S) -> [UInt8] where S.Element == UInt8 {
        let bytes = Bytes(input)
        var output = Bytes()
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
               let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) {
                output.append(high << 4 | low)
                index += 3
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return output
    }

    /// Encodes one `application/x-www-form-urlencoded` name or value.
    private static func formEncode(_ input: String) -> String {
        encode(input.utf8, formSet).replacingOccurrences(of: " ", with: "+")
    }

    /// Decodes one `application/x-www-form-urlencoded` name or value.
    private static func formDecode<S: Sequence>(_ input: S) -> String where S.Element == UInt8 {
        string(percentDecode(input.map { $0 == UInt8(ascii: "+") ? UInt8(ascii: " ") : $0 }))
    }
}
