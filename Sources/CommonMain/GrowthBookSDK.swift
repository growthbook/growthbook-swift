import Foundation

/// GrowthBookBuilder - Root Class for SDK Initializers for GrowthBook SDK
protocol GrowthBookProtocol: AnyObject {
    var growthBookBuilderModel: GrowthBookModel { get set }

    func setForcedVariations(forcedVariations: [String: Int]) -> GrowthBookBuilder
    func setQAMode(isEnabled: Bool) -> GrowthBookBuilder
    func setEnabled(isEnabled: Bool) -> GrowthBookBuilder
    func initializer() -> GrowthBookSDK
}

/// GrowthBookBuilder - inItializer for GrowthBook SDK for Apps
/// - HostURL - Server URL
/// - EncryptionKey - Key for decrypting encrypted feature from API
/// - UserAttributes - User Attributes
/// - Tracking Closure - Track Events for Experiments
@objc public class GrowthBookBuilder: NSObject, GrowthBookProtocol {
    var growthBookBuilderModel: GrowthBookModel

    private var refreshHandler: CacheRefreshHandler?
    private var networkDispatcher: NetworkProtocol = CoreNetworkClient()
    private var cachingManager: CachingLayer
    private var ttlSeconds: Int

    @nonobjc public init(
        growthBookBuilderModel: GrowthBookModel,
        networkDispatcher: NetworkProtocol,
        ttlSeconds: Int = 60,
        cachingManager: CachingLayer,
        refreshHandler: CacheRefreshHandler? = nil) {

        self.growthBookBuilderModel = growthBookBuilderModel
        self.refreshHandler = refreshHandler
        self.networkDispatcher = networkDispatcher
        self.cachingManager = cachingManager
        self.ttlSeconds = ttlSeconds

        super.init()
    }

    @nonobjc public convenience init(
        growthBookBuilderModel: GrowthBookModel,
        apiRequestHeaders: [String: String] = [:],
        streamingHostRequestHeaders: [String: String] = [:],
        ttlSeconds: Int = 60,
        refreshHandler: CacheRefreshHandler? = nil,
        cachingManager: CachingLayer) {

        let networkDispatcher = CoreNetworkClient(
            apiRequestHeaders: apiRequestHeaders,
            streamingHostRequestHeaders: streamingHostRequestHeaders
        )
        self.init(
            growthBookBuilderModel: growthBookBuilderModel,
            networkDispatcher: networkDispatcher,
            ttlSeconds: ttlSeconds,
            cachingManager: cachingManager,
            refreshHandler: refreshHandler
        )
    }

    @objc public init(
        apiHost: String? = nil,
        clientKey: String? = nil,
        encryptionKey: String? = nil,
        attributes: [String: Any],
        features: Data? = nil,
        trackingCallback: @escaping TrackingCallback,
        refreshHandler: CacheRefreshHandler? = nil,
        backgroundSync: Bool = false,
        remoteEval: Bool = false,
        ttlSeconds: Int = 60,
        apiRequestHeaders: [String: String]? = nil,
        streamingHostRequestHeaders: [String: String]? = nil) {

            growthBookBuilderModel = GrowthBookModel(
                apiHost: apiHost,
                clientKey: clientKey,
                encryptionKey: encryptionKey,
                features: features,
                attributes: JSON(attributes),
                trackingClosure: trackingCallback,
                backgroundSync: backgroundSync,
                remoteEval: remoteEval,
                apiRequestHeaders: apiRequestHeaders,
                streamingHostRequestHeaders: streamingHostRequestHeaders
            )
            self.refreshHandler = refreshHandler
            self.networkDispatcher = CoreNetworkClient(
                apiRequestHeaders: apiRequestHeaders ?? [:],
                streamingHostRequestHeaders: streamingHostRequestHeaders ?? [:]
            )
            self.cachingManager = CachingManager(apiKey: clientKey)
            self.ttlSeconds = ttlSeconds
        }


    @objc public init(
        features: Data,
        attributes: [String: Any],
        trackingCallback: @escaping TrackingCallback,
        refreshHandler: CacheRefreshHandler? = nil,
        backgroundSync: Bool,
        remoteEval: Bool = false,
        ttlSeconds: Int = 60,
        apiRequestHeaders: [String: String]? = nil,
        streamingHostRequestHeaders: [String: String]? = nil) {

            growthBookBuilderModel = GrowthBookModel(
                features: features,
                attributes: JSON(attributes),
                trackingClosure: trackingCallback,
                backgroundSync: backgroundSync,
                remoteEval: remoteEval,
                apiRequestHeaders: apiRequestHeaders,
                streamingHostRequestHeaders: streamingHostRequestHeaders
            )

            self.refreshHandler = refreshHandler
            self.networkDispatcher = CoreNetworkClient(
                apiRequestHeaders: apiRequestHeaders ?? [:],
                streamingHostRequestHeaders: streamingHostRequestHeaders ?? [:]
            )
            self.cachingManager = CachingManager()
            self.ttlSeconds = ttlSeconds
        }


    init(
        apiHost: String,
        clientKey: String,
        encryptionKey: String? = nil,
        attributes: JSON,
        trackingCallback: @escaping TrackingCallback,
        refreshHandler: CacheRefreshHandler?,
        backgroundSync: Bool,
        remoteEval: Bool = false,
        ttlSeconds: Int = 60,
        apiRequestHeaders: [String: String]? = nil,
        streamingHostRequestHeaders: [String: String]? = nil
    ) {
        growthBookBuilderModel = GrowthBookModel(
            apiHost: apiHost,
            clientKey: clientKey,
            encryptionKey: encryptionKey,
            attributes: JSON(attributes),
            trackingClosure: trackingCallback,
            backgroundSync: backgroundSync,
            remoteEval: remoteEval,
            apiRequestHeaders: apiRequestHeaders,
            streamingHostRequestHeaders: streamingHostRequestHeaders
        )
        self.refreshHandler = refreshHandler
        self.networkDispatcher = CoreNetworkClient(
            apiRequestHeaders: apiRequestHeaders ?? [:],
            streamingHostRequestHeaders: streamingHostRequestHeaders ?? [:]
        )
        self.cachingManager = CachingManager(apiKey: clientKey)
        self.ttlSeconds = ttlSeconds
    }

    /// Set Refresh Handler - Will be called when cache is refreshed
    /// - Parameter refreshHandler: CacheRefreshHandler
    /// - Returns: GrowthBookBuilder
    @objc public func setRefreshHandler(refreshHandler: @escaping CacheRefreshHandler) -> GrowthBookBuilder {
        self.refreshHandler = refreshHandler
        return self
    }

    /// Set Network Client - Network Client for Making API Calls
    /// - Parameter networkDispatcher: NetworkProtocol
    /// - Returns: GrowthBookBuilder
    @objc public func setNetworkDispatcher(networkDispatcher: NetworkProtocol) -> GrowthBookBuilder {
        self.networkDispatcher = networkDispatcher
        return self
    }

    /// Sets the service instance responsible for handling sticky bucketing operations.
    /// - Parameter stickyBucketService: StickyBucketServiceProtocol
    /// - Returns: GrowthBookBuilder
    @objc public func setCachingManager(cachingManager: CachingLayer) -> GrowthBookBuilder {
        self.cachingManager = cachingManager
        return self
    }

    @objc public func setStickyBucketService(stickyBucketService: StickyBucketServiceProtocol? = StickyBucketService()) -> GrowthBookBuilder {
        growthBookBuilderModel.stickyBucketService = stickyBucketService
        return self
    }

    /// Set log level for SDK Logger. By default log level is set to `info`
    /// - Parameter level: LoggerLevel
    /// - Returns: GrowthBookBuilder
    @objc public func setLogLevel(_ level: LoggerLevel) -> GrowthBookBuilder {
        growthBookBuilderModel.logLevel = GBLogger.getLoggingLevel(from: level)
        return self
    }

    /// Forces specific experiments to use designated variations
    /// - Parameter forcedVariations: [String: Int]
    /// - Returns: GrowthBookBuilder
    @objc public func setForcedVariations(forcedVariations: [String: Int]) -> GrowthBookBuilder {
        growthBookBuilderModel.forcedVariations = JSON(forcedVariations)
        return self
    }
    /// If qaMode is true, experiments return immediately (not in experiment, variationId 0)
    /// - Parameter isEnabled: Bool
    /// - Returns: GrowthBookBuilder
    @objc public func setQAMode(isEnabled: Bool) -> GrowthBookBuilder {
        growthBookBuilderModel.isQaMode = isEnabled
        return self
    }

