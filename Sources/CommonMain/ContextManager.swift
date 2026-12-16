import Foundation

/// Manages the global configuration and evaluation data for GrowthBook SDK.
///
/// This class is responsible for:
/// - Managing immutable global configuration (`GlobalConfig`)
/// - Managing mutable evaluation data (`EvaluationData`)
/// - Creating and caching `EvalContext` instances
/// - Providing controlled access to internal state
/// - Automatically invalidating cache when data changes
///
/// **Key Features:**
/// - Separation of concerns: Global config (immutable) vs Evaluation data (mutable)
/// - Automatic cache invalidation on data updates
/// - Thread-safe context creation with caching
/// - Clean API for updating data through closures
///
/// **Example Usage:**
/// ```swift
/// let globalConfig = GlobalConfig(...)
/// let evalData = EvaluationData(...)
/// let manager = ContextManager(globalConfig: globalConfig, evalData: evalData)
///
/// // Update data
/// manager.updateEvalData { data in
///     data.features = newFeatures
///     data.attributes = newAttributes
/// }
///
/// // Get evaluation context
/// let context = manager.getEvalContext()
/// ```
@objc public class ContextManager: NSObject {
  private let globalConfig: GlobalConfig
  private var evalData: EvaluationData
  private var cachedEvalContext: EvalContext?

  /// Exposures already reported by this SDK instance. Owned here rather than by `GlobalConfig`:
  /// it is mutable runtime state, and a `GlobalConfig` can be built publicly and handed to two
  /// managers, which would share it again. One per manager, so one per SDK instance, and it
  /// outlives every evaluation context the manager builds.
  let experimentHelper = ExperimentHelper()

  /// Initializes a new ContextManager with global configuration and evaluation data.
  ///
  /// - Parameters:
  ///   - globalConfig: Immutable global configuration (API host, client key, etc.)
  ///   - evalData: Mutable evaluation data (features, attributes, etc.)
  init(globalConfig: GlobalConfig, evalData: EvaluationData) {
    self.globalConfig = globalConfig
    self.evalData = evalData
  }

  /// Tracking sink installed after init, if any. Layered over `globalConfig.trackingClosure`
  /// rather than replacing it, because `GlobalConfig` is immutable by design — everything in it is
  /// fixed when the SDK is built. This is the one mutable exception, and it lives here so every
  /// evaluation reads the same sink from the same place.
  ///
  /// Guarded by `deferredLock`, together with the buffer: the holding closure reads it to forward
  /// to the sink once one is installed, and that closure can be called from any thread.
  private var trackingClosureOverride: ((Experiment, ExperimentResult) -> Void)?

  /// The newest sink passed to `setTrackingCallback` that is not installed yet. Read and written
  /// under the SDK lock only.
  private var pendingTrackingClosure: ((Experiment, ExperimentResult) -> Void)?
  /// Whether a `setTrackingCallback` call is delivering held exposures right now. Read and written
  /// under the SDK lock only.
  private var deliveringHeldExposures = false

  /// Exposures that happened while no sink was installed, keyed by their dedup key.
  ///
  /// The reference SDK keeps the same shape, a `Map` keyed by `getExperimentDedupeKey` (here an
  /// `ExperimentHelper.ExposureKey`, the dedup history's own key — see there). Today a
  /// duplicate never reaches it — the tracking closure runs only when the dedup history sees an
  /// exposure for the first time — but keying it bounds the memory by distinct exposures rather
  /// than evaluations, and guards against a future second caller.
  private var deferredExposures: [ExperimentHelper.ExposureKey: (Experiment, ExperimentResult)] = [:]
  /// The keys of `deferredExposures` in the order they were held. A dictionary alone would
  /// deliver them in arbitrary order; the reference SDK's `Map` keeps insertion order, and a sink
  /// that timestamps on receipt would otherwise get the sequence shuffled.
  private var deferredOrder: [ExperimentHelper.ExposureKey] = []
  /// Upper bound on `deferredExposures`. With no sink ever installed the buffer would otherwise
  /// grow with every distinct user × experiment × variation for the life of the instance. Past
  /// the bound the oldest exposure is dropped: a sink that arrives that late is unlikely to want
  /// the earliest ones most.
  static let maxDeferredExposures = 1000
  /// Guards the buffer. Evaluations write it under the SDK lock, but the holding closure also
  /// escapes through `getGBContext().trackingClosure`, and an app may call that from any thread.
  private let deferredLock = NSLock()
  private var warnedDeferredEviction = false

