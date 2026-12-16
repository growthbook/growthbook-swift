import XCTest
@testable import GrowthBook

/// Covers `subscribe` receiving experiments that a feature rule ran.
///
/// Experiments usually reach users through feature rules rather than a direct `run(experiment:)`,
/// so a subscriber that only heard about direct runs saw almost nothing — the same gap the JS SDK
/// closes by reporting every evaluation into `onExperimentEval`.
class SubscribeFeatureExperimentsTests: XCTestCase {

    /// A feature whose rule runs an experiment, split evenly so the user lands in it.
    private func makeSDK(
        featureKey: String = "exp-feature",
        experimentKey: String,
        userId: String = "user-1",
        trackingCallback: @escaping TrackingCallback = { _, _ in }
    ) -> GrowthBookSDK {
        let payload = """
        {"features":{"\(featureKey)":{"defaultValue":"off","rules":[
            {"key":"\(experimentKey)","variations":["a","b"],"weights":[0.5,0.5],"coverage":1}
        ]}}}
        """
        return GrowthBookBuilder(
            features: payload.data(using: .utf8)!,
            attributes: ["id": userId],
            trackingCallback: trackingCallback,
            refreshHandler: nil,
            backgroundSync: false
        ).initializer()
    }

    @discardableResult
    private func evaluate(_ sdk: GrowthBookSDK, _ featureKey: String = "exp-feature") -> JSON {
        sdk.getFeatureValue(feature: featureKey, default: JSON("none"))
    }

    /// Replaces the SDK's features, as a refresh would.
    private func setFeatures(_ sdk: GrowthBookSDK, _ json: String) throws {
        let features = try JSONDecoder().decode(Features.self, from: json.data(using: .utf8)!)
        sdk.featuresFetchedSuccessfully(features: features, isRemote: true)
    }

    /// A feature with one experiment rule split evenly, as JSON for `setFeatures`.
    private func experimentFeature(_ featureKey: String, _ experimentKey: String, weights: String = "0.5,0.5") -> String {
        """
        "\(featureKey)":{"defaultValue":"off","rules":[
            {"key":"\(experimentKey)","variations":["a","b"],"weights":[\(weights)],"coverage":1}
        ]}
        """
    }

    // MARK: - A subscriber that arrives after the assignment

    /// On Apple platforms the screen that cares about a flag is built well after the first
    /// evaluation, so a late subscriber is the normal case rather than an edge one. It used to
    /// hear nothing: the reporting path stays silent when nothing changed, which is exactly the
    /// situation a late subscriber is in.
    func testASubscriberAddedLaterIsGivenTheCurrentAssignment() {
        let sdk = makeSDK(experimentKey: "late-sub-\(UUID().uuidString)")
        var early = 0, late = 0

        sdk.subscribe { _, _ in early += 1 }
        evaluate(sdk)
        XCTAssertEqual(early, 1)

        sdk.subscribe { _, _ in late += 1 }

        XCTAssertEqual(late, 1, "The assignment already in force has to be handed over")
        XCTAssertEqual(early, 1, "...and only to the subscriber that had not heard it")
    }

    /// The usual order on iOS: the app evaluates at launch, and the first screen that subscribes
    /// comes later. With no subscriber at all before the evaluation, nothing was recording
    /// assignments yet, so the first subscriber was handed nothing.
    func testTheFirstSubscriberIsGivenAnAssignmentMadeBeforeAnyoneSubscribed() {
        let sdk = makeSDK(experimentKey: "first-sub-\(UUID().uuidString)")
        evaluate(sdk)

        var received = 0
        sdk.subscribe { _, _ in received += 1 }

        XCTAssertEqual(received, 1, "The assignment made at launch has to reach the first subscriber")
    }

    // MARK: - Which recorded assignments are replayed

