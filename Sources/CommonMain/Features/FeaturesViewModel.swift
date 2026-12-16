import Foundation

/// Interface for Feature API Completion Events
protocol FeaturesFlowDelegate: AnyObject {
    func featuresFetchedSuccessfully(features: Features, isRemote: Bool)
    func featuresAPIModelSuccessfully(model: FeaturesDataModel)
    func featuresFetchFailed(error: SDKError, isRemote: Bool)
    func savedGroupsFetchFailed(error: SDKError, isRemote: Bool)
    func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool)
    func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool)
    func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool)
    /// A payload arrived that carries no bandit definitions at all — neither plain nor encrypted.
    func contextualBanditsCleared(isRemote: Bool)
    /// A payload arrived that carries no saved groups at all — neither plain nor encrypted.
    func savedGroupsCleared(isRemote: Bool)
    func interleavingsFetchedSuccessfully(interleavings: JSON, isRemote: Bool)
    /// A payload arrived that carries no interleaving definitions — neither plain nor encrypted.
    func interleavingsCleared(isRemote: Bool)
    func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool)
    /// Runs `body` under the lock that guards the delegate's state, so a check and the update it
    /// guards can't interleave with other updates.
    func performLocked(_ body: () -> Void)
}

extension FeaturesFlowDelegate {
    /// Default no-op: only GrowthBookSDK owns bandit state.
    func contextualBanditsCleared(isRemote: Bool) {}
    /// Default no-op: only GrowthBookSDK owns saved-group state.
    func savedGroupsCleared(isRemote: Bool) {}
    /// Default no-ops: only GrowthBookSDK owns interleaving state.
    func interleavingsFetchedSuccessfully(interleavings: JSON, isRemote: Bool) {}
    func interleavingsCleared(isRemote: Bool) {}
    func performLocked(_ body: () -> Void) { body() }
}

/// View Model for Features
class FeaturesViewModel {
    weak var delegate: FeaturesFlowDelegate?
    let dataSource: FeaturesDataSource
    var encryptionKey: String?
    /// Caching Manager
    let manager: CachingLayer
    internal var sseHandler: SSEHandler?
    private let ttlSeconds: Int
    private var expiresAt: TimeInterval?
    /// Numbers remote-eval requests, so a reply for older inputs never replaces a newer one's.
    /// Read and written only inside `delegate.performLocked`.
    private var latestRemoteEvalRequest = 0
    /// Set once a fetched payload starts being applied, before any of it is cached. From then on
    /// the cache read no longer takes a missing interleavings file for a payload without them.
    /// Read and written only inside `delegate.performLocked`.
    private var hasAppliedPayload = false
    
    init(delegate: FeaturesFlowDelegate, dataSource: FeaturesDataSource, cachingManager: CachingLayer, ttlSeconds: Int, preloadedFeatures: Features? = nil) {
        self.delegate = delegate
        self.dataSource = dataSource
        self.manager = cachingManager
        self.ttlSeconds = ttlSeconds
        // A supplied payload is applied, and cached by the builder, before any cache read, so a
        // missing interleavings file is one that failed to write rather than one an older SDK left
        self.hasAppliedPayload = preloadedFeatures != nil
        // Skip the cache read when the caller has already supplied parsed features.
        // This eliminates the disk round-trip that would otherwise occur on every init
        // when features are provided directly to the builder.
        if preloadedFeatures == nil {
            self.fetchCachedFeatures()
        }
    }
    
    
    private func isCacheExpired() -> Bool {
        guard let expiresAt = expiresAt else {
            return true
        }
        return Date().timeIntervalSince1970 >= expiresAt
    }
    
    private func refreshExpiresAt() {
        expiresAt = Date().timeIntervalSince1970 + Double(ttlSeconds)
    }
    
    func connectBackgroundSync(sseUrl: String) {
        guard let url = URL(string: sseUrl) else { return }
        
        // Disconnect existing connection if any
        sseHandler?.disconnect()
        
        let streamingUpdate = SSEHandler(url: url)
        sseHandler = streamingUpdate
        
        streamingUpdate.addEventListener(event: "features") { [weak self] id, event, data in
            guard let data = data, !data.isEmpty,
                  let jsonData = data.data(using: .utf8) else { return }
            self?.prepareFeaturesData(data: jsonData)
        }
        streamingUpdate.connect()
        
        // The handler owns reconnecting, so there is nothing to do while it still intends to come
        // back. Once it gives up, streaming is over for this instance and nothing else reports it,
        // which would otherwise leave features silently frozen — so log that much. A cancelled task
        // is our own `disconnect()` above (or in deinit) and is not a failure.
        streamingUpdate.onDisconnect { statusCode, willReconnect, error in
            guard willReconnect != true else { return }
            let cancelled = error?.domain == NSURLErrorDomain && error?.code == NSURLErrorCancelled
            guard !cancelled else { return }

            let reason = error?.localizedDescription ?? statusCode.map { "HTTP \($0)" } ?? "unknown reason"
            logger.error("Streaming stopped and will not reconnect: \(reason)")
        }
    }
    
