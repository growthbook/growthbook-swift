import Foundation

/// Constants Class - GrowthBook
public enum Constants {
    /// ID Attribute Key
    public static let idAttributeKey = "id"
    /// Identifier for Caching Feature Data in Internal Storage File
    public static let featureCache = "FeatureCache"
    
    public static let savedGroupsCache = "SavedGroupsCache"

    public static let contextualBanditsCache = "ContextualBanditsCache"

    static let experimentsCache = "ExperimentsCache"

    /// Attribute holding the ids of the remote saved groups the user is in. Internal attributes start
    /// with `__gb_`, matching GrowthBook's back end.
    public static let remoteGroupIdsAttribute = "__gb_remoteGroupIds"
}

/// Type Alias for Feature in GrowthBook
typealias Features = [String: Feature]

/// Type Alias for Condition Element in GrowthBook Rules
typealias Condition = JSON

public struct ParentConditionInterface: Codable {
    public let id: String
    public let condition: JSON
    public let gate: Bool?
    
    init(json: [String: JSON]) {
        self.id = json["id"]?.stringValue ?? ""
        self.condition = json["condition"] ?? JSON()
        self.gate = json["gate"]?.boolValue
    }
}

/// Handler for Refresh Cache Request
/// 
/// It updates back whether cache was refreshed or not
public typealias CacheRefreshHandler = @Sendable (SDKError?) -> Void

/// Handler for experiment result
public typealias TrackingCallback = (Experiment, ExperimentResult) -> Void

/// Handler for subscribed experiment result
public typealias ExperimentRunCallback = (Experiment, ExperimentResult) -> Void

/// Triple Tuple for GrowthBook Namespaces
///
/// It has ID, StartRange & EndRange
typealias NameSpace = (String, Double, Double)

/// Double Struct for GrowthBook Ranges
public struct BucketRange: Codable {
    let number1: Double
    let number2: Double
    
    init(number1: Double, number2: Double) {
        self.number1 = number1
        self.number2 = number2
    }
    
    init(json: JSON) {
        let values = json.arrayValue
        if values.count < 2 {
            number1 = 0
            number2 = 0
        } else {
            self.number1 = values[0].doubleValue
            self.number2 = values[1].doubleValue
        }
    }

    /// The wire format is a two-element JSON array `[start, end]`, e.g. `[0, 0.75]`.
    /// Swift's synthesised Codable would look for keyed fields, so we implement manually.
    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        number1 = try container.decode(Double.self)
        number2 = try container.decode(Double.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(number1)
        try container.encode(number2)
    }
}

public enum SDKErrorCode: String {
    case failedToLoadData
    case failedParsedData
    case failedMissingKey
    case failedEncryptedFeatures
    case failedEncryptedSavedGroups
    case failedEncryptedContextualBandits
    case failedEncryptedExperiments
    case failedParsedEncryptedData
    case failedToFetchData
    case invalidAPIURL
}

/// GrowthBook Error Class to handle any error / exception scenario
@objc public final class SDKError: NSObject, Error {
    static let failedToLoadData = SDKError(code: .failedToLoadData)
    static let failedParsedData = SDKError(code: .failedParsedData)
    static let failedMissingKey = SDKError(code: .failedMissingKey)
    static let failedEncryptedFeatures = SDKError(code: .failedEncryptedFeatures)
    static let failedEncryptedSavedGroups = SDKError(code: .failedEncryptedSavedGroups)
    static let failedEncryptedContextualBandits = SDKError(code: .failedEncryptedContextualBandits)
    static let failedEncryptedExperiments = SDKError(code: .failedEncryptedExperiments)
    static let failedParsedEncryptedData = SDKError(code: .failedParsedEncryptedData)
    static let failedToFetchData = SDKError(code: .failedToFetchData)
    static let invalidAPIURL = SDKError(code: .invalidAPIURL)

    static func failedToFetchData(_ error: Error?) -> SDKError { .init(code: .failedToFetchData, underlying: error) }
    
