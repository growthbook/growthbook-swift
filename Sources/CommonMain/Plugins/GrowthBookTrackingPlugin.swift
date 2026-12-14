import Foundation

/// A built-in GrowthBook plugin that batches experiment and feature evaluation events
/// and POSTs them to the GrowthBook ingest endpoint.
///
/// **Wire contract**
/// - Endpoint:  POST `{ingestorHost}/track?client_key={clientKey}`
/// - Default host: `https://us1.gb-ingest.com`
/// - Body: a plain JSON array of `IngestEnvelope` payloads
/// - Headers: `Content-Type: application/json`, `User-Agent: growthbook-swift-sdk/{version}`
///
/// If initialised with an empty `clientKey` the plugin degrades to no-op behaviour
/// so it never crashes the host app.
public final class GrowthBookTrackingPlugin: NSObject, GrowthBookPlugin {

    // MARK: - Config

    public struct Config {
        public let ingestorHost: String
        public let batchSize: Int
        public let batchTimeout: TimeInterval
        /// How many recent event keys to remember when suppressing duplicates. Zero turns
        /// deduplication off and sends every evaluation.
        ///
        /// Feature evaluations are keyed per user (see `dedupeKeyAttributes`), so an app that
        /// evaluates for many users fills the cache faster, and an evicted key is sent again
        /// for a user who is still active. Exposures share the same cache, so they are evicted
        /// sooner too and an unchanged `Experiment Viewed` can be re-sent. Raise it if one process
        /// sees many users or reads many flags.
        public let dedupeCacheSize: Int
        /// Attributes that identify *who* a feature evaluation belongs to, and the only ones that
        /// enter its dedupe key.
        ///
        /// A `Feature Evaluated` event names no unit of its own, so without any of these two
        /// people reading the same flag to the same value collapse into one event. Keying on the
        /// whole attribute map would fix that and cause the opposite problem: `sessionCount`,
        /// `appVersion` or `lastSeen` move on their own, and every move would re-report every
        /// feature.
        ///
        /// This is deliberately narrower than the reference SDK's option of the same name. In
        /// `growthbook-tracking.ts` a configured `dedupeKeyAttributes` goes into the key of every
        /// deduped event, `Experiment Viewed` included; here it applies to `Feature Evaluated`
        /// only. An exposure already carries its identity — `hashAttribute` and `hashValue` are in
        /// its properties — so adding attributes would only re-report one assignment whenever one
        /// of them moved. The JS default is also empty, where this one is not.
        ///
        /// Defaults to `id`, `user_id`, `device_id` and `anonymous_id`: the identifiers the ingest
        /// envelope already treats as identity, none of which move within a session. Absent ones
        /// are skipped, so an app that only sets `id` keys on `id` alone. `session_id` and
        /// `page_id` are left out because they do move. An app keyed on anything else — `userId`,
        /// `accountId`, any camelCase spelling — must add it here, since none of those match the
        /// default and its users would collapse into one again. Matching is exact and
        /// case-sensitive — `ID` or `Id` don't match `id` — and only top-level attributes count,
        /// so an identifier nested under an object (`user.id`) gives no identity either. The
        /// plugin logs a warning once if none of these is present on a feature evaluation.
        /// An object or array named here is keyed whole, so every field inside it is part of the
        /// identity: with `user = { id, lastSeen }`, each `lastSeen` update re-reports every
        /// feature. Name a scalar where possible; an object must hold only fields that don't move.
        /// Empty means no identity in the key at all, which is what the single-user reference SDK
        /// does by default.
        public let dedupeKeyAttributes: [String]
        /// When false, feature evaluations stop being reported. Experiment exposures and events
        /// raised through `logEvent` are unaffected — an app that only needs exposures can drop
        /// the far larger volume of usage events without losing its experiment data.
        public let enableFeatureUsageEvents: Bool

        public static let defaultIngestorHost = "https://us1.gb-ingest.com"
        public static let defaultBatchSize    = 100
        public static let defaultBatchTimeout: TimeInterval = 10.0
        public static let defaultDedupeCacheSize = 1000
        public static let defaultDedupeKeyAttributes = ["id", "user_id", "device_id", "anonymous_id"]

