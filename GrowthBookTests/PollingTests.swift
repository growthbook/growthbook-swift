import XCTest
@testable import GrowthBook

/// Covers the polling loop added for hosts where SSE never connects.
///
/// The cases that matter are the ones a fixed-interval timer gets wrong: polling must not run
/// alongside a live stream, it must ignore the TTL that `refreshCache()` obeys, and a failing host
/// must not be hammered at the configured rate.
class PollingTests: XCTestCase {

    private let apiHost = "https://host.com"
    private let clientKey = "polling-tests"

    private func makeSDK(
        network: NetworkProtocol,
        pollingInterval: TimeInterval?,
        backgroundSync: Bool = false,
        ttlSeconds: Int = 60
    ) -> GrowthBookSDK {
        let builder = GrowthBookBuilder(
            apiHost: apiHost,
            clientKey: clientKey,
            encryptionKey: nil,
            attributes: [:],
            trackingCallback: { _, _ in },
            refreshHandler: nil,
            backgroundSync: backgroundSync,
            ttlSeconds: ttlSeconds
        )
        .setNetworkDispatcher(networkDispatcher: network)
        if let pollingInterval {
            _ = builder.setPollingInterval(seconds: pollingInterval)
        }
        return builder.initializer()
    }

    /// A view model with no SDK around it, for the cases that are about the stream callbacks
    /// rather than the public API.
    private final class SilentDelegate: FeaturesFlowDelegate {
        func featuresFetchedSuccessfully(features: Features, isRemote: Bool) {}
        func featuresAPIModelSuccessfully(model: FeaturesDataModel) {}
        func featuresFetchFailed(error: SDKError, isRemote: Bool) {}
        func savedGroupsFetchFailed(error: SDKError, isRemote: Bool) {}
        func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool) {}
        func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool) {}
        func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool) {}
        func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool) {}
    }

    private var delegates: [SilentDelegate] = []

    private func makeViewModel() -> FeaturesViewModel {
        let delegate = SilentDelegate()
        delegates.append(delegate)  // the view model holds it weakly
        let manager = CachingManager(apiKey: UUID().uuidString)
        manager.clearCache()
        let dataSource = FeaturesDataSource(
            dispatcher: MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        )
        return FeaturesViewModel(delegate: delegate, dataSource: dataSource,
                                 cachingManager: manager, ttlSeconds: 60)
    }

    // MARK: - Starting and stopping

    func testPollingDoesNotStartWithoutAnInterval() {
        let sdk = makeSDK(network: MockNetworkClient(successResponse: MockResponse().successResponse, error: nil),
                          pollingInterval: nil)
        XCTAssertFalse(sdk.startPolling(), "Without a configured interval there is nothing to poll at")
        XCTAssertFalse(sdk.isPolling)
    }

    func testPollingStartsAndStops() {
        let sdk = makeSDK(network: MockNetworkClient(successResponse: MockResponse().successResponse, error: nil),
                          pollingInterval: 60)
        XCTAssertTrue(sdk.startPolling())
        XCTAssertTrue(sdk.isPolling)

        sdk.stopPolling()
        XCTAssertFalse(sdk.isPolling)
    }

    /// Every other builder option lives in `GrowthBookModel`, so an app that configures the SDK
    /// through the model must be able to set the interval there too.
    func testTheIntervalCanBeSetThroughTheModel() {
        let model = GrowthBookModel(apiHost: apiHost, clientKey: clientKey, pollingInterval: 60)
        let cache = CachingManager(apiKey: UUID().uuidString)
        defer { cache.clearCache() }
        let sdk = GrowthBookBuilder(growthBookBuilderModel: model,
                                    networkDispatcher: CountingNetworkClient(response: MockResponse().successResponse),
                                    cachingManager: cache)
            .initializer()

        XCTAssertTrue(sdk.startPolling(), "the model's interval must reach startPolling()")
        sdk.stopPolling()
    }

    func testStartingTwiceDoesNotStartASecondLoop() {
        let sdk = makeSDK(network: MockNetworkClient(successResponse: MockResponse().successResponse, error: nil),
                          pollingInterval: 60)
        XCTAssertTrue(sdk.startPolling())
        XCTAssertFalse(sdk.startPolling(), "A second loop would double the request rate")
        sdk.stopPolling()
    }

    func testStoppingWhenNotPollingIsHarmless() {
        let sdk = makeSDK(network: MockNetworkClient(successResponse: MockResponse().successResponse, error: nil),
                          pollingInterval: 60)
        sdk.stopPolling()
        XCTAssertFalse(sdk.isPolling)
    }

    // MARK: - Mutual exclusion with streaming

    /// Drives the handler's delegate callback directly rather than opening a connection: the
    /// response is what decides whether a stream counts as open, and a unit test has no business
    /// reaching the configured host to find out.
    ///
    /// The handler is set to `.connecting` first, as `connect()` leaves it: only a connecting
    /// stream becomes connected, so a response landing after `disconnect()` can't reopen it.
    private func deliverResponse(statusCode: Int, to handler: SSEHandler) {
        handler.connectionStatus = .connecting
        let url = URL(string: "https://host.com/sub/\(clientKey)")!
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        handler.urlSession(URLSession.shared,
                           dataTask: URLSession.shared.dataTask(with: url),
                           didReceive: response,
                           completionHandler: { _ in })
    }

    /// The case the feature exists for. A client built with `backgroundSync: true` whose stream a
    /// proxy silently drops must still be able to poll — previously the handler being constructed
    /// was enough to refuse it for the life of the instance.
    func testPollingRunsWhenAStreamIsConfiguredButNeverOpens() {
        let vm = makeViewModel()
        // Constructed but never opened — the state a client is left in when a proxy swallows the
        // stream. Built rather than connected: a unit test has no business reaching the host.
        vm.sseHandler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)

        let ran = expectation(description: "a round ran")
        ran.assertForOverFulfill = false
        XCTAssertTrue(vm.startPolling(interval: 0.1) { completion in
            ran.fulfill()
            completion(nil)
        }, "A stream that never opened must not refuse polling")

        wait(for: [ran], timeout: 30)
        vm.stopPolling()
    }

    /// ...and once the stream really opens, the loop is retired: both refresh from the same
    /// endpoint and the stream is the cheaper of the two.
    func testAStreamOpeningStopsPolling() {
        let vm = makeViewModel()
        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)

        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
        XCTAssertTrue(vm.isPolling)

        deliverResponse(statusCode: 200, to: handler)

        let deadline = Date().addingTimeInterval(5)
        while vm.isPolling && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertFalse(vm.isPolling, "An open stream supersedes the loop")
        vm.stopPolling()
    }

    /// A proxy answering 502, or an auth layer answering 401, produces a response too. Treating
    /// those as an open stream would retire polling at exactly the moment it is needed.
    func testAStreamRejectedByTheServerDoesNotStopPolling() {
        for statusCode in [401, 404, 502, 503] {
            let vm = makeViewModel()
            let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)

            XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
            deliverResponse(statusCode: statusCode, to: handler)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))

            XCTAssertTrue(vm.isPolling, "HTTP \(statusCode) is not an open stream")
            vm.stopPolling()
        }
    }

    /// Waits for main-queue work — the stream's callbacks are delivered there — to settle `check`.
    private func waitUntil(_ check: @autoclosure () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !check() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Ends a stream as the handler would report it, then tears the handler down so the reconnect
    /// it schedules never dials the host.
    private func drop(_ handler: SSEHandler, statusCode: Int?) {
        let error = statusCode == nil ? NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost) : nil
        handler.handleStreamCompletion(statusCode: statusCode, error: error)
        handler.disconnect()
    }

    /// `onConnect` fires once. A loop asked for after the stream opened — the first foreground of a
    /// `backgroundSync` client, as the docs recommend — used to start and run alongside the stream
    /// for the rest of the session.
    func testStartingWhileTheStreamIsOpenIssuesNoRequests() {
        let vm = makeViewModel()
        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(vm.isStreamOpen)

        let lock = NSLock()
        var rounds = 0
        XCTAssertFalse(vm.startPolling(interval: 0.05) { completion in
            lock.lock(); rounds += 1; lock.unlock()
            completion(nil)
        }, "The stream is open")
        XCTAssertFalse(vm.isPolling)

        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        lock.lock(); XCTAssertEqual(rounds, 0, "Polled alongside an open stream"); lock.unlock()
        vm.stopPolling()
        handler.disconnect()
    }

    /// The outage this feature exists for, after the stream had once opened: a network whose proxy
    /// blocks SSE. The stream keeps reconnecting and never delivers, so polling has to come back on
    /// the drop rather than wait for the stream to give up — it never does. A terminal status
    /// brings it back the same way.
    func testPollingResumesWhenAnOpenStreamDrops() {
        for statusCode in [nil, 401] as [Int?] {
            let vm = makeViewModel()
            let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)

            XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
            deliverResponse(statusCode: 200, to: handler)
            waitUntil(!vm.isPolling)
            XCTAssertFalse(vm.isPolling, "The open stream pauses the loop")

            drop(handler, statusCode: statusCode)
            waitUntil(vm.isPolling)
            XCTAssertTrue(vm.isPolling, "The loop has to come back when the stream drops (\(String(describing: statusCode)))")
            vm.stopPolling()
        }
    }

    /// A request made while the stream was open is held, not discarded: it is the same state as a
    /// loop the stream paused.
    func testARequestMadeWhileTheStreamIsOpenStartsWhenItDrops() {
        let vm = makeViewModel()
        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(vm.isStreamOpen)

        XCTAssertFalse(vm.startPolling(interval: 60) { $0(nil) })
        drop(handler, statusCode: nil)
        waitUntil(vm.isPolling)

        XCTAssertTrue(vm.isPolling)
        vm.stopPolling()
    }

    /// When a stream is replaced, the old handler's callbacks can land after the new stream has
    /// opened. They must not mark it closed — polling would then run alongside a live stream.
    func testAReplacedStreamsCallbacksDoNotTouchTheCurrentOne() {
        let vm = makeViewModel()
        let old = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        let current = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        vm.sseHandler = current

        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
        deliverResponse(statusCode: 200, to: current)
        waitUntil(vm.isStreamOpen)

        // The old stream's cancellation, then a drop, both arriving late.
        old.handleStreamCompletion(statusCode: nil, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        drop(old, statusCode: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        XCTAssertTrue(vm.isStreamOpen, "a replaced stream's callbacks must not close the current one")
        XCTAssertFalse(vm.isPolling, "polling must stay paused while the current stream is open")
        vm.stopPolling()
        vm.sseHandler = nil
        current.disconnect()
    }

    /// `stopPolling()` withdraws the request, so a later drop does not bring the loop back.
    func testStoppingWhileTheStreamIsOpenKeepsPollingOff() {
        let vm = makeViewModel()
        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)

        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(!vm.isPolling)
        vm.stopPolling()

        drop(handler, statusCode: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(vm.isPolling)
    }

    // MARK: - Remote evaluation

    /// A remote-eval client refreshes by posting its attributes to `/api/eval/`. The loop built its
    /// own request from `getFeaturesURL()`, so it polled `/api/features/` — the wrong endpoint, for
    /// the whole session, with nothing reporting it.
    func testPollingUsesTheRemoteEvalEndpointWhenRemoteEvalIsOn() {
        let network = URLRecordingNetworkClient(response: MockResponse().successResponse)
        let builder = GrowthBookBuilder(
            apiHost: apiHost,
            clientKey: clientKey,
            encryptionKey: nil,
            attributes: ["id": "user-1"],
            trackingCallback: { _, _ in },
            refreshHandler: nil,
            backgroundSync: false,
            remoteEval: true,
            ttlSeconds: 60
        )
        .setNetworkDispatcher(networkDispatcher: network)
        _ = builder.setPollingInterval(seconds: 0.2)
        let sdk = builder.initializer()

        network.reset()
        XCTAssertTrue(sdk.startPolling())
        let deadline = Date().addingTimeInterval(5)
        while network.urls.isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        sdk.stopPolling()

        XCTAssertFalse(network.urls.isEmpty, "The loop has to have reached the network")
        for url in network.urls {
            XCTAssertTrue(url.contains("/api/eval/"), "Polled \(url) instead of the remote-eval endpoint")
        }
        XCTAssertTrue(network.sawPost, "Remote eval posts its attributes")
    }

    /// A setter that changes the remote-eval inputs supersedes the poll round in flight, and #209
    /// drops a superseded reply without reporting it. The round's completion must still arrive —
    /// with the newer request's outcome — or the next round is never armed and polling stops
    /// silently while `isPolling` keeps saying true.
    func testASetterOverlappingAPollRoundDoesNotStallTheLoop() {
        let network = HeldPostNetworkClient()
        let builder = GrowthBookBuilder(
            apiHost: apiHost,
            clientKey: clientKey,
            encryptionKey: nil,
            attributes: ["id": "user-1"],
            trackingCallback: { _, _ in },
            refreshHandler: nil,
            backgroundSync: false,
            remoteEval: true,
            ttlSeconds: 60
        )
        .setNetworkDispatcher(networkDispatcher: network)
        _ = builder.setPollingInterval(seconds: 0.05)
        let sdk = builder.initializer()
        waitUntil(network.heldCount == 1)  // init's own request

        XCTAssertTrue(sdk.startPolling())
        waitUntil(network.heldCount == 2)
        XCTAssertEqual(network.heldCount, 2, "the first poll round is in flight")

        sdk.setForcedVariations(forcedVariations: ["exp": 1])  // supersedes the round
        XCTAssertEqual(network.heldCount, 3)

        network.reply(to: 1)  // the poll round's reply: superseded, dropped
        network.reply(to: 2)  // the setter's reply settles it
        waitUntil(network.heldCount >= 4)
        sdk.stopPolling()
        XCTAssertGreaterThanOrEqual(network.heldCount, 4, "the loop must arm the next round")
    }

    /// A poll round must ask for exactly what a manual refresh asks for. The loop used to build its
    /// own copy of the remote-eval payload, and that copy kept sending the bare attributes after
    /// the real one started carrying the resolved remote saved group ids.
    func testAPolledRemoteEvalRequestMatchesAManualOne() {
        let network = URLRecordingNetworkClient(response: MockResponse().successResponse)
        let builder = GrowthBookBuilder(
            apiHost: apiHost,
            clientKey: clientKey,
            encryptionKey: nil,
            attributes: ["id": "user-1"],
            trackingCallback: { _, _ in },
            refreshHandler: nil,
            backgroundSync: false,
            remoteEval: true,
            ttlSeconds: 0  // so the manual refresh below reaches the network too
        )
        .setNetworkDispatcher(networkDispatcher: network)
        .setRemoteGroupIds(["grp_vip"])
        _ = builder.setPollingInterval(seconds: 0.1)
        let sdk = builder.initializer()

        network.reset()
        XCTAssertTrue(sdk.startPolling())
        let deadline = Date().addingTimeInterval(30)
        while network.postedParams.isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        sdk.stopPolling()
        guard let polled = network.postedParams.first else { return XCTFail("The loop never posted") }

        network.reset()
        sdk.refreshForRemoteEval()
        guard let manual = network.postedParams.first else { return XCTFail("The manual refresh never posted") }

        XCTAssertEqual(JSON(polled["attributes"] as Any), JSON(manual["attributes"] as Any))
        XCTAssertEqual(JSON(polled["attributes"] as Any)[Constants.remoteGroupIdsAttribute].arrayValue.map(\.stringValue),
                       ["grp_vip"], "The polled request dropped the resolved remote group ids")
    }

    // MARK: - The loop chains rather than repeats

    /// A round that outlasts the interval must delay the next one, not run alongside it. A
    /// repeating timer fired on its own cadence, so on a slow network the requests piled up.
    ///
    /// Driven through the loop's own round closure rather than an SDK: the SDK fetches once during
    /// init, and that request is still in flight when a short interval arms the first round — an
    /// overlap the loop did not cause. Waiting a fixed time for it to settle is a guess about the
    /// machine, and it was wrong on CI. There is nothing to settle here.
    func testRoundsDoNotOverlap() {
        let vm = makeViewModel()
        let lock = NSLock()
        var inFlight = 0
        var maxConcurrent = 0
        var rounds = 0

        XCTAssertTrue(vm.startPolling(interval: 0.05) { completion in
            lock.lock()
            inFlight += 1
            maxConcurrent = max(maxConcurrent, inFlight)
            rounds += 1
            lock.unlock()
            // A round that takes six times the interval. A repeating timer would have armed five
            // more before this one answered.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                lock.lock(); inFlight -= 1; lock.unlock()
                completion(nil)
            }
        })

        // Wait for rounds to happen rather than for a stopwatch: a loaded runner produces them
        // more slowly, never more concurrently, so the ceiling only ever gets easier to meet.
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            lock.lock(); let seen = rounds; lock.unlock()
            if seen >= 3 { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        vm.stopPolling()

        lock.lock(); let seenRounds = rounds; let peak = maxConcurrent; lock.unlock()
        XCTAssertGreaterThanOrEqual(seenRounds, 3, "The loop has to have run")
        XCTAssertEqual(peak, 1, "A round must finish before the next is armed; \(seenRounds) ran")
    }

    /// The backoff is wired into the loop, not merely computed: failing rounds run by the real
    /// timer accumulate, and the loop is rearmed with the backoff for that many failures.
    ///
    /// Checks the delay the loop was rearmed with rather than timing the rounds. Comparing real
    /// gaps failed on a loaded CI simulator: a stall adds to a gap instead of scaling it, so a
    /// 0.3s pause in the first 0.1–0.15s gap made it longer than the third.
    func testFailingRoundsPushTheNextOneFurtherOut() {
        let vm = makeViewModel()
        let interval: TimeInterval = 0.05
        let lock = NSLock()
        var rounds = 0

        // Three rounds fail; the fourth never completes, so the loop holds still while it is read.
        XCTAssertTrue(vm.startPolling(interval: interval) { completion in
            lock.lock(); rounds += 1; let round = rounds; lock.unlock()
            if round <= 3 { completion(.failedToLoadData) }
        })

        waitUntil({ lock.lock(); defer { lock.unlock() }; return rounds >= 4 }(), timeout: 30)
        lock.lock(); let ran = rounds; lock.unlock()   // orders the reads after the loop's writes
        XCTAssertEqual(ran, 4, "the loop has to have run")

        XCTAssertEqual(vm.pollFailures, 3, "every failed round has to count")
        // The backoff doubles per failure with 1.0–1.5x jitter: at least interval × 2^(3-1).
        let delay = vm.lastPollDelay ?? 0
        XCTAssertGreaterThanOrEqual(delay, interval * 4,
                                    "the loop was rearmed with \(delay)s after 3 failures, not the backoff")
        vm.stopPolling()
    }

    /// ...and a success puts the interval back, so a host that recovers is polled normally again
    /// rather than staying on the backed-off delay.
    func testASuccessResetsTheBackoff() {
        let vm = makeViewModel()
        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
        let generation = vm.pollGeneration

        vm.scheduleNextPoll(generation: generation, interval: 60, failed: true)
        vm.scheduleNextPoll(generation: generation, interval: 60, failed: true)
        XCTAssertEqual(vm.pollFailures, 2)

        vm.scheduleNextPoll(generation: generation, interval: 60, failed: false)
        XCTAssertEqual(vm.pollFailures, 0, "One success clears the backoff")

        vm.stopPolling()
    }

    /// A round still in flight when the loop is stopped and started again — background, then
    /// foreground — belongs to the old loop. Its completion must not rearm the new one: a failure
    /// there gave the fresh loop a backoff it never earned and pushed its first tick out.
    func testARoundFromAStoppedLoopDoesNotTouchTheNextOne() {
        let vm = makeViewModel()
        let lock = NSLock()
        var held: ((SDKError?) -> Void)?
        let started = expectation(description: "first round started")

        XCTAssertTrue(vm.startPolling(interval: 0.05) { completion in
            lock.lock(); held = completion; lock.unlock()
            started.fulfill()
        })
        wait(for: [started], timeout: 30)

        vm.stopPolling()
        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })

        lock.lock(); let oldRound = held; lock.unlock()
        oldRound?(.failedToLoadData)

        XCTAssertEqual(vm.pollFailures, 0, "The old round's failure landed on the new loop")
        vm.stopPolling()
    }

    // MARK: - The loop itself

    /// The point of the feature: a host that never delivers a stream still gets updates.
    func testPollingIssuesRequestsAtTheConfiguredInterval() {
        let network = CountingNetworkClient(response: MockResponse().successResponse)
        let sdk = makeSDK(network: network, pollingInterval: 0.2)
        let initial = network.callCount

        XCTAssertTrue(sdk.startPolling())
        // Two intervals plus slack: the assertion is "more than zero", so a slow runner only
        // makes it more likely to hold.
        let deadline = Date().addingTimeInterval(5)
        while network.callCount <= initial && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        sdk.stopPolling()

        XCTAssertGreaterThan(network.callCount, initial, "Polling must reach the network on its own")
    }

    /// `refreshCache()` skips the network while the cache is fresh, so a poll interval shorter than
    /// the TTL would otherwise produce no requests at all — the loop would look alive and do nothing.
    func testPollingBypassesTheTTLCache() {
        let network = CountingNetworkClient(response: MockResponse().successResponse)
        let sdk = makeSDK(network: network, pollingInterval: 0.2, ttlSeconds: 3600)
        let initial = network.callCount

        XCTAssertTrue(sdk.startPolling())
        let deadline = Date().addingTimeInterval(5)
        while network.callCount <= initial && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        sdk.stopPolling()

        XCTAssertGreaterThan(network.callCount, initial,
                             "A one-hour TTL must not silence a 0.2s poll interval")
    }

    /// Stopping has to take effect on the loop, not just on the flag: a timer left behind would
    /// keep issuing requests for the lifetime of the process.
    func testStoppingEndsTheRequests() {
        let network = CountingNetworkClient(response: MockResponse().successResponse)
        let sdk = makeSDK(network: network, pollingInterval: 0.2)

        XCTAssertTrue(sdk.startPolling())
        let deadline = Date().addingTimeInterval(5)
        while network.callCount == 0 && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        sdk.stopPolling()

        let afterStop = network.callCount
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        XCTAssertEqual(network.callCount, afterStop, "No request may be issued after stopPolling()")
    }

    // MARK: - Backoff

    /// A host that is down must not be polled at the configured rate: the delay grows, is capped so
    /// recovery is still noticed, and carries jitter so many devices that fail together do not all
    /// return as one burst.
    /// The backoff's ceiling is below a long interval. Without a floor, a failing host was polled
    /// more often than a healthy one — 200–300s instead of the configured 300s or 3600s.
    func testAFailingHostIsNeverPolledMoreOftenThanAHealthyOne() {
        for interval in [10.0, 300, 3600] as [TimeInterval] {
            for failures in 0...12 {
                XCTAssertGreaterThanOrEqual(FeaturesViewModel.nextPollDelay(interval: interval, failures: failures), interval,
                                            "interval \(interval), \(failures) failures")
            }
        }
    }

    /// Replacing an open stream hands back to polling until the new one opens. The old handler's
    /// own report is ignored once it is replaced, so without this the loop stayed paused.
    func testReplacingAnOpenStreamResumesPollingUntilTheNewOneOpens() {
        let vm = makeViewModel()
        let old = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        vm.replaceStream(with: old)
        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
        deliverResponse(statusCode: 200, to: old)
        waitUntil(!vm.isPolling)
        XCTAssertFalse(vm.isPolling, "the open stream pauses the loop")

        let new = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        vm.replaceStream(with: new)   // not opened: a test must not dial the host

        waitUntil(vm.isPolling)
        XCTAssertTrue(vm.isPolling, "the replacement has not opened, so polling resumes")
        vm.stopPolling()
        vm.sseHandler = nil
        new.disconnect()
    }

    /// A proxy that answers the stream with 200 and closes it at once: every reconnect pauses the
    /// loop, every drop resumes it. Each resume used to restart the countdown at a full interval,
    /// so a stream that came back before the first tick held every round back for the session.
    ///
    /// Checks the deadline rather than counting rounds in real time: whether a round lands in a
    /// short closed spell depends on the runner, and that timing made this flaky on CI.
    func testAStreamThatKeepsOpeningAndDroppingKeepsTheDeadline() {
        let vm = makeViewModel()
        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
        let deadline = vm.nextPollDeadline
        XCTAssertNotNil(deadline)

        for _ in 0..<3 {
            let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
            deliverResponse(statusCode: 200, to: handler)
            waitUntil(vm.isStreamOpen)
            drop(handler, statusCode: nil)
            waitUntil(vm.isPolling)
            XCTAssertTrue(vm.isPolling, "the drop resumes the loop")
            XCTAssertEqual(vm.nextPollDeadline, deadline, "a drop restarted the countdown")
        }
        vm.stopPolling()
    }

    /// A cancellation that reaches the current stream did not come from us — `replaceStream` and
    /// `deinit` never let ours through — and the handler won't reconnect after one. Treating it as
    /// deliberate left the client with neither stream nor polling.
    func testACancellationOfTheCurrentStreamResumesPolling() {
        let vm = makeViewModel()
        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        vm.sseHandler = handler
        XCTAssertTrue(vm.startPolling(interval: 60) { $0(nil) })
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(!vm.isPolling)

        handler.handleStreamCompletion(statusCode: nil, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        waitUntil(vm.isPolling)

        XCTAssertTrue(vm.isPolling, "a stream cancelled from outside does not come back, so polling must")
        vm.stopPolling()
        vm.sseHandler = nil
        handler.disconnect()
    }

    /// The docs say to call `startPolling()` on every foreground. While the stream holds the
    /// request, a repeat call must not restart the countdown, or a flapping stream plus frequent
    /// foregrounds would hold rounds back again.
    func testARepeatStartWhileHeldKeepsTheDeadline() {
        let vm = makeViewModel()
        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(vm.isStreamOpen)

        XCTAssertFalse(vm.startPolling(interval: 60) { $0(nil) })
        let first = vm.nextPollDeadline
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(vm.startPolling(interval: 60) { $0(nil) })

        XCTAssertNotNil(first)
        XCTAssertEqual(vm.nextPollDeadline, first, "a repeat start pushed the held round back")
        vm.stopPolling()
        handler.disconnect()
    }

    /// The deadline a resumed loop gets: the one it had while that is ahead, a short grace once it
    /// has passed — and drops coming faster than the grace don't push the round back either.
    func testAResumedLoopKeepsItsDeadline() {
        let now = DispatchTime.now()
        let interval: TimeInterval = 300, grace: TimeInterval = 5

        let ahead = now + 120
        XCTAssertEqual(FeaturesViewModel.resumeDeadline(kept: ahead, now: now, interval: interval, grace: grace), ahead,
                       "a deadline still ahead is kept, not restarted")

        let passed = now - 1
        XCTAssertEqual(FeaturesViewModel.resumeDeadline(kept: passed, now: now, interval: interval, grace: grace), now + grace,
                       "an overdue round waits the grace, so a stream that reconnects at once costs nothing")

        let graced = now + grace
        let nextDrop = now + 1
        XCTAssertEqual(FeaturesViewModel.resumeDeadline(kept: graced, now: nextDrop, interval: interval, grace: grace), graced,
                       "a second drop inside the grace must not push the round back")

        XCTAssertEqual(FeaturesViewModel.resumeDeadline(kept: nil, now: now, interval: interval, grace: grace), now + interval)
    }

    /// A stream that opens and drops while a round is out resumes the loop on a new timer. That
    /// timer must not send a second request while the first is still waiting on a slow network:
    /// the two replies could land in either order, the older one replacing newer features. It
    /// waits for the round out, which rearms it.
    func testAStreamDropMidRoundDoesNotStartASecondRequest() {
        let vm = makeViewModel()
        vm.streamDropGrace = 0.05
        let lock = NSLock()
        var rounds = 0
        var pending: ((SDKError?) -> Void)?
        XCTAssertTrue(vm.startPolling(interval: 0.05) { completion in
            lock.lock(); rounds += 1; if rounds == 1 { pending = completion }; lock.unlock()
        })
        waitUntil({ lock.lock(); defer { lock.unlock() }; return rounds == 1 }(), timeout: 30)

        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(vm.isStreamOpen)
        drop(handler, statusCode: nil)
        waitUntil(vm.isPolling)

        // The resumed loop comes due within 0.05s; give it ample time to (wrongly) fire.
        Thread.sleep(forTimeInterval: 0.5)
        lock.lock(); let whileOut = rounds; let finish = pending; lock.unlock()
        XCTAssertEqual(whileOut, 1, "a second round went out while the first was still in flight")

        finish?(nil)
        waitUntil({ lock.lock(); defer { lock.unlock() }; return rounds >= 2 }(), timeout: 30)
        vm.stopPolling()
    }

    /// A stream that opens and drops pauses and resumes the loop, but a failing host stays backed
    /// off: the failure count survives the pause. Only a successful round or `stopPolling()`
    /// clears it.
    func testAStreamPauseKeepsTheBackoff() {
        let vm = makeViewModel()
        XCTAssertTrue(vm.startPolling(interval: 60) { _ in })
        vm.scheduleNextPoll(generation: vm.pollGeneration, interval: 60, failed: true)
        vm.scheduleNextPoll(generation: vm.pollGeneration, interval: 60, failed: true)
        XCTAssertEqual(vm.pollFailures, 2)

        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(vm.isStreamOpen)
        drop(handler, statusCode: nil)
        waitUntil(vm.isPolling)
        XCTAssertEqual(vm.pollFailures, 2, "the stream pausing the loop wiped its backoff")

        vm.stopPolling()
        XCTAssertEqual(vm.pollFailures, 0, "stopPolling() starts the next loop without a backoff")
    }

    /// A stream that opens while a round is out pauses the loop, and that round's completion no
    /// longer rearms it. The deadline left behind must be a full interval from the round, or the
    /// next drop lets a second round follow within the grace.
    ///
    /// Checks the deadline rather than waiting to see whether a second round comes, which depends
    /// on how fast the runner gets through the steps in between.
    func testARoundCutShortByAStreamDoesNotLetTheNextOneFollowAtOnce() {
        let vm = makeViewModel()
        vm.streamDropGrace = 0.05
        let interval: TimeInterval = 0.3
        let lock = NSLock()
        var roundStart: DispatchTime?
        var pending: ((SDKError?) -> Void)?
        XCTAssertTrue(vm.startPolling(interval: interval) { completion in
            lock.lock()
            if roundStart == nil { roundStart = .now(); pending = completion }   // later rounds just hang
            lock.unlock()
        })
        waitUntil({ lock.lock(); defer { lock.unlock() }; return roundStart != nil }(), timeout: 30)

        let handler = vm.makeStreamingHandler(url: URL(string: "https://host.com/sub/\(clientKey)")!)
        deliverResponse(statusCode: 200, to: handler)
        waitUntil(vm.isStreamOpen)
        lock.lock(); let finish = pending; let started = roundStart; lock.unlock()
        finish?(nil)
        drop(handler, statusCode: nil)
        waitUntil(vm.isPolling)

        let deadline = vm.nextPollDeadline
        XCTAssertNotNil(started)
        XCTAssertNotNil(deadline)
        if let started, let deadline {
            // The provisional deadline is set just before the round's closure runs; allow for that.
            XCTAssertGreaterThanOrEqual(deadline, started + interval - 0.05,
                                        "the next round was allowed to follow the cut-short one within the grace")
        }
        vm.stopPolling()
    }

    /// Without a host and key every round fails with `.invalidAPIURL` for the whole session, so
    /// `startPolling()` refuses up front. An SDK built from a preloaded payload is the usual case.
    func testPollingDoesNotStartWithoutAHostToPoll() {
        let sdk = GrowthBookBuilder(features: Data(MockResponse().successResponse.utf8),
                                    attributes: [:],
                                    trackingCallback: { _, _ in },
                                    backgroundSync: false)
            .setPollingInterval(seconds: 60)
            .initializer()

        XCTAssertFalse(sdk.startPolling(), "every round would fail with .invalidAPIURL")
        XCTAssertFalse(sdk.isPolling)
    }

    func testBackoffGrowsIsCappedAndCarriesJitter() {
        let interval: TimeInterval = 10

        let first = FeaturesViewModel.backoffDelay(interval: interval, failures: 1)
        XCTAssertGreaterThanOrEqual(first, interval)
        XCTAssertLessThanOrEqual(first, interval * 1.5)

        let third = FeaturesViewModel.backoffDelay(interval: interval, failures: 3)
        XCTAssertGreaterThanOrEqual(third, interval * 4, "Each failure doubles the base delay")

        // 10s doubled eleven times is far past the ceiling. The ceiling is five minutes including
        // the jitter, and devices stuck at it still spread out.
        let far = (0..<40).map { _ in FeaturesViewModel.backoffDelay(interval: interval, failures: 12) }
        XCTAssertLessThanOrEqual(far.max()!, 300, "The delay is capped at five minutes, jitter included")
        XCTAssertGreaterThan(Set(far).count, 1, "Devices at the ceiling must not retry in lockstep")

        let samples = Set((0..<40).map { _ in FeaturesViewModel.backoffDelay(interval: interval, failures: 2) })
        XCTAssertGreaterThan(samples.count, 1, "Without jitter every client retries in lockstep")
    }
}