  /// The sink evaluation should use: the override when one was installed, otherwise the closure
  /// the SDK was built with — or, when the app supplied none, one that holds the exposure until a
  /// sink arrives.
  ///
  /// The holding closure forwards to the sink once one is installed, rather than holding for good:
  /// a `Context` taken from `getGBContext()` before `setTrackingCallback` keeps this closure, and
  /// what it reports after the install would otherwise fill a buffer nothing drains.
  var effectiveTrackingClosure: (Experiment, ExperimentResult) -> Void {
    if let installed = installedTrackingClosure { return installed }
    guard globalConfig.hasTrackingSink else {
      return { [weak self] experiment, result in
        self?.deferExposure(experiment, result)
      }
    }
    return globalConfig.trackingClosure
  }

  private var installedTrackingClosure: ((Experiment, ExperimentResult) -> Void)? {
    deferredLock.lock(); defer { deferredLock.unlock() }
    return trackingClosureOverride
  }

  /// Holds an exposure, or hands it to the sink if one was installed since the caller took the
  /// holding closure.
  private func deferExposure(_ experiment: Experiment, _ result: ExperimentResult) {
    let key = ExperimentHelper.dedupeKey(experiment, result)
    deferredLock.lock()
    if let installed = trackingClosureOverride {
      deferredLock.unlock()
      installed(experiment, result)
      return
    }
    var evicted = false
    if deferredExposures.updateValue((experiment, result), forKey: key) == nil {
      deferredOrder.append(key)
      if deferredOrder.count > Self.maxDeferredExposures {
        deferredExposures[deferredOrder.removeFirst()] = nil
        evicted = !warnedDeferredEviction
        warnedDeferredEviction = true
      }
    }
    deferredLock.unlock()
    if evicted {
      // The evicted exposure is already in the dedup history, so it can never be reported again.
      logger.warning("More than \(Self.maxDeferredExposures) exposures are held waiting for a tracking callback; " +
                     "the oldest are being dropped and won't be reported. Call setTrackingCallback, or " +
                     "discardHeldExposures if the user declined tracking.")
    }
  }

  /// Drops every held exposure without delivering it — for when the user declines tracking.
  ///
  /// For good: the dedup history already counts them as reported, so a sink installed later in
  /// the same process does not get them, and re-evaluating the same experiments reports nothing.
  /// Taking them back out of the history was considered and rejected: the history gates plugins
  /// too, and they have already received these exposures, so a re-evaluation would send them a
  /// second time.
  func discardDeferredExposures() {
    deferredLock.lock(); defer { deferredLock.unlock() }
    deferredExposures = [:]
    deferredOrder = []
    // An empty buffer can fill and evict again; that should be reported again too.
    warnedDeferredEviction = false
  }

  /// Whether a held exposure was bucketed on the user the attributes describe now.
  ///
  /// Consent is given by the current user, so only their exposures may reach the sink. An exposure
  /// whose hash attribute no longer has the value it was bucketed on belongs to someone else — the
  /// user before a logout — and carries that person's id. One with no hash value identifies no one.
  private static func belongsToCurrentUser(_ result: ExperimentResult, attributes: JSON) -> Bool {
    guard let hashAttribute = result.hashAttribute, let valueHash = result.valueHash, !valueHash.isEmpty else {
      return true
    }
    return Utils.hashableValue(attributes[hashAttribute]) == valueHash
  }