        public init(
            ingestorHost: String = defaultIngestorHost,
            batchSize: Int = defaultBatchSize,
            batchTimeout: TimeInterval = defaultBatchTimeout,
            dedupeCacheSize: Int = defaultDedupeCacheSize,
            dedupeKeyAttributes: [String] = defaultDedupeKeyAttributes,
            enableFeatureUsageEvents: Bool = true
        ) {
            self.ingestorHost = ingestorHost
            self.batchSize = batchSize
            self.batchTimeout = batchTimeout
            self.dedupeCacheSize = dedupeCacheSize
            self.dedupeKeyAttributes = dedupeKeyAttributes
            self.enableFeatureUsageEvents = enableFeatureUsageEvents
        }
    }

    // MARK: - State

    private static let sdkVersion = gbSdkVersion

    /// Readable internally so a test can see what the Objective-C initialisers configured.
    let config: Config

    // All mutable state is accessed exclusively from `queue`.
    private var clientKey: String = ""
    private var isInitialized = false
    /// An event waiting to be sent, together with the cache entry admitting it created. The entry
    /// travels with the event so that a batch which fails withdraws exactly the entries it made,
    /// and not an identical one a later batch has since put there.
    private struct BufferedEvent {
        let event: IngestEvent
        let dedupeEntry: DedupeCache.Entry?
    }

    private var eventQueue: [BufferedEvent] = []
    private var flushTimer: DispatchSourceTimer?
    private let dedupeCache: DedupeCache

    private let queue = DispatchQueue(label: "com.growthbook.tracking-plugin", qos: .utility)
    // Used to detect re-entrant calls to close() from deinit triggered on the queue thread.
    private static let queueKey = DispatchSpecificKey<Bool>()
    // Tracks sends that already left `eventQueue`, so close() can wait for them too.
    private let inFlight = DispatchGroup()

    private let urlSession: URLSession
    // Non-nil only in tests — bypasses URLSession entirely.
    private let sendHandler: ((URLRequest, @escaping (Bool) -> Void) -> Void)?

    // MARK: - Init

    public init(config: Config = Config()) {
        self.config = config
        self.dedupeCache = DedupeCache(capacity: config.dedupeCacheSize)

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.urlCache = nil
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.urlSession = URLSession(configuration: sessionConfig)
        self.sendHandler = nil
        super.init()
        queue.setSpecific(key: Self.queueKey, value: true)
    }

    /// Objective-C entry point. `Config` is a Swift struct and cannot cross the bridge, so its
    /// fields are taken individually here.
    @objc public convenience init(
        ingestorHost: String,
        batchSize: Int,
        batchTimeout: TimeInterval,
        dedupeCacheSize: Int,
        enableFeatureUsageEvents: Bool
    ) {
        self.init(config: Config(
            ingestorHost: ingestorHost,
            batchSize: batchSize,
            batchTimeout: batchTimeout,
            dedupeCacheSize: dedupeCacheSize,
            enableFeatureUsageEvents: enableFeatureUsageEvents
        ))
    }

    /// Objective-C entry point that also names the identifying attributes for feature usage — see
    /// `Config.dedupeKeyAttributes`. A separate initialiser so the one above keeps its selector;
    /// without this an Objective-C app was stuck with the default, and one identifying users by
    /// anything else had them collapse into one event with no way to fix it.
    @objc public convenience init(
        ingestorHost: String,
        batchSize: Int,
        batchTimeout: TimeInterval,
        dedupeCacheSize: Int,
        dedupeKeyAttributes: [String],
        enableFeatureUsageEvents: Bool
    ) {
        self.init(config: Config(
            ingestorHost: ingestorHost,
            batchSize: batchSize,
            batchTimeout: batchTimeout,
            dedupeCacheSize: dedupeCacheSize,
            dedupeKeyAttributes: dedupeKeyAttributes,
            enableFeatureUsageEvents: enableFeatureUsageEvents
        ))
    }

    /// Objective-C entry point using the defaults.
    @objc public convenience override init() {
        self.init(config: Config())
    }

    // Internal — lets tests intercept requests without URLProtocol. The completion reports whether
    // the send succeeded, which decides if the batch's dedupe keys survive.
    init(
        config: Config = Config(),
        send: @escaping (URLRequest, @escaping (Bool) -> Void) -> Void
    ) {
        self.config = config
        self.dedupeCache = DedupeCache(capacity: config.dedupeCacheSize)
        let sessionConfig = URLSessionConfiguration.default
        self.urlSession = URLSession(configuration: sessionConfig)
        self.sendHandler = send
        super.init()
        queue.setSpecific(key: Self.queueKey, value: true)
    }