    /// If isEnabled is false, return immediately (not in experiment, variationId 0)
    /// - Parameter isEnabled: Bool
    /// - Returns: GrowthBookBuilder
    @objc public func setEnabled(isEnabled: Bool) -> GrowthBookBuilder {
        growthBookBuilderModel.isEnabled = isEnabled
        return self
    }

    /// When true, features fetched remotely are cached but not applied to the running SDK.
    /// The updated payload is picked up automatically on next SDK initialization (app restart).
    ///
    /// - Note: When used together with `backgroundSync: true`, the SSE stream stays open and
    ///   keeps the on-disk cache warm for the next session. This is correct behaviour, but it
    ///   maintains an open connection whose sole effect during the current session is writing
    ///   to disk. Only enable backgroundSync alongside stableSession if you explicitly need
    ///   the cache to stay fresh between cold starts.
    /// - Parameter value: Bool
    /// - Returns: GrowthBookBuilder
    @objc public func setStableSession(_ value: Bool) -> GrowthBookBuilder {
        growthBookBuilderModel.stableSession = value
        return self
    }

    /// Sets the system directory path used for system-level cache storage.
    /// - Parameter systemDirectory: CacheDirectory
    /// - Returns: GrowthBookBuilder
    @objc public func setSystemCacheDirectory(_ systemDirectory: CacheDirectory) -> GrowthBookBuilder {
        cachingManager.setSystemCacheDirectory(systemDirectory)
        return self
    }

    /// Sets the custom directory path for\ cache storage.
    /// - Parameter customDirectory: String
    /// - Returns: GrowthBookBuilder
    @objc public func setCustomCacheDirectory(_ customDirectory: String) -> GrowthBookBuilder {
        cachingManager.setCustomCachePath(customDirectory)
        return self
    }

    /// Initialize the SDK with all previously set parameters and methods.
    /// - Returns: GrowthBookSDK
    @objc public func setStreamingHost(streamingHost: String) -> GrowthBookBuilder {
        growthBookBuilderModel.streamingHost = streamingHost
        return self
    }

    @objc public func setForcedFeatures(forcedFeatures: [String: Any]) -> GrowthBookBuilder {
        growthBookBuilderModel.forcedFeatureValues = JSON(forcedFeatures)
        return self
    }

    /// Sets the remote saved groups the user is in, resolved by the app. See
    /// `GrowthBookSDK.setRemoteGroupIds(_:)`; leave unset while they are unresolved.
    /// - Parameter remoteGroupIds: [String]
    /// - Returns: GrowthBookBuilder
    @objc public func setRemoteGroupIds(_ remoteGroupIds: [String]) -> GrowthBookBuilder {
        growthBookBuilderModel.remoteGroupIds = remoteGroupIds
        return self
    }

    /// Registers a plugin that will receive experiment and feature evaluation events.
    /// - Parameter plugin: Any object conforming to `GrowthBookPlugin`.
    /// - Returns: GrowthBookBuilder
    public func addPlugin(_ plugin: GrowthBookPlugin) -> GrowthBookBuilder {
        growthBookBuilderModel.plugins.append(plugin)
        return self
    }

    /// Registers the built-in tracking plugin. The Objective-C entry point to `addPlugin`.
    ///
    /// `GrowthBookPlugin` carries `JSON` and the SDK's Swift model types, none of which are
    /// representable in Objective-C, so the protocol itself cannot cross the bridge. Exposing the
    /// built-in plugin covers what an Objective-C app actually needs; a custom plugin still has to
    /// be written in Swift.
    @objc public func addTrackingPlugin(_ plugin: GrowthBookTrackingPlugin) -> GrowthBookBuilder {
        growthBookBuilderModel.plugins.append(plugin)
        return self
    }

