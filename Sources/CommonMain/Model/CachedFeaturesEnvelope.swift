import Foundation

/// The on-disk form of the features cache: the parsed features plus when they were cached, so
/// the cache TTL survives an app restart. Caches written before the envelope existed hold bare
/// `Features`, and readers fall back to decoding that.
struct CachedFeaturesEnvelope: Codable {
    let features: Features
    let cachedAt: TimeInterval
}
