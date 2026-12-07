import XCTest
@testable import GrowthBook

/// Covers the exposure history: what counts as the same exposure, and — the part that was wrong —
/// which SDK instance it belongs to.
final class ExperimentHelperTests: XCTestCase {

    private func result(variationId: Int = 1, hashValue: String = "user-A") -> ExperimentResult {
        ExperimentResult(inExperiment: true, variationId: variationId, value: JSON(variationId),
                         hashAttribute: "id", hashValue: hashValue, key: String(variationId))
    }

    private func experiment(key: String) -> Experiment {
        Experiment(key: key, variations: [JSON(0), JSON(1)])
    }

    // MARK: - What counts as the same exposure

    func testTheSameExposureIsTrackedOnce() {
        let helper = ExperimentHelper()
        let exp = experiment(key: "exp")

        XCTAssertFalse(helper.isTracked(exp, result()))
        XCTAssertTrue(helper.isTracked(exp, result()))
        XCTAssertTrue(helper.isTracked(exp, result()))
    }

    func testADifferentBucketingUnitIsADifferentExposure() {
        let helper = ExperimentHelper()
        let exp = experiment(key: "exp")

        XCTAssertFalse(helper.isTracked(exp, result(hashValue: "user-A")))
        XCTAssertFalse(helper.isTracked(exp, result(hashValue: "user-B")))
    }

    func testADifferentVariationIsADifferentExposure() {
        let helper = ExperimentHelper()
        let exp = experiment(key: "exp")

        XCTAssertFalse(helper.isTracked(exp, result(variationId: 0)))
        XCTAssertFalse(helper.isTracked(exp, result(variationId: 1)))
    }

    func testADifferentExperimentIsADifferentExposure() {
        let helper = ExperimentHelper()

        XCTAssertFalse(helper.isTracked(experiment(key: "exp-a"), result()))
        XCTAssertFalse(helper.isTracked(experiment(key: "exp-b"), result()))
    }

    /// The parts used to be concatenated bare: user `12` in `x` and user `1` in `2x` both keyed as
    /// `id12x0`, so after a user switch the second exposure was never reported.
    func testExposuresWhosePartsRunTogetherAreStillDifferent() {
        let helper = ExperimentHelper()

        XCTAssertFalse(helper.isTracked(experiment(key: "x"), result(variationId: 0, hashValue: "12")))
        XCTAssertFalse(helper.isTracked(experiment(key: "2x"), result(variationId: 0, hashValue: "1")),
                       "a different user in a different experiment, taken for the first")
    }

    /// A separator wouldn't have closed it: the hash value is the user's attribute and the key
    /// comes from the payload, so either can contain one.
    func testExposuresStayApartWhateverCharactersTheirPartsContain() {
        let helper = ExperimentHelper()
        let sep = "\u{1F}"

        XCTAssertFalse(helper.isTracked(experiment(key: "c"), result(variationId: 0, hashValue: "a\(sep)b")))
        XCTAssertFalse(helper.isTracked(experiment(key: "b\(sep)c"), result(variationId: 0, hashValue: "a")))
    }

    // MARK: - Ownership

    /// The defect: the history used to be a process-wide singleton, so one instance's exposures
    /// silenced another's.
    func testTwoHelpersDoNotSeeEachOther() {
        let a = ExperimentHelper()
        let b = ExperimentHelper()
        let exp = experiment(key: "exp")

        XCTAssertFalse(a.isTracked(exp, result()))
        XCTAssertFalse(b.isTracked(exp, result()),
                       "A second instance must report an exposure the first already saw")
    }
}

/// The same thing through the public API, where it actually bites.
final class ExperimentExposureScopeTests: XCTestCase {