    @objc public func initializer() -> GrowthBookSDK {
        let globalConfig = GlobalConfig(
            apiHost: growthBookBuilderModel.apiHost,
            clientKey: growthBookBuilderModel.clientKey,
            encryptionKey: growthBookBuilderModel.encryptionKey,
            isEnabled: growthBookBuilderModel.isEnabled,
            isQaMode: growthBookBuilderModel.isQaMode,
            backgroundSync: growthBookBuilderModel.backgroundSync,
            stableSession: growthBookBuilderModel.stableSession,
            remoteEval: growthBookBuilderModel.remoteEval,
            trackingClosure: growthBookBuilderModel.trackingClosure,
            stickyBucketService: growthBookBuilderModel.stickyBucketService,
            plugins: growthBookBuilderModel.plugins
        )

        // TODO: extract parsePreloadedFeatures() and resolveInitialFeatures() helpers to
        // reduce the length of initializer() — tracked for a follow-up refactoring PR.

        // Parse features from Data if available.
        // hasPreloadedPayload is set to true only on successful parse — an
        // unrecognised or corrupted payload must not suppress the fallback network fetch.
        var initialFeatures: Features = [:]
        var hasPreloadedPayload = false
        // Contextual bandit definitions travel in the same envelope as the features. They are
        // applied independently of hasPreloadedPayload: a payload can legitimately carry bandits
        // while the features themselves come from cache or network.
        var initialContextualBandits: JSON? = nil
        // Saved groups travel in the same envelope as the features and must reach evaluation:
        // without them every `$inGroup` resolves against an empty group and, worse, every
        // `$notInGroup` matches, so a rule meant to exclude a group would apply to everyone.
        // Applied independently of hasPreloadedPayload — a payload can carry saved groups while
        // the features themselves come from cache or network.
        var initialSavedGroups: JSON? = nil
        // initialSavedGroups and initialContextualBandits as their caches store them, written with
        // the features below
        var savedGroupsCacheContent: Data? = nil
        var contextualBanditsCacheContent: Data? = nil
        // Whether the payload carries a section that couldn't be decrypted. Its cache is left as it
        // is rather than cleared, and stableSession doesn't lock the session without it.
        var savedGroupsUnreadable = false
        var contextualBanditsUnreadable = false

        if let featuresData = growthBookBuilderModel.features {
            let decoder = JSONDecoder()
            // Try to decode as FeaturesDataModel first (API format).
            // Guard requires at least one known envelope field to be non-nil: because every field on
            // FeaturesDataModel is Optional, the decoder accepts any JSON object and always succeeds,
            // so without this check the else-if fallback for raw-map payloads is unreachable.
            if let featuresModel = try? decoder.decode(FeaturesDataModel.self, from: featuresData),
               featuresModel.features != nil || featuresModel.encryptedFeatures != nil {
                initialContextualBandits = parsePreloadedContextualBandits(
                    from: featuresModel,
                    encryptionKey: growthBookBuilderModel.encryptionKey
                )
                initialSavedGroups = parsePreloadedSavedGroups(
                    from: featuresModel,
                    encryptionKey: growthBookBuilderModel.encryptionKey
                )
                savedGroupsUnreadable = initialSavedGroups == nil
                    && !(featuresModel.encryptedSavedGroups ?? "").isEmpty
                contextualBanditsUnreadable = initialContextualBandits == nil
                    && !(featuresModel.encryptedContextualBandits ?? "").isEmpty
                if let contextualBandits = initialContextualBandits {
                    if let encrypted = featuresModel.encryptedContextualBandits, !encrypted.isEmpty {
                        contextualBanditsCacheContent = encrypted.data(using: .utf8)
                    } else {
                        contextualBanditsCacheContent = try? JSONEncoder().encode(contextualBandits)
                    }
                }
                if let savedGroups = initialSavedGroups {
                    // The encrypted string for an encrypted payload, JSON otherwise
                    if let encrypted = featuresModel.encryptedSavedGroups, !encrypted.isEmpty {
                        savedGroupsCacheContent = encrypted.data(using: .utf8)
                    } else {
                        savedGroupsCacheContent = try? JSONEncoder().encode(savedGroups)
                    }
                }
                // encryptedFeatures wins, as on the network path: an encrypted API payload also
                // carries an empty `features` object, which would otherwise load no features.
                if let encryptedString = featuresModel.encryptedFeatures, !encryptedString.isEmpty {
                    // Decrypt inline so the SDK can serve features without a network round-trip
                    if let encryptionKey = growthBookBuilderModel.encryptionKey, !encryptionKey.isEmpty,
                       let features = Crypto().getFeaturesFromEncryptedFeatures(
                        encryptedString: encryptedString,
                        encryptionKey: encryptionKey
                       ) {
                        initialFeatures = features
                        hasPreloadedPayload = true
                    }
                    // No key or decrypt failed → hasPreloadedPayload stays false → fallback fetch fires
                } else if let features = featuresModel.features {
                    initialFeatures = features
                    hasPreloadedPayload = true
                }
            } else if let features = try? decoder.decode(Features.self, from: featuresData) {
                // Fallback: try to decode directly as Features dictionary
                initialFeatures = features
                hasPreloadedPayload = true
            }
            // All decode attempts failed → hasPreloadedPayload stays false → fallback fetch fires
        }

        // In stableSession mode, an empty parsed payload is an invalid config — the session
        // would be locked with no features. Log a warning and fall back to the normal
        // cache/network fetch path so the session gets properly established.
        if globalConfig.stableSession && hasPreloadedPayload && initialFeatures.isEmpty {
            logger.warning("stableSession is enabled but the provided features payload parsed to an empty set. " +
                           "The SDK will operate without features until the first network fetch completes. " +
                           "Falling back to network fetch.")
            hasPreloadedPayload = false
        }

        let evaluationData = EvaluationData(
            streamingHost: growthBookBuilderModel.streamingHost,
            attributes: growthBookBuilderModel.attributes,
            forcedVariations: growthBookBuilderModel.forcedVariations,
            stickyBucketAssignmentDocs: nil,
            stickyBucketIdentifierAttributes: nil,
            features: initialFeatures,
            savedGroups: initialSavedGroups,
            contextualBandits: initialContextualBandits,
            url: nil,
            forcedFeatureValues: growthBookBuilderModel.forcedFeatureValues,
            remoteGroupIds: growthBookBuilderModel.remoteGroupIds
        )

        let contextManager = ContextManager(globalConfig: globalConfig, evalData: evaluationData)

        if let clientKey = growthBookBuilderModel.clientKey {
            cachingManager.setCacheKey(clientKey)
        }

        // Write the *parsed* features (Features dict format) to cache, not the raw API
        // envelope. fetchCachedFeatures() decodes the cache as Features ([String: Feature]),
        // so writing the raw FeaturesDataModel envelope would produce junk on decode and
        // silently overwrite the live feature set the next time refreshCache() is called.
        // Note: when hasPreloadedPayload was reset to false above (stableSession + empty payload),
        // this block is intentionally skipped. The fallback network fetch will write to cache
        // on its first successful response.
        if hasPreloadedPayload && !initialFeatures.isEmpty,
           let featureData = try? JSONEncoder().encode(initialFeatures) {
            cachingManager.saveContent(fileName: Constants.featureCache, content: featureData)
            // Cache the saved groups and bandits with the features they belong to, or clear them
            // when the payload has none: a later launch that reads the features from cache would
            // otherwise evaluate them with an earlier payload's groups and bandits, or without
            // them. Stored as the network path stores them, which is the form
            // fetchCachedFeatures() reads back. A section that failed to decrypt is left alone, as
            // on the network path; one that failed to encode is cleared.
            if let savedGroupsCacheContent {
                cachingManager.saveContent(fileName: Constants.savedGroupsCache, content: savedGroupsCacheContent)
            } else if !savedGroupsUnreadable {
                cachingManager.saveContent(fileName: Constants.savedGroupsCache, content: Data())
            }
            if let contextualBanditsCacheContent {
                cachingManager.saveContent(fileName: Constants.contextualBanditsCache, content: contextualBanditsCacheContent)
            } else if !contextualBanditsUnreadable {
                cachingManager.saveContent(fileName: Constants.contextualBanditsCache, content: Data())
            }
        }

        // Pass the parsed features when the caller supplied a valid, non-empty payload,
        // so GrowthBookSDK.init() skips the automatic refreshCache() call.
        // nil means "no payload provided (or invalid/empty) — fall back to cache/network."
        let preloadedFeatures: Features? = hasPreloadedPayload ? initialFeatures : nil
        return GrowthBookSDK(contextManager: contextManager, refreshHandler: refreshHandler, logLevel: growthBookBuilderModel.logLevel, networkDispatcher: networkDispatcher, features: preloadedFeatures, cachingManager: cachingManager, ttlSeconds: ttlSeconds,
                             preloadedSavedGroupsUnreadable: savedGroupsUnreadable,
                             preloadedContextualBanditsUnreadable: contextualBanditsUnreadable)
    }

    /// Extracts the `contextualBandits` section from a preloaded (offline-mode) payload, decrypting
    /// it first when the payload uses `encryptedContextualBandits`.
    ///
    /// Returns `nil` when the payload carries no bandits or when decryption fails — a missing
    /// definition makes contextual bandit rules fall back to aggregate/equal weights rather than
    /// failing evaluation.
    private func parsePreloadedContextualBandits(from model: FeaturesDataModel, encryptionKey: String?) -> JSON? {
        if let encryptedContextualBandits = model.encryptedContextualBandits,
           !encryptedContextualBandits.isEmpty {
            guard let encryptionKey, !encryptionKey.isEmpty else {
                logger.error("Preloaded payload has encryptedContextualBandits but no encryption key was provided")
                return nil
            }
            guard let contextualBandits = Crypto().getContextualBanditsFromEncryptedFeatures(
                encryptedString: encryptedContextualBandits,
                encryptionKey: encryptionKey
            ) else {
                logger.error("Failed to decrypt contextual bandits from preloaded payload")
                return nil
            }
            return contextualBandits
        }
        return model.contextualBandits
    }

    /// Extracts the `savedGroups` section from a preloaded (offline-mode) payload, decrypting it
    /// first when the payload uses `encryptedSavedGroups`.
    ///
    /// Returns `nil` when the payload carries no saved groups or when decryption fails. Note that
    /// `nil` is not a neutral outcome for evaluation: conditions using `$notInGroup` will match
    /// every user, so a decryption failure is logged as an error rather than passed over silently.
    private func parsePreloadedSavedGroups(from model: FeaturesDataModel, encryptionKey: String?) -> JSON? {
        if let encryptedSavedGroups = model.encryptedSavedGroups, !encryptedSavedGroups.isEmpty {
            guard let encryptionKey, !encryptionKey.isEmpty else {
                logger.error("Preloaded payload has encryptedSavedGroups but no encryption key was provided. " +
                             "Saved group conditions will not evaluate correctly.")
                return nil
            }
            guard let savedGroups = Crypto().getSavedGroupsFromEncryptedFeatures(
                encryptedString: encryptedSavedGroups,
                encryptionKey: encryptionKey
            ) else {
                logger.error("Failed to decrypt saved groups from preloaded payload. " +
                             "Saved group conditions will not evaluate correctly.")
                return nil
            }
            return savedGroups
        }
        return model.savedGroups
    }
}

/// The main export of the libraries is a simple GrowthBook wrapper class that takes a Context object in the constructor.
///
/// It exposes two main methods: feature and run.
@objc public class GrowthBookSDK: NSObject, FeaturesFlowDelegate {
    var refreshHandler: CacheRefreshHandler?
    private var subscriptions: [ExperimentRunCallback] = []
    /// Bumped by `clearSubscriptions()`, so a notification queued before it — which holds its own
    /// copy of the subscriber list — is dropped rather than delivered to a cleared subscriber.
    private var subscriptionEpoch = 0
    /// The latest assignment seen per experiment key: what to compare against, and what to hand a
    /// subscriber that arrives after the fact.
    ///
    /// A feature rule is evaluated on every `getFeatureValue` call, so reporting each evaluation
    /// would turn one assignment into a stream of identical notifications. The JS SDK draws the
    /// same line: it notifies when the key is new, or when participation or the variation differs
    /// from the last one seen.
    ///
    /// The whole result is kept, not just the two fields the comparison needs, so a late
    /// subscriber can be given the assignment that is already in force. That is the same shape as
    /// the JS SDK's `_assigned`, which stores `{ experiment, result }`, and it costs nothing in
    /// cardinality: one entry per experiment key either way.
    private var lastAssignments: [String: (experiment: Experiment, result: ExperimentResult)] = [:]
    /// Feature-triggered results collected during the evaluation in progress, delivered once it
    /// has returned. See `deliverFeatureTriggeredExperiments`.
    private var pendingFeatureExperiments: [(experiment: Experiment, result: ExperimentResult)] = []
    private var networkDispatcher: NetworkProtocol
    private var contextManager: ContextManager
    private var featureVM: FeaturesViewModel!
    private var forcedFeatures: JSON = JSON()
    private var attributeOverrides: JSON = JSON()
    /// Saved groups the app supplied through `Context`. Used when a payload has none, so they
    /// aren't dropped (JS also keeps its saved groups when a payload has none).
    private var appSavedGroups: JSON?
    private var evalContext: EvalContext? = nil
    private var ttlSeconds: Int
    var cachingManager: CachingLayer