    /// An assignment belongs to the user it was made for. After `setAttributes` switches user, a
    /// screen that subscribes must not be handed the previous user's assignment.
    func testAnotherUsersAssignmentIsNotReplayed() {
        let sdk = makeSDK(experimentKey: "user-switch-\(UUID().uuidString)", userId: "user-a")
        evaluate(sdk)

        sdk.setAttributes(attributes: ["id": "user-b"])
        var received = 0
        sdk.subscribe { _, _ in received += 1 }

        XCTAssertEqual(received, 0, "user-a's assignment must not be replayed to user-b's screen")
    }

    /// For a new user an assignment is new even when the variation happens to be the same, so it
    /// is reported. (The JS SDK compares participation and variation only.)
    func testANewUserInTheSameVariationIsReported() {
        let experimentKey = "same-variation-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: experimentKey, userId: "user-a")
        let variationA = evaluate(sdk)
        // A second user who lands in the same variation.
        let userB = (0..<200).map { "user-b-\($0)" }.first {
            evaluate(makeSDK(experimentKey: experimentKey, userId: $0)) == variationA
        }!

        var received = 0
        sdk.subscribe { _, _ in received += 1 }   // caught up with user-a's assignment
        sdk.setAttributes(attributes: ["id": userB])
        evaluate(sdk)

        XCTAssertEqual(received, 2, "user-b's assignment is new to user-b")
    }

