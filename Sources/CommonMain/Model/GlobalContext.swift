import Foundation

@objc public class GlobalContext: NSObject {
    var features: Features
    public var experiments: [Experiment]?
    public var savedGroups: JSON?
    /// Contextual bandit definitions from the feature payload, keyed by bandit ref. Read during
    /// evaluation to resolve contextual bandit feature rules. May be `nil` or empty.
    public var contextualBandits: JSON?

    init(
        features: Features = [:],
        experiments: [Experiment]? = nil,
        savedGroups: JSON? = nil,
        contextualBandits: JSON? = nil
    ) {
        self.features = features
        self.experiments = experiments
        self.savedGroups = savedGroups
        self.contextualBandits = contextualBandits
    }
}

@objc public class ClientOptions: NSObject {
    /// Switch to globally disable all experiments. Default true.
    public let isEnabled: Bool
    /// If true, random assignment is disabled and only explicitly forced variations are used.
    public let isQaMode: Bool
    /// A function that takes experiment and result as arguments.
    public let trackingClosure: (Experiment, ExperimentResult) -> Void
    /// Sticky bucketing is enabled if stickyBucketService is available
    public let stickyBucketService: StickyBucketServiceProtocol?
    /// Stick bucketing specific configurations for specific keys
    public var stickyBucketAssignmentDocs: [String: StickyAssignmentsDocument]?
    /// Features that uses sticky bucketing
    public var stickyBucketIdentifierAttributes: [String]?
    /// Registry that dispatches events to all registered plugins.
    public let pluginRegistry: PluginRegistry
    /// The SDK instance's exposure history, gating both the tracking closure and the registry.
    /// Passed in by reference so it survives the context being rebuilt on every attribute change.
    /// Required, with no default: a fresh one per context re-reports every exposure on every
    /// evaluation, so each construction site has to say whose history it is.
    let experimentHelper: ExperimentHelper
    /// Notifies `subscribe` listeners about an experiment a feature rule ran.
    ///
    /// Evaluators are stateless and know nothing about the SDK, so this travels with the context
    /// the same way `trackingClosure` and `pluginRegistry` do. Internal: it is the SDK's own
    /// plumbing, not an option, and an app that set it would bypass the change filter and the
    /// replay record.
    let experimentRunCallback: (Experiment, ExperimentResult) -> Void

    public var url: String?

    init(isEnabled: Bool,
         stickyBucketAssignmentDocs:  [String: StickyAssignmentsDocument]? = nil,
         stickyBucketIdentifierAttributes: [String]? = nil,
         stickyBucketService: StickyBucketServiceProtocol? = nil,
         isQaMode: Bool,
         url: String? = nil,
         trackingClosure: @escaping (Experiment, ExperimentResult) -> Void,
         pluginRegistry: PluginRegistry = .empty,
         experimentHelper: ExperimentHelper,
         experimentRunCallback: @escaping (Experiment, ExperimentResult) -> Void = { _, _ in }) {
        self.isEnabled = isEnabled
        self.stickyBucketAssignmentDocs = stickyBucketAssignmentDocs
        self.stickyBucketIdentifierAttributes = stickyBucketIdentifierAttributes
        self.stickyBucketService = stickyBucketService
        self.isQaMode = isQaMode
        self.trackingClosure = trackingClosure
        self.pluginRegistry = pluginRegistry
        self.experimentHelper = experimentHelper
        self.experimentRunCallback = experimentRunCallback
        self.url = url
    }
}

@objc public class UserContext: NSObject {
    public var attributes: JSON
    public var stickyBucketAssignmentDocs: [String: StickyAssignmentsDocument]?
    public var forcedVariations: JSON?
    public var forcedFeatureValues: JSON?

    init(attributes: JSON, stickyBucketAssignmentDocs: [String : StickyAssignmentsDocument]? = nil, forcedVariations: JSON? = nil, forcedFeatureValues: JSON? = nil) {
        self.attributes = attributes
        self.stickyBucketAssignmentDocs = stickyBucketAssignmentDocs
        self.forcedVariations = forcedVariations
        self.forcedFeatureValues = forcedFeatureValues
    }
}

@objc public class StackContext: NSObject {
    public var id: String?
    public var evaluatedFeatures: Set<String>

    init(id: String? = nil, evaluatedFeatures: Set<String> = []) {
        self.id = id
        self.evaluatedFeatures = evaluatedFeatures
    }
}

@objc public class EvalContext : NSObject {
    public var globalContext: GlobalContext
    public var userContext: UserContext
    public var stackContext: StackContext
    public var options: ClientOptions

    init(globalContext: GlobalContext, userContext: UserContext, stackContext: StackContext, options: ClientOptions) {
        self.globalContext = globalContext
        self.userContext = userContext
        self.stackContext = stackContext
        self.options = options
    }
}