    private let lock = NSRecursiveLock()
    /// How many `withLock` frames the thread holding `lock` is inside. Guarded by `lock`.
    private var lockDepth = 0
    /// Subscriber notifications queued while the lock was held, run by the outermost `withLock`
    /// once it has released the lock. Guarded by `lock`.
    private var subscriberOutbox: [() -> Void] = []
    /// True once the session's initial features have been applied.
    /// Set once and never reset — used as the stableSession latch.
    private var sessionEstablished: Bool = false
    /// True once the session's contextual bandit definitions have been applied.
    ///
    /// Bandits need a latch of their own rather than reusing `sessionEstablished`: on a network
    /// fetch the features callback fires first and would already have latched, which would block
    /// the bandits arriving in the very same payload. Bandit weights decide which variation a user
    /// is bucketed into, so under stableSession they must be frozen for the session just like the
    /// features are.
    private var banditsEstablished: Bool = false
    /// True once the session's saved groups are locked with its features. A latch of its own for
    /// the same reason as `banditsEstablished`: saved groups decide who a rule targets, so under
    /// stableSession replacing them mid-session would change results just as new features would.
    private var savedGroupsEstablished: Bool = false
    /// True while a stableSession's preloaded saved groups (or bandits) couldn't be decrypted, so
    /// the session waits for a fetched payload to supply them. A cache read meanwhile would apply an
    /// earlier payload's section, or lock an empty one, to the preloaded features.
    private var savedGroupsAwaitRemote: Bool = false
    private var banditsAwaitRemote: Bool = false

    /// Delivers what plugins have buffered, and waits for it to leave the device.
    ///
    /// Call this when the app is heading to the background. Nothing else flushes: the tracking
    /// plugin batches for up to `batchTimeout` seconds, and `deinit` does not run when the system
    /// kills a suspended app — which is how most iOS apps end. Those events are simply lost.
    ///
    /// **Returning does not prove delivery.** The wait is bounded by the tracking plugin's
    /// `batchTimeout`, so a request slower than that is still in flight when this returns, and is
    /// lost if the app is killed straight afterwards.
    ///
    /// Plugins keep running afterwards, so recording resumes when the app returns.
    @objc public func flush() {
        // The registry is read under the lock; the plugins are called without it. Holding the lock
        // across the call would make a flush that is waiting on a slow request block every feature
        // read on other threads for as long as that request took.
        let registry = withLock { contextManager.getGlobalConfig().pluginRegistry }
        registry.flush()
    }

    /// Records an event of the app's own, alongside the exposures and evaluations the SDK tracks
    /// by itself.
    ///
    /// Buffered and batched like every other event, so it is subject to the same loss on
    /// termination — call `flush` when the app goes to the background. Unlike the SDK's own
    /// events these are never deduplicated: a repeat is a second occurrence, not a redundant
    /// re-evaluation.
    ///
    /// - Parameters:
    ///   - eventName: The event's name, as it should appear in analysis.
    ///   - properties: The event's own fields. Omit for an event that carries none.
    @objc public func logEvent(_ eventName: String, properties: [String: Any]? = nil) {
        withLock {
            let context = contextManager.getEvalContext()
            contextManager.getGlobalConfig().pluginRegistry.logEvent(
                eventName: eventName,
                properties: properties.map { JSON($0) },
                attributes: context.userContext.attributes
            )
        }
    }

    /// Shuts plugins down, flushing what they hold first.
    ///
    /// Unlike `flush`, this ends them: nothing is recorded afterwards, and later evaluations are
    /// dropped rather than buffered. `deinit` calls it too, but relying on that means the timing is
    /// whenever the instance happens to be released. Calling it more than once is harmless.
    ///
    /// The same bounded wait as `flush` applies to whatever is delivered on the way out.
    @objc public func close() {
        let registry = withLock { contextManager.getGlobalConfig().pluginRegistry }
        registry.close()
        // The exposure history is deliberately kept. close() shuts the plugins only: evaluations
        // and the tracking callback carry on, and clearing the history would re-send the app's
        // callback every exposure this instance has already seen. It is released with the instance.
    }

    deinit {
        contextManager.getGlobalConfig().pluginRegistry.close()
    }

    init(contextManager: ContextManager,
         refreshHandler: CacheRefreshHandler? = nil,
         logLevel: Level = .info,
         networkDispatcher: NetworkProtocol = CoreNetworkClient(),
         features: Features? = nil,
         savedGroups: JSON? = nil,
         cachingManager: CachingLayer,
         ttlSeconds: Int,
         preloadedSavedGroupsUnreadable: Bool = false,
         preloadedContextualBanditsUnreadable: Bool = false,
         appSavedGroups: JSON? = nil) {
        self.contextManager = contextManager
        self.refreshHandler = refreshHandler
        self.networkDispatcher = networkDispatcher
        self.appSavedGroups = appSavedGroups
        self.cachingManager = cachingManager
        self.ttlSeconds = ttlSeconds
        super.init()

        // Installed here rather than on the first `subscribe`: the sink is also what records the
        // assignments a late subscriber is caught up from, so anything evaluated before the first
        // subscriber would otherwise go unrecorded. The cost without subscribers is one dictionary
        // write per experiment evaluation.
        contextManager.setExperimentRunSink { [weak self] experiment, result in
            self?.collectFeatureTriggeredExperiment(experiment, result)
        }

        // Saved groups and bandits lock with the features they arrived with: only when the
        // features were preloaded. A payload whose features didn't load leaves all three to the
        // first fetch, and a section that couldn't be decrypted is left to it too, rather than
        // locking the session without it. Set before featureVM is constructed, as its init can
        // already deliver callbacks. Safe to set without withLock: the object has not yet escaped
        // to other threads.
        if contextManager.getGlobalConfig().stableSession, features != nil {
            savedGroupsEstablished = !preloadedSavedGroupsUnreadable
            banditsEstablished = !preloadedContextualBanditsUnreadable
            savedGroupsAwaitRemote = preloadedSavedGroupsUnreadable
            banditsAwaitRemote = preloadedContextualBanditsUnreadable
        }

        self.featureVM = FeaturesViewModel(delegate: self, dataSource: FeaturesDataSource(dispatcher: networkDispatcher), cachingManager: cachingManager, ttlSeconds: ttlSeconds, preloadedFeatures: features)

        let evalData = contextManager.getEvaluationData()
        let globalConfig = contextManager.getGlobalConfig()
        // Set on the preload path too: later refreshes and streamed payloads need it
        featureVM.encryptionKey = globalConfig.encryptionKey ?? ""

        if let features = features {
            contextManager.updateEvalData { data in
                data.features = features
            }
            if globalConfig.stableSession {
                // Safe to set without withLock: the object has not yet escaped to other
                // threads at this point in init(), so no concurrent access is possible.
                sessionEstablished = true
            }
        } else {
            refreshCache()
        }

        if let savedGroups {
            contextManager.updateEvalData { data in
                data.savedGroups = savedGroups
            }
        }

        // if the SSE URL is available and background sync variable is set to true, then we have to connect to SSE Server
        if let sseURL = contextManager.getSSEUrl(), globalConfig.backgroundSync {
            featureVM.connectBackgroundSync(sseUrl: sseURL)
        }

        // Logger setup. if we have logHandler we have to re-initialise logger
        logger.minLevel = logLevel

        if let service = globalConfig.stickyBucketService,
           let docs = evalData.stickyBucketAssignmentDocs {
            for (_, doc) in docs {
                service.saveAssignments(doc: doc) { _ in
                    // Ignore hydration errors
                }
            }
        }
        refreshStickyBucketService()

        let clientKey = globalConfig.clientKey ?? ""
        globalConfig.pluginRegistry.initialize(clientKey: clientKey)
    }

