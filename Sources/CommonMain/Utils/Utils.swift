import Foundation


/// GrowthBook Utils Class
///
/// Contains Methods for:
/// - hash
/// - inNameSpace
/// - getEqualWeights
/// - getBucketRanges
/// - chooseVariation
/// - getGBNameSpace
public class Utils {
    
    /// Hashes a string to a float between 0 and 1
    static func hash(seed: String, value: String, version: Float) -> Double? {
        
        switch version {
        case 2:
            // New unbiased hashing algorithm
            let combinedValue = seed + value
            let hashedCombinedValue = digest(combinedValue).description + ""
            let hashedValue = digest(hashedCombinedValue) % 10000
            return Double(hashedValue) / 10000
        case 1:
            // Original biased hashing algorithm (keep for backwards compatibility)
            let combinedValue = value + seed
            let hashedValue = digest(combinedValue)
            return Double(hashedValue % 1000) / 1000
        default:
            // Unknown hash version
            return nil
        }
    }
    
    ///This is a helper method to evaluate `filters` for both feature flags and experiments.
    static func isFilteredOut(filters: [Filter], attributes: JSON) -> Bool {
        return filters.contains { filter in
            let hashValue = Utils.getHashAttribute(attr: filter.attribute, attributes: attributes).hashValue
            guard !hashValue.isEmpty else { return true }
            
            let hash = hash(seed: filter.seed, value: hashValue, version: filter.hashVersion)
            guard let hashValue = hash else { return true }
            
            return !filter.ranges.contains { range in
                return inRange(n: hashValue, range: range)
            }
        }
    }
    
    ///Determines if the user is part of a gradual feature rollout.
    static func isIncludedInRollout(attributes: JSON, seed: String, hashAttribute: String?, fallbackAttribute: String?, range: BucketRange?, coverage: Double?, hashVersion: Float?) -> Bool {
        if range == nil, coverage == nil {
            return true
        }
        
        if range == nil, coverage == 0 {
            return false
        }
        
        let hashValue = Utils.getHashAttribute(attr: hashAttribute, fallback: fallbackAttribute, attributes: attributes).hashValue
        guard !hashValue.isEmpty else { return false }
        
        let hash = Utils.hash(seed: seed, value: hashValue, version: hashVersion ?? 1)
        
        guard let hash = hash else { return false }
        
        if let range = range {
            return Utils.inRange(n: hash, range: range)
        } else if let coverage = coverage {
            // Half-open like `inRange`: a coverage of k/10000 includes exactly k hash buckets
            return hash < coverage
        } else {
            return true
        }
    }
    
    /// This checks if a userId is within an experiment namespace or not.
    static func inNamespace(userId: String, namespace: NameSpace) -> Bool {
        guard let hash = hash(seed: namespace.0, value: userId + "__", version: 1.0) else { return false }
        return inRange(n: hash, range: BucketRange(number1: namespace.1, number2: namespace.2))
    }
    
    /// Returns an array of floats with numVariations items that are all equal and sum to 1. For example, getEqualWeights(2) would return [0.5, 0.5].
    static func getEqualWeights(numVariations: Int) -> [Double] {
        if numVariations <= 0 { return [] }
        return Array(repeating: 1.0 / Double(numVariations), count: numVariations)
    }
    
    /// This converts and experiment's coverage and variation weights into an array of bucket ranges.
    static func getBucketRanges(numVariations: Int, coverage: Double, weights: [Double]?) -> [BucketRange] {
        var bucketRange: [BucketRange]
        
        var targetCoverage = coverage
        
        // Clamp the value of coverage to between 0 and 1 inclusive.
        if coverage < 0 { targetCoverage = 0 }
        if coverage > 1 { targetCoverage = 1 }
        
        // Default to equal weights if the weights don't match the number of variations.
        let equal = getEqualWeights(numVariations: numVariations)
        var targetWeights = weights ?? equal
        if targetWeights.count != numVariations {
            targetWeights = equal
        }
        
        // Default to equal weights if the sum is not equal 1 (or close enough when rounding errors are factored in):
        let weightsSum = targetWeights.sum()
        if weightsSum < 0.99 || weightsSum > 1.01 {
            targetWeights = equal
        }
        
        // Convert weights to ranges and return
        var cumulative: Double = 0
        
        bucketRange = targetWeights.map { weight in
            let start = cumulative
            cumulative += weight
            
            return BucketRange(number1: start, number2: start + (targetCoverage * weight))
        }
        
        return bucketRange
    }
    
