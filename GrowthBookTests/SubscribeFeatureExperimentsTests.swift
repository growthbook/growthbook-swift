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
