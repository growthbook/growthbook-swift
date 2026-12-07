import Foundation

/// A plugin that receives lifecycle and evaluation events from the GrowthBook SDK.
///
/// Implement this protocol to intercept experiment and feature evaluation events.
/// Plugin methods are always called after the existing tracking callbacks fire.
public protocol GrowthBookPlugin: AnyObject {
    /// Called once when the SDK is initialized.
    func initialize(clientKey: String)

    /// Called every time a user is exposed to an experiment variation.
    /// Mirrors the existing `TrackingCallback` but is routed through the plugin system.
    func onExperimentViewed(experiment: Experiment, result: ExperimentResult, attributes: JSON?)

    /// Called every time a feature flag is evaluated.
    func onFeatureEvaluated(featureKey: String, result: FeatureResult, attributes: JSON?)

    /// Called for an event the app raised itself through `GrowthBookSDK.logEvent`.
    ///
    /// Unlike the two callbacks above, these are never deduplicated: the app chose when to send
    /// each one, so a repeat is a second occurrence rather than a redundant re-evaluation.
    func logEvent(eventName: String, properties: JSON?, attributes: JSON?)

    /// Sends any buffered data without shutting down, blocking until it has left or the
    /// implementation's own time limit expires — returning is not a guarantee of delivery.
    ///
    /// Separate from `close` because an app heading to the background needs its buffer delivered
    /// but expects to keep recording when it returns; `close` ends the plugin for good.
    func flush()

    /// Called when the SDK is shut down. Implementations should flush any buffered
    /// data synchronously before returning.
    ///
    /// The registry stops dispatching once this has been called, but it releases its lock before
    /// calling plugins, so a callback that passed that check concurrently can still arrive
    /// afterwards. An implementation that must record nothing after shutdown has to make itself
    /// inert here rather than rely on the registry alone.
    func close()
}

public extension GrowthBookPlugin {
    func initialize(clientKey: String) {}
    func onExperimentViewed(experiment: Experiment, result: ExperimentResult, attributes: JSON?) {}
    func onFeatureEvaluated(featureKey: String, result: FeatureResult, attributes: JSON?) {}
    func logEvent(eventName: String, properties: JSON?, attributes: JSON?) {}
    func flush() {}
    func close() {}
}

// MARK: - Ingest event models

/// Wire format for a single event sent to the GrowthBook ingest endpoint.
public enum IngestEvent: Encodable {
    case experimentViewed(ExperimentViewedEvent)
    case featureEvaluated(FeatureEvaluatedEvent)
    case custom(CustomEvent)

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .experimentViewed(let event): try event.encode(to: encoder)
        case .featureEvaluated(let event): try event.encode(to: encoder)
        case .custom(let event): try event.encode(to: encoder)
        }
    }

    /// The key a duplicate has to match on, or nil for events that are never deduplicated.
    var dedupeKey: String? {
        switch self {
        case .experimentViewed(let event): return event.dedupeKey
        case .featureEvaluated(let event): return event.dedupeKey
        case .custom: return nil
        }
    }
}

/// Builds the string two identical events must agree on.
///
/// The name and the event's own fields go in, plus `identity` for events that name no unit of
/// their own. An exposure names the unit it was bucketed on — `hashAttribute` and `hashValue` are
/// part of its properties — so it needs no help here, and keying it on the whole attribute map
/// would re-report one assignment every time an unrelated attribute moved. A feature evaluation
/// names nothing, so without `identity` two people reading the same flag collapse into one event
/// and the second person is never reported.
///
/// Keys are sorted because dictionary ordering is not guaranteed between encodes, and two
/// serializations of the same evaluation that differ only in key order would never match.
func ingestDedupeKey<Properties: Encodable>(
    eventName: String,
    properties: Properties,
    identity: JSON? = nil
) -> String? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let input = DedupeKeyInput(eventName: eventName, properties: properties, identity: identity)
    guard let data = try? encoder.encode(input) else {
        return nil
    }
    return String(data: data, encoding: .utf8)
}

private struct DedupeKeyInput<Properties: Encodable>: Encodable {
    let eventName: String
    let properties: Properties
    /// Omitted entirely when absent, so an event that needs no identity keys exactly as before.
    let identity: JSON?
}

