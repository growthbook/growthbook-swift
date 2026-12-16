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
    func performLocked(_ body: () -> Void) { body() }
}

/// Performs one refresh and reports its outcome.
///
/// The loop is handed this rather than a URL so that what a round *is* stays with the SDK, next to
/// the same decision `refreshCache()` makes. A remote-eval client refreshes by posting its
/// attributes to a different endpoint, and a loop that built its own request went to the wrong one.
typealias PollRound = (@escaping (SDKError?) -> Void) -> Void

/// View Model for Features
class FeaturesViewModel {
    weak var delegate: FeaturesFlowDelegate?
    let dataSource: FeaturesDataSource
    var encryptionKey: String?
    /// Caching Manager
    let manager: CachingLayer
    /// The installed stream. Guarded by `pollLock`: it is written from whichever thread calls
    /// `connectBackgroundSync`, and read on the main queue by the stream's callbacks, which decide
    /// from it whether a callback still describes the current stream.
    private var installedStream: SSEHandler?
    /// Internal so a test can install a handler it built without connecting it.
    var sseHandler: SSEHandler? {
        get { pollLock.lock(); defer { pollLock.unlock() }; return installedStream }
        set { pollLock.lock(); installedStream = newValue; pollLock.unlock() }
    }
    private let ttlSeconds: Int
    /// Guarded by `ttlLock`. Written from the network callbacks, which arrive on the session's
    /// delegate queue, and read from whatever thread called in — `refreshCache()` holds the SDK
    /// lock while it does so, but the callbacks do not, so the SDK lock does not cover this.
    private var expiresAt: TimeInterval?
    /// Numbers remote-eval requests, so a reply for older inputs never replaces a newer one's.
    /// Read and written only inside `delegate.performLocked`.
    private var latestRemoteEvalRequest = 0
    /// The newest remote-eval request whose reply has been applied or reported.
    /// Read and written only inside `delegate.performLocked`.
    private var settledRemoteEvalRequest = 0
    /// Completions of superseded remote-eval requests, waiting for the newest one to settle.
    /// Read and written only inside `delegate.performLocked`.
    private var supersededRemoteEvalCompletions: [(SDKError?) -> Void] = []
    private let ttlLock = NSLock()

    /// Guards the polling state below, which is read from the caller's thread and written from the
    /// timer's queue. A leaf lock: it is never held across a fetch or a delegate call.
    private let pollLock = NSLock()
    /// Readable internally so a test can hand `scheduleNextPoll` the loop it belongs to.
    private(set) var pollTimer: DispatchSourceTimer?
    /// The loop the caller asked for with `startPolling`, kept while an open stream has it paused so
    /// it can come back when the stream drops. Cleared only by `stopPolling()`.
    private var pollRequest: (interval: TimeInterval, round: PollRound)?
    /// When the next round is due. Kept while an open stream has the loop paused, so a stream that
    /// keeps opening and dropping can't push the round back forever (see `streamDidClose`).
    /// Cleared only by `stopPolling()`.
    private var pollDeadline: DispatchTime?
    /// Whether the stream is open right now: set by its `onConnect` (a 200), cleared by any
    /// `onDisconnect`. `sseHandler` existing says nothing about this — it is built once and kept.
    private var streamOpen = false
    /// Consecutive failed rounds, used to grow the backoff. Reset by the first success and by
    /// `stopPolling()` — not by a stream pausing the loop: a proxy that keeps opening and dropping
    /// the stream would otherwise wipe the backoff on every drop, and a failing host would be
    /// polled at the plain interval. Readable internally so a test can assert it without waiting
    /// out a real backoff.
    private(set) var pollFailures = 0
    /// Whether a round's request is out. A round is never started while another is: a stream that
    /// opens and drops mid-round resumes the loop on a new timer, and that timer could fire while
    /// the earlier round is still waiting on a slow network — two requests whose replies can land
    /// in either order, the older one replacing the newer features.
    private var pollRoundInFlight = false
    /// Whether the current loop came due while a round was out and skipped its own; that round's
    /// completion then rearms it.
    private var pollRoundSkipped = false
    /// Bumped by `stopPolling()`. A round's completion counts towards the backoff only for the
    /// loop it belongs to: after a stop and a restart mid-round (background, then foreground), a
    /// failure there gave the new loop a backoff it never earned.
    private(set) var pollGeneration = 0
    /// The delay the loop was last rearmed with. Readable internally so a test can check the
    /// backoff reaches the timer without timing real rounds.
    private(set) var lastPollDelay: TimeInterval?
    private let pollQueue = DispatchQueue(label: "com.growthbook.polling", qos: .utility)