/// Network double that counts requests and always succeeds. `MockNetworkClient` cannot be used for
/// the loop tests because they assert on how many requests were issued over time.
/// Records which URLs were asked for, and whether any of them was a POST.
private final class URLRecordingNetworkClient: NetworkProtocol {
    private let lock = NSLock()
    private let response: String
    private var _urls: [String] = []
    private var _sawPost = false
    private var _postedParams: [[String: Any]] = []

    init(response: String) { self.response = response }

    var urls: [String] { lock.lock(); defer { lock.unlock() }; return _urls }
    var sawPost: Bool { lock.lock(); defer { lock.unlock() }; return _sawPost }
    var postedParams: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _postedParams }

    func reset() { lock.lock(); _urls = []; _sawPost = false; _postedParams = []; lock.unlock() }

    func consumeGETRequest(url: String, successResult: @escaping (Data) -> Void, errorResult: @escaping (Error) -> Void) {
        lock.lock(); _urls.append(url); lock.unlock()
        successResult(response.data(using: .utf8) ?? Data())
    }

    func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (Error) -> Void) {
        lock.lock(); _urls.append(url); _sawPost = true; _postedParams.append(params); lock.unlock()
        successResult(response.data(using: .utf8) ?? Data())
    }
}

private final class CountingNetworkClient: NetworkProtocol {
    private let lock = NSLock()
    private let response: String
    private var _callCount = 0

    init(response: String) { self.response = response }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _callCount
    }

    func consumeGETRequest(url: String, successResult: @escaping (Data) -> Void, errorResult: @escaping (Error) -> Void) {
        lock.lock(); _callCount += 1; lock.unlock()
        successResult(response.data(using: .utf8) ?? Data())
    }

    func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (Error) -> Void) {
        consumeGETRequest(url: url, successResult: successResult, errorResult: errorResult)
    }
}

/// Holds each remote-eval POST until the test replies to it, so a setter can overlap a poll round.
private final class HeldPostNetworkClient: NetworkProtocol {
    private let lock = NSLock()
    private var held: [(Data) -> Void] = []

    var heldCount: Int { lock.lock(); defer { lock.unlock() }; return held.count }

    func reply(to index: Int) {
        lock.lock(); let success = held[index]; lock.unlock()
        success(MockResponse().successResponse.data(using: .utf8) ?? Data())
    }

    func consumeGETRequest(url: String, successResult: @escaping (Data) -> Void, errorResult: @escaping (Error) -> Void) {
        consumePOSTRequest(url: url, params: [:], successResult: successResult, errorResult: errorResult)
    }

    func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (Error) -> Void) {
        lock.lock(); held.append(successResult); lock.unlock()
    }
}