    deinit {
        close()
    }

    // MARK: - GrowthBookPlugin

    public func initialize(clientKey: String) {
        guard !clientKey.isEmpty else { return }
        queue.async {
            self.clientKey = clientKey
            self.isInitialized = true
            self.startTimer()
        }
    }

    public func onExperimentViewed(experiment: Experiment, result: ExperimentResult, attributes: JSON?) {
        queue.async {
            guard self.isInitialized else { return }
            self.enqueue(.experimentViewed(ExperimentViewedEvent(experiment: experiment, result: result, attributes: attributes ?? JSON([:]))))
        }
    }

    public func onFeatureEvaluated(featureKey: String, result: FeatureResult, attributes: JSON?) {
        guard config.enableFeatureUsageEvents else { return }
        queue.async {
            guard self.isInitialized else { return }
            let event = FeatureEvaluatedEvent(featureKey: featureKey, result: result, attributes: attributes ?? JSON([:]),
                                              dedupeKeyAttributes: self.config.dedupeKeyAttributes)
            self.warnOnceIfNoIdentity(event)
            self.enqueue(.featureEvaluated(event))
        }
    }

    /// How many times the missing-identity warning was logged: at most once. Written on `queue`;
    /// read it after a `queue.sync` such as `flush()`. A count rather than a flag so a test can
    /// tell "once" from "on every evaluation".
    private(set) var noIdentityWarnings = 0

    /// Logs once per plugin, from `queue`, when a feature evaluation carries none of
    /// `dedupeKeyAttributes`. A misconfigured identity — `userId` where the default expects `id` —
    /// otherwise stays silent while every user collapses into one.
    ///
    /// Skipped while deduplication is off (nothing is collapsed then), while the attributes are
    /// still empty, and while a configured key is present but holds no identity. The last two are
    /// a correct configuration before the user is known: an app that loads its user asynchronously
    /// evaluates once before `setAttributes`, and a logged-out app sets a placeholder like
    /// `id: ""`. Warning then would spend the one warning on them and miss a real misconfiguration
    /// later, such as an id set under another name (`userId`), which is what this is for.
    private func warnOnceIfNoIdentity(_ event: FeatureEvaluatedEvent) {
        guard noIdentityWarnings == 0, config.dedupeCacheSize > 0, !config.dedupeKeyAttributes.isEmpty,
              !event.attributes.dictionaryValue.isEmpty,
              !config.dedupeKeyAttributes.contains(where: { event.attributes[$0].exists() }) else { return }
        noIdentityWarnings += 1
        logger.warning("GrowthBookTrackingPlugin: none of dedupeKeyAttributes \(config.dedupeKeyAttributes) is set on the " +
                       "evaluated attributes, so feature usage from different users is deduplicated together. " +
                       "Add the attribute that identifies your users (matching is exact and case-sensitive).")
    }

    public func logEvent(eventName: String, properties: JSON?, attributes: JSON?) {
        queue.async {
            guard self.isInitialized else { return }
            self.enqueue(.custom(CustomEvent(eventName: eventName, properties: properties, attributes: attributes ?? JSON([:]))))
        }
    }

    /// Sends whatever is buffered and waits for every request already accepted to finish, leaving
    /// the plugin running.
    ///
    /// The wait is capped at `batchTimeout`, so a request slower than that is still in flight when
    /// this returns — a hung connection delays the caller by at most that long rather than
    /// indefinitely, at the cost of making the return no proof of delivery.
    ///
    /// The timer keeps its schedule: this is the call an app makes on the way to the background,
    /// where the buffer must be delivered but recording resumes on the next foreground. `close`
    /// is the one that ends the plugin.
    public func flush() {
        if DispatchQueue.getSpecific(key: Self.queueKey) == true {
            flushAndWaitOnQueue()
        } else {
            queue.sync { self.flushAndWaitOnQueue() }
        }
    }

    public func close() {
        if DispatchQueue.getSpecific(key: Self.queueKey) == true {
            // Already on the queue (e.g. deinit triggered by a queue closure).
            // Execute inline to avoid deadlocking on queue.sync.
            closeOnQueue()
        } else {
            // queue.sync waits for all pending work then runs closeOnQueue.
            // The closure completes fully before sync returns — no retain-after-deinit issue.
            queue.sync { self.closeOnQueue() }
        }
    }