    public let code: SDKErrorCode
    public let underlying: Error?
    
    init(code: SDKErrorCode, underlying: Error? = nil) {
        self.code = code
        self.underlying = underlying
    }
}

/// Meta info about the variations
public struct VariationMeta: Codable {
    /// Used to implement holdout groups
    let passthrough: Bool?
    /// A unique key for this variation
    let key: String?
    /// A human-readable name for this variation
    let name: String?
    
    init(json: [String: JSON]) {
        self.passthrough = json["passthrough"]?.boolValue
        self.key = json["key"]?.stringValue
        self.name = json["name"]?.stringValue
    }
}

/// How `UrlTarget.pattern` is written
public enum UrlTargetType: String, Codable {
    /// A URL or path, with `*` as a wildcard
    case simple
    /// A regular expression, searched for in the full URL and in the URL without its origin
    case regex
    /// A type this SDK version doesn't know. Never matches.
    case unknown
}

/// A rule of `Experiment.urlPatterns`
public struct UrlTarget: Codable {
    /// `false` keeps matching URLs out of the experiment
    public let include: Bool
    public let type: UrlTargetType
    public let pattern: String

    public init(type: UrlTargetType, pattern: String, include: Bool = true) {
        self.include = include
        self.type = type
        self.pattern = pattern
    }

    init(json: [String: JSON]) {
        self.init(type: json["type"]?.string, pattern: json["pattern"]?.string, include: json["include"]?.bool)
    }

    /// Lenient, as a rule that can't be read must not fail the whole payload.
    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        self.init(type: try? container?.decode(String.self, forKey: .type),
                  pattern: try? container?.decode(String.self, forKey: .pattern),
                  include: try? container?.decode(Bool.self, forKey: .include))
    }

    /// A rule without a pattern never matches, like one of an unknown type.
    private init(type: String?, pattern: String?, include: Bool?) {
        self.include = include ?? true
        self.type = pattern == nil ? .unknown : type.flatMap(UrlTargetType.init(rawValue:)) ?? .unknown
        self.pattern = pattern ?? ""
    }
}

public struct Track: Codable {
    public let experiment: Experiment?
    public let result: ExperimentResult?
    
    init(json: [String: JSON]) {
        experiment = Experiment(json: json["experiment"]?.dictionaryValue ?? [:])
        result = ExperimentResult(json: json["result"]?.dictionaryValue ?? [:])
    }
}

///Used for remote feature evaluation to trigger the `TrackingCallback`
public struct TrackData: Codable {
    let experiment: Experiment
    let result: ExperimentResult
    
    init(json: [String: JSON]) {
        // TODO: - Need to check it
        experiment = Experiment(json: json["experiment"]?.dictionaryValue ?? [:])
        result = ExperimentResult(json: json["result"]?.dictionaryValue ?? [:])
    }
}

/// Object used for mutual exclusion and filtering users out of experiments based on random hashes.
@objc public class Filter: NSObject, Codable {
    /// The attribute to use (default to `"id"`)
    var attribute: String?
    /// The seed used in the hash
    var seed: String
    /// The hash version to use (default to `2`)
    var hashVersion: Float
    /// Array of ranges that are included
    var ranges: [BucketRange]
    
    var fallbackAttribute: String?
    
    init(attribute: String?, seed: String, hashVersion: Float, ranges: [BucketRange], fallbackAttribute: String?) {
        self.attribute = attribute
        self.seed = seed
        self.hashVersion = hashVersion
        self.ranges = ranges
        self.fallbackAttribute = fallbackAttribute
    }
    
    init(json: [String: JSON]) {
        self.attribute = json["attribute"]?.stringValue
        self.seed = json["seed"]?.stringValue ?? ""
        self.hashVersion = json["hashVersion"]?.floatValue ?? 2.0
        self.ranges = json["ranges"]?.map({ key, value in
            BucketRange(json: value)
        }) ?? []
    }
}