    /// An experiment whose feature left the payload is not replayed for the rest of the session.
    func testAnAssignmentWhoseFeatureWasRemovedIsNotReplayed() throws {
        let sdk = makeSDK(experimentKey: "removed-\(UUID().uuidString)")
        evaluate(sdk)

        try setFeatures(sdk, #"{"other":{"defaultValue":true}}"#)
        var received = 0
        sdk.subscribe { _, _ in received += 1 }

        XCTAssertEqual(received, 0)
    }

    /// A replay callback that switches the user stops the rest of the replay: `setAttributes`
    /// leaves the record alone, so the remaining entries — the previous user's — still passed the
    /// "still recorded" check.
    func testAUserChangeDuringTheReplayStopsTheRest() throws {
        let sdk = makeSDK(experimentKey: "unused-\(UUID().uuidString)")
        try setFeatures(sdk, "{\(experimentFeature("f1", "switch-1-\(UUID().uuidString)")),"
                           + "\(experimentFeature("f2", "switch-2-\(UUID().uuidString)"))}")
        evaluate(sdk, "f1")
        evaluate(sdk, "f2")

        var received = 0
        sdk.subscribe { _, _ in
            received += 1
            sdk.setAttributes(attributes: ["id": "user-2"])   // logout, then the next user logs in
        }

        XCTAssertEqual(received, 1, "user-1's second assignment was replayed after the switch to user-2")
        sdk.clearSubscriptions()   // the subscriber holds the SDK
    }

    /// The same for a live report: subscriber 1 switching the user means subscriber 2 is not
    /// handed the previous user's assignment.
    func testAUserChangeInOneSubscriberStopsTheReportToTheNext() {
        let sdk = makeSDK(experimentKey: "switch-live-\(UUID().uuidString)")
        var second = 0
        sdk.subscribe { _, _ in sdk.setAttributes(attributes: ["id": "user-2"]) }
        sdk.subscribe { _, _ in second += 1 }

        evaluate(sdk)

        XCTAssertEqual(second, 0, "user-1's assignment reached the next subscriber after the switch")
        sdk.clearSubscriptions()
    }

    /// A contextual bandit rule carries its variations under `contextualVariations`. The replay
    /// took such a rule for one that had left the feature: it dropped the record, so a late
    /// subscriber got nothing and the next unchanged evaluation was reported again.
    func testABanditAssignmentIsReplayedAndNotReportedTwice() throws {
        let key = "bandit-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: "unused-\(UUID().uuidString)")
        try setFeatures(sdk, """
            {"bandit-feature":{"defaultValue":"off","rules":[
                {"key":"\(key)","contextualVariations":["a","b"],"weights":[0.5,0.5],"coverage":1}
            ]}}
            """)
        var early = 0, late = 0
        sdk.subscribe { _, _ in early += 1 }
        evaluate(sdk, "bandit-feature")
        XCTAssertEqual(early, 1)

        sdk.subscribe { _, _ in late += 1 }
        evaluate(sdk, "bandit-feature")

        XCTAssertEqual(late, 1, "the bandit assignment in force was not replayed")
        XCTAssertEqual(early, 1, "an unchanged bandit assignment was reported again")
    }

    /// A subscriber reading a feature from its catch-up callback can change an assignment further
    /// down the replay list. It hears the new assignment as it happens and must not then be handed
    /// the older one from the snapshot.
    func testTheReplayDoesNotHandOverAnAssignmentThatChangedDuringIt() throws {
        let first = "replay-1-\(UUID().uuidString)", second = "replay-2-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: first)
        try setFeatures(sdk, "{\(experimentFeature("f1", first)),\(experimentFeature("f2", second, weights: "1,0"))}")
        evaluate(sdk, "f1")
        evaluate(sdk, "f2")   // records variation "a" for the second experiment
        // The second experiment now assigns everyone to "b"; nothing has re-read it yet.
        try setFeatures(sdk, "{\(experimentFeature("f1", first)),\(experimentFeature("f2", second, weights: "0,1"))}")

        var seen: [(String, Int)] = []
        sdk.subscribe { experiment, result in
            seen.append((experiment.key, result.variationId))
            if experiment.key == first { _ = sdk.getFeatureValue(feature: "f2", default: JSON("none")) }
        }

        let forSecond = seen.filter { $0.0 == second }.map { $0.1 }
        XCTAssertEqual(forSecond, [1], "only the new assignment, not the stale one after it")
    }

    /// The replay compares assignments by value. Every evaluation stores a new result object, so a
    /// feature re-read with the same assignment between `subscribe` and its replay used to make the
    /// replay drop that entry as "superseded".
    func testAnUnchangedReEvaluationDuringTheReplayIsStillHandedOver() throws {
        let first = "same-1-\(UUID().uuidString)", second = "same-2-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: first)
        try setFeatures(sdk, "{\(experimentFeature("f1", first)),\(experimentFeature("f2", second))}")
        evaluate(sdk, "f1")
        evaluate(sdk, "f2")

        var seen: [String] = []
        sdk.subscribe { experiment, _ in
            seen.append(experiment.key)
            // Re-reads f2 with the same assignment before its replay entry is reached.
            if experiment.key == first { _ = sdk.getFeatureValue(feature: "f2", default: JSON("none")) }
        }

        XCTAssertEqual(Set(seen), [first, second], "the same assignment re-evaluated is still in force")
    }

    /// An experiment whose rule left its feature is not replayed, nor one whose feature is forced.
    func testAnExperimentNoLongerRunOrForcedAwayIsNotReplayed() throws {
        let removed = "rule-gone-\(UUID().uuidString)", forced = "forced-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: removed)
        try setFeatures(sdk, "{\(experimentFeature("f1", removed)),\(experimentFeature("f2", forced))}")
        evaluate(sdk, "f1")
        evaluate(sdk, "f2")

        try setFeatures(sdk, #"{"f1":{"defaultValue":"off"},"#  + experimentFeature("f2", forced) + "}")
        sdk.setForcedFeatures(forcedFeatures: ["f2": "pinned"])
        var seen: [String] = []
        sdk.subscribe { experiment, _ in seen.append(experiment.key) }

        XCTAssertEqual(seen, [])
    }

    /// `clearSubscriptions()` also stops a notification that was queued before it. Reading every
    /// feature in one call queues one notification per experiment; the first subscriber call
    /// clears, and the rest must not arrive.
    func testClearingSubscriptionsStopsNotificationsAlreadyQueued() throws {
        let sdk = makeSDK(experimentKey: "unused-\(UUID().uuidString)")
        try setFeatures(sdk, "{\(experimentFeature("f1", "queued-1-\(UUID().uuidString)")),\(experimentFeature("f2", "queued-2-\(UUID().uuidString)"))}")
        var calls = 0
        sdk.subscribe { _, _ in
            calls += 1
            sdk.clearSubscriptions()
        }

        _ = sdk.getAllFeatureResults()

        XCTAssertEqual(calls, 1, "the second queued notification went to a cleared subscriber")
    }

    /// The "still current" check runs before each subscriber, not once for the list. Subscriber 1
    /// moving the assignment from its callback delivers the new one to everyone straight away, and
    /// subscriber 2 must not then be handed the old one — change-only reporting would never
    /// correct it.
    func testASubscriberThatChangesTheAssignmentLeavesTheNextOneOnTheNewOne() throws {
        let key = "reentrant-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: key)
        try setFeatures(sdk, "{\(experimentFeature("f", key, weights: "1,0"))}")
        var changed = false
        var second: [Int] = []
        sdk.subscribe { _, result in
            guard !changed, result.variationId == 0 else { return }
            changed = true
            try? self.setFeatures(sdk, "{\(self.experimentFeature("f", key, weights: "0,1"))}")
            self.evaluate(sdk, "f")
        }
        sdk.subscribe { _, result in second.append(result.variationId) }

        evaluate(sdk, "f")

        XCTAssertTrue(changed)
        XCTAssertEqual(second, [1], "the second subscriber ended on the assignment the user no longer has")
        sdk.clearSubscriptions()   // the first subscriber holds the SDK
    }

    /// A subscriber that calls `clearSubscriptions()` from its callback is the last one called, for
    /// a feature rule's report and for a direct run alike.
    func testClearingSubscriptionsFromACallbackStopsTheRestOfTheList() {
        let sdk = makeSDK(experimentKey: "clear-mid-\(UUID().uuidString)")
        var later = 0
        sdk.subscribe { _, _ in sdk.clearSubscriptions() }
        sdk.subscribe { _, _ in later += 1 }
        evaluate(sdk)
        XCTAssertEqual(later, 0, "feature rule")

        // A fresh SDK, so the new subscribers aren't caught up on the assignment above.
        let direct = makeSDK(experimentKey: "clear-mid-unused-\(UUID().uuidString)")
        direct.subscribe { _, _ in direct.clearSubscriptions() }
        direct.subscribe { _, _ in later += 1 }
        _ = direct.run(experiment: Experiment(key: "clear-mid-run-\(UUID().uuidString)", variations: [0, 1]))
        XCTAssertEqual(later, 0, "direct run")
    }

    /// A delivery that is no longer the recorded assignment by the time it runs is dropped. Between
    /// two threads that happens when deliveries arrive out of order, which a test can't force; here
    /// both are queued under one hold of the lock, so the older one runs after the record moved on.
    func testADeliverySupersededBeforeItRunsIsDropped() throws {
        let key = "superseded-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: key)
        try setFeatures(sdk, "{\(experimentFeature("f", key, weights: "1,0"))}")
        var seen: [Int] = []
        sdk.subscribe { _, result in seen.append(result.variationId) }

        sdk.performLocked {
            self.evaluate(sdk, "f")   // queues variation 0
            try? self.setFeatures(sdk, "{\(self.experimentFeature("f", key, weights: "0,1"))}")
            self.evaluate(sdk, "f")   // queues variation 1 and records it
        }

        XCTAssertEqual(seen, [1])
    }

    // MARK: - Subscribers run outside the SDK lock

    /// Subscribers are called after the SDK lock is released. One that waits on a thread which is
    /// itself calling into the SDK — `DispatchQueue.main.sync` while the main thread evaluates —
    /// deadlocked when it was called under the lock, and feature reads now report to subscribers.
    func testSubscribersAreCalledOutsideTheSDKLock() {
        let sdk = makeSDK(experimentKey: "lock-\(UUID().uuidString)")
        var otherThreadGotTheLock: [Bool] = []
        sdk.subscribe { _, _ in
            let done = DispatchSemaphore(value: 0)
            Thread { _ = sdk.isOn(feature: "exp-feature"); done.signal() }.start()
            otherThreadGotTheLock.append(done.wait(timeout: .now() + 2) == .success)
        }

        evaluate(sdk)                                          // a feature read that reports
        _ = sdk.run(experiment: Experiment(key: "direct-lock", variations: [0, 1]))   // a direct run
        sdk.subscribe { _, _ in }                              // (no replay to the first one)

        XCTAssertEqual(otherThreadGotTheLock, [true, true])
    }

    // MARK: - Prerequisites

    /// An experiment on a prerequisite feature is reported when a dependent feature is read, even
    /// though the app never read the prerequisite. The JS SDK does the same: it evaluates the parent
    /// with the same context, and its experiment reaches `onExperimentEval`.
    func testAnExperimentOnAPrerequisiteIsReported() throws {
        let parentExperiment = "parent-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: "unused-\(UUID().uuidString)")
        try setFeatures(sdk, """
        {\(experimentFeature("parent", parentExperiment)),
         "child":{"defaultValue":false,"rules":[
            {"parentConditions":[{"id":"parent","condition":{"value":{"$exists":true}}}],"force":true}
         ]}}
        """)

        var reported: [String] = []
        sdk.subscribe { experiment, _ in reported.append(experiment.key) }
        _ = sdk.isOn(feature: "child")

        XCTAssertEqual(reported, [parentExperiment])
    }

    /// A subscriber reading the feature whose assignment just changed is the natural reaction to
    /// the report. It was called mid-evaluation, while the feature was still on the evaluation
    /// stack, so the nested read was taken for a cyclic prerequisite and returned the default.
    func testASubscriberCanReadTheFeatureItWasToldAbout() {
        let sdk = makeSDK(experimentKey: "reentrant-\(UUID().uuidString)")
        var readInCallback: JSON?
        sdk.subscribe { _, _ in readInCallback = sdk.getFeatureValue(feature: "exp-feature", default: JSON("none")) }

        let value = evaluate(sdk)

        XCTAssertNotEqual(value, JSON("none"))
        XCTAssertEqual(readInCallback, value, "The subscriber saw the default instead of the assignment")
    }

    /// The caught-up report carries the real assignment, not a placeholder.
    func testTheCaughtUpReportCarriesTheAssignment() {
        let key = "late-payload-\(UUID().uuidString)"
        let sdk = makeSDK(experimentKey: key)

        sdk.subscribe { _, _ in }
        evaluate(sdk)

        var seenKey: String?
        var seenInExperiment: Bool?
        sdk.subscribe { experiment, result in
            seenKey = experiment.key
            seenInExperiment = result.inExperiment
        }

        XCTAssertEqual(seenKey, key)
        XCTAssertEqual(seenInExperiment, true)
    }

    /// Catching up is not re-reporting: the next evaluation of an unchanged assignment still says
    /// nothing, to the late subscriber as much as to the early one.
    func testCatchingUpDoesNotRestartTheStream() {
        let sdk = makeSDK(experimentKey: "late-quiet-\(UUID().uuidString)")
        var late = 0

        sdk.subscribe { _, _ in }
        evaluate(sdk)
        sdk.subscribe { _, _ in late += 1 }
        XCTAssertEqual(late, 1)

        evaluate(sdk)
        evaluate(sdk)
        XCTAssertEqual(late, 1, "An unchanged assignment is still not a report")
    }

    /// Nothing to catch up on when nothing has been evaluated yet.
    func testSubscribingBeforeAnyEvaluationReportsNothing() {
        let sdk = makeSDK(experimentKey: "late-empty-\(UUID().uuidString)")
        var calls = 0

        sdk.subscribe { _, _ in calls += 1 }

        XCTAssertEqual(calls, 0)
    }

    // MARK: - The gap being closed

    func testSubscriberReceivesAnExperimentRunByAFeatureRule() {
        var seen: [String] = []
        let sdk = makeSDK(experimentKey: "exp-from-feature-rule")
        sdk.subscribe { experiment, _ in seen.append(experiment.key) }

        evaluate(sdk)

        XCTAssertEqual(seen, ["exp-from-feature-rule"],
                       "An experiment the user was assigned to must reach subscribers")
    }

    func testSubscriberReceivesTheResultOfThatExperiment() {
        var received: ExperimentResult?
        let sdk = makeSDK(experimentKey: "exp-result-delivered")
        sdk.subscribe { _, result in received = result }

        let value = evaluate(sdk)

        XCTAssertNotNil(received)
        XCTAssertEqual(received?.value.stringValue, value.stringValue,
                       "The reported result must be the one the feature resolved to")
    }

    // MARK: - Not a stream

    /// A feature rule is evaluated on every read, so reporting each evaluation would turn one
    /// assignment into a stream of identical notifications.
    func testRepeatedEvaluationsOfTheSameAssignmentReportOnce() {
        var seen: [String] = []
        let sdk = makeSDK(experimentKey: "exp-reported-once")
        sdk.subscribe { experiment, _ in seen.append(experiment.key) }

        evaluate(sdk)
        evaluate(sdk)
        evaluate(sdk)

        XCTAssertEqual(seen.count, 1, "An unchanged assignment is not news")
    }

    /// A different user is a different assignment, so it is worth reporting even though the
    /// experiment key is the same.
    func testAChangedAssignmentIsReportedAgain() {
        var seen: [Int] = []
        let sdk = makeSDK(experimentKey: "exp-changed-assignment", userId: "user-a")
        sdk.subscribe { _, result in seen.append(result.variationId) }

        evaluate(sdk)

        // Walk user ids until one lands in the other variation, so the test does not depend on the
        // hashing of any particular id.
        let firstVariation = seen.first
        for candidate in (1...40).map({ "user-\($0)" }) {
            sdk.setAttributes(attributes: ["id": candidate])
            evaluate(sdk)
            if seen.count > 1 { break }
        }

        XCTAssertGreaterThan(seen.count, 1, "A different variation for a new user is a new assignment")
        XCTAssertNotEqual(seen.last, firstVariation)
    }

    // MARK: - Existing behaviour is untouched

    func testDirectRunStillReachesSubscribers() {
        var seen: [String] = []
        let sdk = makeSDK(experimentKey: "exp-unused")
        sdk.subscribe { experiment, _ in seen.append(experiment.key) }

        _ = sdk.run(experiment: Experiment(key: "exp-direct-run", variations: ["a", "b"]))

        XCTAssertEqual(seen, ["exp-direct-run"])
    }

    func testClearingSubscriptionsStopsReports() {
        var seen: [String] = []
        let sdk = makeSDK(experimentKey: "exp-after-clear")
        sdk.subscribe { experiment, _ in seen.append(experiment.key) }
        sdk.clearSubscriptions()

        evaluate(sdk)

        XCTAssertTrue(seen.isEmpty, "A cleared subscription must not be called")
    }

    /// Tracking and subscriptions are separate channels; closing the subscription gap must not
    /// change how often the tracking callback fires.
    func testTrackingCallbackStillFiresOncePerAssignment() {
        var tracked: [String] = []
        let sdk = makeSDK(experimentKey: "exp-tracking-untouched",
                          userId: "user-tracking",
                          trackingCallback: { experiment, _ in tracked.append(experiment.key) })
        sdk.subscribe { _, _ in }

        evaluate(sdk)
        evaluate(sdk)

        XCTAssertEqual(tracked, ["exp-tracking-untouched"])
    }
}