    // MARK: - Private helpers (called from queue)

    private func enqueue(_ event: IngestEvent) {
        // A flag that is read on every screen produces the same evaluation over and over; sending
        // each one costs bandwidth and tells the ingestor nothing it did not already have.
        var entry: DedupeCache.Entry?
        if let key = event.dedupeKey {
            guard let admitted = dedupeCache.admit(key) else { return }
            entry = admitted
        }

        eventQueue.append(BufferedEvent(event: event, dedupeEntry: entry))
        if eventQueue.count >= config.batchSize {
            flushOnQueue()
        }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + config.batchTimeout, repeating: config.batchTimeout)
        timer.setEventHandler { [weak self] in self?.flushOnQueue() }
        timer.resume()
        flushTimer = timer
    }

    private func flushOnQueue() {
        let events = eventQueue
        eventQueue = []
        guard !events.isEmpty else { return }
        post(buffered: events, completion: nil)
    }

    private func flushAndWaitOnQueue() {
        flushOnQueue()
        // Waiting on the buffer alone would return immediately whenever a flush has just handed its
        // events to a request, so wait on the in-flight sends — the batch above is one of them.
        _ = inFlight.wait(timeout: .now() + config.batchTimeout)
    }

    private func closeOnQueue() {
        // Dropping this makes the plugin inert even if a callback reaches it after shutdown. The
        // registry latches too, but it releases its lock before dispatching, so an evaluation can
        // pass that check and arrive here while a concurrent close is finishing. Anything already
        // queued behind this runs first — the serial queue orders it — so events admitted before
        // shutdown are still delivered by the flush below.
        isInitialized = false

        flushTimer?.cancel()
        flushTimer = nil
        let events = eventQueue
        eventQueue = []
        if !events.isEmpty {
            post(buffered: events, completion: nil)
        }
        // Waiting on `eventQueue` alone would return immediately whenever a flush has just
        // handed its events to a request, so wait on the in-flight sends instead — the batch
        // posted above is one of them.
        _ = inFlight.wait(timeout: .now() + config.batchTimeout)
    }

    private func post(buffered: [BufferedEvent], completion: (() -> Void)?) {
        let key = clientKey
        let events = buffered.map(\.event)

        // The entries were recorded when these events were accepted, before anything was known
        // about whether they would arrive. A batch that never lands has to give them back, or the
        // evaluations it carried stay suppressed — and because re-evaluating one refreshes its
        // place in the cache, they would never age out either.
        let dedupeEntries = buffered.compactMap(\.dedupeEntry)

        guard
            let body = try? JSONEncoder().encode(events),
            let url = URL(string: "\(config.ingestorHost)/track?client_key=\(key)")
        else {
            releaseDedupeEntries(dedupeEntries)
            completion?()
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("growthbook-swift-sdk/\(Self.sdkVersion)", forHTTPHeaderField: "User-Agent")

        // Balanced in `finish`, which every send path calls exactly once.
        inFlight.enter()
        let finish: (Bool) -> Void = { [weak self, inFlight] succeeded in
            if !succeeded { self?.releaseDedupeEntries(dedupeEntries) }
            inFlight.leave()
            completion?()
        }

        if let handler = sendHandler {
            handler(request, finish)
        } else {
            urlSession.dataTask(with: request) { _, response, error in
                // No response at all is a failure; a response the ingestor rejected is one too.
                // Anything 2xx counts as delivered — the body is not read.
                let status = (response as? HTTPURLResponse)?.statusCode
                finish(error == nil && (status.map { (200..<300).contains($0) } ?? false))
            }.resume()
        }
    }

    /// Lets a failed batch's events be reported again. Dispatched onto the queue when called from
    /// a URLSession callback; run inline when the caller is already on it, so a send that fails
    /// synchronously has given the keys back before the next event is admitted.
    private func releaseDedupeEntries(_ entries: [DedupeCache.Entry]) {
        guard !entries.isEmpty else { return }

        if DispatchQueue.getSpecific(key: Self.queueKey) == true {
            for entry in entries { dedupeCache.withdraw(entry) }
        } else {
            queue.async { for entry in entries { self.dedupeCache.withdraw(entry) } }
        }
    }
}
