import Foundation

// Team-draft interleaving, ported from the reference SDK's interleave plugin
// (`@growthbook/growthbook` 2.0.0, `src/plugins/interleave.ts`) and growthbook-golang #124.
// `GrowthBookSDK.interleave` is the entry point; this file holds the types and the logic that
// doesn't touch SDK state.

/// Receives every interleaved impression. Registered with
/// `GrowthBookBuilder.setInterleaveExposureHandler(_:)`.
public typealias InterleaveExposureHandler = (InterleaveExposure) -> Void

/// Why `GrowthBookSDK.interleave` served one ranker's list instead of interleaving.
public enum InterleaveReason: String {
    /// The call passed `enabled: false`, or the SDK is disabled or in QA mode.
    case disabled
    /// The experiment is not in the payload or doesn't have two rankers. Check the key, that the
    /// payload has loaded and that the SDK connection supports interleaving.
    case noExperiment
    /// The experiment's targeting or coverage excludes the user, or its `$interleave:` flag is
    /// missing or names a ranker to serve.
    case notTargeted
    /// The user has no value for the experiment's hash attribute.
    case noHashAttribute
    /// The second ranker's list could not be fetched.
    case rankerFailed
    /// An item has an empty id.
    case noItemId
}

/// One ranker of an interleaving experiment: its key, reported on exposures, and its config as
/// authored in GrowthBook, handed as-is to the caller's ranking function.
public struct InterleaveRanker: Equatable {
    public let key: String
    public let config: JSON
}

/// One item of an interleaved list.
public struct InterleavedItem: Equatable {
    public let itemId: String
    /// The key of the ranker that drafted the item. Arbitrary for a tie, since both rankers picked
    /// it; the supplying ranker for an item left after one ranker ran out, or a `maxItems` fill.
    public let variation: String
    /// The item's 0-based index in the list.
    public let position: Int
    /// False for ties, leftovers and fills. The analysis only counts competitive items.
    public let competitive: Bool
}

/// One interleaved impression, reported once per `GrowthBookSDK.interleave` call that drafted.
public struct InterleaveExposure: Equatable {
    /// The name the exposure is logged under to plugins, as in the other GrowthBook SDKs.
    public static let eventName = "Interleave Exposure"

    public let timestamp: Date
    /// The interleaving's tracking key, which the analysis joins clicks on.
    public let experimentId: String
    public let rankingId: String
    public let hashAttribute: String
    public let hashValue: String
    public let items: [InterleavedItem]

    /// The exposure as event properties, under the keys the other GrowthBook SDKs use.
    var eventProperties: JSON {
        JSON([
            "timestamp": Int64((timestamp.timeIntervalSince1970 * 1000).rounded()),
            "experimentId": experimentId,
            "rankingId": rankingId,
            "hashAttribute": hashAttribute,
            "hashValue": hashValue,
            "items": items.map { item -> [String: Any] in
                ["itemId": item.itemId, "variation": item.variation,
                 "position": item.position, "competitive": item.competitive]
            },
        ] as [String: Any])
    }
}

/// The outcome of a `GrowthBookSDK.interleave` call.
public struct InterleaveResult<T> {
    /// The list to show, in order. Don't re-sort or filter it: the recorded positions would no
    /// longer match.
    public let result: [T]
    /// True when `result` was drafted from both rankers.
    public let inExperiment: Bool
    /// The key of the ranker whose list was served when not interleaved. `nil` when interleaved,
    /// or when the fallback config was used.
    public let variation: String?
    /// Why `result` was not interleaved. `nil` when it was.
    public let reason: InterleaveReason?
    public let rankingId: String
    /// `experiment_id` and `ranking_id`, to send with engagement events on the list. Empty when the
    /// list was not interleaved.
    public let trackingProps: [String: String]

    /// The properties to log with an engagement event on one item of the list, e.g. a click: the
    /// item's id and, when the list was interleaved, the experiment and ranking ids the analysis
    /// joins on.
    ///
    /// ```swift
    /// gb.logEvent("Product Clicked", properties: result.eventProperties(itemId: product.id))
    /// ```
    public func eventProperties(itemId: String) -> [String: Any] {
        var properties: [String: Any] = trackingProps
        properties["item_id"] = itemId
        return properties
    }
}

// MARK: - Payload

/// An interleaving experiment as the payload carries it under `interleavings`, parsed leniently
/// like the reference SDKs do: a field of the wrong type is left empty, so such a definition fails
/// the two-ranker check and serves the fallback rather than failing.
struct InterleavingDefinition {
    let trackingKey: String
    let hashAttribute: String
    let seed: String
    /// The rankers, the control first. Interleaving needs exactly two.
    let variations: [InterleaveRanker]