  /// How many exposures are held. Internal so a test can see a user change drop them.
  var heldExposureCount: Int {
    deferredLock.lock(); defer { deferredLock.unlock() }
    return deferredOrder.count
  }

  /// Drops held exposures that belong to another user. Call with the buffer's lock held.
  private func dropOtherUsersExposuresLocked(attributes: JSON) {
    let kept = deferredOrder.filter { key in
      guard let (_, result) = deferredExposures[key] else { return false }
      return Self.belongsToCurrentUser(result, attributes: attributes)
    }
    guard kept.count != deferredOrder.count else { return }
    let keptKeys = Set(kept)
    deferredExposures = deferredExposures.filter { keptKeys.contains($0.key) }
    deferredOrder = kept
  }

  /// Takes the oldest held exposure out of the buffer — or, when nothing is held, installs `sink`
  /// in the same step, so an exposure can't be held between the check and the install. Exposures
  /// of a user other than the current one are dropped rather than delivered: the sink is
  /// installed on the current user's consent, which says nothing about anyone else's.
  ///
  /// One at a time rather than the whole buffer, so that whatever happens while the previous one
  /// is being delivered still applies to the rest: the sink switching the user, a logout on
  /// another thread, or `discardHeldExposures()`. Taken as a batch, the remaining exposures were
  /// already out of the buffer, where neither could reach them, and went out with the previous
  /// user's id.
  private func takeDeferredExposure(orInstall sink: @escaping (Experiment, ExperimentResult) -> Void) -> (Experiment, ExperimentResult)? {
    let attributes = evalData.evaluationAttributes
    deferredLock.lock(); defer { deferredLock.unlock() }
    // Only the head is checked: filtering the whole buffer on every call made delivering a full
    // one quadratic. Another user's exposures further back are dropped when they reach the head,
    // and `setAttributes` drops them from the whole buffer anyway.
    while !deferredOrder.isEmpty {
      guard let held = deferredExposures.removeValue(forKey: deferredOrder.removeFirst()) else { continue }
      if Self.belongsToCurrentUser(held.1, attributes: attributes) { return held }
    }
    trackingClosureOverride = sink
    // An empty buffer can fill and evict again; that should be reported again too.
    warnedDeferredEviction = false
    return nil
  }

  /// Asks for `closure` to become the tracking sink. Call under the SDK lock.
  ///
  /// - Returns: whether the caller should deliver the held exposures, by calling
  ///   `nextHeldExposure()` until it returns nil. False when another call is already
  ///   delivering: that one picks `closure` up — for the next exposure it delivers, and as the sink it installs —
  ///   so the newest call wins and only one thread ever delivers. Blocking this call until the
  ///   other finished instead would deadlock an app whose sink hops to a thread making this call.
  func requestTrackingClosure(_ closure: @escaping (Experiment, ExperimentResult) -> Void) -> Bool {
    pendingTrackingClosure = closure
    guard !deliveringHeldExposures else { return false }
    deliveringHeldExposures = true
    return true
  }

  /// The oldest held exposure and the sink to deliver it to, for the caller to deliver once it
  /// has released the SDK lock. Nil once nothing is held, at which point the newest requested
  /// sink is installed. Call under the SDK lock.
  ///
  /// The sink is installed only when the buffer is empty. Until then exposures keep being held,
  /// so one evaluated on another thread during the delivery joins the buffer behind the others
  /// rather than reaching the sink first, and the SDK never calls the sink from two threads at
  /// once — every other call it makes happens under the SDK lock. A closure the app took from
  /// `getGBContext()` runs wherever the app calls it, as it always has.
  ///
  /// The held exposures are delivered on install rather than on the next evaluation, because there
  /// may not be one: the dedup history already counts them as reported, so re-evaluating the same
  /// experiment for the same user reports nothing. Flushing is also what the reference SDK does —
  /// `setTrackingCallback` calls `fireDeferredTrackingCalls` immediately.
  ///
  /// Plugins are not replayed. They are told about an exposure when it is evaluated, independently
  /// of this sink, so they already have it; calling them again would ingest the event twice.
  ///
  /// The cache is dropped defensively. Today every evaluation calls `syncFromEvaluation`, which
  /// invalidates it anyway, so no test can tell the difference — but that makes the correctness of
  /// this setter depend on an unrelated method, which is not a property worth relying on.
  func nextHeldExposure() -> (sink: (Experiment, ExperimentResult) -> Void, experiment: Experiment, result: ExperimentResult)? {
    guard let sink = pendingTrackingClosure else { return nil }
    if let (experiment, result) = takeDeferredExposure(orInstall: sink) { return (sink, experiment, result) }
    pendingTrackingClosure = nil
    deliveringHeldExposures = false
    invalidateCache()
    return nil
  }