    // Convenience init for backward compatibility
    convenience init(context: Context,
                     refreshHandler: CacheRefreshHandler? = nil,
                     logLevel: Level = .info,
                     networkDispatcher: NetworkProtocol = CoreNetworkClient(),
                     features: Features? = nil,
                     savedGroups: JSON? = nil,
                     cachingManager: CachingLayer,
                     ttlSeconds: Int
    ) {
        // Create GlobalConfig from Context
        let globalConfig = GlobalConfig(
            apiHost: context.apiHost,
            clientKey: context.clientKey,
            encryptionKey: context.encryptionKey,
            isEnabled: context.isEnabled,
            isQaMode: context.isQaMode,
            backgroundSync: context.backgroundSync,
            remoteEval: context.remoteEval,
            trackingClosure: context.trackingClosure,
            stickyBucketService: context.stickyBucketService
        )

        // Create EvaluationData from Context
        let evaluationData = EvaluationData(
            streamingHost: context.streamingHost,
            attributes: context.attributes,
            forcedVariations: context.forcedVariations,
            stickyBucketAssignmentDocs: context.stickyBucketAssignmentDocs,
            stickyBucketIdentifierAttributes: context.stickyBucketIdentifierAttributes,
            features: features ?? context.features,
            savedGroups: savedGroups ?? context.savedGroups,
            contextualBandits: context.contextualBandits,
            url: context.url,
            forcedFeatureValues: context.forcedFeatureValues
        )

        // Create ContextManager
        let contextManager = ContextManager(globalConfig: globalConfig, evalData: evaluationData)

        // Call main init
        self.init(
            contextManager: contextManager,
            refreshHandler: refreshHandler,
            logLevel: logLevel,
            networkDispatcher: networkDispatcher,
            features: features,
            savedGroups: savedGroups,
            cachingManager: cachingManager,
            ttlSeconds: ttlSeconds,
            appSavedGroups: savedGroups ?? context.savedGroups
        )
    }

    func performLocked(_ body: () -> Void) {
        withLock(body)
    }

