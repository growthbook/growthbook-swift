import XCTest
@testable import GrowthBook

/// Covers replacing the tracking callback after the SDK has been built.
///
/// The builder callback is enough when the analytics sink exists at startup. On Apple platforms it
/// often does not: it appears after the tracking-consent prompt, after login, or after a third-party
/// SDK finishes starting. These tests pin that a sink installed later actually receives exposures,
/// and that the one it replaced stops receiving them.
class RuntimeTrackingCallbackTests: XCTestCase {

    /// Collects experiment exposures from a tracking callback.
    private final class Sink {
        private let lock = NSLock()
        private var keys: [String] = []

        func record(_ experiment: Experiment, _ result: ExperimentResult) {
            lock.lock(); keys.append(experiment.key); lock.unlock()
        }

        var count: Int {
            lock.lock(); defer { lock.unlock() }
            return keys.count
        }
    }

    private func makeSDK(trackingCallback: @escaping TrackingCallback) -> GrowthBookSDK {
        GrowthBookBuilder(
            features: MockResponse().successResponse.data(using: .utf8)!,
            attributes: ["id": "user-1"],
            trackingCallback: trackingCallback,
            refreshHandler: nil,
            backgroundSync: false
        ).initializer()
    }

    /// Runs an experiment and returns its result.
    ///
    /// Every call needs its own key: `ExperimentHelper.shared` dedupes tracked exposures in a
    /// process-wide set, so reusing a key across tests would silence the callback and the assertion
    /// would be measuring the dedup rather than the sink.
    @discardableResult
    private func runExperiment(_ sdk: GrowthBookSDK, key: String) -> ExperimentResult {
        sdk.run(experiment: Experiment(key: key, variations: [0, 1]))
    }

    func testBuilderCallbackReceivesExposuresByDefault() {
        let builderSink = Sink()
        let sdk = makeSDK(trackingCallback: builderSink.record)

        runExperiment(sdk, key: "exp-default-sink")

        XCTAssertEqual(builderSink.count, 1, "Without an override the builder callback is the sink")
    }

    func testInstalledCallbackReceivesSubsequentExposures() {
        let builderSink = Sink()
        let runtimeSink = Sink()
        let sdk = makeSDK(trackingCallback: builderSink.record)

        sdk.setTrackingCallback(runtimeSink.record)
        runExperiment(sdk, key: "exp-installed-sink")

        XCTAssertEqual(runtimeSink.count, 1, "The installed callback must receive the exposure")
        XCTAssertEqual(builderSink.count, 0, "The replaced callback must stop receiving exposures")
    }

    /// The context is cached, so a stale cache would keep firing into the sink captured when it was
    /// built — the failure this is really guarding against.
    func testReplacementTakesEffectAfterAnEvaluationHasAlreadyRun() {
        let builderSink = Sink()
        let runtimeSink = Sink()
        let sdk = makeSDK(trackingCallback: builderSink.record)

        runExperiment(sdk, key: "exp-first")
        XCTAssertEqual(builderSink.count, 1)

        sdk.setTrackingCallback(runtimeSink.record)
        runExperiment(sdk, key: "exp-second")

        XCTAssertEqual(runtimeSink.count, 1, "A cached context must not pin the old sink")
        XCTAssertEqual(builderSink.count, 1, "The first exposure stays with the sink that received it")
    }

    func testTheLastInstalledCallbackWins() {
        let first = Sink()
        let second = Sink()
        let sdk = makeSDK(trackingCallback: { _, _ in })

        sdk.setTrackingCallback(first.record)
        sdk.setTrackingCallback(second.record)
        runExperiment(sdk, key: "exp-last-wins")

        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(first.count, 0)
    }

    /// The legacy `Context` bridge reads the tracking closure too; if it kept reporting the builder
    /// one, a caller inspecting it would be told the wrong sink is installed.
    func testLegacyContextBridgeReportsTheInstalledCallback() {
        let runtimeSink = Sink()
        let sdk = makeSDK(trackingCallback: { _, _ in })

        // Run first, so the exposure this produces goes to the builder sink and cannot be confused
        // with the bridge invocation below.
        let experiment = Experiment(key: "exp-bridge", variations: [0, 1])
        let result = runExperiment(sdk, key: experiment.key)

        sdk.setTrackingCallback(runtimeSink.record)
        sdk.getGBContext().trackingClosure(experiment, result)

        XCTAssertEqual(runtimeSink.count, 1, "The bridge must expose the sink evaluation actually uses")
    }
}
