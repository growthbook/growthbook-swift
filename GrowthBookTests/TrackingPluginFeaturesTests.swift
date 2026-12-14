import XCTest
@testable import GrowthBook

/// Covers the tracking plugin's missing features from growthbook-swift#193: deduplication,
/// `logEvent`, and the switch that turns feature usage events off.
final class TrackingPluginFeaturesTests: XCTestCase {

    // MARK: - Helpers

    /// Collects every event that actually reached the wire, across all batches.
    private final class Recorder {
        private let lock = NSLock()
        private var _events: [[String: Any]] = []

        var events: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _events }
        var eventNames: [String] { events.compactMap { $0["event_name"] as? String } }

        func record(_ request: URLRequest) {
            guard
                let body = request.httpBody,
                let batch = try? JSONSerialization.jsonObject(with: body) as? [[String: Any]]
            else { return }
            lock.lock(); defer { lock.unlock() }
            _events.append(contentsOf: batch)
        }
    }

    /// `batchTimeout` is long so nothing is sent until `close()`, keeping the assertions about
    /// what was buffered rather than about timing.
    private func makePlugin(
        dedupeCacheSize: Int = GrowthBookTrackingPlugin.Config.defaultDedupeCacheSize,
        dedupeKeyAttributes: [String] = GrowthBookTrackingPlugin.Config.defaultDedupeKeyAttributes,
        enableFeatureUsageEvents: Bool = true,
        into recorder: Recorder
    ) -> GrowthBookTrackingPlugin {
        GrowthBookTrackingPlugin(
            config: .init(
                batchSize: 10_000,
                batchTimeout: 600,
                dedupeCacheSize: dedupeCacheSize,
                dedupeKeyAttributes: dedupeKeyAttributes,
                enableFeatureUsageEvents: enableFeatureUsageEvents
            )
        ) { request, completion in
            recorder.record(request)
            completion(true)
        }
    }

    private func featureResult(value: JSON = JSON(true), ruleId: String = "rule-1") -> FeatureResult {
        FeatureResult(value: value, isOn: true, source: "force",
                      experiment: nil, result: nil, ruleId: ruleId)
    }

    /// Experiment keys are unique per test: `ExperimentHelper.shared` dedupes tracked exposures in
    /// a process-wide set, so two tests sharing a key would silence each other.
    private func experiment(key: String) -> Experiment {
        Experiment(key: key, variations: [JSON(0), JSON(1)])
    }

    private func experimentResult(key: String = "1", hashValue: String = "user-1") -> ExperimentResult {
        ExperimentResult(inExperiment: true, variationId: 1, value: JSON(1),
                         hashAttribute: "id", hashValue: hashValue, key: key)
    }

    // MARK: - Deduplication

    /// The reported problem: a flag read on every screen queues an identical event each time.
    func testRepeatedIdenticalFeatureEvaluationsAreSentOnce() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        for _ in 0..<5 {
            plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        }
        plugin.close()

        XCTAssertEqual(recorder.eventNames, ["Feature Evaluated"])
    }

    /// The issue text only names feature evaluations, but the reference SDK dedupes exposures too,
    /// and an exposure repeats just as readily.
    func testRepeatedIdenticalExperimentExposuresAreSentOnce() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        for _ in 0..<5 {
            plugin.onExperimentViewed(experiment: experiment(key: "dedupe-exposure"),
                                      result: experimentResult(), attributes: nil)
        }
        plugin.close()

        XCTAssertEqual(recorder.eventNames, ["Experiment Viewed"])
    }

    /// Deduping must key on what the event says, not merely on the feature it is about —
    /// otherwise a flag that flips value would report only its first state.
    func testADifferentEvaluationOfTheSameFeatureIsNotADuplicate() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(value: JSON(true)), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(value: JSON(false)), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(value: JSON(true), ruleId: "rule-2"), attributes: nil)
        plugin.close()

        XCTAssertEqual(recorder.events.count, 3)
    }

    /// Feature usage belongs to whoever was evaluated, and nothing in the event itself says who
    /// that was. Two people reading the same flag to the same value are two evaluations, not a
    /// repeat of one — so the attributes are part of the key.
    func testADifferentUserReadingTheSameFlagIsReported() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["id": "user-A"]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["id": "user-B"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 2,
                       "The second user's evaluation is dropped before it is ever queued")
    }

    /// The flip side: the same user re-reading the same flag is still one event. Deduping has to
    /// keep working, or a flag read on every screen floods the ingestor.
    func testTheSameUserRereadingTheSameFlagIsStillDeduped() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        for _ in 0..<5 {
            plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                      attributes: JSON(["id": "user-A", "plan": "pro"]))
        }
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1)
    }

    /// The key is a serialization of a dictionary, and dictionary ordering is not stable between
    /// encodes. Without sorting, the same user would look like a new one at random.
    func testAttributeOrderDoesNotSplitTheKey() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeKeyAttributes: ["id", "plan", "country"], into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["id": "user-A", "plan": "pro", "country": "UA"]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["country": "UA", "id": "user-A", "plan": "pro"]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["plan": "pro", "country": "UA", "id": "user-A"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1)
    }

    /// Nested attributes have to sort too, or an app that nests its user object gets the same
    /// random re-reporting one level down.
    func testNestedAttributeOrderDoesNotSplitTheKey() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeKeyAttributes: ["user"], into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["user": ["id": "A", "tier": "gold"]]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["user": ["tier": "gold", "id": "A"]]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1)
    }

    /// The nested test above only proves anything if an object attribute gives an identity: two
    /// different users nested under it must not collapse into one.
    func testAnObjectAttributeConfiguredAsTheIdentityTellsUsersApart() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeKeyAttributes: ["user"], into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["user": ["id": "A"]]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["user": ["id": "B"]]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 2)
    }

    /// A numeric id and its string form are the same user, as bucketing treats them; the ingest
    /// envelope already writes identifiers as strings.
    func testANumericIdAndItsStringFormAreTheSameUser() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["id": 123]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["id": "123"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1)
    }

    // MARK: - Missing-identity warning

    /// Fires once for a key none of whose attributes are set, however many evaluations follow.
    func testTheMissingIdentityWarningFiresOnceForAMisconfiguredKey() {
        let plugin = makePlugin(dedupeKeyAttributes: ["userId"], into: Recorder())
        plugin.initialize(clientKey: "sdk-test")

        for user in ["a", "b", "c"] {
            plugin.onFeatureEvaluated(featureKey: "flag", result: featureResult(), attributes: JSON(["id": user]))
        }
        plugin.flush()

        XCTAssertEqual(plugin.noIdentityWarnings, 1)
        plugin.close()
    }

    /// Never while the attributes are still empty — an app loading its user evaluates once before
    /// `setAttributes` — nor while a configured key holds a logged-out placeholder, nor when
    /// nothing is being collapsed, nor when the identity is present.
    func testTheMissingIdentityWarningStaysQuietWhenNothingIsMisconfigured() {
        let cases: [(String, GrowthBookTrackingPlugin, JSON)] = [
            ("empty attributes", makePlugin(into: Recorder()), JSON([String: JSON]())),
            ("identity present", makePlugin(into: Recorder()), JSON(["id": "a"])),
            ("logged-out placeholder", makePlugin(into: Recorder()), JSON(["id": "", "appVersion": "1.0"])),
            ("dedupe off", makePlugin(dedupeCacheSize: 0, dedupeKeyAttributes: ["userId"], into: Recorder()), JSON(["id": "a"])),
            ("no identity asked for", makePlugin(dedupeKeyAttributes: [], into: Recorder()), JSON(["id": "a"])),
        ]
        for (label, plugin, attributes) in cases {
            plugin.initialize(clientKey: "sdk-test")
            plugin.onFeatureEvaluated(featureKey: "flag", result: featureResult(), attributes: attributes)
            plugin.flush()
            XCTAssertEqual(plugin.noIdentityWarnings, 0, label)
            plugin.close()
        }
    }

    /// Identity follows bucketing's rules: a logged-out placeholder (`id: ""`), zero or a bool is
    /// no identity, so it can't make every logged-out user one "user".
    func testPlaceholderIdsAreNoIdentity() {
        let result = featureResult()
        for placeholder in [JSON(""), JSON(0), JSON(true)] {
            let event = FeatureEvaluatedEvent(featureKey: "my-flag", result: result, attributes: JSON(["id": placeholder]))
            XCTAssertNil(event.identity, "\(placeholder) must not count as a user")
        }
    }

    /// A plugin that builds the event itself, without saying which attributes identify the user,
    /// gets the tracking plugin's default identity rather than none — none was the bug.
    func testTheEventsOwnInitialiserDefaultsToTheStandardIdentity() {
        let result = featureResult()
        let a = FeatureEvaluatedEvent(featureKey: "my-flag", result: result, attributes: JSON(["id": "A"]))
        let b = FeatureEvaluatedEvent(featureKey: "my-flag", result: result, attributes: JSON(["id": "B"]))
        XCTAssertNotEqual(a.dedupeKey, b.dedupeKey)
    }

    /// The reason the key is narrowed to the identifying attributes rather than taking the whole
    /// map. `sessionCount`, `appVersion`, `lastSeen` move on their own; keying on all of them
    /// would re-report every feature on every move — the same churn that keeps exposures off the
    /// attribute map.
    func testAnUnrelatedAttributeChangeDoesNotReReportUsage() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["id": "user-A", "sessionCount": 1, "appVersion": "1.0"]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["id": "user-A", "sessionCount": 2, "appVersion": "1.1"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1, "Only the identifying attributes may split the key")
    }

    /// The default covers the identifiers the ingest envelope already treats as identity, so an
    /// app keyed on `user_id`, `device_id` or `anonymous_id` rather than `id` is told apart
    /// without configuring anything.
    func testTheDefaultTellsUsersApartByAnyStandardIdentifier() {
        for key in ["id", "user_id", "device_id", "anonymous_id"] {
            let recorder = Recorder()
            let plugin = makePlugin(into: recorder)
            plugin.initialize(clientKey: "sdk-test")

            plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON([key: "A"]))
            plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON([key: "B"]))
            plugin.close()

            XCTAssertEqual(recorder.events.count, 2, "Two users identified by \(key) collapsed into one")
        }
    }

    /// ...and leaves out the identifiers that move within a session. `session_id` and `page_id`
    /// are identity columns in the envelope too, but keying on them would re-report every
    /// feature on every new session or page.
    func testTheDefaultIgnoresIdentifiersThatMoveWithinASession() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["id": "user-A", "session_id": "s1", "page_id": "p1"]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(),
                                  attributes: JSON(["id": "user-A", "session_id": "s2", "page_id": "p2"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1)
    }

    /// An app that identifies its users by something other than `id` has to say so — otherwise the
    /// configured attribute is absent, nothing identifies the event, and users collapse again.
    func testTheIdentifyingAttributesAreConfigurable() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeKeyAttributes: ["userId"], into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["userId": "A"]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["userId": "B"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 2)
    }

    /// `Config` cannot cross into Objective-C, so the identifying attributes need an initialiser of
    /// their own there; the original one keeps its selector and the default.
    func testObjectiveCInitialisersConfigureTheIdentifyingAttributes() {
        let custom = GrowthBookTrackingPlugin(ingestorHost: "https://ingest.example.com", batchSize: 10,
                                              batchTimeout: 1, dedupeCacheSize: 10,
                                              dedupeKeyAttributes: ["accountId"],
                                              enableFeatureUsageEvents: true)
        XCTAssertEqual(custom.config.dedupeKeyAttributes, ["accountId"])

        let legacy = GrowthBookTrackingPlugin(ingestorHost: "https://ingest.example.com", batchSize: 10,
                                              batchTimeout: 1, dedupeCacheSize: 10,
                                              enableFeatureUsageEvents: true)
        XCTAssertEqual(legacy.config.dedupeKeyAttributes,
                       GrowthBookTrackingPlugin.Config.defaultDedupeKeyAttributes)
        custom.close()
        legacy.close()
    }

    /// Configuring none restores the reference SDK's single-user default: no identity in the key.
    func testNoIdentifyingAttributesMeansNoIdentityInTheKey() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeKeyAttributes: [], into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["id": "user-A"]))
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: JSON(["id": "user-B"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1)
    }

    /// Exposures are left alone. `hashAttribute` and `hashValue` are already part of an exposure's
    /// properties, so its identity is the bucketing unit — keying it on the whole attribute map
    /// would re-report one assignment every time an unrelated attribute moved.
    func testAnUnrelatedAttributeChangeDoesNotReReportAnExposure() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        let exp = experiment(key: "dedupe-exposure-attrs")
        plugin.onExperimentViewed(experiment: exp, result: experimentResult(hashValue: "user-A"),
                                  attributes: JSON(["id": "user-A", "plan": "free"]))
        plugin.onExperimentViewed(experiment: exp, result: experimentResult(hashValue: "user-A"),
                                  attributes: JSON(["id": "user-A", "plan": "pro"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 1)
    }

    /// The whole bug through the public API: one SDK, one plugin, a login. Multi-user support is
    /// not needed to hit it — `setAttributes` after a user switch is enough.
    func testSwitchingUserWithSetAttributesReportsBothUsers() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)

        let payload = #"{"features":{"paywall":{"defaultValue":true}}}"#.data(using: .utf8)!
        let sdk = GrowthBookBuilder(
            apiHost: "https://host.com",
            clientKey: "sdk-test",
            attributes: ["id": "user-A"],
            features: payload,
            trackingCallback: { _, _ in },
            backgroundSync: false,
            ttlSeconds: 60
        )
        .setNetworkDispatcher(networkDispatcher: MockNetworkClient(successResponse: nil, error: nil))
        .addPlugin(plugin)
        .initializer()

        _ = sdk.isOn(feature: "paywall")
        sdk.setAttributes(attributes: ["id": "user-B"])
        _ = sdk.isOn(feature: "paywall")

        plugin.close()

        XCTAssertEqual(recorder.events.count, 2,
                       "After a login the second user's feature usage is never ingested")
    }

    /// ...but two bucketing units are still two exposures.
    func testTwoBucketingUnitsAreTwoExposures() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        let exp = experiment(key: "dedupe-exposure-units")
        plugin.onExperimentViewed(experiment: exp, result: experimentResult(hashValue: "user-A"),
                                  attributes: JSON(["id": "user-A"]))
        plugin.onExperimentViewed(experiment: exp, result: experimentResult(hashValue: "user-B"),
                                  attributes: JSON(["id": "user-B"]))
        plugin.close()

        XCTAssertEqual(recorder.events.count, 2)
    }

    func testDedupingCanBeTurnedOff() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeCacheSize: 0, into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        for _ in 0..<4 {
            plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        }
        plugin.close()

        XCTAssertEqual(recorder.events.count, 4, "A zero cache must send everything, not drop everything")
    }

    /// The cache is bounded, so an evaluation seen long enough ago is reported again rather than
    /// suppressed forever.
    func testAnEvaluationPushedOutOfTheCacheIsReportedAgain() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeCacheSize: 2, into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "flag-a", result: featureResult(), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "flag-b", result: featureResult(), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "flag-c", result: featureResult(), attributes: nil)
        // flag-a is now the evicted one.
        plugin.onFeatureEvaluated(featureKey: "flag-a", result: featureResult(), attributes: nil)
        plugin.close()

        XCTAssertEqual(recorder.events.count, 4)
    }

    /// What makes the cache an LRU rather than a queue: re-seeing an entry has to protect it from
    /// eviction, or a flag read constantly would still be re-reported once the cache turned over.
    func testSeeingAnEvaluationAgainProtectsItFromEviction() {
        let recorder = Recorder()
        let plugin = makePlugin(dedupeCacheSize: 2, into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "flag-a", result: featureResult(), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "flag-b", result: featureResult(), attributes: nil)
        // Refreshes flag-a, making flag-b the oldest.
        plugin.onFeatureEvaluated(featureKey: "flag-a", result: featureResult(), attributes: nil)
        // Evicts flag-b, not flag-a.
        plugin.onFeatureEvaluated(featureKey: "flag-c", result: featureResult(), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "flag-a", result: featureResult(), attributes: nil)
        plugin.close()

        let features = recorder.events.compactMap {
            ($0["properties_json"] as? [String: Any])?["feature"] as? String
        }
        XCTAssertEqual(features, ["flag-a", "flag-b", "flag-c"],
                       "flag-a was refreshed and must not have been evicted")
    }

    // MARK: - Failed sends

    /// The cache records an evaluation when it is accepted, before anything is known about whether
    /// it will arrive. A batch dropped while the device is offline would otherwise suppress its
    /// events for good — and because re-evaluating one refreshes its place in the cache, it would
    /// never age out either, so a single offline moment ends a flag's reporting for the session.
    func testADroppedBatchDoesNotSuppressItsEventsForEver() {
        var attempts = 0
        var succeeds = false
        let plugin = GrowthBookTrackingPlugin(
            config: .init(batchSize: 1000, batchTimeout: 600)
        ) { _, finish in
            attempts += 1
            finish(succeeds)
        }
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        plugin.flush()
        XCTAssertEqual(attempts, 1)

        succeeds = true
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        plugin.flush()

        XCTAssertEqual(attempts, 2, "The evaluation was never delivered, so it must be sent again")
    }

    /// The mirror image: a batch that did land must stay suppressed, or deduping would do nothing.
    func testADeliveredBatchKeepsItsEventsSuppressed() {
        var attempts = 0
        let plugin = GrowthBookTrackingPlugin(
            config: .init(batchSize: 1000, batchTimeout: 600)
        ) { _, finish in
            attempts += 1
            finish(true)
        }
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        plugin.flush()
        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        plugin.flush()

        XCTAssertEqual(attempts, 1)
    }

    /// Only the failed batch's own keys come back; a flag delivered earlier stays suppressed.
    func testOnlyTheFailedBatchGetsItsKeysBack() {
        var attempts = 0
        var succeeds = true
        let plugin = GrowthBookTrackingPlugin(
            config: .init(batchSize: 1000, batchTimeout: 600)
        ) { _, finish in
            attempts += 1
            finish(succeeds)
        }
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "delivered", result: featureResult(), attributes: nil)
        plugin.flush()

        succeeds = false
        plugin.onFeatureEvaluated(featureKey: "dropped", result: featureResult(), attributes: nil)
        plugin.flush()

        succeeds = true
        plugin.onFeatureEvaluated(featureKey: "delivered", result: featureResult(), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "dropped", result: featureResult(), attributes: nil)
        plugin.flush()

        // 1: delivered. 2: dropped. 3: the retry of dropped alone — `delivered` is still suppressed.
        XCTAssertEqual(attempts, 3)
    }

    /// Requests can finish out of order, so a failure must only forget the cache entry its own
    /// batch created. The entry is keyed by content, so an older batch failing late would otherwise
    /// remove an identical entry that a newer, successful batch had put there — and the next
    /// evaluation would be sent again despite having been delivered.
    func testALateFailureDoesNotForgetAnEntryANewerRequestDelivered() {
        let held = Held()
        let plugin = GrowthBookTrackingPlugin(
            // One entry, so the middle evaluation evicts the first and the third is accepted anew.
            // `batchTimeout` is short because these requests are deliberately left unfinished, and
            // the barrier below waits on them.
            config: .init(batchSize: 1, batchTimeout: 0.2, dedupeCacheSize: 1)
        ) { request, finish in
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
            let feature = (body?.first?["properties_json"] as? [String: Any])?["feature"] as? String
            held.append(feature ?? "?", finish)
        }
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "A", result: featureResult(), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "B", result: featureResult(), attributes: nil)
        plugin.onFeatureEvaluated(featureKey: "A", result: featureResult(), attributes: nil)
        plugin.flush()
        XCTAssertEqual(held.features, ["A", "B", "A"], "all three should have been sent")

        // The newer A lands, then the original A fails — the out-of-order case.
        held.finish(2, true)
        held.finish(1, true)
        held.finish(0, false)

        plugin.onFeatureEvaluated(featureKey: "A", result: featureResult(), attributes: nil)
        plugin.flush()

        XCTAssertEqual(held.features.count, 3, "A was already delivered; re-sending it is avoidable traffic")
        held.finishAll()
    }

    /// The send handler runs on the plugin's queue while the test reads from its own thread.
    private final class Held {
        private let lock = NSLock()
        private var entries: [(feature: String, finish: (Bool) -> Void)] = []
        private var done: Set<Int> = []

        var features: [String] { lock.lock(); defer { lock.unlock() }; return entries.map(\.feature) }

        func append(_ feature: String, _ finish: @escaping (Bool) -> Void) {
            lock.lock(); entries.append((feature, finish)); lock.unlock()
        }

        /// Each completion balances one `inFlight.enter()`, so calling one twice would make the
        /// group leave more often than it entered and trap.
        func finish(_ index: Int, _ succeeded: Bool) {
            lock.lock()
            let finish = done.insert(index).inserted ? entries[index].finish : nil
            lock.unlock()
            finish?(succeeded)
        }

        /// Balances whatever is still outstanding, so nothing is left waiting on teardown.
        func finishAll() {
            lock.lock()
            let pending = entries.indices.filter { done.insert($0).inserted }.map { entries[$0].finish }
            lock.unlock()
            for finish in pending { finish(true) }
        }
    }

    // MARK: - Shutdown

    /// `PluginRegistry` drops the lock before dispatching, so an evaluation can pass its open check
    /// and reach the plugin after a concurrent `close()` has finished. The plugin has to be inert
    /// on its own account — the registry's latch cannot be the only defence.
    func testThePluginIgnoresEventsAdmittedAfterItsOwnClose() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")
        plugin.close()

        plugin.onFeatureEvaluated(featureKey: "after-close", result: featureResult(), attributes: nil)
        plugin.onExperimentViewed(experiment: experiment(key: "after-close-exposure"),
                                  result: experimentResult(), attributes: nil)
        plugin.logEvent(eventName: "after_close", properties: nil, attributes: nil)
        // A second close would send anything that had been buffered by the calls above.
        plugin.close()

        XCTAssertTrue(recorder.events.isEmpty, "A closed plugin must not buffer or send anything")
    }

    // MARK: - logEvent

    func testLogEventReachesTheWireWithItsNameAndProperties() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.logEvent(eventName: "checkout_completed",
                        properties: JSON(["total": 42]),
                        attributes: JSON(["user_id": "u-1", "plan": "pro"]))
        plugin.close()

        let event = recorder.events.first
        XCTAssertEqual(event?["event_name"] as? String, "checkout_completed")
        XCTAssertEqual((event?["properties_json"] as? [String: Any])?["total"] as? Int, 42)
        XCTAssertEqual(event?["user_id"] as? String, "u-1",
                       "Custom events share the envelope, so identity is promoted here too")
        XCTAssertEqual((event?["context_json"] as? [String: Any])?["plan"] as? String, "pro")
    }

    /// An event with no fields still has to be a record: a null `properties_json` is a different
    /// shape from an empty one.
    func testLogEventWithoutPropertiesSendsAnEmptyObject() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.logEvent(eventName: "app_opened", properties: nil, attributes: nil)
        plugin.close()

        let properties = recorder.events.first?["properties_json"] as? [String: Any]
        XCTAssertNotNil(properties)
        XCTAssertTrue(properties?.isEmpty == true)
    }

    /// The app decided to send each of these, so a repeat is a second occurrence rather than a
    /// redundant re-evaluation.
    func testRepeatedCustomEventsAreNeverDeduplicated() {
        let recorder = Recorder()
        let plugin = makePlugin(into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        for _ in 0..<3 {
            plugin.logEvent(eventName: "button_tapped", properties: JSON(["id": "buy"]), attributes: nil)
        }
        plugin.close()

        XCTAssertEqual(recorder.events.count, 3)
    }

    // MARK: - enableFeatureUsageEvents

    func testFeatureUsageEventsCanBeTurnedOff() {
        let recorder = Recorder()
        let plugin = makePlugin(enableFeatureUsageEvents: false, into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        plugin.close()

        XCTAssertTrue(recorder.events.isEmpty)
    }

    /// Turning usage events off must not cost the app its experiment data — that is the whole
    /// point of the switch being separate from disabling the plugin.
    func testTurningUsageEventsOffKeepsExposuresAndCustomEvents() {
        let recorder = Recorder()
        let plugin = makePlugin(enableFeatureUsageEvents: false, into: recorder)
        plugin.initialize(clientKey: "sdk-test")

        plugin.onFeatureEvaluated(featureKey: "my-flag", result: featureResult(), attributes: nil)
        plugin.onExperimentViewed(experiment: experiment(key: "usage-off-exposure"),
                                  result: experimentResult(), attributes: nil)
        plugin.logEvent(eventName: "app_opened", properties: nil, attributes: nil)
        plugin.close()

        XCTAssertEqual(recorder.eventNames, ["Experiment Viewed", "app_opened"])
    }

    // MARK: - SDK facade

    func testSdkLogEventReachesRegisteredPlugins() {
        final class CapturingPlugin: GrowthBookPlugin {
            var eventName: String?
            var properties: JSON?
            var attributes: JSON?
            func logEvent(eventName: String, properties: JSON?, attributes: JSON?) {
                self.eventName = eventName
                self.properties = properties
                self.attributes = attributes
            }
        }

        let plugin = CapturingPlugin()
        let sdk = GrowthBookBuilder(
            features: "{\"features\":{}}".data(using: .utf8)!,
            attributes: ["id": "user-1"],
            trackingCallback: { _, _ in },
            refreshHandler: nil,
            backgroundSync: false
        )
        .addPlugin(plugin)
        .initializer()

        sdk.logEvent("checkout_completed", properties: ["total": 42])

        XCTAssertEqual(plugin.eventName, "checkout_completed")
        XCTAssertEqual(plugin.properties?["total"].int, 42)
        XCTAssertEqual(plugin.attributes?["id"].string, "user-1",
                       "The event has to carry the attributes current at the time it was logged")
    }

    /// `close` promises nothing is recorded afterwards, and a custom event is a recording like any
    /// other — the registry's latch has to cover `logEvent` too.
    func testSdkLogEventStopsAfterClose() {
        final class CountingPlugin: GrowthBookPlugin {
            var count = 0
            func logEvent(eventName: String, properties: JSON?, attributes: JSON?) { count += 1 }
        }

        let plugin = CountingPlugin()
        let sdk = GrowthBookBuilder(
            features: "{\"features\":{}}".data(using: .utf8)!,
            attributes: ["id": "user-1"],
            trackingCallback: { _, _ in },
            refreshHandler: nil,
            backgroundSync: false
        )
        .addPlugin(plugin)
        .initializer()

        sdk.logEvent("before_close")
        sdk.close()
        sdk.logEvent("after_close")

        XCTAssertEqual(plugin.count, 1)
    }

    // MARK: - Objective-C surface

    /// `GrowthBookTrackingPlugin()` has to keep resolving for Swift callers now that an @objc
    /// `init()` sits alongside `init(config:)` with its defaulted argument.
    func testTheNoArgumentInitialiserStillCarriesTheDefaults() {
        let plugin = GrowthBookTrackingPlugin()
        XCTAssertNotNil(plugin)

        let config = GrowthBookTrackingPlugin.Config()
        XCTAssertEqual(config.dedupeCacheSize, 1000)
        XCTAssertTrue(config.enableFeatureUsageEvents)
        XCTAssertEqual(config.ingestorHost, "https://us1.gb-ingest.com")
    }

    /// `addPlugin` takes a Swift-only protocol, so Objective-C apps had no way to register the
    /// built-in plugin at all.
    func testTrackingPluginCanBeRegisteredThroughTheObjectiveCEntryPoint() {
        let plugin = GrowthBookTrackingPlugin(
            ingestorHost: GrowthBookTrackingPlugin.Config.defaultIngestorHost,
            batchSize: 10,
            batchTimeout: 5,
            dedupeCacheSize: 100,
            enableFeatureUsageEvents: false
        )

        let sdk = GrowthBookBuilder(
            features: "{\"features\":{}}".data(using: .utf8)!,
            attributes: ["id": "user-1"],
            trackingCallback: { _, _ in },
            refreshHandler: nil,
            backgroundSync: false
        )
        .addTrackingPlugin(plugin)
        .initializer()

        // Reaching the plugin at all is the point; close() would fail if it were never registered.
        sdk.close()
    }
}

// MARK: - DedupeCache

final class DedupeCacheTests: XCTestCase {

    /// `admit` returns the entry it created, or nil when the key is a duplicate.
    private func isDuplicate(_ cache: DedupeCache, _ key: String) -> Bool {
        cache.admit(key) == nil
    }

    func testReportsADuplicateOnlyOnTheSecondSighting() {
        let cache = DedupeCache(capacity: 10)

        XCTAssertFalse(isDuplicate(cache, "a"))
        XCTAssertTrue(isDuplicate(cache, "a"))
    }

    func testNeverGrowsBeyondItsCapacity() {
        let cache = DedupeCache(capacity: 3)

        for index in 0..<100 {
            _ = cache.admit("key-\(index)")
        }

        XCTAssertEqual(cache.count, 3)
    }

    func testEvictsTheLeastRecentlyUsedEntry() {
        let cache = DedupeCache(capacity: 2)

        _ = cache.admit("a")
        _ = cache.admit("b")
        _ = cache.admit("a")   // refreshes a, so b is now oldest
        _ = cache.admit("c")   // evicts b

        XCTAssertTrue(isDuplicate(cache, "a"), "a was refreshed and must survive")
        XCTAssertFalse(isDuplicate(cache, "b"), "b was the least recently used")
    }

    /// Single-entry and zero capacities are the cases most likely to walk off the end of the list.
    func testHandlesDegenerateCapacities() {
        let single = DedupeCache(capacity: 1)
        XCTAssertFalse(isDuplicate(single, "a"))
        XCTAssertTrue(isDuplicate(single, "a"))
        XCTAssertFalse(isDuplicate(single, "b"))
        XCTAssertFalse(isDuplicate(single, "a"), "a was evicted by b")
        XCTAssertEqual(single.count, 1)

        let disabled = DedupeCache(capacity: 0)
        XCTAssertFalse(isDuplicate(disabled, "a"))
        XCTAssertFalse(isDuplicate(disabled, "a"))
        XCTAssertEqual(disabled.count, 0)
    }

    /// A negative capacity would otherwise make every `count > capacity` check evict immediately.
    func testTreatsANegativeCapacityAsDisabled() {
        let cache = DedupeCache(capacity: -5)

        XCTAssertFalse(isDuplicate(cache, "a"))
        XCTAssertFalse(isDuplicate(cache, "a"))
    }

    // MARK: - Withdrawing

    func testWithdrawingAnEntryLetsTheKeyBeAdmittedAgain() {
        let cache = DedupeCache(capacity: 10)

        let entry = try? XCTUnwrap(cache.admit("a"))
        XCTAssertTrue(isDuplicate(cache, "a"))

        cache.withdraw(try! XCTUnwrap(entry))

        XCTAssertFalse(isDuplicate(cache, "a"), "the entry was withdrawn, so this is a fresh sighting")
    }

    /// The case the review found: entries are keyed by content, so withdrawing by key alone would
    /// forget an identical entry admitted since — one a newer, successful batch is relying on.
    func testWithdrawingAStaleEntryLeavesTheCurrentOneAlone() {
        let cache = DedupeCache(capacity: 1)

        let first = try! XCTUnwrap(cache.admit("a"))
        _ = cache.admit("b")                                    // evicts a
        let second = try! XCTUnwrap(cache.admit("a"))           // a is admitted afresh

        cache.withdraw(first)

        XCTAssertTrue(isDuplicate(cache, "a"), "the current entry for a must survive a stale withdrawal")
        cache.withdraw(second)
        XCTAssertFalse(isDuplicate(cache, "a"), "withdrawing the current entry does take effect")
    }

    func testWithdrawingAnAlreadyEvictedEntryIsHarmless() {
        let cache = DedupeCache(capacity: 1)

        let entry = try! XCTUnwrap(cache.admit("a"))
        _ = cache.admit("b")                                    // evicts a

        cache.withdraw(entry)

        XCTAssertTrue(isDuplicate(cache, "b"), "b must be untouched")
        XCTAssertEqual(cache.count, 1)
    }
}
