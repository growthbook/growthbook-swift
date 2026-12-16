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

        var recorded: [String] {
            lock.lock(); defer { lock.unlock() }
            return keys
        }
    }

    private func makeSDK(trackingCallback: TrackingCallback? = nil) -> GrowthBookSDK {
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
    /// Within one SDK instance a reused key is deduped: the exposure is already in the instance's
    /// history, so it never reaches the sink again. That is what a real app hits when its sink
    /// arrives after consent, which is why the cases below deliberately reuse a key where it
    /// matters and use fresh ones elsewhere.
    @discardableResult
    private func runExperiment(_ sdk: GrowthBookSDK, key: String) -> ExperimentResult {
        sdk.run(experiment: Experiment(key: key, variations: [0, 1]))
    }

    // MARK: - Exposures that happen before the sink arrives

    /// The case the feature exists for, and the one the tests above step around by giving every
    /// run its own key. A real app evaluates before consent: the exposure is reported to whatever
    /// sink is installed — nothing — and the dedup history marks it delivered, so re-evaluating
    /// reports nothing either. It has to arrive when the sink does.
    func testAnExposureFromBeforeTheSinkArrivesIsDelivered() {
        let sdk = makeSDK()   // no sink yet: consent has not been given
        let sink = Sink()

        runExperiment(sdk, key: "pre-consent-\(UUID().uuidString)")
        XCTAssertEqual(sink.count, 0, "Nothing can have been delivered yet")

        sdk.setTrackingCallback(sink.record)

        XCTAssertEqual(sink.count, 1, "The held exposure must arrive on setTrackingCallback itself")
    }

    /// ...and it arrives without a second evaluation, which is the whole point: the dedup history
    /// already counts it, so a re-evaluation would report nothing.
    func testTheHeldExposureNeedsNoSecondEvaluation() {
        let sdk = makeSDK()
        let sink = Sink()
        let key = "no-reeval-\(UUID().uuidString)"

        runExperiment(sdk, key: key)
        sdk.setTrackingCallback(sink.record)
        XCTAssertEqual(sink.count, 1)

        runExperiment(sdk, key: key)   // the same exposure again
        XCTAssertEqual(sink.count, 1, "A repeat evaluation must not report it twice")
    }

    /// The same exposure seen repeatedly before the sink arrives is still one exposure. The dedup
    /// history marks it on the first evaluation, so repeats never reach the buffer; this pins that
    /// the combination delivers it exactly once.
    func testTheSameExposureHeldTwiceIsDeliveredOnce() {
        let sdk = makeSDK()
        let sink = Sink()
        let key = "held-twice-\(UUID().uuidString)"

        runExperiment(sdk, key: key)
        runExperiment(sdk, key: key)
        runExperiment(sdk, key: key)

        sdk.setTrackingCallback(sink.record)
        XCTAssertEqual(sink.count, 1)
    }

    /// An empty closure is a sink, not the absence of one: the SDK cannot tell a placeholder from a
    /// no-op the app meant. Pins the documented contract — omit the callback until the sink exists,
    /// because exposures handed to a placeholder are not held and do not reach the later sink.
    func testAnEmptyBuilderCallbackCountsAsASink() {
        let sdk = makeSDK(trackingCallback: { _, _ in })
        let sink = Sink()
        let key = "placeholder-\(UUID().uuidString)"

        runExperiment(sdk, key: key)
        sdk.setTrackingCallback(sink.record)
        XCTAssertEqual(sink.count, 0, "An exposure given to the placeholder is not held")

        runExperiment(sdk, key: key)
        XCTAssertEqual(sink.count, 0, "...and the dedup history already counts it as delivered")
    }

    /// Two different exposures are two deliveries.
    func testEveryHeldExposureIsDelivered() {
        let sdk = makeSDK()
        let sink = Sink()

        runExperiment(sdk, key: "held-a-\(UUID().uuidString)")
        runExperiment(sdk, key: "held-b-\(UUID().uuidString)")

        sdk.setTrackingCallback(sink.record)
        XCTAssertEqual(sink.count, 2)
    }

    /// The buffer is keyed like the dedup history, field by field. Joined into one string, user
    /// `12` in experiment `x` (hashed on `id`) and user `d1` in experiment `2x` (hashed on `i`) both
    /// read `id12x0`, so the second exposure overwrote the first while held and only one arrived.
    func testHeldExposuresWhoseJoinedKeysCollideAreBothDelivered() {
        let sdk = makeSDK()
        sdk.setAttributes(attributes: ["id": "12", "i": "d1"])
        let sink = Sink()

        // Weights [1, 0] put everyone in variation 0, so both keys end in `0`.
        sdk.run(experiment: Experiment(key: "x", variations: [0, 1], hashAttribute: "id", weights: [1, 0]))
        sdk.run(experiment: Experiment(key: "2x", variations: [0, 1], hashAttribute: "i", weights: [1, 0]))

        sdk.setTrackingCallback(sink.record)
        XCTAssertEqual(sink.recorded, ["x", "2x"])
    }

    /// Held exposures arrive in the order they happened, as with the reference SDK's `Map`. A sink
    /// that timestamps on receipt would otherwise get the sequence shuffled.
    func testHeldExposuresAreDeliveredInTheOrderTheyHappened() {
        let sdk = makeSDK()
        let sink = Sink()
        let keys = (0..<20).map { "ordered-\($0)-\(UUID().uuidString)" }

        keys.forEach { runExperiment(sdk, key: $0) }
        sdk.setTrackingCallback(sink.record)

        XCTAssertEqual(sink.recorded, keys)
    }

    /// The held batch is delivered after the SDK lock is released. A sink that waits on another
    /// thread which is itself calling into the SDK — `DispatchQueue.main.sync` while the main
    /// thread evaluates — would otherwise deadlock.
    func testHeldExposuresAreDeliveredOutsideTheSDKLock() {
        let sdk = makeSDK()
        runExperiment(sdk, key: "lock-\(UUID().uuidString)")

        var otherThreadGotTheLock = false
        sdk.setTrackingCallback { _, _ in
            // A separate thread evaluating while the sink runs, as the main thread would. With
            // the lock held it blocks; the timeout turns that into a failure instead of a hang.
            let done = DispatchSemaphore(value: 0)
            Thread { _ = sdk.isOn(feature: "onboarding"); done.signal() }.start()
            otherThreadGotTheLock = done.wait(timeout: .now() + 2) == .success
        }
        XCTAssertTrue(otherThreadGotTheLock, "the sink ran while the SDK lock was held")
    }

    /// A user who declines tracking: the app discards what was held, and a sink installed later —
    /// for another purpose, or after a later consent — must not receive it.
    func testDiscardedExposuresAreNeverDelivered() {
        let sdk = makeSDK()
        let sink = Sink()
        runExperiment(sdk, key: "declined-\(UUID().uuidString)")

        sdk.discardHeldExposures()
        sdk.setTrackingCallback(sink.record)

        XCTAssertEqual(sink.count, 0)
    }

    /// With no sink ever installed the buffer is bounded; past the bound the oldest go first.
    func testTheBufferIsBoundedAndDropsTheOldest() {
        let sdk = makeSDK()
        let sink = Sink()
        let limit = ContextManager.maxDeferredExposures
        let keys = (0...limit).map { "bounded-\($0)-\(UUID().uuidString)" }  // one over the limit

        keys.forEach { runExperiment(sdk, key: $0) }
        sdk.setTrackingCallback(sink.record)

        XCTAssertEqual(sink.count, limit)
        XCTAssertEqual(sink.recorded, Array(keys.dropFirst()), "the oldest exposure is the one dropped")
    }

    /// An exposure evaluated on another thread while the held batch is being delivered joins the
    /// buffer behind it, so the sink gets everything in order and is never called concurrently.
    func testAnExposureDuringTheFlushIsDeliveredAfterTheHeldOnes() {
        let sdk = makeSDK()
        let heldKeys = (0..<2).map { "flush-held-\($0)-\(UUID().uuidString)" }
        heldKeys.forEach { runExperiment(sdk, key: $0) }
        let duringKey = "flush-during-\(UUID().uuidString)"

        let sink = Sink()
        var triggered = false
        sdk.setTrackingCallback { experiment, result in
            sink.record(experiment, result)
            guard !triggered else { return }
            triggered = true
            // Another thread evaluates a new experiment while the first held exposure is delivered.
            let done = DispatchSemaphore(value: 0)
            Thread { self.runExperiment(sdk, key: duringKey); done.signal() }.start()
            XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        }

        XCTAssertEqual(sink.recorded, heldKeys + [duringKey])
    }

    /// The holding closure escapes through `getGBContext()`; calling it from several threads while
    /// the SDK evaluates must not race on the buffer. (Run under TSan to see the race it guards.)
    func testTheHoldingClosureIsSafeFromAnyThread() {
        let sdk = makeSDK()
        let hold = sdk.getGBContext().trackingClosure
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            if i % 2 == 0 {
                hold(Experiment(key: "escaped-\(i)", variations: [0, 1]), self.runExperiment(sdk, key: "escaped-run-\(i)"))
            } else {
                runExperiment(sdk, key: "concurrent-\(i)-\(UUID().uuidString)")
            }
        }
        let sink = Sink()
        sdk.setTrackingCallback(sink.record)
        XCTAssertGreaterThan(sink.count, 0)
    }

    /// Nothing is held when the app did supply a sink: those exposures were delivered as they
    /// happened, and replaying them into a replacement sink would report them twice.
    func testExposuresDeliveredToABuilderSinkAreNotReplayed() {
        let first = Sink()
        let sdk = makeSDK(trackingCallback: first.record)
        let second = Sink()

        runExperiment(sdk, key: "already-delivered-\(UUID().uuidString)")
        XCTAssertEqual(first.count, 1)

        sdk.setTrackingCallback(second.record)
        XCTAssertEqual(second.count, 0, "The replacement sink must not be handed old exposures")
    }

    func testBuilderCallbackReceivesExposuresByDefault() {
        let builderSink = Sink()
        let sdk = makeSDK(trackingCallback: builderSink.record)

        runExperiment(sdk, key: "exp-default-sink-\(UUID().uuidString)")

        XCTAssertEqual(builderSink.count, 1, "Without an override the builder callback is the sink")
    }

    func testInstalledCallbackReceivesSubsequentExposures() {
        let builderSink = Sink()
        let runtimeSink = Sink()
        let sdk = makeSDK(trackingCallback: builderSink.record)

        sdk.setTrackingCallback(runtimeSink.record)
        runExperiment(sdk, key: "exp-installed-sink-\(UUID().uuidString)")

        XCTAssertEqual(runtimeSink.count, 1, "The installed callback must receive the exposure")
        XCTAssertEqual(builderSink.count, 0, "The replaced callback must stop receiving exposures")
    }

    /// The context is cached, so a stale cache would keep firing into the sink captured when it was
    /// built — the failure this is really guarding against.
    func testReplacementTakesEffectAfterAnEvaluationHasAlreadyRun() {
        let builderSink = Sink()
        let runtimeSink = Sink()
        let sdk = makeSDK(trackingCallback: builderSink.record)

        runExperiment(sdk, key: "exp-first-\(UUID().uuidString)")
        XCTAssertEqual(builderSink.count, 1)

        sdk.setTrackingCallback(runtimeSink.record)
        runExperiment(sdk, key: "exp-second-\(UUID().uuidString)")

        XCTAssertEqual(runtimeSink.count, 1, "A cached context must not pin the old sink")
        XCTAssertEqual(builderSink.count, 1, "The first exposure stays with the sink that received it")
    }

    func testTheLastInstalledCallbackWins() {
        let first = Sink()
        let second = Sink()
        let sdk = makeSDK(trackingCallback: { _, _ in })

        sdk.setTrackingCallback(first.record)
        sdk.setTrackingCallback(second.record)
        runExperiment(sdk, key: "exp-last-wins-\(UUID().uuidString)")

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
        let experiment = Experiment(key: "exp-bridge-\(UUID().uuidString)", variations: [0, 1])
        let result = runExperiment(sdk, key: experiment.key)

        sdk.setTrackingCallback(runtimeSink.record)
        sdk.getGBContext().trackingClosure(experiment, result)

        XCTAssertEqual(runtimeSink.count, 1, "The bridge must expose the sink evaluation actually uses")
    }

    // MARK: - Review round 2026-12-07

    /// A plugin receives every exposure, so an app that tracks only through plugins has its sink.
    /// It must not hold — the JS SDK doesn't, since its tracking plugins install a sink — or it
    /// keeps up to 1000 user-identifying exposures for the session that nothing ever drains.
    func testAPluginOnlyAppHoldsNothing() {
        final class ViewPlugin: GrowthBookPlugin {
            private let lock = NSLock()
            private var views = 0
            func onExperimentViewed(experiment: Experiment, result: ExperimentResult, attributes: JSON?) {
                lock.lock(); views += 1; lock.unlock()
            }
            var count: Int { lock.lock(); defer { lock.unlock() }; return views }
        }
        let plugin = ViewPlugin()
        let sdk = GrowthBookBuilder(
            features: MockResponse().successResponse.data(using: .utf8)!,
            attributes: ["id": "user-1"],
            refreshHandler: nil,
            backgroundSync: false
        ).addPlugin(plugin).initializer()

        runExperiment(sdk, key: "plugin-only-\(UUID().uuidString)")
        XCTAssertEqual(plugin.count, 1)

        let sink = Sink()
        sdk.setTrackingCallback(sink.record)
        XCTAssertEqual(sink.count, 0, "a plugin-only app held the exposure")
    }

    /// Two overlapping calls: the one made while the other is delivering is the newer one and must
    /// end up installed. Here the first sink makes the second call itself, mid-batch — the same
    /// interleaving as consent and login completing on different threads. The earlier call used to
    /// finish last and install its own sink over the newer one.
    func testANewerCallDuringADeliveryWins() {
        let sdk = makeSDK()
        runExperiment(sdk, key: "overlap-held-\(UUID().uuidString)")

        let first = Sink()
        let second = Sink()
        var handedOver = false
        sdk.setTrackingCallback { experiment, result in
            first.record(experiment, result)
            if !handedOver {
                handedOver = true
                sdk.setTrackingCallback(second.record)   // returns at once: a delivery is running
            }
        }
        XCTAssertEqual(first.count, 1, "the batch in flight finishes on the sink it started on")

        runExperiment(sdk, key: "overlap-after-\(UUID().uuidString)")
        XCTAssertEqual(second.count, 1, "the newer call must be the one installed")
        XCTAssertEqual(first.count, 1, "the older sink was installed over the newer one")
    }

    /// A `Context` taken before the sink is installed keeps the holding closure. Once the sink is
    /// in place that closure must forward to it: holding there would fill a buffer nothing drains.
    func testAContextTakenBeforeTheSinkForwardsToIt() {
        let sdk = makeSDK()
        let early = sdk.getGBContext()
        let experiment = Experiment(key: "early-context-\(UUID().uuidString)", variations: [0, 1])
        let result = runExperiment(sdk, key: experiment.key)

        let sink = Sink()
        sdk.setTrackingCallback(sink.record)
        XCTAssertEqual(sink.count, 1, "the held exposure")

        early.trackingClosure(experiment, result)
        XCTAssertEqual(sink.count, 2, "the early context's closure kept holding after the install")
    }

    /// Consent comes from the current user. A user who logs out leaves their held exposures — with
    /// their id — behind; the next user consenting on the same instance must not send them.
    func testAnotherUsersHeldExposuresAreNotDelivered() {
        let sdk = makeSDK()   // attributes id = user-1
        runExperiment(sdk, key: "previous-user-\(UUID().uuidString)")

        sdk.setAttributes(attributes: ["id": "user-2"])   // logout, then the next user logs in
        let sink = Sink()
        sdk.setTrackingCallback(sink.record)

        XCTAssertEqual(sink.count, 0, "user-1's exposure reached the sink user-2 consented to")
    }

    /// A user change made while the held exposures are being delivered — here by the sink itself,
    /// on its first call — reaches the ones not delivered yet. Taken out of the buffer as one
    /// batch, they went out with the previous user's id.
    func testAUserChangeDuringDeliveryStopsTheRest() {
        let sdk = makeSDK()
        var delivered: [String] = []

        runExperiment(sdk, key: "first-\(UUID().uuidString)")
        runExperiment(sdk, key: "second-\(UUID().uuidString)")

        sdk.setTrackingCallback { experiment, _ in
            delivered.append(experiment.key)
            sdk.setAttributes(attributes: ["id": "user-2"])   // logout, then the next user logs in
        }
        XCTAssertEqual(delivered.count, 1, "user-1's second exposure went out after the switch to user-2")
    }

    /// The same for `discardHeldExposures()` called during the delivery.
    func testADiscardDuringDeliveryStopsTheRest() {
        let sdk = makeSDK()
        var delivered = 0

        runExperiment(sdk, key: "first-\(UUID().uuidString)")
        runExperiment(sdk, key: "second-\(UUID().uuidString)")

        sdk.setTrackingCallback { _, _ in
            delivered += 1
            sdk.discardHeldExposures()
        }
        XCTAssertEqual(delivered, 1, "an exposure was delivered after it had been discarded")
    }

    /// ...but an attribute change that keeps the user — a new property for the same id — keeps
    /// their held exposures.
    func testTheSameUsersHeldExposuresSurviveAnAttributeChange() {
        let sdk = makeSDK()
        runExperiment(sdk, key: "same-user-\(UUID().uuidString)")

        sdk.setAttributes(attributes: ["id": "user-1", "plan": "pro"])
        let sink = Sink()
        sdk.setTrackingCallback(sink.record)

        XCTAssertEqual(sink.count, 1)
    }

    /// An exposure the app hands to an early `Context`'s closure for another user is dropped on
    /// delivery too, not only when the attributes change.
    func testAnotherUsersExposureFromAnEarlyContextIsNotDelivered() {
        let other = makeSDK()
        other.setAttributes(attributes: ["id": "someone-else"])
        let experiment = Experiment(key: "early-other-\(UUID().uuidString)", variations: [0, 1])
        let foreign = other.run(experiment: experiment)   // bucketed on someone-else

        let sdk = makeSDK()
        sdk.getGBContext().trackingClosure(experiment, foreign)
        let sink = Sink()
        sdk.setTrackingCallback(sink.record)

        XCTAssertEqual(sink.count, 0)
    }

    /// The previous user's exposures are dropped when the user changes, not only when a sink is
    /// installed: until then they would sit in memory, with that user's id, while someone else
    /// uses the app.
    func testAUserChangeDropsThePreviousUsersHeldExposures() {
        let config = GlobalConfig(apiHost: nil, clientKey: nil, encryptionKey: nil, isEnabled: true,
                                  isQaMode: false, backgroundSync: false, stableSession: false,
                                  remoteEval: false, trackingClosure: { _, _ in }, hasTrackingSink: false,
                                  stickyBucketService: nil, plugins: [])
        let manager = ContextManager(globalConfig: config,
                                     evalData: EvaluationData(streamingHost: nil, attributes: JSON(["id": "user-1"]), forcedVariations: nil))
        let experiment = Experiment(key: "user-change-\(UUID().uuidString)", variations: [0, 1])
        let result = makeSDK().run(experiment: experiment)   // bucketed on id = user-1
        manager.effectiveTrackingClosure(experiment, result)
        XCTAssertEqual(manager.heldExposureCount, 1)

        manager.updateEvalData { $0.attributes = JSON(["id": "user-1", "plan": "pro"]) }
        XCTAssertEqual(manager.heldExposureCount, 1, "the same user keeps their exposures")

        manager.updateEvalData { $0.attributes = JSON(["id": "user-2"]) }
        XCTAssertEqual(manager.heldExposureCount, 0, "user-1's exposure stayed in memory after the switch")
    }
}