    init(json: JSON) {
        trackingKey = json["trackingKey"].string ?? ""
        hashAttribute = json["hashAttribute"].string ?? ""
        seed = json["seed"].string ?? ""
        variations = json["variations"].array?.map {
            InterleaveRanker(key: $0["key"].string ?? "", config: $0["config"])
        } ?? []
    }

    static let featurePrefix = "$interleave:"
}

// MARK: - Plan

/// What `interleave` decided from one snapshot of the SDK, under its lock: serve one list, or
/// draft both. Everything after this runs without the lock, while the caller's rankers fetch.
enum InterleavePlan {
    case serve(config: JSON, variation: String?, reason: InterleaveReason)
    case draft(InterleaveDraft)
}

struct InterleaveDraft {
    let key: String
    let definition: InterleavingDefinition
    let hashValue: String
    /// Reports a drafted impression to the exposure handler and the plugins.
    let report: (InterleaveExposure) -> Void
}

/// The options every `interleave` call takes, resolved.
struct InterleaveCall<T> {
    let rankingId: String
    let maxItems: Int?
    let getItemId: (T) -> String

    init(rankingId: String?, maxItems: Int?, getItemId: ((T) -> String)?) {
        // A UUID per call, lower-cased as the reference SDK generates them
        self.rankingId = rankingId ?? UUID().uuidString.lowercased()
        if let maxItems, maxItems < 0 {
            logger.error("interleave: maxItems must not be negative; treating \(maxItems) as 0")
            self.maxItems = 0
        } else {
            self.maxItems = maxItems
        }
        self.getItemId = getItemId ?? { defaultInterleaveItemId($0) }
    }

    /// `maxItems` caps every list `interleave` returns, not just the drafted one.
    func cap(_ items: [T]) -> [T] {
        guard let maxItems, items.count > maxItems else { return items }
        return Array(items.prefix(maxItems))
    }

    func notInterleaved(_ items: [T], variation: String?, reason: InterleaveReason) -> InterleaveResult<T> {
        InterleaveResult(result: cap(items), inExperiment: false, variation: variation, reason: reason,
                         rankingId: rankingId, trackingProps: [:])
    }

    /// Drafts the two rankers' lists, or serves the control's when the second ranker failed or an
    /// item has no id, and reports a drafted impression.
    func finish(_ draft: InterleaveDraft, control: [T], treatment: Result<[T], Error>) -> InterleaveResult<T> {
        let variations = draft.definition.variations
        let treatmentItems: [T]
        switch treatment {
        case .success(let items):
            treatmentItems = items
        case .failure(let error):
            // A broken ranker shouldn't take the other one's list down with it. The error's type
            // only: its message is the caller's and may carry the query or other user data.
            logger.error("interleave: ranker '\(variations[1].key)' of '\(draft.key)' failed (\(type(of: error))), serving '\(variations[0].key)'")
            return notInterleaved(control, variation: variations[0].key, reason: .rankerFailed)
        }

        let lists = [control, treatmentItems]
        let ids = lists.map { $0.map(getItemId) }
        if ids.contains(where: { $0.contains(where: \.isEmpty) }) {
            logger.error("interleave: every item of '\(draft.key)' needs an id, pass getItemId")
            return notInterleaved(control, variation: variations[0].key, reason: .noItemId)
        }

        // One hash per round, split at the midpoint: hash v2 buckets into 10000, so this is a fair coin
        let seed = draft.definition.seed
        let picks = teamDraft(ids: ids, firstPicker: { round in
            (Utils.hash(seed: seed, value: "\(rankingId):\(round)", version: 2) ?? 0) < 0.5 ? 0 : 1
        }, maxItems: maxItems)

        let items = picks.map { lists[$0.ranker][$0.index] }
        let meta = picks.enumerated().map { position, pick in
            InterleavedItem(itemId: ids[pick.ranker][pick.index], variation: variations[pick.ranker].key,
                            position: position, competitive: pick.competitive)
        }
        draft.report(InterleaveExposure(timestamp: Date(), experimentId: draft.definition.trackingKey,
                                        rankingId: rankingId, hashAttribute: draft.definition.hashAttribute,
                                        hashValue: draft.hashValue, items: meta))
        return InterleaveResult(result: items, inExperiment: true, variation: nil, reason: nil, rankingId: rankingId,
                                trackingProps: ["experiment_id": draft.definition.trackingKey, "ranking_id": rankingId])
    }
}

// MARK: - Team draft

/// One item of a drafted list: the ranker it came from and its index in that ranker's list.
struct DraftPick: Equatable {
    let ranker: Int
    let index: Int
    let competitive: Bool
}