    static func inRange(n: Double, range: BucketRange) -> Bool {
        return n >= range.number1 && n < range.number2
    }
    
    /// Choose Variation from List of ranges which matches particular number
    static func chooseVariation(n: Double, ranges: [BucketRange]) -> Int {
        for (index, range) in ranges.enumerated() {
            if inRange(n: n, range: range) {
                return index
            }
        }
        return -1
    }
    
    /// Convert JsonArray to NameSpace
    static func getGBNameSpace(namespace: [JSON]) -> NameSpace? {
        if namespace.count >= 3 {
            
            let title = namespace[0].string
            let start = namespace[1].double
            let end = namespace[2].double
            
            if let title = title, let start = start, let end = end {
                return NameSpace(title, start, end)
            }
            
        }
        return nil
    }
    
    /// Width each numeric version part is padded to, so string comparison orders them numerically.
    private static let versionPartWidth = 5

    /// Coerces a JSON value the same way the other SDKs do before padding it: numbers are stringified
    /// and anything that is not a string falls back to "0", so an absent, boolean or collection
    /// attribute compares as version "0" instead of failing the condition outright.
    static func paddedVersionString(input: JSON) -> String {
        switch input.type {
        case .number, .string:
            return paddedVersionString(input: input.stringValue)
        default:
            return paddedVersionString(input: "0")
        }
    }

    static func paddedVersionString(input: String) -> String {
        // An empty version string is "0", matching the `!input` guard in the JS reference. This lives
        // here rather than in the JSON overload because `JSON` is ExpressibleByStringLiteral: a bare
        // string literal binds to this overload, so the two entry points would otherwise disagree.
        let source = input.isEmpty ? "0" : input

        // Remove build info and leading `v` if any
        // Split version into parts (both core version numbers and pre-release tags)
        // "v1.2.3-rc.1+build123" -> ["1","2","3","rc","1"]
        // Build metadata starts at the first `+`. No regex here: `\+.*$` is quadratic on many `+`s then a newline.
        var scalars = Substring(source).unicodeScalars
        if scalars.first == "v" { scalars = scalars.dropFirst() }
        if let buildIndex = scalars.firstIndex(of: "+") { scalars = scalars[..<buildIndex] }
        var partArray = String(scalars).components(separatedBy: CharacterSet(charactersIn: ".-"))

        // If it's SemVer without a pre-release, add `~` to the end
        // ["1","0","0"] -> ["1","0","0","~"]
        // "~" is the largest ASCII character, so this will make "1.0.0" greater than "1.0.0-beta" for example
        if partArray.count == 3 {
            partArray.append("~")
        }

        // Left pad each numeric part with spaces so string comparisons will work ("9">"10", but " 9"<"10")
        // Parts already at least as long as the target width are left untouched, matching `padStart` elsewhere.
        // `isASCII` is deliberate: `isNumber` alone admits ½ and XII, which are not version numbers.
        return partArray.map({ part in
            let isNumeric = !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
            guard isNumeric else { return part }
            return String(repeating: " ", count: max(0, versionPartWidth - part.count)) + part
        }).joined(separator: "-")
    }
    
    static func convertJsonToDouble(from value: JSON?) -> Double? {
        if let doubleValue = value?.double {
            return doubleValue
        } else if let stringValue = value?.string {
            let doubleFromString = Double(stringValue)
            return doubleFromString
        }
        return nil
    }
    
    /// Hashes UTF-16 code units, like JS `charCodeAt`, so non-ASCII values match the other SDKs.
    static private func digest(_ string: String) -> UInt32 {
        return Common.fnv1a(Array(string.utf16), offsetBasis: Common.offsetBasis32, prime: Common.prime32)
    }
    
    /// Returns the value as a hash input, or nil when it can't identify a user.
    ///
    /// Only non-empty strings and finite, non-zero numbers qualify. Everything else (`0`, `""`,
    /// booleans, null, arrays, objects) counts as missing, as in the JS SDK. Numbers are formatted
    /// like JS `String()`, so `1.0` hashes as `"1"`.
    static func hashableValue(_ value: JSON) -> String? {
        switch value.type {
        case .string:
            let string = value.stringValue
            return string.isEmpty ? nil : string
        case .number:
            let number = value.doubleValue
            guard number != 0, number.isFinite else { return nil }
            return value.stringValue
        default:
            return nil
        }
    }