  /// Creates a new `EvalContext` from the current configuration and data.
  ///
  /// The context is cached and reused until invalidated by data updates.
  /// Each call returns the same cached instance until `updateEvalData()` or
  /// `syncFromEvaluation()` is called, which invalidates the cache.
  ///
  /// - Returns: A new or cached `EvalContext` instance
  ///
  /// **Note:** The `StackContext` is reset on each new context creation,
  /// ensuring clean state for feature evaluation.
  public func getEvalContext() -> EvalContext {
    if let cached = cachedEvalContext {
      return cached
    }
    
    let newEvalContext = buildEvalContext()
    cachedEvalContext = newEvalContext
    return newEvalContext
  }

  /// Returns the current evaluation data.
  ///
  /// - Returns: The current `EvaluationData` instance
  ///
  /// **Note:** This returns a reference to the internal data.
  /// To modify data, use `updateEvalData()` instead of modifying directly.
  public func getEvaluationData() -> EvaluationData {
    return evalData
  }

  /// Returns the global configuration.
  ///
  /// - Returns: The `GlobalConfig` instance (immutable)
  public func getGlobalConfig() -> GlobalConfig {
    return globalConfig
  }

  /// Constructs the features API URL from the global configuration.
  ///
  /// - Returns: The features API URL in format `{apiHost}/api/features/{clientKey}`, or `nil` if `apiHost` or `clientKey` is missing
  public func getFeaturesURL() -> String? {
    if let apiHost = globalConfig.apiHost, let clientKey = globalConfig.clientKey {
      return "\(apiHost)/api/features/\(clientKey)"
    } else {
      return nil
    }
  }

  /// Constructs the remote evaluation API URL from the global configuration.
  ///
  /// - Returns: The remote eval API URL in format `{apiHost}/api/eval/{clientKey}`, or `nil` if `apiHost` or `clientKey` is missing
  public func getRemoteEvalUrl() -> String? {
    if let apiHost = globalConfig.apiHost, let clientKey = globalConfig.clientKey {
      return "\(apiHost)/api/eval/\(clientKey)"
    } else {
      return nil
    }
  }

  /// Constructs the SSE (Server-Sent Events) URL for streaming updates.
  ///
  /// Uses `streamingHost` from evaluation data if available, otherwise falls back to `apiHost` from global config.
  ///
  /// - Returns: The SSE URL in format `{host}/sub/{clientKey}`, or `nil` if host or `clientKey` is missing
  public func getSSEUrl() -> String? {
    let evalData = getEvaluationData()
    if let host = evalData.streamingHost ?? globalConfig.apiHost, let clientKey = globalConfig.clientKey {
      return "\(host)/sub/\(clientKey)"
    } else {
      return nil
    }
  }