    /// Ceiling for the error backoff. Past this the interval stops growing, so a host that is down
    /// for an hour still gets one attempt every five minutes rather than one a day.
    private static let maxPollBackoff: TimeInterval = 300

    /// How long a dropped stream gets to come back before an overdue round goes out. The
    /// handler's first reconnects come within 0.5–1s and then 1–2s, so a drop on a working stream
    /// costs no request. Internal so a test can shorten it.
    var streamDropGrace: TimeInterval = 5
    
    init(delegate: FeaturesFlowDelegate, dataSource: FeaturesDataSource, cachingManager: CachingLayer, ttlSeconds: Int, preloadedFeatures: Features? = nil) {
        self.delegate = delegate
        self.dataSource = dataSource
        self.manager = cachingManager
        self.ttlSeconds = ttlSeconds
        // Skip the cache read when the caller has already supplied parsed features.
        // This eliminates the disk round-trip that would otherwise occur on every init
        // when features are provided directly to the builder.
        if preloadedFeatures == nil {
            self.fetchCachedFeatures()
        }
    }
    
    
    private func isCacheExpired() -> Bool {
        ttlLock.lock(); defer { ttlLock.unlock() }
        guard let expiresAt = expiresAt else {
            return true
        }
        return Date().timeIntervalSince1970 >= expiresAt
    }

    private func refreshExpiresAt() {
        ttlLock.lock(); defer { ttlLock.unlock() }
        expiresAt = Date().timeIntervalSince1970 + Double(ttlSeconds)
    }
    
    /// Whether a poll loop is currently scheduled. False while an open stream has it paused.
    var isPolling: Bool {
        pollLock.lock(); defer { pollLock.unlock() }
        return pollTimer != nil
    }

    /// When the next round is due. Internal so a test can check a deadline is kept without
    /// timing real rounds.
    var nextPollDeadline: DispatchTime? {
        pollLock.lock(); defer { pollLock.unlock() }
        return pollDeadline
    }

    /// Whether `startPolling` was asked for and `stopPolling()` hasn't been called since — whether
    /// a round is wanted at all. The SDK checks it under its own lock before sending a round, so a
    /// timer that fired while `stopPolling()` held that lock sends nothing after the stop returns.
    var isPollingRequested: Bool {
        pollLock.lock(); defer { pollLock.unlock() }
        return pollRequest != nil
    }

    /// Whether the stream is open right now.
    var isStreamOpen: Bool {
        pollLock.lock(); defer { pollLock.unlock() }
        return streamOpen
    }

    /// Starts periodic refreshes every `interval` seconds.
    ///
    /// Polling is the fallback for when the stream is not open — a proxy or firewall that blocks SSE
    /// leaves a `backgroundSync` client with no updates at all, and nothing reports that. The two
    /// never run together: both hit the same endpoint, and the stream is the cheaper one. So the
    /// request is held while a stream is open, and the loop runs whenever it is not: an opening
    /// stream pauses it, and a stream that drops — for good or only until its next reconnect —
    /// resumes it.
    ///
    /// Each round bypasses the TTL cache. `fetchFeatures` skips the network entirely while the cache
    /// is fresh, so an interval shorter than `ttlSeconds` would otherwise issue no requests at all.
    ///
    /// - Returns: whether a loop started now. False when one is already running, or when the stream
    ///   is open — in which case the request is kept and the loop starts if the stream drops.
    @discardableResult
    func startPolling(interval: TimeInterval, round: @escaping PollRound) -> Bool {
        guard interval > 0 else { return false }

        pollLock.lock()
        guard pollTimer == nil else {
            pollLock.unlock()
            return false
        }
        // Held, not refused outright: `onConnect` fires once, so a loop asked for after the stream
        // opened would otherwise run alongside it for the rest of the session. A request already
        // held keeps its deadline: the docs say to call this on every foreground, and restarting
        // the countdown each time would let a flapping stream hold rounds back again.
        guard !streamOpen else {
            if pollRequest == nil { pollDeadline = .now() + interval }
            pollRequest = (interval, round)
            pollLock.unlock()
            return false
        }
        pollRequest = (interval, round)
        // The first round is one interval out, not immediate: init has already fetched, so firing
        // now would double the request every time polling is (re)started on foreground.
        let deadline = DispatchTime.now() + interval
        pollDeadline = deadline
        let timer = makePollTimerLocked(interval: interval, round: round, deadline: deadline)
        pollLock.unlock()

        timer.resume()
        return true
    }