    /// Deep equality that, unlike JSON's `==` on objects and arrays, tells a bool from a number:
    /// SwiftyJSON compares those through `NSDictionary` / `NSArray`, where `true == 1`, so
    /// `["beta": 1]` and `["beta": true]` compare equal. Top-level scalars are fine with `==`,
    /// which checks the type first; this applies the same rule all the way down.
    ///
    /// Strings and object keys are compared by UTF-16 code units, as hashing and the condition
    /// operators compare them: Swift's `==` takes "\u{E9}" and "e\u{301}" as one string, but they
    /// hash differently, so a change between the two forms is a change.
    ///
    /// Values must be JSON-representable. One that isn't (a `Date`, any other object) is
    /// `.unknown`, which keeps no value to compare, so it never equals anything.
    static func sameJSON(_ a: JSON, _ b: JSON) -> Bool {
        guard a.type == b.type else { return false }
        switch a.type {
        case .dictionary:
            let left = a.dictionaryValue, right = b.dictionaryValue
            guard left.count == right.count else { return false }
            // `right[key]` would also find a key in the other normalization form.
            let rightKeys = Set(right.keys.map { Array($0.utf16) })
            return left.allSatisfy { key, value in
                rightKeys.contains(Array(key.utf16)) && (right[key].map { sameJSON(value, $0) } ?? false)
            }
        case .array:
            let left = a.arrayValue, right = b.arrayValue
            return left.count == right.count && zip(left, right).allSatisfy { sameJSON($0, $1) }
        case .string:
            return Common.sameCodeUnits(a.stringValue, b.stringValue)
        default:
            return a == b
        }
    }
    
    ///Returns tuple out of 2 elements: the attribute itself an its hash value
    static func getHashAttribute(attr: String?, fallback: String? = nil, attributes: JSON) -> (hashAttribute: String, hashValue: String) {
        var hashAttribute = attr ?? "id"
        var hashValue = hashableValue(attributes[hashAttribute]) ?? ""
        
        // if no match, try fallback
        if hashValue.isEmpty, let fallback = fallback, let fallbackValue = hashableValue(attributes[fallback]) {
            hashValue = fallbackValue
            hashAttribute = fallback
        }
        
        return (hashAttribute, hashValue)
    }
    
    // Returns assignments for StickyAssignmentsDocuments
    static func getStickyBucketAssignments(
        context: EvalContext,
        expHashAttribute: String?,
        expFallbackAttribute: String? = nil
    ) -> [String: String] {
        
        guard let stickyBucketAssignmentDocs = context.userContext.stickyBucketAssignmentDocs else {
            return [:]
        }
        
        let (hashAttribute, hashValue) = getHashAttribute(
            attr: expHashAttribute,
            fallback: nil,
            attributes: context.userContext.attributes
        )
        
        let hashKey = "\(hashAttribute)||\(hashValue)"
        
        let (fallbackAttribute, fallbackValue) = getHashAttribute(
            attr: expFallbackAttribute,
            fallback: nil,
            attributes: context.userContext.attributes
        )
        
        let fallbackKey = fallbackValue.isEmpty ? nil : "\(fallbackAttribute)||\(fallbackValue)"
        
        var mergedAssignments: [String: String] = [:]
        
        if let fallbackKey = fallbackKey, let fallbackAssignments = stickyBucketAssignmentDocs[fallbackKey] {
            mergedAssignments.merge(fallbackAssignments.assignments) { (_, new) in new }
        }
        
        if let hashAssignments = stickyBucketAssignmentDocs[hashKey] {
            mergedAssignments.merge(hashAssignments.assignments) { (_, new) in new }
        }
        
        return mergedAssignments
    }
    
    // Update sticky bucketing configuration
    static func refreshStickyBuckets(stickyBucketService: StickyBucketServiceProtocol,
                                     context: EvalContext,
                                     attributes: JSON,
                                     data: FeaturesDataModel?,
                                     completion: @escaping ([String: StickyAssignmentsDocument]?) -> Void) {
        let allAttributes = getStickyBucketAttributes(
                context: context, attributes: attributes, data: data
            )
        
        stickyBucketService.getAllAssignments(attributes: allAttributes) { docs, _ in
                completion(docs)
        }
    }
    