  /// Updates the evaluation data using a closure.
  ///
  /// After the update, the cached `EvalContext` is automatically invalidated,
  /// ensuring that the next call to `getEvalContext()` will create a fresh context
  /// with the updated data.
  ///
  /// - Parameter update: A closure that receives the `EvaluationData` to modify
  ///
  /// **Example:**
  /// ```swift
  /// contextManager.updateEvalData { data in
  ///     data.features = newFeatures
  ///     data.attributes = JSON(["id": "user123"])
  ///     data.savedGroups = newSavedGroups
  /// }
  /// ```
  ///
  /// **Thread Safety:** This method should be called from the main thread or with proper synchronization.
  public func updateEvalData(_ update: (EvaluationData) -> Void) {
    update(evalData)
    invalidateCache()
    // A change of user — logout, then login on the same instance — must not leave the previous
    // user's exposures, with their id, waiting for a sink the new user consents to. Dropped here
    // rather than only on delivery, so they are not kept in memory while someone else uses the app.
    let attributes = evalData.evaluationAttributes
    deferredLock.lock()
    if !deferredOrder.isEmpty { dropOtherUsersExposuresLocked(attributes: attributes) }
    deferredLock.unlock()
  }

  /// Synchronizes sticky bucket assignment documents from an evaluation result.
  ///
  /// This method copies `stickyBucketAssignmentDocs` from the evaluation result's
  /// `userContext` back into the evaluation data, and invalidates the cache.
  ///
  /// This is typically called after feature or experiment evaluation to persist
  /// any sticky bucket assignments that were created during evaluation.
  ///
  /// - Parameter evaluationResult: The `EvalContext` from which to sync sticky bucket assignments
  ///
  /// **Example:**
  /// ```swift
  /// let context = contextManager.getEvalContext()
  /// let result = FeatureEvaluator(context: context, featureKey: "my-feature").evaluateFeature()
  /// // Sticky bucket assignments may have been created in context.userContext
  /// contextManager.syncFromEvaluation(context)
  /// ```
  public func syncFromEvaluation(_ evaluationResult: EvalContext) {
    evalData.stickyBucketAssignmentDocs = evaluationResult.userContext.stickyBucketAssignmentDocs
    invalidateCache()
  }

  /// Invalidates the cached `EvalContext`.
  ///
  /// The next call to `getEvalContext()` will create a new context.
  private func invalidateCache() {
    cachedEvalContext = nil
  }

  /// Builds a new `EvalContext` from the current `globalConfig` and `evalData`.
  ///
  /// This method creates:
  /// - `ClientOptions` from `globalConfig`
  /// - `GlobalContext` from `evalData.features`, `evalData.savedGroups` and `evalData.contextualBandits`
  /// - `UserContext` from `evalData` (attributes, forced variations, etc.)
  /// - A fresh `StackContext` (reset state)
  ///
  /// - Returns: A new `EvalContext` instance
  private func buildEvalContext() -> EvalContext {
    // Create a new StackContext (reset state)
    let stackContext = StackContext()
    
    // ClientOptions is created from globalConfig
    let options = ClientOptions(
      isEnabled: globalConfig.isEnabled,
      stickyBucketAssignmentDocs: evalData.stickyBucketAssignmentDocs,
      stickyBucketIdentifierAttributes: evalData.stickyBucketIdentifierAttributes,
      stickyBucketService: globalConfig.stickyBucketService,
      isQaMode: globalConfig.isQaMode,
      url: evalData.url,
      trackingClosure: effectiveTrackingClosure,
      pluginRegistry: globalConfig.pluginRegistry,
      experimentHelper: experimentHelper
    )
    
    // GlobalContext is created from evalData.features, evalData.savedGroups and
    // evalData.contextualBandits
    let globalContext = GlobalContext(
      features: evalData.features,
      savedGroups: evalData.savedGroups,
      contextualBandits: evalData.contextualBandits
    )
    
    // UserContext is created from evalData
    let userContext = UserContext(
      attributes: evalData.evaluationAttributes,
      stickyBucketAssignmentDocs: evalData.stickyBucketAssignmentDocs,
      forcedVariations: evalData.forcedVariations,
      forcedFeatureValues: evalData.forcedFeatureValues
    )
    
    // Return a new EvalContext
    let evalContext = EvalContext(
      globalContext: globalContext,
      userContext: userContext,
      stackContext: stackContext,
      options: options
    )
    
    return evalContext
  }
}