/// Team-draft interleaving over the two rankers' item ids, as the reference SDK drafts.
///
/// Each round, `firstPicker` says which ranker (0 or 1) picks first; each ranker then takes its
/// highest-ranked item not already placed. A shared top is placed once as a non-competitive tie, so
/// the two items placed in a competitive round are always distinct. Once one ranker runs out, the
/// other's remainder is placed as non-competitive. `maxItems` caps the list; a round places two
/// items, so a single slot an earlier tie left is filled non-competitively.
func teamDraft(ids: [[String]], firstPicker: (Int) -> Int, maxItems: Int?) -> [DraftPick] {
    var picks: [DraftPick] = []
    var taken = Set<String>()
    var cursors = [0, 0]

    func next(_ ranker: Int) -> Int? {
        let list = ids[ranker]
        var c = cursors[ranker]
        while c < list.count && taken.contains(list[c]) { c += 1 }
        cursors[ranker] = c
        return c < list.count ? c : nil
    }
    func place(_ ranker: Int, _ index: Int, competitive: Bool) {
        taken.insert(ids[ranker][index])
        picks.append(DraftPick(ranker: ranker, index: index, competitive: competitive))
    }
    func capped(_ count: Int) -> Bool {
        guard let maxItems else { return false }
        return picks.count + count > maxItems
    }

    var round = 0
    while true {
        let first = firstPicker(round)
        round += 1
        let second = 1 - first
        let firstIndex = next(first)
        let secondIndex = next(second)

        if let firstIndex, let secondIndex {
            if ids[first][firstIndex] == ids[second][secondIndex] {
                if capped(1) { break }
                place(first, firstIndex, competitive: false)
                continue
            }
            if capped(2) {
                // An earlier tie can leave a single slot. Filling it beats returning a short list,
                // and non-competitive keeps the fill out of the analysis
                if !capped(1) { place(first, firstIndex, competitive: false) }
                break
            }
            place(first, firstIndex, competitive: true)
            place(second, secondIndex, competitive: true)
            continue
        }

        // One ranker is out of items; the other's remainder isn't competitive
        guard let (ranker, index) = firstIndex.map({ (first, $0) }) ?? secondIndex.map({ (second, $0) }) else { break }
        if capped(1) { break }
        place(ranker, index, competitive: false)
    }
    return picks
}

// MARK: - JS value rules

/// The id of an item that carries its own, as the reference SDK reads it: strings and numbers are
/// their own ids, and a JSON object or dictionary uses its `id` field. Empty for anything else
/// (a struct, a bool), which then needs `getItemId`.
///
/// Integers keep every digit, unlike in JS: a Swift `Int64` id past 2^53 is exact, and rounding it
/// through a double would give two products one id, and an exposure an id the app never logs.
func defaultInterleaveItemId(_ item: Any) -> String {
    // A Swift Bool would otherwise bridge to an NSNumber below
    if type(of: item) == Bool.self { return "" }
    switch item {
    case let string as String:
        return string
    case let integer as any BinaryInteger:
        return "\(integer)"
    case let json as JSON:
        switch json.type {
        case .string: return json.stringValue
        case .number: return json.number.map(numberId) ?? ""
        case .dictionary: return idField(json["id"])
        default: return ""
        }
    case let number as NSNumber:
        return numberId(number)
    case let dictionary as [String: Any]:
        return dictionary["id"].map { defaultIdField($0) } ?? ""
    default:
        return ""
    }
}

/// A dictionary's `id` value: a string or number as `defaultInterleaveItemId` reads one, anything
/// else as JS `String(id)`.
private func defaultIdField(_ id: Any) -> String {
    if id is NSNull { return "" }
    // A boolean id is JS `String(id)`, as `idField` reads one from a JSON object. Checked before the
    // number case, which would read a Swift Bool or a CFBoolean as no id
    if type(of: id) == Bool.self, let flag = id as? Bool { return flag ? "true" : "false" }
    if let number = id as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue ? "true" : "false"
    }
    if id is String || id is NSNumber || id is any BinaryInteger {
        return defaultInterleaveItemId(id)
    }
    return idField(JSON(id))
}

/// JS `String(item.id)`, with a missing or null id as no id. Numbers as `numberId`.
private func idField(_ id: JSON) -> String {
    switch id.type {
    case .null, .unknown: return ""
    case .number: return id.number.map(numberId) ?? ""
    default: return jsString(id)
    }
}

/// An NSNumber as an id: a boolean (`true` from JSON) is none, an integer keeps every digit, and a
/// fraction prints as JS would.
private func numberId(_ number: NSNumber) -> String {
    if CFGetTypeID(number) == CFBooleanGetTypeID() { return "" }
    switch String(cString: number.objCType) {
    case "c", "C", "s", "S", "i", "I", "l", "L", "q", "Q": return number.stringValue
    default: return jsNumberString(number.doubleValue)
    }
}

/// A hash attribute's value as the exposure records it (JS `String(value)`), or `nil` when it is
/// missing or falsy — null, false, 0, NaN and "" — as the reference SDK tests it.
func interleaveHashValue(_ value: JSON) -> String? {
    jsTruthy(value) ? jsString(value) : nil
}