    // Returns hash value for every attribute
    static func getStickyBucketAttributes(context: EvalContext, attributes: JSON, data: FeaturesDataModel?) -> [String: String] {
        
        var attributesResult: [String: String] = [:]
        let stickyBucketIdentifierAttributes = deriveStickyBucketIdentifierAttributes(context: context, data: data)
        
        stickyBucketIdentifierAttributes.forEach { attr in
            let hashValue = Utils.getHashAttribute(attr: attr, attributes: attributes)
            attributesResult[attr] = hashValue.hashValue
        }
        return attributesResult
    }
    
    // Returns fallback attributes for features that have variations
    static func deriveStickyBucketIdentifierAttributes(context: EvalContext, data: FeaturesDataModel?) -> [String] {
        
        var attributes: Set<String> = []
        
        let features = data?.features ?? context.globalContext.features
        let experiments = data?.experiments ?? context.globalContext.experiments
        
        features.keys.forEach({ id in
            let feature = features[id]
            if let rules = feature?.rules {
                for rule in rules {
                    // A contextual bandit rule carries its variations under contextualVariations, so
                    // checking `variations` alone would leave its hash and fallback attributes
                    // unregistered and the sticky bucket service would never be asked for that
                    // experiment's assignment documents.
                    if rule.variations != nil || rule.contextualVariations != nil {
                        attributes.insert(rule.hashAttribute ?? "id")
                        if let fallbackAttribute = rule.fallbackAttribute {
                            attributes.insert(fallbackAttribute)
                        }
                    }
                }
            }
        })
        experiments?.forEach({ experiment in
            attributes.insert(experiment.hashAttribute ?? "id")
            if let fallbackAttribute = experiment.fallbackAttribute {
                attributes.insert(fallbackAttribute)
            }
        })
        
        return Array(attributes)
    }
    
    // Get variation of sticky bucketing to use specific functionality
    static func getStickyBucketVariation(
        context: EvalContext,
        experimentKey: String,
        experimentBucketVersion: Int = 0,
        minExperimentBucketVersion: Int = 0,
        meta: [VariationMeta] = [],
        expFallBackAttribute: String? = nil,
        expHashAttribute: String? = "id"
    ) -> (variation: Int, versionIsBlocked: Bool?) {
        
        let id = getStickyBucketExperimentKey(experimentKey, experimentBucketVersion)
        let assignments = getStickyBucketAssignments(
            context: context,
            expHashAttribute: expHashAttribute,
            expFallbackAttribute: expFallBackAttribute
        )
        
        if minExperimentBucketVersion > 0 {
            for version in 0..<minExperimentBucketVersion {
                let blockedKey = getStickyBucketExperimentKey(experimentKey, version)
                if let _ = assignments[blockedKey] {
                    return (variation: -1, versionIsBlocked: true)
                }
            }
        }
        guard let variationKey = assignments[id] else {
            return (variation: -1, versionIsBlocked: nil)
        }
        guard let variation = meta.firstIndex(where: { $0.key == variationKey }) else {
            // invalid assignment, treat as "no assignment found"
            return (variation: -1, versionIsBlocked: nil)
        }
        
        return (variation: variation, versionIsBlocked: nil)
    }
    
    // Get experiment key that is going to use sticky bucketing
    static func getStickyBucketExperimentKey(_ experimentKey: String, _ experimentBucketVersion: Int = 0) -> String {
        return  "\(experimentKey)__\(experimentBucketVersion)" //`${experimentKey}__${experimentBucketVersion}`;
    }
    
    // Create assignment document
    static func generateStickyBucketAssignmentDoc(context: EvalContext, attributeName: String,
                                                  attributeValue: String,
                                                  assignments: [String: String]) -> (key: String, doc: StickyAssignmentsDocument, changed: Bool) {
        let key = "\(attributeName)||\(attributeValue)"
        let existingAssignments: [String: String] = (context.userContext.stickyBucketAssignmentDocs?[key]?.assignments) ?? [:]
        var newAssignments = existingAssignments
        assignments.forEach { newAssignments[$0] = $1 }
        
        let changed = NSDictionary(dictionary: existingAssignments).isEqual(to: newAssignments) == false
        
        return (
            key: key,
            doc: StickyAssignmentsDocument(
                attributeName: attributeName,
                attributeValue: attributeValue,
                assignments: newAssignments
            ),
            changed: changed
        )
    }
    