    deinit {
        sseHandler?.disconnect()
    }

    /// Reads the cache. `isRemote` is passed to the features callbacks only: saved groups and
    /// bandits are always reported as cached, even after a 304 or failed fetch, so stableSession's
    /// guards for cached sections apply.
    @discardableResult
    private func fetchCachedFeatures(logging: Bool = false, isRemote: Bool = false) -> SDKError? {
        var occurredError: SDKError? = nil
        // Applied together once everything is read: see `applyStaged`
        let staged = StagedUpdates()
        let stage = staged.add
        defer { applyStaged(staged) }
        // Check for cache data
        if let data = manager.getContent(fileName: Constants.featureCache) {
            let decoder = JSONDecoder()
            // The network and preload paths cache features already decrypted, so plain JSON comes
            // first even with an encryption key; an encrypted string is still read for older caches.
            if let features = try? decoder.decode(Features.self, from: data) {
                // Call Success Delegate with mention of data available but its not remote
                stage { $0.featuresFetchedSuccessfully(features: features, isRemote: isRemote) }
            } else if let encryptedString = String(data: data, encoding: .utf8), let encryptionKey, !encryptionKey.isEmpty {
                let crypto: CryptoProtocol = Crypto()
                if let features = crypto.getFeaturesFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) {
                    stage { $0.featuresFetchedSuccessfully(features: features, isRemote: isRemote) }
                } else {
                    let error = SDKError.failedParsedEncryptedData
                    stage { $0.featuresFetchFailed(error: error, isRemote: isRemote) }
                    if logging { logger.error("Failed get features from cached encrypted features") }
                    return error
                }
            } else {
                let error = SDKError.failedParsedData
                stage { $0.featuresFetchFailed(error: error, isRemote: isRemote) }
                occurredError = error
                if logging { logger.error("Failed parse local data") }
            }
        } else {
            let error = SDKError.failedToLoadData
            stage { $0.featuresFetchFailed(error: error, isRemote: isRemote) }
            occurredError = error
            if logging { logger.info("Cache directory is empty. Nothing to fetch.") }
        }