    /// Stops the poll loop and forgets the request, so a stream dropping later does not bring it
    /// back. Safe to call when not polling.
    func stopPolling() {
        pollLock.lock()
        pollRequest = nil
        pollDeadline = nil
        pollFailures = 0
        pollRoundSkipped = false
        pollGeneration += 1
        let timer = pausePollingLocked()
        pollLock.unlock()
        timer?.cancel()
    }

    /// `handler` opened: pause the loop, but keep the request for when it drops. Ignored unless
    /// `handler` is the current stream — checked under the same lock as the pause, so a stream
    /// replaced in between can't pause the loop after its replacement resumed it.
    func streamDidOpen(from handler: SSEHandler?) {
        pollLock.lock()
        guard isCurrentStreamLocked(handler) else { pollLock.unlock(); return }
        streamOpen = true
        let timer = pausePollingLocked()
        pollLock.unlock()
        timer?.cancel()
    }

    /// `handler` is not open any more. Resumes a requested loop whether or not the stream intends
    /// to reconnect: a blocked stream retries indefinitely and never delivers, so waiting for it to
    /// give up would mean never polling — the outage this feature exists for.
    ///
    /// The loop resumes on the deadline it had, not a full interval from now. Restarting the
    /// countdown on every drop let a stream that opens and drops faster than the interval — a
    /// proxy that answers 200 and closes at once, reconnecting every few minutes at the backoff
    /// ceiling — hold every round back for the whole session. A deadline that passed while the
    /// stream was open waits `streamDropGrace` first, so a working stream that drops and
    /// reconnects within seconds costs no request.
    ///
    /// Every close of the current stream resumes polling, a cancelled task included. Our own
    /// cancellations never get here: `replaceStream` installs the new handler before cancelling the
    /// old one, and `deinit` has no `self` left to call. So a cancellation that does arrive came
    /// from elsewhere, and the handler does not reconnect after one — treating it as deliberate
    /// left the client with neither stream nor polling.
    ///
    /// - Returns: whether `handler` is the current stream; a replaced one's report is ignored.
    @discardableResult
    func streamDidClose(from handler: SSEHandler?) -> Bool {
        pollLock.lock()
        guard isCurrentStreamLocked(handler) else { pollLock.unlock(); return false }
        let timer = streamClosedLocked()
        pollLock.unlock()
        timer?.resume()
        return true
    }

    /// Marks the stream closed and rebuilds a requested loop. The caller resumes the returned timer
    /// after releasing `pollLock`.
    private func streamClosedLocked() -> DispatchSourceTimer? {
        streamOpen = false
        guard pollTimer == nil, let request = pollRequest else { return nil }
        let deadline = Self.resumeDeadline(kept: pollDeadline, now: .now(),
                                           interval: request.interval, grace: streamDropGrace)
        pollDeadline = deadline
        return makePollTimerLocked(interval: request.interval, round: request.round, deadline: deadline)
    }