/// The envelope every ingested event is wrapped in.
///
/// The ingestor reads a flat payload: the event's own fields go in `properties_json`, the unit's
/// identity is promoted to top-level columns, and whatever attributes are left land in
/// `context_json`. Sending the attributes as one undivided blob parses, but the identity columns
/// come back empty, so the events cannot be joined to a user at all.
///
/// `url` is always empty on Apple platforms: the plugin callbacks carry attributes but no URL, and
/// widening the `GrowthBookPlugin` protocol to pass one would break every app that implements it.
/// The Kotlin SDK sends an empty string here for the same reason.
struct IngestEnvelope<Properties: Encodable>: Encodable {
    let eventName: String
    let properties: Properties
    let attributes: JSON

    /// Attribute keys promoted to top-level fields; everything else goes to `context_json`.
    /// Mirrors the reference SDK's list exactly — dropping a key here silently stops it being
    /// queryable as a column on the ingested event.
    static var topLevelAttributeKeys: Set<String> {
        [
            "user_id", "device_id", "anonymous_id", "id", "page_id", "session_id",
            "utmCampaign", "utmContent", "utmMedium", "utmSource", "utmTerm", "pageTitle"
        ]
    }

    private enum CodingKeys: String, CodingKey {
        case eventName = "event_name"
        case propertiesJson = "properties_json"
        case sdkLanguage = "sdk_language"
        case sdkVersion = "sdk_version"
        case url
        case contextJson = "context_json"
        case userId = "user_id"
        case deviceId = "device_id"
        case pageId = "page_id"
        case sessionId = "session_id"
        case utmSource = "utm_source"
        case utmMedium = "utm_medium"
        case utmCampaign = "utm_campaign"
        case utmTerm = "utm_term"
        case utmContent = "utm_content"
        case pageTitle = "page_title"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(eventName, forKey: .eventName)
        try container.encode(properties, forKey: .propertiesJson)
        try container.encode("swift", forKey: .sdkLanguage)
        try container.encode(gbSdkVersion, forKey: .sdkVersion)
        try container.encode("", forKey: .url)

        let values = attributes.dictionaryObject ?? [:]
        let context = values.filter { !Self.topLevelAttributeKeys.contains($0.key) }
        try container.encode(JSON(context), forKey: .contextJson)

        // Identity columns are always written, null when the attribute is missing or is not a
        // string. Omitting them instead would leave the column absent rather than explicitly empty.
        func string(_ key: String) -> String? { values[key] as? String }

        try encode(string("user_id"), orNullFor: .userId, in: &container)
        try encode(string("device_id") ?? string("anonymous_id") ?? string("id"),
                   orNullFor: .deviceId, in: &container)
        try encode(string("page_id"), orNullFor: .pageId, in: &container)
        try encode(string("session_id"), orNullFor: .sessionId, in: &container)

        // Campaign fields are optional: absent means absent, not null.
        try container.encodeIfPresent(string("utmSource"), forKey: .utmSource)
        try container.encodeIfPresent(string("utmMedium"), forKey: .utmMedium)
        try container.encodeIfPresent(string("utmCampaign"), forKey: .utmCampaign)
        try container.encodeIfPresent(string("utmTerm"), forKey: .utmTerm)
        try container.encodeIfPresent(string("utmContent"), forKey: .utmContent)
        try container.encodeIfPresent(string("pageTitle"), forKey: .pageTitle)
    }

    private func encode(
        _ value: String?,
        orNullFor key: CodingKeys,
        in container: inout KeyedEncodingContainer<CodingKeys>
    ) throws {
        if let value = value {
            try container.encode(value, forKey: key)
        } else {
            try container.encodeNil(forKey: key)
        }
    }
}

public struct ExperimentViewedEvent: Encodable {
    private struct Properties: Encodable {
        let experimentId: String
        /// The assigned variation's key, not its index.
        ///
        /// Analysis joins exposures on the key, so sending the array index means an experiment with
        /// custom variation keys gets no matched exposures at all — the events arrive and simply
        /// never line up. The JS, Go and Kotlin SDKs all send the key.
        let variationId: String
        /// The attribute the assignment was made on, and its value. Without them an exposure cannot
        /// be attributed to the unit it belongs to.
        let hashAttribute: String?
        let hashValue: String?
    }

    /// The name the ingestor matches on. Kept in one place so the dedupe key and the wire payload
    /// cannot drift apart.
    static let eventName = "Experiment Viewed"

    private let properties: Properties
    public let attributes: JSON

    var dedupeKey: String? { ingestDedupeKey(eventName: Self.eventName, properties: properties) }