        // Saved groups and bandits are cached as plain JSON when the payload had them unencrypted,
        // even with an encryption key, so plain JSON comes first here as for the features. Only a
        // JSON object is accepted: the encrypted form isn't JSON, and a scalar from a corrupt file
        // would make every `$notInGroup` match. An empty file means the payload had none, which is
        // reported like a payload without them so stableSession locks that in.
        if let savedGroupsData = manager.getContent(fileName: Constants.savedGroupsCache) {
            if savedGroupsData.isEmpty {
                stage { $0.savedGroupsCleared(isRemote: false) }
            } else if let savedGroups = try? JSONDecoder().decode(JSON.self, from: savedGroupsData),
                      savedGroups.type == .dictionary {
                stage { $0.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: false) }
            } else if let encryptionKey, !encryptionKey.isEmpty,
                      let encryptedString = String(data: savedGroupsData, encoding: .utf8),
                      let savedGroups = Crypto().getSavedGroupsFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) {
                stage { $0.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: false) }
            }
        }

        if let contextualBanditsData = manager.getContent(fileName: Constants.contextualBanditsCache) {
            if contextualBanditsData.isEmpty {
                stage { $0.contextualBanditsCleared(isRemote: false) }
            } else if let contextualBandits = try? JSONDecoder().decode(JSON.self, from: contextualBanditsData),
                      contextualBandits.type == .dictionary {
                stage { $0.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: false) }
            } else if let encryptionKey, !encryptionKey.isEmpty,
                      let encryptedString = String(data: contextualBanditsData, encoding: .utf8),
                      let contextualBandits = Crypto().getContextualBanditsFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) {
                stage { $0.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: false) }
            }
        }

        if let interleavingsData = manager.getContent(fileName: Constants.interleavingsCache) {
            if interleavingsData.isEmpty {
                stage { $0.interleavingsCleared(isRemote: false) }
            } else if let interleavings = try? JSONDecoder().decode(JSON.self, from: interleavingsData),
                      interleavings.type == .dictionary {
                stage { $0.interleavingsFetchedSuccessfully(interleavings: interleavings, isRemote: false) }
            } else if let encryptionKey, !encryptionKey.isEmpty,
                      let encryptedString = String(data: interleavingsData, encoding: .utf8),
                      let interleavings = Crypto().getInterleavingsFromEncrypted(encryptedString: encryptedString, encryptionKey: encryptionKey),
                      interleavings.type == .dictionary {
                stage { $0.interleavingsFetchedSuccessfully(interleavings: interleavings, isRemote: false) }
            }
        } else if occurredError == nil {
            // Features cached without an interleavings file, as an SDK from before interleaving
            // left them, came from a payload with none: report that, so stableSession locks the
            // session's interleavings with these features rather than taking the next payload's.
            // Only until this process applies a payload: after that a missing file is one being
            // written right now, or one that failed to write, and clearing would drop live
            // definitions. Checked when the staged calls run, under the lock that
            // `prepareFeaturesData` sets the flag under, so a payload can't start in between.
            stage { [self] delegate in
                if !hasAppliedPayload { delegate.interleavingsCleared(isRemote: false) }
            }
        }
        return occurredError
    }
    
    
    /// Fetch Features
    /// - Parameter force: fetch even while the cached features are fresh. Remote-eval results
    ///   depend on the request's attributes and forced values, so a change to those must refetch.
    func fetchFeatures(apiUrl: String?, remoteEval: Bool = false, payload: RemoteEvalParams? = nil, force: Bool = false) {
        // Check for cache data. A forced fetch skips it: the in-memory state is already current,
        // and the reply replaces it.
        if !force {
            fetchCachedFeatures(logging: true)
        }
        guard let apiUrl else {
            delegate?.featuresUpdateIsComplete(error: .invalidAPIURL, isRemote: false)
            return
        }
        guard force || isCacheExpired() else {
            delegate?.featuresUpdateIsComplete(error: nil, isRemote: true)
            return
        }

        if remoteEval {
            var request = 0
            performLocked {
                latestRemoteEvalRequest += 1
                request = latestRemoteEvalRequest
            }
            dataSource.fetchRemoteEval(apiUrl: apiUrl, params: payload) { [request] result in
                // Replies can arrive out of order; only the newest request's inputs are current.
                // Only the check runs under the lock, so evaluations on other threads don't wait
                // for the reply to be decoded and cached. A superseded reply is dropped silently:
                // reporting it would tell refreshHandler about a refresh that applied nothing.
                var isCurrent = false
                self.performLocked { isCurrent = request == self.latestRemoteEvalRequest }
                guard isCurrent else { return }
                switch result {
                case .success(let data):
                    self.prepareFeaturesData(data: data, isRemoteEval: true)
                case .failure(let error):
                    logger.error("Failed get features: \(error.localizedDescription)")
                    let error: SDKError = .failedToLoadData
                    self.delegate?.featuresFetchFailed(error: error, isRemote: true)
                    self.delegate?.featuresUpdateIsComplete(error: error, isRemote: true)
                }
            }
        } else {
            dataSource.fetchFeatures(apiUrl: apiUrl) { result in
                switch result {
                case .success(let data):
                    self.prepareFeaturesData(data: data)
                case .failure(let error):
                    if (error as NSError).code == 304 {
                        self.refreshExpiresAt()
                        let fetchCachedFeaturesError = self.fetchCachedFeatures(isRemote: true)
                        self.delegate?.featuresUpdateIsComplete(error: fetchCachedFeaturesError, isRemote: true)
                        return
                    }
                    logger.info("Failed to get features from remote: \(error.localizedDescription)")
                    let sdkError: SDKError = .failedToFetchData(error)
                    self.delegate?.featuresFetchFailed(error: sdkError, isRemote: true)
                    self.fetchCachedFeatures(isRemote: true)
                    self.delegate?.featuresUpdateIsComplete(error: sdkError, isRemote: true)
                }
            }
        }
    }
    
    private func performLocked(_ body: () -> Void) {
        if let delegate { delegate.performLocked(body) } else { body() }
    }

    /// Cache API Response and push success event
    /// - Parameter isRemoteEval: the reply is a remote evaluation, which carries only features and
    ///   experiments (proxy-eval), so a section it lacks says nothing about the payload's.
    func prepareFeaturesData(data: Data, isRemoteEval: Bool = false) {
        // Call Success Delegate with mention of data available with remote
        var occurredError: SDKError? = nil
        defer {
            delegate?.featuresUpdateIsComplete(error: occurredError, isRemote: true)
        }
        // Applied together, on every exit and before the completion above: see `applyStaged`
        let staged = StagedUpdates()
        let stage = staged.add
        defer { applyStaged(staged) }

        let decoder = JSONDecoder()
        if let jsonPetitions = try? decoder.decode(FeaturesDataModel.self, from: data) {
            // Before the features are cached: see fetchCachedFeatures' missing interleavings file
            performLocked { hasAppliedPayload = true }
            stage { $0.featuresAPIModelSuccessfully(model: jsonPetitions) }
            if let encryptedString = jsonPetitions.encryptedFeatures {
                if let encryptionKey = encryptionKey, !encryptionKey.isEmpty {
                    let crypto: CryptoProtocol = Crypto()
                    if let features = crypto.getFeaturesFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) {
                        if let featureData = try? JSONEncoder().encode(features) {
                            manager.saveContent(fileName: Constants.featureCache, content: featureData)
                            refreshExpiresAt()
                        } else {
                            logger.error("Failed encode features")
                        }
                        stage { $0.featuresFetchedSuccessfully(features: features, isRemote: true) }
                    } else {
                        let error: SDKError = .failedEncryptedFeatures
                        stage { $0.featuresFetchFailed(error: error, isRemote: true) }
                        occurredError = error
                        logger.error("Failed get features from encrypted features")
                        return
                    }
                } else {
                    let error: SDKError = .failedMissingKey
                    stage { $0.featuresFetchFailed(error: error, isRemote: true) }
                    occurredError = error
                    logger.error("Failed get encryption key or it's empty")
                    return
                }
            } else if let features = jsonPetitions.features {
                if let featureData = try? JSONEncoder().encode(features) {
                    manager.saveContent(fileName: Constants.featureCache, content: featureData)
                    refreshExpiresAt()
                }
                stage { $0.featuresFetchedSuccessfully(features: features, isRemote: true) }
            } else {
                let error: SDKError = .failedMissingKey
                stage { $0.featuresFetchFailed(error: error, isRemote: true) }
                occurredError = error
                logger.error("Failed get encrypted features or it's empty")
                return
            }
            
            // Encrypted groups that can't be opened are an error, not a payload without groups:
            // clearing them would make every `$notInGroup` match.
            if let encryptedSavedGroups = jsonPetitions.encryptedSavedGroups, !encryptedSavedGroups.isEmpty {
                let crypto = Crypto()
                if let encryptionKey, !encryptionKey.isEmpty,
                   let savedGroups = crypto.getSavedGroupsFromEncryptedFeatures(encryptedString: encryptedSavedGroups, encryptionKey: encryptionKey) {
                    if let encryptedSavedGroups = encryptedSavedGroups.data(using: .utf8) {
                        manager.saveContent(fileName: Constants.savedGroupsCache, content: encryptedSavedGroups)
                    } else {
                        logger.error("Failed encode saved groups")
                    }
                    stage { $0.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: true) }
                } else {
                    let error: SDKError = .failedEncryptedSavedGroups
                    stage { $0.savedGroupsFetchFailed(error: .failedEncryptedSavedGroups, isRemote: true) }
                    occurredError = error
                    // No return: the features are already applied, so the bandits still need theirs
                    logger.error("Failed get saved groups from encrypted saved groups")
                }
            } else if let savedGroups = jsonPetitions.savedGroups {
                if let savedGroupsData = try? JSONEncoder().encode(savedGroups) {
                    manager.saveContent(fileName: Constants.savedGroupsCache, content: savedGroupsData)
                }
                stage { $0.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: true) }
            } else {
                // The payload carries no saved groups. Clear them like the bandits below, so a later
                // launch doesn't pair these features with an earlier payload's groups.
                manager.saveContent(fileName: Constants.savedGroupsCache, content: Data())
                stage { $0.savedGroupsCleared(isRemote: true) }
            }

            applyInterleavings(from: jsonPetitions, isRemoteEval: isRemoteEval, occurredError: &occurredError, stage: stage)

            if let encryptedContextualBandits = jsonPetitions.encryptedContextualBandits, !encryptedContextualBandits.isEmpty {
                let crypto = Crypto()
                if let encryptionKey, !encryptionKey.isEmpty,
                   let contextualBandits = crypto.getContextualBanditsFromEncryptedFeatures(encryptedString: encryptedContextualBandits, encryptionKey: encryptionKey) {
                    if let encryptedContextualBanditsData = encryptedContextualBandits.data(using: .utf8) {
                        manager.saveContent(fileName: Constants.contextualBanditsCache, content: encryptedContextualBanditsData)
                    } else {
                        logger.error("Failed encode contextual bandits")
                    }
                    stage { $0.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: true) }
                } else {
                    let error: SDKError = .failedEncryptedContextualBandits
                    stage { $0.contextualBanditsFetchFailed(error: error, isRemote: true) }
                    occurredError = error
                    logger.error("Failed get contextual bandits from encrypted contextual bandits")
                    return
                }
            } else if let contextualBandits = jsonPetitions.contextualBandits {
                if let contextualBanditsData = try? JSONEncoder().encode(contextualBandits) {
                    manager.saveContent(fileName: Constants.contextualBanditsCache, content: contextualBanditsData)
                }
                stage { $0.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: true) }
            } else {
                // The payload carries no bandit definitions. Without this branch a previously cached
                // definition would survive both in memory and on disk, and rules would keep bucketing
                // on stale weights and a stale banditVersion instead of falling back to the aggregate
                // weights, which is the documented behaviour for a missing reference.
                manager.saveContent(fileName: Constants.contextualBanditsCache, content: Data())
                stage { $0.contextualBanditsCleared(isRemote: true) }
            }
        } else {
            let error: SDKError = .failedParsedData
            stage { $0.featuresFetchFailed(error: .failedParsedData, isRemote: true) }
            occurredError = error
            logger.error("Failed get features data model")
            return
        }
    }

    /// Applies and caches the payload's interleaving definitions. Runs before the bandits, whose
    /// failure ends the payload early, so a bandit error can't leave these features paired with an
    /// earlier payload's interleavings.
    ///
    /// A payload without them clears them, so a stopped experiment stops being drafted — except a
    /// remote-evaluation reply, which never carries them (proxy-eval returns only features and
    /// experiments): clearing on it would drop, on the first attribute change, the definitions a
    /// preloaded payload or the cache supplied. Encrypted ones that can't be opened are an error
    /// and keep the previous definitions, as for saved groups. A section that isn't a JSON object,
    /// encrypted or not, is treated as none: definitions are optional, and a malformed one must
    /// not cost the features it arrived with.
    private func applyInterleavings(from model: FeaturesDataModel, isRemoteEval: Bool, occurredError: inout SDKError?,
                                    stage: (@escaping (FeaturesFlowDelegate) -> Void) -> Void) {
        let interleavings: JSON?
        // Cached as it arrived, so encrypted ones stay encrypted at rest
        let cacheContent: Data?
        if let encryptedInterleavings = model.encryptedInterleavings, !encryptedInterleavings.isEmpty {
            guard let encryptionKey, !encryptionKey.isEmpty,
                  let decrypted = Crypto().getInterleavingsFromEncrypted(encryptedString: encryptedInterleavings, encryptionKey: encryptionKey) else {
                occurredError = occurredError ?? .failedParsedEncryptedData
                logger.error("Failed get interleavings from encrypted interleavings")
                return
            }
            interleavings = decrypted
            cacheContent = encryptedInterleavings.data(using: .utf8)
        } else {
            interleavings = model.interleavings
            cacheContent = interleavings.flatMap { try? JSONEncoder().encode($0) }
        }

        if let interleavings, interleavings.type == .dictionary {
            if let cacheContent {
                manager.saveContent(fileName: Constants.interleavingsCache, content: cacheContent)
            }
            stage { $0.interleavingsFetchedSuccessfully(interleavings: interleavings, isRemote: true) }
        } else if !isRemoteEval {
            manager.saveContent(fileName: Constants.interleavingsCache, content: Data())
            stage { $0.interleavingsCleared(isRemote: true) }
        }
    }

    /// Makes the delegate calls a payload or a cache read staged, in order, under one hold of the
    /// delegate's lock. Each section's update takes that lock on its own, so applied one by one an
    /// `interleave` or evaluation in between would see the new features with the previous
    /// payload's interleavings, saved groups or bandits: a new `$interleave:` flag drafting the old
    /// experiment's rankers under its old tracking key. The sections are decrypted and cached
    /// first, outside the lock, so evaluations don't wait on that.
    private func applyStaged(_ staged: StagedUpdates) {
        guard let delegate, !staged.calls.isEmpty else { return }
        delegate.performLocked {
            for call in staged.calls { call(delegate) }
        }
    }
}

/// The delegate calls one payload or cache read makes, collected to be made together.
private final class StagedUpdates {
    private(set) var calls: [(FeaturesFlowDelegate) -> Void] = []

    func add(_ call: @escaping (FeaturesFlowDelegate) -> Void) {
        calls.append(call)
    }
}