    /// When a loop resumed after a stream drop fires: on the deadline it had while that is still
    /// ahead, or `grace` from now once it has passed. Never later than the kept deadline when it is
    /// ahead — so drops coming faster than the grace can't push a round back either: the first
    /// drop past the deadline sets one `grace` out, and the drops after it keep that.
    static func resumeDeadline(kept: DispatchTime?, now: DispatchTime,
                               interval: TimeInterval, grace: TimeInterval) -> DispatchTime {
        guard let kept else { return now + interval }
        return kept > now ? kept : now + grace
    }

    /// Creates and arms a loop; the caller resumes it after releasing `pollLock`.
    private func makePollTimerLocked(interval: TimeInterval, round: @escaping PollRound,
                                     deadline: DispatchTime) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        pollTimer = timer
        timer.setEventHandler { [weak self, weak timer] in
            guard let timer else { return }
            self?.pollOnce(timer: timer, interval: interval, round: round)
        }
        // One-shot, rearmed from each round's completion rather than repeating on a fixed cadence.
        // A repeating timer fires whether or not the previous round has finished: on a slow network
        // — the request timeout is 60s by default — rounds overlap and requests pile up, and every
        // one of them that fails bumps `pollFailures` on its own, so the backoff jumps several
        // steps at once for what is really a single outage. The reference SDK chains the same way.
        timer.schedule(deadline: deadline)
        return timer
    }

    /// Detaches the current loop; the caller cancels it after releasing `pollLock`.
    private func pausePollingLocked() -> DispatchSourceTimer? {
        let timer = pollTimer
        pollTimer = nil
        return timer
    }

    private func pollOnce(timer: DispatchSourceTimer, interval: TimeInterval, round: @escaping PollRound) {
        pollLock.lock()
        // A stopped or paused loop sends nothing. The handler can already be queued when the timer
        // is cancelled, or be waiting for this lock while `stopPolling()` holds it.
        guard pollTimer === timer else { pollLock.unlock(); return }
        // The round still out rearms this loop when it completes (`scheduleNextPoll`).
        guard !pollRoundInFlight else { pollRoundSkipped = true; pollLock.unlock(); return }
        pollRoundInFlight = true
        let generation = pollGeneration
        // Provisional, until the round's completion sets the real one: if a stream opens mid-round
        // the loop is paused, and the deadline it would leave behind — this round's — would let
        // the next round follow seconds after the stream drops.
        pollDeadline = .now() + interval
        pollLock.unlock()
        round { [weak self] error in
            self?.scheduleNextPoll(generation: generation, interval: interval, failed: error != nil)
        }
    }

    /// Arms the next round from the completion of the one that just finished.
    ///
    /// Every path through `fetchFeatures` reports a result — `prepareFeaturesData` calls the
    /// completion from a `defer` — so the chain cannot stall on a round that quietly returns.
    ///
    /// The loop rearmed is whichever is current: the one that sent the round, or one a stream drop
    /// resumed meanwhile, which waited for this round instead of overlapping it. None while a
    /// stream has the loop paused; the deadline set here is the one it resumes on. A round from
    /// before a `stopPolling()` (`generation`) neither counts towards the backoff nor moves the
    /// new loop's deadline — unless that loop came due and skipped its round waiting for this one,
    /// in which case it gets one an interval out.
    func scheduleNextPoll(generation: Int, interval: TimeInterval, failed: Bool) {
        pollLock.lock()
        pollRoundInFlight = false
        let skipped = pollRoundSkipped
        pollRoundSkipped = false
        guard generation == pollGeneration else {
            // The current loop's own deadline stands, unless it came due and skipped its round.
            guard skipped, let current = pollTimer else { pollLock.unlock(); return }
            let deadline = DispatchTime.now() + interval
            pollDeadline = deadline
            pollLock.unlock()
            current.schedule(deadline: deadline)
            return
        }
        pollFailures = failed ? pollFailures + 1 : 0
        let delay = Self.nextPollDelay(interval: interval, failures: pollFailures)
        lastPollDelay = delay
        let deadline = DispatchTime.now() + delay
        pollDeadline = deadline
        let current = pollTimer
        pollLock.unlock()
        current?.schedule(deadline: deadline)
    }

    /// The wait before the next round: the configured interval while rounds succeed, the backoff
    /// after failures — but never shorter than the interval. The backoff's five-minute ceiling is
    /// below a long interval (the README's own example polls every 300s), and without the floor a
    /// failing host was polled *more* often than a healthy one: a 3600s interval fell to 200–300s.
    static func nextPollDelay(interval: TimeInterval, failures: Int) -> TimeInterval {
        guard failures > 0 else { return interval }
        return max(interval, backoffDelay(interval: interval, failures: failures))
    }

    /// Exponential backoff with jitter, capped at `maxPollBackoff`. The jitter matters when many
    /// devices lose the same host at once: without it they all retry in lockstep and arrive as one
    /// burst. The base is capped at two thirds of the ceiling before the jitter (×1–1.5), so the
    /// delay never exceeds the ceiling and devices stuck at it still spread out. `nextPollDelay`
    /// keeps the result from undercutting the interval.
    static func backoffDelay(interval: TimeInterval, failures: Int) -> TimeInterval {
        let maxJitter = 1.5
        let exponential = interval * pow(2, Double(max(0, failures - 1)))
        let base = min(exponential, maxPollBackoff / maxJitter)
        return base * Double.random(in: 1.0...maxJitter)
    }

    /// Builds a stream handler and wires its callbacks, without opening it.
    ///
    /// Separate from `connectBackgroundSync` so the wiring can be driven in a test: the callbacks
    /// are what matters here, and reaching them through `connect()` would mean a unit test opening
    /// a real connection to whatever host it was configured with.
    func makeStreamingHandler(url: URL) -> SSEHandler {
        let streamingUpdate = SSEHandler(url: url)

        streamingUpdate.addEventListener(event: "features") { [weak self] id, event, data in
            guard let data = data, !data.isEmpty,
                  let jsonData = data.data(using: .utf8) else { return }
            self?.prepareFeaturesData(data: jsonData)
        }
        // Polling is paused once the stream is confirmed open, not when it is constructed. A
        // stream a proxy silently drops is exactly the case polling exists for, and constructing
        // one says nothing about whether it will ever deliver. The reference SDK retires its
        // poller from the same point, `onopen`.
        //
        // Known limit: a proxy that answers 200 and then holds the body pauses polling for as long
        // as it holds the connection. Pausing on the first event instead was considered and
        // rejected: the server need not send one until features change, so a healthy, quiet
        // stream would poll alongside it for the whole session — doubling requests in the common
        // case to cover a rare one.
        streamingUpdate.onConnect { [weak self, weak streamingUpdate] in
            self?.streamDidOpen(from: streamingUpdate)
        }

        // Any drop hands back to polling, if it was asked for (see `streamDidClose`). Beyond that
        // the handler owns reconnecting, so there is nothing to do while it still intends to come
        // back. Once it gives up, streaming is over for this instance and nothing else reports it,
        // which would otherwise leave features silently frozen — so log that much. That includes a
        // cancelled task: our own cancellations are filtered out before this (see `streamDidClose`).
        streamingUpdate.onDisconnect { [weak self, weak streamingUpdate] statusCode, willReconnect, error in
            guard let self, self.streamDidClose(from: streamingUpdate) else { return }
            guard willReconnect != true else { return }

            let reason = error?.localizedDescription ?? statusCode.map { "HTTP \($0)" } ?? "unknown reason"
            logger.error("Streaming stopped and will not reconnect: \(reason)")
        }
        return streamingUpdate
    }

    /// Whether `handler`'s callbacks still describe this view model's stream. When
    /// `connectBackgroundSync` replaces a stream, the old handler's cancellation can land after the
    /// new one has opened; taken at face value it would mark the stream closed and let polling run
    /// alongside it. With no handler installed — a test driving one it built — any handler counts.
    private func isCurrentStreamLocked(_ handler: SSEHandler?) -> Bool {
        guard let installed = installedStream else { return true }
        return installed === handler
    }

    func connectBackgroundSync(sseUrl: String) {
        guard let url = URL(string: sseUrl) else { return }
        let streamingUpdate = makeStreamingHandler(url: url)
        replaceStream(with: streamingUpdate)
        streamingUpdate.connect()
    }

    /// Installs `handler` as the stream, tearing down the one it replaces.
    ///
    /// The old handler's own disconnect report is ignored once it is replaced (see
    /// `isCurrentStream`), so the replacement is reported here instead: the old stream is gone and
    /// the new one has not opened, which is exactly when polling should run. Without this a stream
    /// that had been open left polling paused until the new one opened — for good, if it never did.
    /// Separate from `connectBackgroundSync` so a test can drive it without opening a connection.
    func replaceStream(with handler: SSEHandler) {
        pollLock.lock()
        let previous = installedStream
        installedStream = handler
        let timer = previous != nil ? streamClosedLocked() : nil
        pollLock.unlock()
        previous?.disconnect()
        timer?.resume()
    }
    
    deinit {
        installedStream?.disconnect()
        // Explicit rather than left to release: a round in flight holds the timer until its
        // network callback returns, and that round's completion must find nothing to rearm.
        pollLock.lock()
        let timer = pausePollingLocked()
        pollLock.unlock()
        timer?.cancel()
    }

    /// Reads the cache. `isRemote` is passed to the features callbacks only: saved groups and
    /// bandits are always reported as cached, even after a 304 or failed fetch, so stableSession's
    /// guards for cached sections apply.
    @discardableResult
    private func fetchCachedFeatures(logging: Bool = false, isRemote: Bool = false) -> SDKError? {
        var occurredError: SDKError? = nil
        // Check for cache data
        if let data = manager.getContent(fileName: Constants.featureCache) {
            let decoder = JSONDecoder()
            // The network and preload paths cache features already decrypted, so plain JSON comes
            // first even with an encryption key; an encrypted string is still read for older caches.
            if let features = try? decoder.decode(Features.self, from: data) {
                // Call Success Delegate with mention of data available but its not remote
                delegate?.featuresFetchedSuccessfully(features: features, isRemote: isRemote)
            } else if let encryptedString = String(data: data, encoding: .utf8), let encryptionKey, !encryptionKey.isEmpty {
                let crypto: CryptoProtocol = Crypto()
                if let features = crypto.getFeaturesFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) {
                    delegate?.featuresFetchedSuccessfully(features: features, isRemote: isRemote)
                } else {
                    let error = SDKError.failedParsedEncryptedData
                    delegate?.featuresFetchFailed(error: error, isRemote: isRemote)
                    if logging { logger.error("Failed get features from cached encrypted features") }
                    return error
                }
            } else {
                let error = SDKError.failedParsedData
                delegate?.featuresFetchFailed(error: error, isRemote: isRemote)
                occurredError = error
                if logging { logger.error("Failed parse local data") }
            }
        } else {
            let error = SDKError.failedToLoadData
            delegate?.featuresFetchFailed(error: error, isRemote: isRemote)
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
                delegate?.savedGroupsCleared(isRemote: false)
            } else if let savedGroups = try? JSONDecoder().decode(JSON.self, from: savedGroupsData),
                      savedGroups.type == .dictionary {
                delegate?.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: false)
            } else if let encryptionKey, !encryptionKey.isEmpty,
                      let encryptedString = String(data: savedGroupsData, encoding: .utf8),
                      let savedGroups = Crypto().getSavedGroupsFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) {
                delegate?.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: false)
            }
        }

        if let contextualBanditsData = manager.getContent(fileName: Constants.contextualBanditsCache) {
            if contextualBanditsData.isEmpty {
                delegate?.contextualBanditsCleared(isRemote: false)
            } else if let contextualBandits = try? JSONDecoder().decode(JSON.self, from: contextualBanditsData),
                      contextualBandits.type == .dictionary {
                delegate?.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: false)
            } else if let encryptionKey, !encryptionKey.isEmpty,
                      let encryptedString = String(data: contextualBanditsData, encoding: .utf8),
                      let contextualBandits = Crypto().getContextualBanditsFromEncryptedFeatures(encryptedString: encryptedString, encryptionKey: encryptionKey) {
                delegate?.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: false)
            }
        }
        return occurredError
    }
    
    
    /// Fetch Features
    ///
    /// `completion` reports the outcome of *this* call. The delegate callback cannot serve that
    /// purpose: every refresh source shares it — init, the SSE stream, a manual refresh — so a
    /// caller waiting on the delegate can be resumed by someone else's fetch.
    /// - Parameter force: fetch even while the cached features are fresh. Remote-eval results
    ///   depend on the request's attributes and forced values, so a change to those must refetch.
    func fetchFeatures(apiUrl: String?, remoteEval: Bool = false, payload: RemoteEvalParams? = nil, force: Bool = false, completion: ((SDKError?) -> Void)? = nil) {
        let finish: (SDKError?, Bool) -> Void = { [weak self] error, isRemote in
            self?.delegate?.featuresUpdateIsComplete(error: error, isRemote: isRemote)
            completion?(error)
        }

        // Check for cache data. A forced fetch skips it: the in-memory state is already current,
        // and the reply replaces it.
        if !force {
            fetchCachedFeatures(logging: true)
        }
        guard let apiUrl else {
            finish(.invalidAPIURL, false)
            return
        }
        guard force || isCacheExpired() else {
            finish(nil, true)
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
                //
                // Its own caller still has to be resumed, though — an async `evaluate()` would
                // otherwise wait forever. It is parked until the newest request settles and then
                // gets that request's outcome, which is what it asked for: results for the current
                // inputs. If the newest request has already settled, it resumes at once.
                var isCurrent = false
                var resumeNow = false
                self.performLocked {
                    isCurrent = request == self.latestRemoteEvalRequest
                    guard !isCurrent, let completion else { return }
                    if self.settledRemoteEvalRequest == self.latestRemoteEvalRequest {
                        resumeNow = true
                    } else {
                        self.supersededRemoteEvalCompletions.append(completion)
                    }
                }
                guard isCurrent else {
                    if resumeNow { completion?(nil) }
                    return
                }
                let settle: (SDKError?) -> Void = { error in
                    var parked: [(SDKError?) -> Void] = []
                    self.performLocked {
                        self.settledRemoteEvalRequest = request
                        parked = self.supersededRemoteEvalCompletions
                        self.supersededRemoteEvalCompletions = []
                    }
                    completion?(error)
                    parked.forEach { $0(error) }
                }
                switch result {
                case .success(let data):
                    self.prepareFeaturesData(data: data, completion: settle)
                case .failure(let error):
                    logger.error("Failed get features: \(error.localizedDescription)")
                    let error: SDKError = .failedToLoadData
                    self.delegate?.featuresFetchFailed(error: error, isRemote: true)
                    self.delegate?.featuresUpdateIsComplete(error: error, isRemote: true)
                    settle(error)
                }
            }
        } else {
            dataSource.fetchFeatures(apiUrl: apiUrl) { result in
                switch result {
                case .success(let data):
                    self.prepareFeaturesData(data: data, completion: completion)
                case .failure(let error):
                    if (error as NSError).code == 304 {
                        self.refreshExpiresAt()
                        let fetchCachedFeaturesError = self.fetchCachedFeatures(isRemote: true)
                        finish(fetchCachedFeaturesError, true)
                        return
                    }
                    logger.info("Failed to get features from remote: \(error.localizedDescription)")
                    let sdkError: SDKError = .failedToFetchData(error)
                    self.delegate?.featuresFetchFailed(error: sdkError, isRemote: true)
                    self.fetchCachedFeatures(isRemote: true)
                    finish(sdkError, true)
                }
            }
        }
    }
    
    private func performLocked(_ body: () -> Void) {
        if let delegate { delegate.performLocked(body) } else { body() }
    }

    /// Cache API Response and push success event
    func prepareFeaturesData(data: Data, completion: ((SDKError?) -> Void)? = nil) {
        // Call Success Delegate with mention of data available with remote
        var occurredError: SDKError? = nil
        defer {
            delegate?.featuresUpdateIsComplete(error: occurredError, isRemote: true)
            completion?(occurredError)
        }

        let decoder = JSONDecoder()
        if let jsonPetitions = try? decoder.decode(FeaturesDataModel.self, from: data) {
            delegate?.featuresAPIModelSuccessfully(model: jsonPetitions)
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
                        delegate?.featuresFetchedSuccessfully(features: features, isRemote: true)
                    } else {
                        let error: SDKError = .failedEncryptedFeatures
                        delegate?.featuresFetchFailed(error: error, isRemote: true)
                        occurredError = error
                        logger.error("Failed get features from encrypted features")
                        return
                    }
                } else {
                    let error: SDKError = .failedMissingKey
                    delegate?.featuresFetchFailed(error: error, isRemote: true)
                    occurredError = error
                    logger.error("Failed get encryption key or it's empty")
                    return
                }
            } else if let features = jsonPetitions.features {
                if let featureData = try? JSONEncoder().encode(features) {
                    manager.saveContent(fileName: Constants.featureCache, content: featureData)
                    refreshExpiresAt()
                }
                delegate?.featuresFetchedSuccessfully(features: features, isRemote: true)
            } else {
                let error: SDKError = .failedMissingKey
                delegate?.featuresFetchFailed(error: error, isRemote: true)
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
                    delegate?.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: true)
                } else {
                    let error: SDKError = .failedEncryptedSavedGroups
                    delegate?.savedGroupsFetchFailed(error: .failedEncryptedSavedGroups, isRemote: true)
                    occurredError = error
                    // No return: the features are already applied, so the bandits still need theirs
                    logger.error("Failed get saved groups from encrypted saved groups")
                }
            } else if let savedGroups = jsonPetitions.savedGroups {
                if let savedGroupsData = try? JSONEncoder().encode(savedGroups) {
                    manager.saveContent(fileName: Constants.savedGroupsCache, content: savedGroupsData)
                }
                delegate?.savedGroupsFetchedSuccessfully(savedGroups: savedGroups, isRemote: true)
            } else {
                // The payload carries no saved groups. Clear them like the bandits below, so a later
                // launch doesn't pair these features with an earlier payload's groups.
                manager.saveContent(fileName: Constants.savedGroupsCache, content: Data())
                delegate?.savedGroupsCleared(isRemote: true)
            }

            if let encryptedContextualBandits = jsonPetitions.encryptedContextualBandits, !encryptedContextualBandits.isEmpty {
                let crypto = Crypto()
                if let encryptionKey, !encryptionKey.isEmpty,
                   let contextualBandits = crypto.getContextualBanditsFromEncryptedFeatures(encryptedString: encryptedContextualBandits, encryptionKey: encryptionKey) {
                    if let encryptedContextualBanditsData = encryptedContextualBandits.data(using: .utf8) {
                        manager.saveContent(fileName: Constants.contextualBanditsCache, content: encryptedContextualBanditsData)
                    } else {
                        logger.error("Failed encode contextual bandits")
                    }
                    delegate?.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: true)
                } else {
                    let error: SDKError = .failedEncryptedContextualBandits
                    delegate?.contextualBanditsFetchFailed(error: error, isRemote: true)
                    occurredError = error
                    logger.error("Failed get contextual bandits from encrypted contextual bandits")
                    return
                }
            } else if let contextualBandits = jsonPetitions.contextualBandits {
                if let contextualBanditsData = try? JSONEncoder().encode(contextualBandits) {
                    manager.saveContent(fileName: Constants.contextualBanditsCache, content: contextualBanditsData)
                }
                delegate?.contextualBanditsFetchedSuccessfully(contextualBandits: contextualBandits, isRemote: true)
            } else {
                // The payload carries no bandit definitions. Without this branch a previously cached
                // definition would survive both in memory and on disk, and rules would keep bucketing
                // on stale weights and a stale banditVersion instead of falling back to the aggregate
                // weights, which is the documented behaviour for a missing reference.
                manager.saveContent(fileName: Constants.contextualBanditsCache, content: Data())
                delegate?.contextualBanditsCleared(isRemote: true)
            }
        } else {
            let error: SDKError = .failedParsedData
            delegate?.featuresFetchFailed(error: .failedParsedData, isRemote: true)
            occurredError = error
            logger.error("Failed get features data model")
            return
        }
    }
    
}