    public func encode(to encoder: Encoder) throws {
        try IngestEnvelope(eventName: Self.eventName, properties: properties, attributes: attributes)
            .encode(to: encoder)
    }

    public init(experiment: Experiment, result: ExperimentResult, attributes: JSON) {
        self.properties = Properties(
            experimentId: experiment.key,
            variationId: result.key,
            hashAttribute: result.hashAttribute,
            hashValue: result.valueHash
        )
        self.attributes = attributes
    }
}

public struct FeatureEvaluatedEvent: Encodable {
    private struct Properties: Encodable {
        let feature: String
        let value: JSON?
        let source: String
        /// Normalized the way the reference SDK does it: `$default` when the value came from the
        /// feature's default, and an empty string rather than null when a rule carries no id. Left
        /// as-is, the same evaluation produces a different stored value on each platform.
        let ruleId: String
        /// The variation key when the value came from an experiment, empty otherwise.
        let variationId: String
    }

    /// See `ExperimentViewedEvent.eventName`.
    static let eventName = "Feature Evaluated"

    private let properties: Properties
    public let attributes: JSON

    /// The identifying attributes this event belongs to, or nil when none were configured or none
    /// were present. Only these enter the dedupe key — see `Config.dedupeKeyAttributes`.
    let identity: JSON?

    /// Keyed on who was evaluated as well as on the evaluation: feature usage belongs to someone,
    /// and nothing in the event itself says who.
    var dedupeKey: String? {
        ingestDedupeKey(eventName: Self.eventName, properties: properties, identity: identity)
    }

    public func encode(to encoder: Encoder) throws {
        try IngestEnvelope(eventName: Self.eventName, properties: properties, attributes: attributes)
            .encode(to: encoder)
    }

    /// The public initialiser, unchanged from before identity existed so prebuilt callers keep
    /// their symbol. The event's identity is the tracking plugin's default; the dedupe key it
    /// feeds is internal to the SDK.
    public init(featureKey: String, result: FeatureResult, attributes: JSON) {
        self.init(featureKey: featureKey, result: result, attributes: attributes,
                  dedupeKeyAttributes: GrowthBookTrackingPlugin.Config.defaultDedupeKeyAttributes)
    }

    /// - Parameter dedupeKeyAttributes: which attributes identify the unit this evaluation
    ///   belongs to. Narrowing to these rather than taking the whole map is what keeps an
    ///   unrelated attribute moving — `sessionCount`, `appVersion` — from re-reporting every
    ///   feature.
    ///
    /// A scalar counts as identity on the same terms as for bucketing (`Utils.hashableValue`): a
    /// number is keyed as its string form, so `id: 123` and `id: "123"` are one user, and an empty
    /// string, zero or a bool is no identity — a logged-out placeholder like `id: ""` must not make
    /// every logged-out user one. An object or array configured as the identity is keyed as it is,
    /// whole — see `GrowthBookTrackingPlugin.Config.dedupeKeyAttributes`.
    init(featureKey: String, result: FeatureResult, attributes: JSON, dedupeKeyAttributes: [String]) {
        var identifying: [String: JSON] = [:]
        for key in dedupeKeyAttributes {
            let value = attributes[key]
            switch value.type {
            case .dictionary, .array: identifying[key] = value
            default:
                if let scalar = Utils.hashableValue(value) { identifying[key] = JSON(scalar) }
            }
        }
        self.identity = identifying.isEmpty ? nil : JSON(identifying)
        self.properties = Properties(
            feature: featureKey,
            value: result.value,
            source: result.source,
            ruleId: result.source == "defaultValue" ? "$default" : (result.ruleId ?? ""),
            variationId: result.experimentResult?.key ?? ""
        )
        self.attributes = attributes
    }
}

/// An event the app raised through `GrowthBookSDK.logEvent`, carried in the same envelope as the
/// SDK's own events so the ingestor needs no special case for it.
public struct CustomEvent: Encodable {
    private let eventName: String
    private let properties: JSON
    public let attributes: JSON

    public func encode(to encoder: Encoder) throws {
        try IngestEnvelope(eventName: eventName, properties: properties, attributes: attributes)
            .encode(to: encoder)
    }

    public init(eventName: String, properties: JSON?, attributes: JSON) {
        self.eventName = eventName
        // An absent body is an empty object, not null: the ingestor reads `properties_json` as a
        // record and a null there is a different shape from "this event carried no fields".
        self.properties = properties ?? JSON([:])
        self.attributes = attributes
    }
}