    static func parseQueryString(_ queryString: String?) -> [String: String] {
        var map: [String: String] = [:]
        
        guard let queryString = queryString, !queryString.isEmpty else {
            return map
        }
        
        let params = queryString.split(separator: "&")
        for param in params {
            let keyValuePair = param.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            
            guard let name = keyValuePair.first?.removingPercentEncoding,
                  !name.isEmpty else {
                continue
            }
            
            let value = keyValuePair.count > 1
            ? keyValuePair[1].removingPercentEncoding ?? ""
            : ""
            
            map[name] = value
        }
        
        return map
    }
    
    static func getQueryStringOverride(id: String, url: URL, numberOfVariations: Int) -> Int? {
        let queryMap = parseQueryString(url.query)
        
        guard let possibleValue = queryMap[id] else {
            return nil
        }
        
        if let variationValue = Int(possibleValue),
           variationValue >= 0 && variationValue < numberOfVariations {
            return variationValue
        } else {
            return nil
        }
    }
    
    static func getQueryStringOverride(id: String, urlString: String?, numberOfVariations: Int) -> Int? {
        guard let urlString = urlString, !urlString.isEmpty else {
            return nil
        }
        
        guard let url = URL(string: urlString) else {
            return nil
        }
        
        return getQueryStringOverride(id: id, url: url, numberOfVariations: numberOfVariations)
    }
    
    /// Creates an EvalContext from a Context object.
    /// 
    /// - Deprecated: This method is deprecated. Use `ContextManager.getEvalContext()` instead.
    ///   The logic has been moved to `ContextManager.buildEvalContext()` for better encapsulation.
    ///   This method is kept for backward compatibility with existing tests.
    /// 
    /// - Parameter context: The Context object to create EvalContext from
    /// - Returns: A new EvalContext instance
    @available(*, deprecated, message: "Use ContextManager.getEvalContext() instead. This method is kept for backward compatibility with tests.")
    static func initializeEvalContext(context: Context) -> EvalContext {
        let options = ClientOptions(isEnabled: context.isEnabled,
                                    stickyBucketAssignmentDocs: context.stickyBucketAssignmentDocs,
                                    stickyBucketIdentifierAttributes: context.stickyBucketIdentifierAttributes,
                                    stickyBucketService: context.stickyBucketService,
                                    isQaMode: context.isQaMode,
                                    url: context.url,
                                    trackingClosure: context.trackingClosure)
        
        let globalContext = GlobalContext(features: context.features,
                                          savedGroups: context.savedGroups,
                                          contextualBandits: context.contextualBandits)
        
        // should create manual force features
            let userContext = UserContext(attributes: context.attributes, stickyBucketAssignmentDocs: context.stickyBucketAssignmentDocs, forcedVariations: context.forcedVariations, forcedFeatureValues: context.forcedFeatureValues)
        
        let evalContext = EvalContext(globalContext: globalContext, userContext: userContext, stackContext: StackContext(), options: options)
        return evalContext
    }
    
    /// Propagates sticky bucket assignments from child evaluation context to parent context
    static func propagateStickyAssignments(from childContext: EvalContext, to parentContext: EvalContext) {
        guard let childAssignments = childContext.userContext.stickyBucketAssignmentDocs,
              !childAssignments.isEmpty else { return }
        
        if parentContext.userContext.stickyBucketAssignmentDocs == nil {
            parentContext.userContext.stickyBucketAssignmentDocs = [:]
        }
        
        for (key, childDoc) in childAssignments {
            if let existingDoc = parentContext.userContext.stickyBucketAssignmentDocs?[key] {
                let mergedAssignments = existingDoc.assignments.merging(childDoc.assignments) { _, new in new }
                let mergedDoc = StickyAssignmentsDocument(
                    attributeName: childDoc.attributeName,
                    attributeValue: childDoc.attributeValue,
                    assignments: mergedAssignments
                )
                parentContext.userContext.stickyBucketAssignmentDocs?[key] = mergedDoc
            } else {
                parentContext.userContext.stickyBucketAssignmentDocs?[key] = childDoc
            }
        }
    }
}
