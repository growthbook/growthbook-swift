import Foundation

/// Controls how `refreshCache()` / SDK initialization balance the on-disk cache against the network.
///
/// The cache is read and applied first unless the fetch is forced, so features are available
/// immediately; the policy only decides whether — and when — a network fetch follows. A fetch is
/// forced in remote-eval mode when the attributes or forced values change: the cache then holds
/// the evaluation for the old inputs, so it isn't re-applied — under any policy.
@objc public enum CachePolicy: Int {
    /// Serve the cache and only hit the network when the cache is expired (per `ttlSeconds`) or
    /// the fetch is forced. This is the default and matches the SDK's historical behaviour.
    case cacheFirst = 0

    /// Always attempt a network fetch (ignoring the TTL), falling back to the cache if it fails.
    case networkFirst = 1

    /// Never hit the network — serve only what is in the cache. Useful for an explicit offline
    /// mode. Note: this applies even to `refreshCache()` and initialization, so features come
    /// solely from a previously persisted cache, and `backgroundSync` opens no streaming
    /// connection. With an empty cache the refresh reports the error rather than success.
    ///
    /// Not supported with `remoteEval`, where it is treated as `.cacheFirst` and an error is
    /// logged: a cached remote evaluation was computed for the attributes it was made for, so
    /// serving only the cache would show the next user the previous one's features.
    case cacheOnly = 2
}
