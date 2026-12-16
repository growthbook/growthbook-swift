import Foundation

/// Immutable global configuration for GrowthBook SDK.
///
/// This class holds all configuration values that do not change after initialization,
/// such as API endpoints, client keys, and SDK-wide settings.
///
/// **Key Characteristics:**
/// - All properties are `let` (immutable)
/// - Created once during SDK initialization
/// - Shared across all evaluations
///
/// **Example:**
/// ```swift
/// let config = GlobalConfig(
///     apiHost: "https://api.growthbook.io",
///     clientKey: "sdk-abc123",
///     encryptionKey: "enc-key",
///     isEnabled: true,
///     isQaMode: false,
///     backgroundSync: true,
///     remoteEval: false,
///     trackingClosure: { experiment, result in
///         // Track experiment exposure
///     },
///     stickyBucketService: stickyBucketService
/// )
/// ```
@objc public class GlobalConfig: NSObject {
  /// Your api host
  public let apiHost: String?
  /// Unique client key
  public let clientKey: String?
  /// Encryption key for encrypted features.
  public let encryptionKey: String?
  /// Switch to globally disable all experiments. Default true.
  public let isEnabled: Bool
  /// If true, random assignment is disabled and only explicitly forced variations are used.
  public let isQaMode: Bool
  /// Disable background streaming connection
  public let backgroundSync: Bool
  /// When true, features fetched remotely are cached but not applied to the running SDK.
  /// The updated payload is picked up automatically on next SDK initialization (app restart).
  public let stableSession: Bool
  /// Enable to use remote evaluation
  public let remoteEval: Bool
  /// How refreshes balance the on-disk cache against the network. Under remote eval `.cacheOnly`
  /// is replaced by `.cacheFirst` — see `init`.
  public let cachePolicy: CachePolicy
  /// Whether `.cacheOnly` was asked for together with remote eval and replaced by `.cacheFirst`.
  /// `GrowthBookSDK` logs it once its logger is configured.
  let cacheOnlyReplacedForRemoteEval: Bool
  /// A function that takes experiment and result as arguments.
  public let trackingClosure: (Experiment, ExperimentResult) -> Void
  /// Sticky bucketing is enabled if stickyBucketService is available
  public let stickyBucketService: StickyBucketServiceProtocol?
  /// Plugins that receive experiment and feature evaluation events.
  public let plugins: [GrowthBookPlugin]
  /// Single registry instance shared across all evaluations.
  public let pluginRegistry: PluginRegistry

  @nonobjc public init(apiHost: String?,
    clientKey: String?,
    encryptionKey: String?,
    isEnabled: Bool,
    isQaMode: Bool,
    backgroundSync: Bool = false,
    stableSession: Bool = false,
    remoteEval: Bool = false,
    cachePolicy: CachePolicy = .cacheFirst,
    trackingClosure: @escaping (Experiment, ExperimentResult) -> Void,
    stickyBucketService: StickyBucketServiceProtocol? = nil,
    plugins: [GrowthBookPlugin] = []) {
    self.apiHost = apiHost
    self.clientKey = clientKey
    self.encryptionKey = encryptionKey
    self.isEnabled = isEnabled
    self.isQaMode = isQaMode
    self.backgroundSync = backgroundSync
    self.stableSession = stableSession
    self.remoteEval = remoteEval
    // Remote evaluation can't honour .cacheOnly. Its result is computed on the server for the
    // attributes sent, so serving only the cache means that after `setAttributes` switches user,
    // the SDK keeps serving the previous user's evaluation — features targeted at someone else.
    // .cacheFirst instead: the cache still serves at once, and an attribute change re-evaluates.
    // Done here, where every SDK instance gets its config, rather than in the builder only.
    self.cacheOnlyReplacedForRemoteEval = remoteEval && cachePolicy == .cacheOnly
    self.cachePolicy = cacheOnlyReplacedForRemoteEval ? .cacheFirst : cachePolicy
    self.trackingClosure = trackingClosure
    self.stickyBucketService = stickyBucketService
    self.plugins = plugins
    self.pluginRegistry = PluginRegistry(plugins: plugins)
  }

  @objc public convenience init(apiHost: String?,
    clientKey: String?,
    encryptionKey: String?,
    isEnabled: Bool,
    isQaMode: Bool,
    backgroundSync: Bool = false,
    stableSession: Bool = false,
    remoteEval: Bool = false,
    trackingClosure: @escaping (Experiment, ExperimentResult) -> Void,
    stickyBucketService: StickyBucketServiceProtocol? = nil) {
    self.init(
      apiHost: apiHost,
      clientKey: clientKey,
      encryptionKey: encryptionKey,
      isEnabled: isEnabled,
      isQaMode: isQaMode,
      backgroundSync: backgroundSync,
      stableSession: stableSession,
      remoteEval: remoteEval,
      trackingClosure: trackingClosure,
      stickyBucketService: stickyBucketService,
      plugins: []
    )
  }
}