    /// Runs `body` under the SDK lock. Subscriber notifications queued meanwhile (see
    /// `notifySubscribers`) run after the outermost call has released the lock, on the same thread.
    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        lockDepth += 1
        defer {
            lockDepth -= 1
            var deliveries: [() -> Void] = []
            if lockDepth == 0 {
                deliveries = subscriberOutbox
                subscriberOutbox = []
            }
            lock.unlock()
            deliveries.forEach { $0() }
        }
        return try body()
    }

    /// Queues `notification` to run once the SDK lock is released. Must be called under the lock.
    ///
    /// Subscribers used to be called while it was held. Since feature reads started reporting to
    /// them, that happens on any `getFeatureValue` / `isOn` that changes an assignment, and a
    /// subscriber doing `DispatchQueue.main.sync` from a background evaluation while the main thread
    /// waited in `getFeatureValue` deadlocked.
    private func notifySubscribers(_ notification: @escaping () -> Void) {
        subscriberOutbox.append(notification)
    }

    /// Manually Refresh Cache
    @objc public func refreshCache() {
        withLock {
            let globalConfig = contextManager.getGlobalConfig()
            if globalConfig.remoteEval {
                fetchRemoteEval(force: false)
            } else {
                featureVM.fetchFeatures(apiUrl: contextManager.getFeaturesURL())
            }
        }
    }

    /// This function removes all files and subdirectories within the designated cache directory, which is a specific subdirectory within the app's cache directory.
    @objc public func clearCache() {
        withLock {
            cachingManager.clearCache()
        }
    }

    /// Get Context - Holding the complete data regarding cached features & attributes etc.
    /// Note: This method is kept for backward compatibility but returns a Context created from ContextManager
    @objc public func getGBContext() -> Context {
        withLock {
            let globalConfig = contextManager.getGlobalConfig()
            let evalData = contextManager.getEvaluationData()
            return Context(
                apiHost: globalConfig.apiHost,
                streamingHost: evalData.streamingHost,
                clientKey: globalConfig.clientKey,
                encryptionKey: globalConfig.encryptionKey,
                isEnabled: globalConfig.isEnabled,
                attributes: evalData.attributes,
                forcedVariations: evalData.forcedVariations,
                stickyBucketAssignmentDocs: evalData.stickyBucketAssignmentDocs,
                stickyBucketIdentifierAttributes: evalData.stickyBucketIdentifierAttributes,
                stickyBucketService: globalConfig.stickyBucketService,
                isQaMode: globalConfig.isQaMode,
                trackingClosure: globalConfig.trackingClosure,
                features: evalData.features,
                backgroundSync: globalConfig.backgroundSync,
                remoteEval: globalConfig.remoteEval,
                savedGroups: evalData.savedGroups,
                contextualBandits: evalData.contextualBandits,
                url: evalData.url,
                forcedFeatureValues: evalData.forcedFeatureValues
            )
        }
    }

    public func getGBAttributes() -> JSON {
        withLock { contextManager.getEvaluationData().attributes }
    }

    /// Get Cached Features
    @objc public func getFeatures() -> [String: Feature] {
        withLock { contextManager.getEvaluationData().features }
    }

    /// Called by the evaluator while a feature is still being evaluated, so it only collects.
    ///
    /// Notifying from here called subscribers mid-evaluation, with the feature still on the
    /// evaluation stack: a subscriber that read the same feature — the natural reaction to its
    /// assignment changing — was taken for a cyclic prerequisite and got the default.
    private func collectFeatureTriggeredExperiment(_ experiment: Experiment, _ result: ExperimentResult) {
        withLock { pendingFeatureExperiments.append((experiment, result)) }
    }

    /// Delivers what the evaluation that just returned collected, the way `run(experiment:)` notifies
    /// after its own evaluation. The list is taken before anyone is called, so a subscriber that
    /// evaluates in turn delivers only what its own evaluation collected.
    private func deliverFeatureTriggeredExperiments() {
        guard !pendingFeatureExperiments.isEmpty else { return }
        let pending = pendingFeatureExperiments
        pendingFeatureExperiments = []
        pending.forEach { reportFeatureTriggeredExperiment($0.experiment, $0.result) }
    }

    /// Reports an experiment a feature rule ran, when its assignment differs from the last one.
    ///
    /// The record is updated on every evaluation, not only on the ones that are reported: it is
    /// what a late subscriber is caught up from, so it has to hold the current result rather than
    /// the last one that happened to be a change. The JS SDK writes `_assigned` the same way,
    /// before deciding whether to fire.
    private func reportFeatureTriggeredExperiment(_ experiment: Experiment, _ result: ExperimentResult) {
        withLock {
            let previous = lastAssignments[experiment.key]?.result
            lastAssignments[experiment.key] = (experiment, result)

            let changed = previous.map { !Self.isSameAssignment($0, result) } ?? true
            guard changed, !subscriptions.isEmpty else { return }

            let subscribers = subscriptions
            let epoch = subscriptionEpoch
            notifySubscribers { [weak self] in
                // Delivered after the lock is released, so deliveries from two threads can arrive
                // in either order. One that is no longer the current assignment by now has been
                // superseded, and the newer one is delivered too — handing this one over afterwards
                // would leave the subscriber on an assignment the user no longer has.
                self?.deliver(experiment, result, to: subscribers, epoch: epoch, onlyWhileCurrent: true)
            }
        }
    }

    /// Calls `subscribers` in turn, checking before each call that the notification still applies:
    /// no `clearSubscriptions()` since it was queued and, with `onlyWhileCurrent`, the result is
    /// still the recorded assignment and was made for the current user. `setAttributes` leaves the
    /// record alone, so a callback that switches the user would otherwise leave the rest of the
    /// list — or the rest of a replay — to be handed the previous user's assignment.
    ///
    /// Checked per subscriber rather than once for the list: a callback can re-enter the SDK, and
    /// the nested `withLock` delivers what that changed straight away. Subscriber 1 reading a
    /// feature that moves the assignment from v1 to v2 hands v2 to everyone, and calling subscriber
    /// 2 with v1 after that would leave it on v1 — change-only reporting never corrects it. The
    /// same goes for subscriber 1 calling `clearSubscriptions()`: nobody after it is called.
    ///
    /// That closes the re-entrant case, which is deterministic. Between two threads a window is
    /// left: another thread can record and deliver a newer assignment after the check and before
    /// the call. Closing it means calling subscribers under a lock, which brings back the
    /// `DispatchQueue.main.sync` deadlock that moved them out of the SDK lock.
    ///
    /// Direct runs pass `onlyWhileCurrent: false`: they are not recorded, and each call is reported
    /// as an event of its own rather than as the user's current assignment, so only a clear stops
    /// them.
    private func deliver(_ experiment: Experiment, _ result: ExperimentResult,
                         to subscribers: [ExperimentRunCallback], epoch: Int, onlyWhileCurrent: Bool) {
        for subscriber in subscribers {
            let applies = withLock {
                subscriptionEpoch == epoch
                    && (!onlyWhileCurrent
                        || (lastAssignments[experiment.key].map { Self.isSameAssignment($0.result, result) } == true
                            && isCurrentUsers(result)))
            }
            guard applies else { return }
            subscriber(experiment, result)
        }
    }

    /// Whether two results are the same assignment for subscribers: the same participation and
    /// variation for the same user. A different hash value is a different user, so the assignment
    /// is new to them even when the variation matches; the JS SDK compares participation and
    /// variation only. Results are compared by value — every evaluation builds a new object.
    private static func isSameAssignment(_ a: ExperimentResult, _ b: ExperimentResult) -> Bool {
        a.inExperiment == b.inExperiment && a.variationId == b.variationId && a.valueHash == b.valueHash
    }

    /// Subscribes to experiment assignments, and hands over the ones already in force.
    ///
    /// Without that catch-up a subscriber only ever hears about *changes* that happen after it
    /// arrives, and an assignment made before it subscribed is unreachable: the reporting path
    /// stays silent precisely because nothing changed. On Apple platforms a late subscriber is the
    /// normal case — the screen that cares about a flag is built well after the first evaluation.
    ///
    /// The JS SDK has the same gap and answers it with `getAllResults()`, which this SDK does not
    /// have. Replaying here answers the same question without adding an API whose result is stale
    /// the moment it is returned.
    ///
    /// The catch-up runs before `subscribe` returns, on the calling thread, after the SDK lock is
    /// released — so an object that subscribes from its own initialiser is called back before that
    /// initialiser finishes. It covers assignments made by feature rules for the current user, for
    /// features still in the payload.
    ///
    /// Feature rules report only changes; `run(experiment:)` notifies on every call, as it did
    /// before feature rules reported at all, and is neither recorded nor replayed. That is a
    /// deliberate departure from the JS SDK, where `run()` goes through the same record and change
    /// filter: it keeps existing subscribers that count direct runs working.
    ///
    /// A change is judged against the last assignment recorded, not the last one delivered. So an
    /// assignment that flips and flips back before the queued deliveries run (v1 → v2 → v1, from
    /// two threads or from a subscriber's own callback) drops v2 and reports v1 again. A subscriber
    /// that counts or logs should tolerate the repeat.
    @objc public func subscribe(_ result: @escaping ExperimentRunCallback) {
        withLock {
            self.subscriptions.append(result)

            // Only the new subscriber is caught up; the others have already heard these.
            // Sorted so the order is the same on every run rather than the dictionary's.
            let replay = self.assignmentsInForce()
            let epoch = self.subscriptionEpoch
            notifySubscribers { [weak self] in
                guard let self else { return }
                for (experiment, assignment) in replay {
                    // A subscriber that reads a feature from its callback can change an assignment
                    // further down this list, and it hears the new one as it happens. Handing it
                    // the snapshot's older one afterwards would report a stale assignment. One that
                    // calls `clearSubscriptions()` hears nothing more.
                    self.deliver(experiment, assignment, to: [result], epoch: epoch, onlyWhileCurrent: true)
                }
            }
        }
    }

    /// The recorded assignments that still apply, sorted by experiment key. An assignment belongs
    /// to the user it was made for — after `setAttributes` switches user, the previous user's would
    /// otherwise be replayed — and to a feature still in the payload. Entries that no longer apply
    /// are dropped. Must be called under the lock.
    ///
    /// Also dropped: an experiment whose rule is gone from its feature (a rule counts whether its
    /// variations are under `variations` or, for a contextual bandit, `contextualVariations` — the
    /// evaluator reads either), and one whose feature is now
    /// forced (`setForcedFeatures`), since neither can be the user's assignment any more. Not
    /// detected without re-evaluating: a rule whose condition stopped matching after an unrelated
    /// attribute changed, or changed weights — the next read of the feature reports the change.
    private func assignmentsInForce() -> [(Experiment, ExperimentResult)] {
        let evalData = contextManager.getEvaluationData()
        let features = evalData.features
        let forced = evalData.forcedFeatureValues?.dictionaryValue ?? [:]
        var inForce: [(Experiment, ExperimentResult)] = []
        for key in lastAssignments.keys.sorted() {
            guard let (experiment, result) = lastAssignments[key] else { continue }
            if let featureId = result.featureId {
                guard let feature = features[featureId],
                      feature.rules?.contains(where: { ($0.contextualVariations ?? $0.variations) != nil && ($0.key ?? featureId) == key }) == true else {
                    lastAssignments[key] = nil   // the feature, or its experiment rule, left the payload
                    continue
                }
                guard forced[featureId] == nil else { continue }   // overridden for now, not forgotten
            }
            guard isCurrentUsers(result) else { continue }   // another user's
            inForce.append((experiment, result))
        }
        return inForce
    }

    /// Whether `result` was made for the user the attributes describe now: its hash attribute
    /// still has the value it was bucketed on. Must be called under the lock.
    private func isCurrentUsers(_ result: ExperimentResult) -> Bool {
        // The attributes the evaluation context is built from, read without building one: this
        // runs before every subscriber call, and the context is rebuilt after each evaluation.
        let attributes = contextManager.getEvaluationData().evaluationAttributes
        return (Utils.hashableValue(attributes[result.hashAttribute ?? "id"]) ?? "") == (result.valueHash ?? "")
    }

    /// Remove all experiment callback functions.
    @objc public func clearSubscriptions() {
        withLock {
            self.subscriptions.removeAll()
            // Notifications already queued carry their own copy of the list; this stops them too.
            self.subscriptionEpoch += 1
        }
    }

    /// Get the value of the feature with a fallback
    /// - Parameters:
    ///   - id: String
    ///   - defaultValue: JSON
    /// - Returns: JSON
    public func getFeatureValue(feature id: String, default defaultValue: JSON) -> JSON {
        withLock { _evalFeature(id: id).value ?? defaultValue }
    }

    /// Get the value of a feature decoded into a `Decodable` type, with a fallback.
    ///
    /// Use this for structured values (objects and arrays). For primitive scalars
    /// (`Int`/`String`/`Bool`/`Double`) the dedicated overloads below are preferred —
    /// they read the value directly and avoid JSON fragment decoding edge cases.
    /// - Parameters:
    ///   - id: feature key
    ///   - type: the type to decode into
    ///   - defaultValue: returned if the feature is missing or cannot be decoded as `T`
    /// - Returns: the decoded value, or `defaultValue`
    public func getFeatureValue<T: Decodable>(feature id: String, as type: T.Type, default defaultValue: T) -> T {
        withLock {
            guard let value = _evalFeature(id: id).value,
                  let data = try? value.rawData(),
                  let decoded = try? JSONDecoder().decode(T.self, from: data)
            else { return defaultValue }
            return decoded
        }
    }

    /// Get an `Int` feature value, with a fallback.
    public func getFeatureValue(feature id: String, as type: Int.Type, default defaultValue: Int) -> Int {
        withLock { _evalFeature(id: id).value?.int ?? defaultValue }
    }

    /// Get a `String` feature value, with a fallback.
    public func getFeatureValue(feature id: String, as type: String.Type, default defaultValue: String) -> String {
        withLock { _evalFeature(id: id).value?.string ?? defaultValue }
    }

    /// Get a `Bool` feature value, with a fallback.
    public func getFeatureValue(feature id: String, as type: Bool.Type, default defaultValue: Bool) -> Bool {
        withLock { _evalFeature(id: id).value?.bool ?? defaultValue }
    }

    /// Get a `Double` feature value, with a fallback.
    public func getFeatureValue(feature id: String, as type: Double.Type, default defaultValue: Double) -> Double {
        withLock { _evalFeature(id: id).value?.double ?? defaultValue }
    }

    @objc public func featuresFetchedSuccessfully(features: [String: Feature], isRemote: Bool) {
        withLock {
            let stableSession = contextManager.getGlobalConfig().stableSession

            // In stableSession mode, block every update once the session is established.
            // sessionEstablished is a one-way latch: set on the first apply (or at init when
            // a preloaded payload is provided) and never reset. Using a dedicated flag rather
            // than checking features.isEmpty is essential — an empty features response {} is
            // a valid server response that must also lock the session after it is applied.
            if stableSession && sessionEstablished {
                if isRemote {
                    logger.info("stableSession: new features received from network — cached for next session, not applied now")
                } else {
                    logger.debug("stableSession: ignoring cache refresh — session features already established")
                }
                return
            }

            self.contextManager.updateEvalData { data in
                data.features = features
            }
            self.refreshStickyBucketService()

            if stableSession {
                sessionEstablished = true
                logger.info("stableSession: initial features established. Session is now locked — subsequent refreshes will update the cache only and apply on next SDK initialization.")
            }
        }
    }

    /// The setEncryptedFeatures method takes an encrypted string with an encryption key and then decrypts it with the default method of decrypting or with a method of decrypting from the user
    /// - Parameters:
    ///   - encryptedString: String
    ///   - encryptionKey: String
    ///   - subtle: CryptoProtocol
    /// - Note: This method always writes directly to the session's feature set, even when
    ///   `stableSession` is enabled. It is an explicit, developer-initiated override — not
    ///   a background network or cache callback — and therefore bypasses the stableSession
    ///   guard intentionally. Do not call this mid-session if you need session stability.
    @objc public func setEncryptedFeatures(encryptedString: String, encryptionKey: String, subtle: CryptoProtocol? = nil) {
        let crypto: CryptoProtocol = subtle ?? Crypto()
        guard let features = crypto.getFeaturesFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) else { return }

        withLock {
            self.contextManager.updateEvalData { data in
                data.features = features
            }
            self.refreshStickyBucketService()
        }
    }

    func featuresFetchFailed(error: SDKError, isRemote: Bool) {}

    func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool) {
        withLock {
            refreshHandler?(error)
        }
    }

    private func getEvalContext() -> EvalContext {
        contextManager.getEvalContext()
    }

    // Set once the missing-ids warning has been logged, so it isn't repeated on every evaluation
    private var warnedMissingRemoteGroupIds = false

    /// Logs once when the payload has remote saved groups but the user has no remote group ids,
    /// since every rule using them will then fail. Logs no attribute values. Called under the lock.
    private func warnIfRemoteGroupIdsMissing() {
        guard !warnedMissingRemoteGroupIds else { return }
        let data = contextManager.getEvaluationData()
        // The cached flag first: a payload without remote groups is the common case
        guard data.hasRemoteSavedGroups,
              data.remoteGroupIds == nil,
              data.attributes[Constants.remoteGroupIdsAttribute].array == nil else { return }
        warnedMissingRemoteGroupIds = true
        logger.warning("The payload has remote saved groups, but the user has no remote group ids. " +
                       "Rules using them won't match. See setRemoteGroupIds.")
    }

    func savedGroupsFetchFailed(error: SDKError, isRemote: Bool) {}

    func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool) {
        withLock {
            let stableSession = contextManager.getGlobalConfig().stableSession

            // Replacing the groups mid-session would change who rules target, which stableSession
            // exists to prevent. The network path has already cached them for the next session.
            if stableSession && savedGroupsEstablished {
                logger.debug("stableSession: saved groups not applied — session saved groups already established")
                return
            }
            if !isRemote && savedGroupsAwaitRemote {
                logger.debug("stableSession: cached saved groups not applied — waiting for a fetched payload")
                return
            }
            savedGroupsAwaitRemote = false

            self.contextManager.updateEvalData { data in
                data.savedGroups = savedGroups
            }

            // Lock only once the features have: groups read before any features (say, a cache
            // holding groups but no readable features) must not outlive the features they belong to
            if stableSession && sessionEstablished {
                savedGroupsEstablished = true
            }
        }
    }

    func savedGroupsCleared(isRemote: Bool) {
        withLock {
            let stableSession = contextManager.getGlobalConfig().stableSession

            // Same reasoning as replacing them: the cache is already cleared for the next session
            if stableSession && savedGroupsEstablished {
                logger.debug("stableSession: saved groups removed upstream — cleared from cache for next session, still applied now")
                return
            }
            if !isRemote && savedGroupsAwaitRemote {
                logger.debug("stableSession: cached saved groups not applied — waiting for a fetched payload")
                return
            }
            savedGroupsAwaitRemote = false

            // Fall back to the app's own groups rather than dropping them
            if contextManager.getEvaluationData().savedGroups != appSavedGroups {
                contextManager.updateEvalData { data in
                    data.savedGroups = appSavedGroups
                }
            }

            if stableSession && sessionEstablished {
                savedGroupsEstablished = true
            }
        }
    }

    func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool) {}

    func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool) {
        withLock {
            let stableSession = contextManager.getGlobalConfig().stableSession

            // Applying new bandit weights mid-session would re-bucket users, which is exactly what
            // stableSession exists to prevent. Cache-only from the second payload onwards.
            if stableSession && banditsEstablished {
                if isRemote {
                    logger.info("stableSession: new contextual bandits received from network — cached for next session, not applied now")
                } else {
                    logger.debug("stableSession: ignoring cached contextual bandits — session bandits already established")
                }
                return
            }
            if !isRemote && banditsAwaitRemote {
                logger.debug("stableSession: cached contextual bandits not applied — waiting for a fetched payload")
                return
            }
            banditsAwaitRemote = false

            self.contextManager.updateEvalData { data in
                data.contextualBandits = contextualBandits
            }

            if stableSession {
                banditsEstablished = true
            }
        }
    }

    func contextualBanditsCleared(isRemote: Bool) {
        withLock {
            let stableSession = contextManager.getGlobalConfig().stableSession

            // Same reasoning as applying new weights mid-session: dropping the definitions would
            // re-bucket users. The cache is already cleared, so the next session starts without them.
            if stableSession && banditsEstablished {
                logger.info("stableSession: contextual bandits removed upstream — cleared from cache for next session, still applied now")
                return
            }
            if !isRemote && banditsAwaitRemote {
                logger.debug("stableSession: cached contextual bandits not applied — waiting for a fetched payload")
                return
            }
            banditsAwaitRemote = false

            if contextManager.getEvaluationData().contextualBandits != nil {
                logger.info("Contextual bandit definitions are gone from the payload — rules fall back to aggregate weights")
                contextManager.updateEvalData { data in
                    data.contextualBandits = nil
                }
            }

            // A session whose payload has no bandits keeps having none
            if stableSession && sessionEstablished {
                banditsEstablished = true
            }
        }
    }

    /// If remote eval is enabled, send needed data to backend to proceed remote evaluation.
    /// Always fetches, even while the cached results are fresh: they were evaluated for the inputs
    /// at the time, which the setters that call this have just changed.
    ///
    /// Under stableSession nothing is fetched once the session's features are established, since
    /// the result could not be applied: the setters then don't change remote-eval results.
    @objc public func refreshForRemoteEval() {
        fetchRemoteEval(force: true)
    }

    /// - Parameter force: fetch even while the cached results are fresh
    private func fetchRemoteEval(force: Bool) {
        withLock {
            let globalConfig = contextManager.getGlobalConfig()
            let evalData = contextManager.getEvaluationData()
            if !globalConfig.remoteEval { return }
            if force && globalConfig.stableSession && sessionEstablished {
                logger.debug("stableSession: remote evaluation not refreshed — session features already established")
                return
            }
            let forcedFeaturesArray = convertForcedFeaturesToArray(evalData.forcedFeatureValues)
            let forcedFeaturesJson = JSON(forcedFeaturesArray ?? [])

            let payload = RemoteEvalParams(attributes: evalData.evaluationAttributes, forcedFeatures: forcedFeaturesJson, forcedVariations: evalData.forcedVariations)
            featureVM.fetchFeatures(apiUrl: contextManager.getRemoteEvalUrl(), remoteEval: globalConfig.remoteEval, payload: payload, force: force)
        }
    }

    /// The feature method takes a single string argument, which is the unique identifier for the feature and returns a FeatureResult object.
    /// - Parameter id: String
    /// - Returns: FeatureResult
    @objc public func evalFeature(id: String) -> FeatureResult {
        withLock { _evalFeature(id: id) }
    }

    private func _evalFeature(id: String) -> FeatureResult {
        warnIfRemoteGroupIdsMissing()
        let context = contextManager.getEvalContext()
        let result = FeatureEvaluator(context: context, featureKey: id).evaluateFeature()
        contextManager.syncFromEvaluation(context)
        contextManager.getGlobalConfig().pluginRegistry.onFeatureEvaluated(featureKey: id, result: result, attributes: context.userContext.attributes)
        deliverFeatureTriggeredExperiments()
        return result
    }

    /// The isOn method takes a single string argument, which is the unique identifier for the feature and returns the feature state on/off
    /// - Parameter id: String
    /// - Returns: Bool
    @objc public func isOn(feature id: String) -> Bool {
        withLock { _evalFeature(id: id).isOn }
    }

    /// The isOff method takes a single string argument, which is the unique identifier for the feature and returns whether the feature is off.
    /// - Parameter id: String
    /// - Returns: Bool
    @objc public func isOff(feature id: String) -> Bool {
        withLock { _evalFeature(id: id).isOff }
    }

    /// Evaluate every known feature and return their results keyed by feature id.
    /// - Returns: a dictionary of feature id to its `FeatureResult`
    @objc public func getAllFeatureResults() -> [String: FeatureResult] {
        withLock {
            let features = contextManager.getEvaluationData().features
            var results: [String: FeatureResult] = [:]
            results.reserveCapacity(features.count)
            for key in features.keys {
                results[key] = _evalFeature(id: key)
            }
            return results
        }
    }

    /// The run method takes an Experiment object and returns an experiment result
    /// - Parameter experiment: Experiment
    /// - Returns: ExperimentResult
    @objc public func run(experiment: Experiment) -> ExperimentResult {
        withLock {
            let result = _runExperiment(experiment: experiment)
            let subscribers = self.subscriptions
            let epoch = self.subscriptionEpoch
            notifySubscribers { [weak self] in
                self?.deliver(experiment, result, to: subscribers, epoch: epoch, onlyWhileCurrent: false)
            }
            return result
        }
    }

    private func _runExperiment(experiment: Experiment) -> ExperimentResult {
        warnIfRemoteGroupIdsMissing()
        let context = contextManager.getEvalContext()
        let result = ExperimentEvaluator().evaluateExperiment(context: context, experiment: experiment)
        contextManager.syncFromEvaluation(context)
        // A parent condition evaluates its feature, which can run an experiment of its own.
        deliverFeatureTriggeredExperiments()
        return result
    }


    /// The setForcedFeatures method updates forced features
    /// - Parameter forcedFeatures: Any
    @objc public func setForcedFeatures(forcedFeatures: Any) {
        withLock {
            self.contextManager.updateEvalData { data in
                data.forcedFeatureValues = JSON(forcedFeatures)
            }
            self.refreshForRemoteEval()
        }
    }

    /// Sets the remote saved groups the user is in. A remote saved group keeps its members outside
    /// the payload, so the app resolves the user's groups (for example from its back end) and passes
    /// their ids here. Conditions read them as the `__gb_remoteGroupIds` attribute, over any value
    /// the attributes set for it. In remote-eval mode this triggers a fresh remote evaluation,
    /// except under stableSession once the session is established (see `refreshForRemoteEval`).
    ///
    /// Pass nil while the groups are unresolved: rules that use remote groups then fail, including
    /// "not in group". Don't pass an empty array for that — it means "in no group", so "not in
    /// group" rules match.
    /// - Parameter remoteGroupIds: [String]?
    @objc public func setRemoteGroupIds(_ remoteGroupIds: [String]?) {
        withLock {
            self.contextManager.updateEvalData { data in
                data.remoteGroupIds = remoteGroupIds
            }
            self.refreshForRemoteEval()
        }
    }

    /// The ids of the remote saved groups the user is in, or nil while unresolved.
    @objc public func getRemoteGroupIds() -> [String]? {
        withLock { contextManager.getEvaluationData().remoteGroupIds }
    }

    /// The setAttributes method replaces the Map of user attributes that are used to assign variations
    /// - Parameter attributes: Any
    @objc public func setAttributes(attributes: Any) {
        withLock {
            self.contextManager.updateEvalData { data in
                data.attributes = JSON(attributes)
            }
            self.refreshStickyBucketService()
        }
    }

    /// Merges the provided user attributes with the existing ones.
    /// - Throws: `SwiftyJSON.Error.wrongType` if the top-level JSON types differ
    @objc public func appendAttributes(attributes: Any) throws {
        try withLock {
            let evalData = contextManager.getEvaluationData()
            let updatedAttributes = try evalData.attributes.merged(with: JSON(attributes))
            contextManager.updateEvalData { data in
                data.attributes = updatedAttributes
            }
            refreshStickyBucketService()
        }
    }

    /// Sets custom attribute values that override the default ones
    /// - Parameter overrides: Ant
    @objc public func setAttributeOverrides(overrides: Any) {
        withLock {
            self.attributeOverrides = JSON(overrides)
            let globalConfig = self.contextManager.getGlobalConfig()
            if globalConfig.stickyBucketService != nil {
                self.refreshStickyBucketService()
            }
            self.refreshForRemoteEval()
        }
    }

    /// The setForcedVariations method updates forced variations and makes API call if remote eval is enabled
    /// - Parameter forcedVariations: Any
    @objc public func setForcedVariations(forcedVariations: Any) {
        withLock {
            self.contextManager.updateEvalData { data in
                data.forcedVariations = JSON(forcedVariations)
            }
            self.refreshForRemoteEval()
        }
    }

    /// Updates API request headers for dynamic header management
    /// - Parameter headers: [String: String]
    @objc public func updateApiRequestHeaders(_ headers: [String: String]) {
        if let networkClient = networkDispatcher as? CoreNetworkClient {
            networkClient.apiRequestHeaders = headers
        }
    }

    /// Updates streaming host request headers for SSE connections
    @objc public func updateStreamingHostRequestHeaders(_ headers: [String: String]) {
        if let networkClient = networkDispatcher as? CoreNetworkClient {
            networkClient.streamingHostRequestHeaders = headers
        }
    }

    func featuresAPIModelSuccessfully(model: FeaturesDataModel) {
        withLock {
            refreshStickyBucketService(model)
        }
    }

    @objc private func refreshStickyBucketService(_ data: FeaturesDataModel? = nil) {
        let globalConfig = contextManager.getGlobalConfig()
        guard let service = globalConfig.stickyBucketService else { return }

        let evalData = contextManager.getEvaluationData()
        let context = contextManager.getEvalContext()


        Utils.refreshStickyBuckets(
            stickyBucketService: service,
            context: context,
            attributes: evalData.attributes,
            data: data
        ) { [weak self] docs in
            guard let self = self else { return }
            self.withLock {
                self.contextManager.updateEvalData { data in
                    data.stickyBucketAssignmentDocs = docs
                }
            }
        }
    }

    private func convertForcedFeaturesToArray(_ forcedFeatures: JSON?) -> [[JSON]]? {
        guard let features = forcedFeatures?.dictionaryValue, !features.isEmpty else {
            return nil
        }

        let result = features.map { key, value -> [JSON] in
            return [JSON(key), value]
        }


        return result
    }
}