    private func payload() -> Data {
        #"""
        {"features":{"flag":{"defaultValue":false,"rules":[
          {"key":"scope-exp","variations":[false,true],"weights":[0.5,0.5],"coverage":1}
        ]}}}
        """#.data(using: .utf8)!
    }

    private func makeSDK(_ onTrack: @escaping () -> Void) -> GrowthBookSDK {
        GrowthBookBuilder(
            apiHost: "https://host.com",
            clientKey: "sdk-test",
            attributes: ["id": "user-A"],
            features: payload(),
            trackingCallback: { _, _ in onTrack() },
            backgroundSync: false,
            ttlSeconds: 60
        )
        .setNetworkDispatcher(networkDispatcher: MockNetworkClient(successResponse: nil, error: nil))
        .initializer()
    }

    /// The headline case: an app that rebuilds the SDK — a new environment, a new client key, a
    /// login handled by re-initialising — used to lose every exposure the previous instance saw.
    func testARebuiltSdkReportsAgain() {
        var first = 0, second = 0

        let sdk1 = makeSDK { first += 1 }
        _ = sdk1.isOn(feature: "flag")
        sdk1.close()

        let sdk2 = makeSDK { second += 1 }
        _ = sdk2.isOn(feature: "flag")

        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 1, "The replacement SDK inherited the old instance's history")
    }

    /// The same through `run(experiment:)`, the other evaluator path that reads the history: per
    /// instance, and kept across an attribute change that doesn't change the exposure.
    func testDirectRunsUseThePerInstanceHistory() {
        var a = 0, b = 0
        let sdkA = makeSDK { a += 1 }
        let sdkB = makeSDK { b += 1 }
        let experiment = Experiment(key: "run-scope-exp", variations: [0, 1])

        _ = sdkA.run(experiment: experiment)
        _ = sdkB.run(experiment: experiment)
        sdkA.setAttributes(attributes: ["id": "user-A", "plan": "pro"])
        _ = sdkA.run(experiment: experiment)

        XCTAssertEqual(a, 1, "an unrelated attribute change must not re-report")
        XCTAssertEqual(b, 1, "the second instance was silenced by the first")
    }

    /// close() shuts the plugins only; evaluations and the tracking callback carry on. Clearing
    /// the history there re-sent the app's callback every exposure the instance had already seen.
    func testAnEvaluationAfterCloseDoesNotReReport() {
        var count = 0
        let sdk = makeSDK { count += 1 }
        _ = sdk.isOn(feature: "flag")
        sdk.close()
        _ = sdk.isOn(feature: "flag")

        XCTAssertEqual(count, 1)
    }

    /// The legacy `Utils.initializeEvalContext` path builds a fresh evaluation context per call;
    /// its history must still live as long as the `Context`, or every evaluation reports again.
    func testTheLegacyContextPathDedupesAcrossEvaluations() {
        var count = 0
        let context = Context(apiHost: nil, streamingHost: nil, clientKey: nil, encryptionKey: nil, isEnabled: true,
                              attributes: JSON(["id": "user-A"]), forcedVariations: nil, isQaMode: false,
                              trackingClosure: { _, _ in count += 1 }, backgroundSync: false, savedGroups: nil)
        let experiment = Experiment(key: "legacy-exp", variations: [0, 1])
        for _ in 0..<3 {
            _ = ExperimentEvaluator().evaluateExperiment(context: Utils.initializeEvalContext(context: context), experiment: experiment)
        }
        XCTAssertEqual(count, 1)
    }

    func testTwoLiveInstancesBothReport() {
        var a = 0, b = 0

        let sdkA = makeSDK { a += 1 }
        let sdkB = makeSDK { b += 1 }
        _ = sdkA.isOn(feature: "flag")
        _ = sdkB.isOn(feature: "flag")

        XCTAssertEqual(a, 1)
        XCTAssertEqual(b, 1, "The second instance was silenced by the first")
    }

    /// The guard against over-correcting. The history belongs to the instance, not to the
    /// evaluation context — which is rebuilt on every attribute change. If it were rebuilt with
    /// the context, one user reading one flag twice would report twice.
    func testChangingAttributesDoesNotReReportTheSameExposure() {
        var fired = 0
        let sdk = makeSDK { fired += 1 }

        _ = sdk.isOn(feature: "flag")
        sdk.setAttributes(attributes: ["id": "user-A", "plan": "pro"])
        _ = sdk.isOn(feature: "flag")

        XCTAssertEqual(fired, 1, "The exposure is the same bucketing unit and must report once")
    }

    /// ...but a genuinely different user on the same instance is a new exposure.
    func testSwitchingUserReportsANewExposure() {
        var fired = 0
        let sdk = makeSDK { fired += 1 }

        _ = sdk.isOn(feature: "flag")
        sdk.setAttributes(attributes: ["id": "user-B"])
        _ = sdk.isOn(feature: "flag")

        XCTAssertEqual(fired, 2)
    }
}