/// JS truthiness of a JSON value.
func jsTruthy(_ value: JSON) -> Bool {
    switch value.type {
    case .null, .unknown: return false
    case .bool: return value.boolValue
    case .number:
        let number = value.doubleValue
        return number != 0 && !number.isNaN
    case .string: return !value.stringValue.isEmpty
    case .array, .dictionary: return true
    }
}

/// JS `String(value)` of a JSON value.
func jsString(_ value: JSON) -> String {
    switch value.type {
    case .string: return value.stringValue
    case .number: return jsNumberString(value.doubleValue)
    case .bool: return value.boolValue ? "true" : "false"
    case .dictionary: return "[object Object]"
    // Array elements that are null or undefined print as empty
    case .array: return value.arrayValue.map { $0.type == .null ? "" : jsString($0) }.joined(separator: ",")
    case .null: return "null"
    case .unknown: return "undefined"
    }
}

/// JS `String(number)`: integers without a fraction, other values in their shortest round-trip
/// form, in positional notation from 1e-6 up to 1e21 and with an exponent outside it, written
/// without leading zeros (`1e-7`, not Swift's `1e-07`).
func jsNumberString(_ number: Double) -> String {
    if number.isNaN { return "NaN" }
    if number.isInfinite { return number < 0 ? "-Infinity" : "Infinity" }
    // Every integer below 2^53 converts exactly; larger ones take the general path below, which
    // also keeps clear of Int64's limit
    if number == number.rounded(), abs(number) < 9_007_199_254_740_992 {
        // -0 prints as 0 in JS
        return String(Int64(number))
    }
    // Swift's description is the shortest round-trip digits too, but switches to an exponent at
    // different magnitudes, so rebuild it from the digits and the exponent.
    let text = "\(abs(number))"
    let parts = text.split(separator: "e", maxSplits: 1)
    var exponent = parts.count == 2 ? Int(parts[1]) ?? 0 : 0
    let mantissa = parts[0]
    var digits = mantissa.replacingOccurrences(of: ".", with: "")
    // Where the decimal point sits in `digits`, then shifted by the exponent
    let point = (mantissa.firstIndex(of: ".").map { mantissa.distance(from: mantissa.startIndex, to: $0) } ?? mantissa.count)
    let leadingZeros = digits.prefix(while: { $0 == "0" }).count
    digits = String(digits.dropFirst(leadingZeros))
    exponent += point - leadingZeros - 1   // scientific exponent of the first significant digit
    while digits.count > 1 && digits.hasSuffix("0") { digits.removeLast() }
    let sign = number < 0 ? "-" : ""

    if exponent >= 21 || exponent < -6 {
        let rest = digits.dropFirst()
        let body = rest.isEmpty ? String(digits) : "\(digits.first!).\(rest)"
        return "\(sign)\(body)e\(exponent < 0 ? "-" : "+")\(abs(exponent))"
    }
    if exponent < 0 {
        return "\(sign)0.\(String(repeating: "0", count: -exponent - 1))\(digits)"
    }
    if digits.count <= exponent + 1 {
        return sign + digits + String(repeating: "0", count: exponent + 1 - digits.count)
    }
    let integer = digits.prefix(exponent + 1)
    return "\(sign)\(integer).\(digits.dropFirst(exponent + 1))"
}

// MARK: - Callback plumbing

/// Wraps a ranker completion so it takes effect once. A second report would draft twice, or
/// complete the caller twice.
final class InterleaveOnce<T> {
    private let lock = NSLock()
    private var body: ((Result<[T], Error>) -> Void)?

    init(_ body: @escaping (Result<[T], Error>) -> Void) {
        self.body = body
    }

    func call(_ result: Result<[T], Error>) {
        lock.lock()
        let body = self.body
        self.body = nil
        lock.unlock()
        guard let body else {
            logger.error("interleave: getList reported more than once for one config; the repeat is ignored")
            return
        }
        body(result)
    }
}

/// Waits for both rankers' lists, in whatever order they arrive, then hands them on. The first
/// ranker's failure is the caller's, but only once the second has reported too, as the reference
/// SDK settles both before deciding.
final class InterleaveCollector<T> {
    private let lock = NSLock()
    private var results: [Result<[T], Error>?] = [nil, nil]
    private let done: (Result<[T], Error>, Result<[T], Error>) -> Void

    init(_ done: @escaping (Result<[T], Error>, Result<[T], Error>) -> Void) {
        self.done = done
    }

    func set(_ ranker: Int, _ result: Result<[T], Error>) {
        lock.lock()
        results[ranker] = result
        let both = results[0].flatMap { control in results[1].map { (control, $0) } }
        lock.unlock()
        if let (control, treatment) = both { done(control, treatment) }
    }
}
