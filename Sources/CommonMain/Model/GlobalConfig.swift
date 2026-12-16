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
  /// A function that takes experiment and result as arguments.
  public let trackingClosure: (Experiment, ExperimentResult) -> Void
  /// Whether the app actually supplied a sink when it built the SDK.
  ///
  /// `trackingClosure` cannot answer this: when the builder is given no callback it holds a no-op,
  /// which looks the same as a no-op the caller passed. Without knowing the difference, an
  /// exposure reported before the real sink arrives is handed to that no-op and marked delivered,
  /// and the sink that arrives later never hears about it. False only when the builder was given
  /// no callback and no plugin; an empty closure counts as a sink, and so does any plugin. Internal, so the public shape of
  /// `GlobalConfig` is unchanged: set through the internal initialiser, true otherwise.
  let hasTrackingSink: Bool
  /// Sticky bucketing is enabled if stickyBucketService is available
  public let stickyBucketService: StickyBucketServiceProtocol?
  /// Plugins that receive experiment and feature evaluation events.
  public let plugins: [GrowthBookPlugin]
  /// Single registry instance shared across all evaluations.
  public let pluginRegistry: PluginRegistry

  @nonobjc public convenience init(apiHost: String?,
    clientKey: String?,
    encryptionKey: String?,
    isEnabled: Bool,
    isQaMode: Bool,
    backgroundSync: Bool = false,
    stableSession: Bool = false,
    remoteEval: Bool = false,
    trackingClosure: @escaping (Experiment, ExperimentResult) -> Void,
    stickyBucketService: StickyBucketServiceProtocol? = nil,
    plugins: [GrowthBookPlugin] = []) {
    self.init(apiHost: apiHost, clientKey: clientKey, encryptionKey: encryptionKey,
              isEnabled: isEnabled, isQaMode: isQaMode, backgroundSync: backgroundSync,
              stableSession: stableSession, remoteEval: remoteEval, trackingClosure: trackingClosure,
              hasTrackingSink: true, stickyBucketService: stickyBucketService, plugins: plugins)
  }

  /// The designated initialiser. Internal, so `hasTrackingSink` stays out of the public shape.
  init(apiHost: String?,
    clientKey: String?,
    encryptionKey: String?,
    isEnabled: Bool,
    isQaMode: Bool,
    backgroundSync: Bool,
    stableSession: Bool,
    remoteEval: Bool,
    trackingClosure: @escaping (Experiment, ExperimentResult) -> Void,
    hasTrackingSink: Bool,
    stickyBucketService: StickyBucketServiceProtocol?,
    plugins: [GrowthBookPlugin]) {
    self.hasTrackingSink = hasTrackingSink
    self.apiHost = apiHost
    self.clientKey = clientKey
    self.encryptionKey = encryptionKey
    self.isEnabled = isEnabled
    self.isQaMode = isQaMode
    self.backgroundSync = backgroundSync
    self.stableSession = stableSession
    self.remoteEval = remoteEval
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