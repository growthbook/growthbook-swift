import XCTest
@testable import GrowthBook

class FeaturesViewModelExtendedTests: XCTestCase {

    // MARK: - Delegate capture

    private class Capture: FeaturesFlowDelegate {

        /// A real recursive lock, like the SDK's, so the view model's guarded state can be read
        /// from the test thread.
        private let lock = NSRecursiveLock()
        func performLocked(_ body: () -> Void) { lock.lock(); defer { lock.unlock() }; body() }

        var successCount = 0
        var failCount = 0
        var savedGroupsCount = 0
        var contextualBanditsCount = 0
        var lastError: SDKError?
        var lastFeatures: Features?
        var lastSavedGroups: JSON?
        var lastContextualBandits: JSON?

        func featuresFetchedSuccessfully(features: Features, isRemote: Bool) {
            successCount += 1
            lastFeatures = features
        }
        func featuresFetchFailed(error: SDKError, isRemote: Bool) {
            failCount += 1
            lastError = error
        }
        func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool) {
            savedGroupsCount += 1
            lastSavedGroups = savedGroups
        }
        func savedGroupsFetchFailed(error: SDKError, isRemote: Bool) { failCount += 1 }
        func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool) {
            contextualBanditsCount += 1
            lastContextualBandits = contextualBandits
        }
        func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool) { failCount += 1 }
        func featuresAPIModelSuccessfully(model: FeaturesDataModel) {}

        // featuresUpdateIsComplete
        
        var featuresUpdateIsCompleteCallCount = 0
        var featuresUpdateIsCompleteArguments: [(error: GrowthBook.SDKError?, isRemote: Bool)] = []

        var onComplete: (() -> Void)?
        func featuresUpdateIsComplete(error: GrowthBook.SDKError?, isRemote: Bool) {
            featuresUpdateIsCompleteArguments += [(error, isRemote)]
            featuresUpdateIsCompleteCallCount += 1
            onComplete?()
        }
    }

    private func makeVM(
        response: String? = nil,
        error: Error? = nil,
        delegate: FeaturesFlowDelegate,
        ttlSeconds: Int = 60,
        apiKey: String = UUID().uuidString,
        preloadedFeatures: Features? = nil
    ) -> FeaturesViewModel {
        let manager = CachingManager(apiKey: apiKey)
        manager.clearCache()
        let dataSource = FeaturesDataSource(dispatcher: MockNetworkClient(successResponse: response, error: error))
        return FeaturesViewModel(
            delegate: delegate,
            dataSource: dataSource,
            cachingManager: manager,
            ttlSeconds: ttlSeconds,
            preloadedFeatures: preloadedFeatures
        )
    }

    // MARK: - preloadedFeatures skips cache read

    func testPreloadedFeaturesSkipsCacheRead() {
        let capture = Capture()
        // preloadedFeatures is provided → fetchCachedFeatures is NOT called
        // so no featuresFetchFailed from empty cache
        let preloaded: Features = ["flag": Feature(defaultValue: JSON(true))]
        _ = makeVM(delegate: capture, preloadedFeatures: preloaded)
        // With preloadedFeatures, the VM skips the cache → no success or fail from cache
        XCTAssertEqual(capture.successCount, 0)
        XCTAssertEqual(capture.failCount, 0)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 0)
    }

    func testNoPreloadedFeaturesReadsCache() {
        let capture = Capture()
        // No preloadedFeatures and empty cache → featuresFetchFailed
        _ = makeVM(delegate: capture)
        XCTAssertEqual(capture.failCount, 1)
        XCTAssertEqual(capture.lastError, .failedToLoadData)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 0)
    }

    // MARK: - fetchFeatures with nil apiUrl skips network

    func testFetchFeaturesNilApiUrlSkipsNetwork() {
        let capture = Capture()
        let vm = makeVM(response: MockResponse().successResponse, delegate: capture, ttlSeconds: 0)
        let beforeFail = capture.failCount
        vm.fetchFeatures(apiUrl: nil)
        // No network call → no additional success
        XCTAssertEqual(capture.successCount, 0)
        XCTAssertEqual(capture.failCount, beforeFail + 1) // one more fail from cache read in fetchFeatures
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1) // fetchFeatures
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].error, .invalidAPIURL)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].isRemote, false)
    }

    // MARK: - remoteEval path

    func testFetchFeaturesRemoteEvalSuccess() {
        let capture = Capture()
        let vm = makeVM(response: MockResponse().successResponse, delegate: capture, ttlSeconds: 0)
        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true)
        // Remote eval success should trigger featuresFetchedSuccessfully
        XCTAssertGreaterThan(capture.successCount, 0)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertNil(capture.featuresUpdateIsCompleteArguments[0].error)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    func testFetchFeaturesRemoteEvalFailure() {
        let capture = Capture()
        let vm = makeVM(error: SDKError.failedToFetchData, delegate: capture, ttlSeconds: 0)
        vm.maxRetryAttempts = 0  // disable retry so failure is immediate in this test
        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true)
        XCTAssertGreaterThan(capture.failCount, 0)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].error?.code, .failedToFetchData,
                       "Same error as the GET path; it used to be a bare .failedToLoadData")
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    // MARK: - remoteEval retry

    private func makeRemoteEvalVM(client: MockNetworkClient, delegate: FeaturesFlowDelegate, apiKey: String = UUID().uuidString) -> FeaturesViewModel {
        let manager = CachingManager(apiKey: apiKey)
        manager.clearCache()
        let vm = FeaturesViewModel(delegate: delegate,
                                   dataSource: FeaturesDataSource(dispatcher: client),
                                   cachingManager: manager,
                                   ttlSeconds: 60)
        vm.initialRetryDelay = 0.01
        return vm
    }

    func testRemoteEvalRetriesTransientFailureThenSucceeds() {
        let capture = Capture()
        let client = ScriptedPostClient(failures: [httpError(503), urlError(NSURLErrorTimedOut)])
        let vm = makeRemoteEvalVM(client: client, delegate: capture)
        let done = expectation(description: "refresh completes")
        capture.onComplete = { done.fulfill() }

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)

        wait(for: [done], timeout: 5)
        XCTAssertEqual(client.postCount, 3, "two failures, then the successful attempt")
        XCTAssertEqual(capture.successCount, 1)
        XCTAssertNil(capture.featuresUpdateIsCompleteArguments.last?.error)
    }

    /// Exhausted retries report the transport error, and do not re-read the cache: it holds the
    /// last successful evaluation, made for inputs the caller may have just changed.
    func testRemoteEvalExhaustedRetriesReportErrorWithoutReadingCache() throws {
        let capture = Capture()
        let apiKey = UUID().uuidString
        let client = ScriptedPostClient(failures: Array(repeating: httpError(503), count: 10))
        let vm = makeRemoteEvalVM(client: client, delegate: capture, apiKey: apiKey)
        vm.maxRetryAttempts = 2
        let cached = try JSONEncoder().encode(CachedFeaturesEnvelope(features: ["old": Feature(json: ["defaultValue": true])],
                                                                     cachedAt: Date().timeIntervalSince1970))
        CachingManager(apiKey: apiKey).saveContent(fileName: Constants.featureCache, content: cached)
        let done = expectation(description: "refresh completes")
        capture.onComplete = { done.fulfill() }

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)

        wait(for: [done], timeout: 5)
        XCTAssertEqual(client.postCount, 3, "the first attempt plus maxRetryAttempts")
        XCTAssertEqual(capture.successCount, 0, "the cached evaluation must not be applied")
        let error = capture.featuresUpdateIsCompleteArguments.last?.error
        XCTAssertEqual(error?.code, .failedToFetchData)
        XCTAssertEqual((error?.underlying as NSError?)?.code, 503)
    }

    func testRemoteEvalPermanentFailureIsNotRetried() {
        let capture = Capture()
        let client = ScriptedPostClient(failures: [httpError(401)])
        let vm = makeRemoteEvalVM(client: client, delegate: capture)

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)

        XCTAssertEqual(client.postCount, 1)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1,
                       "A permanent failure must complete the refresh on the first attempt")
        // A behaviour change: every remote-eval failure, including a permanent one like this,
        // reports `.failedToFetchData(underlying)` rather than a bare `.failedToLoadData`.
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments.first?.error?.code, .failedToFetchData)
        XCTAssertEqual((capture.featuresUpdateIsCompleteArguments.first?.error?.underlying as NSError?)?.code, 401)
    }

    /// An abandoned round's failure is not reported once a newer round has had its reply: the
    /// app would get an error after a successful refresh, and show an offline banner over fresh
    /// results.
    func testAnAbandonedRoundsFailureIsNotReportedAfterANewerRoundSucceeded() {
        let capture = Capture()
        let client = ScriptedPostClient(failures: [httpError(503)])
        let vm = makeRemoteEvalVM(client: client, delegate: capture)
        vm.initialRetryDelay = 0.2

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)  // fails, retry scheduled
        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)  // newer round succeeds

        // Wait for the old round's timer to have decided, not for a fixed time.
        let abandoned = expectation(for: NSPredicate { _, _ in vm.abandonedRemoteEvalRoundCount == 1 }, evaluatedWith: nil)
        wait(for: [abandoned], timeout: 10)

        XCTAssertEqual(client.postCount, 2)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments.map { $0.error == nil }, [true],
                       "only the newer round's success, no failure after it")
    }

    /// A round whose retry is already out when a newer round starts: the retry's failure is the
    /// last word on a round that had failed, and its timer has already fired, so nothing else
    /// reports it. Dropping it silently left refreshHandler quiet through an outage for an app
    /// that refreshes at just the wrong moments.
    func testAFailedRetryOfAnAbandonedRoundIsReported() {
        let capture = Capture()
        let client = HeldPostClient()
        let vm = makeRemoteEvalVM(client: client, delegate: capture)

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)
        client.reply(0, with: httpError(503))   // the round fails; its retry goes out shortly
        let retried = expectation(for: NSPredicate { _, _ in client.postCount == 2 }, evaluatedWith: nil)
        wait(for: [retried], timeout: 10)

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)  // newer round, held
        client.reply(1, with: httpError(503))   // the retry fails after it was superseded

        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1, "the abandoned round's failure went unreported")
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments.first?.error?.code, .failedToFetchData)
    }

    /// A newer round means the inputs changed, so a scheduled retry of the older round must not
    /// resend its stale payload.
    func testSupersededRemoteEvalRoundIsNotRetried() {
        let capture = Capture()
        let client = ScriptedPostClient(failures: [httpError(503)], holdAfterFailures: true)
        let vm = makeRemoteEvalVM(client: client, delegate: capture)
        vm.initialRetryDelay = 0.2

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)  // fails, retry scheduled
        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true, force: true)  // newer round, held

        let abandoned = expectation(for: NSPredicate { _, _ in vm.abandonedRemoteEvalRoundCount == 1 }, evaluatedWith: nil)
        wait(for: [abandoned], timeout: 10)

        XCTAssertEqual(client.postCount, 2, "the superseded round must not send its retry")
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1,
                       "the abandoned round had failed, so its failure is reported — an app refreshing faster than the backoff would otherwise never hear one")
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments.first?.error?.code, .failedToFetchData)
    }

    /// A retry sends the inputs as they are when it fires. Not every input change starts a new
    /// round, and resending the round's original payload after a user switch would apply and cache
    /// the previous user's evaluation for the new one.
    func testARetrySendsTheCurrentInputs() {
        final class PayloadDelegate: FeaturesFlowDelegate {
            var current: RemoteEvalParams?
            func featuresFetchedSuccessfully(features: Features, isRemote: Bool) {}
            func featuresAPIModelSuccessfully(model: FeaturesDataModel) {}
            func featuresFetchFailed(error: SDKError, isRemote: Bool) {}
            func savedGroupsFetchFailed(error: SDKError, isRemote: Bool) {}
            func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool) {}
            func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool) {}
            func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool) {}
            var onComplete: (() -> Void)?
            func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool) { onComplete?() }
            func currentRemoteEvalPayload() -> RemoteEvalParams? { current }
        }
        final class RecordingClient: MockNetworkClient {
            var posted: [String] = []
            var failFirst = true
            override func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (any Error) -> Void) {
                posted.append((params["attributes"] as? [String: Any])?["id"] as? String ?? "")
                if failFirst { failFirst = false; errorResult(NSError(domain: Constants.httpErrorDomain, code: 503)); return }
                super.consumePOSTRequest(url: url, params: params, successResult: successResult, errorResult: errorResult)
            }
        }
        let delegate = PayloadDelegate()
        let client = RecordingClient(successResponse: MockResponse().successResponse, error: nil as Error?)
        let vm = makeRemoteEvalVM(client: client, delegate: delegate)
        let done = expectation(description: "the retry completes")
        delegate.onComplete = { done.fulfill() }

        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true,
                         payload: RemoteEvalParams(attributes: JSON(["id": "user-a"]), forcedFeatures: nil, forcedVariations: nil),
                         force: true)
        // The user switches while the retry waits, without starting a new round.
        delegate.current = RemoteEvalParams(attributes: JSON(["id": "user-b"]), forcedFeatures: nil, forcedVariations: nil)

        wait(for: [done], timeout: 5)
        XCTAssertEqual(client.posted, ["user-a", "user-b"])
    }

    // MARK: - prepareFeaturesData: encryptedFeatures without key

    func testPrepareFeaturesDataEncryptedFeaturesWithoutKeyFails() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        // encryptedFeatures present but no encryptionKey set
        let payload = """
        {"status":200,"encryptedFeatures":"someencryptedstring==.abc"}
        """.data(using: .utf8)!
        vm.prepareFeaturesData(data: payload)
        XCTAssertGreaterThan(capture.failCount, 0)
        XCTAssertEqual(capture.lastError, .failedMissingKey)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].error?.code, .failedMissingKey)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    func testPrepareFeaturesDataEncryptedFeaturesWithWrongKeyFails() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        vm.encryptionKey = "wrong-key-that-is-short"
        let payload = """
        {"status":200,"encryptedFeatures":"someencryptedstring==.abc"}
        """.data(using: .utf8)!
        vm.prepareFeaturesData(data: payload)
        XCTAssertGreaterThan(capture.failCount, 0)
        XCTAssertEqual(capture.lastError, .failedEncryptedFeatures)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].error?.code, .failedEncryptedFeatures)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    // MARK: - prepareFeaturesData: no features and no encryptedFeatures

    func testPrepareFeaturesDataNoFeaturesFails() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        let payload = """
        {"status":200}
        """.data(using: .utf8)!
        vm.prepareFeaturesData(data: payload)
        XCTAssertGreaterThan(capture.failCount, 0)
        XCTAssertEqual(capture.lastError, .failedMissingKey)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].error?.code, .failedMissingKey)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    // MARK: - prepareFeaturesData: plain features success

    func testPrepareFeaturesDataPlainFeaturesSuccess() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        let payload = """
        {"status":200,"features":{"my-flag":{"defaultValue":true}}}
        """.data(using: .utf8)!
        vm.prepareFeaturesData(data: payload)
        XCTAssertEqual(capture.successCount, 1)
        XCTAssertNotNil(capture.lastFeatures?["my-flag"])
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertNil(capture.featuresUpdateIsCompleteArguments[0].error)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    // MARK: - prepareFeaturesData: invalid JSON fails

    func testPrepareFeaturesDataInvalidJsonFails() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        vm.prepareFeaturesData(data: "not json".data(using: .utf8)!)
        XCTAssertGreaterThan(capture.failCount, 0)
        XCTAssertEqual(capture.lastError, .failedParsedData)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].error?.code, .failedParsedData)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    // MARK: - prepareFeaturesData: savedGroups in response

    func testPrepareFeaturesDataWithSavedGroups() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        let payload = """
        {"status":200,"features":{"f":{"defaultValue":1}},"savedGroups":{"team":["a","b"]}}
        """.data(using: .utf8)!
        vm.prepareFeaturesData(data: payload)
        XCTAssertEqual(capture.savedGroupsCount, 1)
        XCTAssertNotNil(capture.lastSavedGroups)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertNil(capture.featuresUpdateIsCompleteArguments[0].error)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    // MARK: - fetchFeatures network failure falls back to cache

    func testFetchFeaturesNetworkFailureFallsBackToCache() {
        let capture = Capture()
        // First populate cache
        let apiKey = UUID().uuidString
        let manager = CachingManager(apiKey: apiKey)
        manager.clearCache()

        // Populate cache via a successful VM
        let populateCapture = Capture()
        let populateVM = FeaturesViewModel(
            delegate: populateCapture,
            dataSource: FeaturesDataSource(dispatcher: MockNetworkClient(
                successResponse: MockResponse().successResponse, error: nil
            )),
            cachingManager: manager,
            ttlSeconds: 0
        )
        populateVM.fetchFeatures(apiUrl: "https://example.com")

        // Now fail the network → should fall back to cache
        let failVM = FeaturesViewModel(
            delegate: capture,
            dataSource: FeaturesDataSource(dispatcher: MockNetworkClient(
                successResponse: nil, error: SDKError.failedToFetchData
            )),
            cachingManager: manager,
            ttlSeconds: 0
        )
        failVM.maxRetryAttempts = 0  // disable retry so failure is immediate in this test
        failVM.fetchFeatures(apiUrl: "https://example.com")
        // After network fail, falls back to cache → at least one success
        XCTAssertGreaterThan(capture.successCount, 0)
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[0].error?.code, .failedToFetchData)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)
    }

    // MARK: - persistent TTL survives VM restart

    func testCachedAtTimestampSkipsNetworkOnRestart() {
        let apiKey = UUID().uuidString
        let manager = CachingManager(apiKey: apiKey)
        manager.clearCache()

        // First VM: fetch successfully, writes cachedAt to disk
        let firstClient = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let firstCapture = Capture()
        let firstVM = FeaturesViewModel(
            delegate: firstCapture,
            dataSource: FeaturesDataSource(dispatcher: firstClient),
            cachingManager: manager,
            ttlSeconds: 3600
        )
        firstVM.fetchFeatures(apiUrl: "https://example.com")
        XCTAssertEqual(firstClient.callCount, 1)

        // Second VM simulates cold restart with same cache — TTL still fresh, no network call
        let secondClient = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let secondCapture = Capture()
        let secondVM = FeaturesViewModel(
            delegate: secondCapture,
            dataSource: FeaturesDataSource(dispatcher: secondClient),
            cachingManager: manager,
            ttlSeconds: 3600
        )
        secondVM.fetchFeatures(apiUrl: "https://example.com")
        XCTAssertEqual(secondClient.callCount, 0, "Network should not be called when cache is fresh after restart")
        XCTAssertGreaterThan(secondCapture.successCount, 0, "Cache should still serve features")
    }

    // MARK: - SSE empty / heartbeat payload handling

    /// Empty SSE data ("") must not reach prepareFeaturesData.
    /// Regression: before the fix, `"".data(using: .utf8)` is non-nil so the guard
    /// `guard let jsonData = data?.data(using: .utf8)` passed, triggering a spurious
    /// featuresFetchFailed(error: .failedParsedData) call.
    func testPrepareFeaturesDataEmptyPayloadTriggersError() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        vm.prepareFeaturesData(data: Data())
        XCTAssertGreaterThan(capture.failCount, 0, "Empty Data should be treated as a parse error")
        XCTAssertEqual(capture.lastError, .failedParsedData)
    }

    /// SSE comment lines (heartbeat / keepalive, e.g. ": heartbeat") must be filtered
    /// before any listener is invoked — SSEEvent.init returns nil for them.
    func testSSEEventHeartbeatCommentIsNil() {
        let newlines = ["\r\n", "\n", "\r"]
        XCTAssertNil(SSEEvent(eventString: ": heartbeat", newLineCharacters: newlines))
        XCTAssertNil(SSEEvent(eventString: ":", newLineCharacters: newlines))
        XCTAssertNil(SSEEvent(eventString: ": keepalive", newLineCharacters: newlines))
    }

    /// A well-formed SSE event with an empty data field should produce a non-nil SSEEvent
    /// whose data property is the empty string — confirming the guard `!data.isEmpty` in
    /// connectBackgroundSync is what prevents the empty payload from reaching prepareFeaturesData.
    func testSSEEventEmptyDataFieldIsEmptyString() {
        let newlines = ["\r\n", "\n", "\r"]
        let event = SSEEvent(eventString: "event: features\ndata: ", newLineCharacters: newlines)
        XCTAssertNotNil(event)
        XCTAssertEqual(event?.data ?? "non-empty", "")
    }

    /// An SSE event with a valid JSON payload must be passed through to prepareFeaturesData
    /// and result in a successful feature load.
    func testSSEEventValidJsonPayloadProducesSuccess() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        let validJSON = """
        {"status":200,"features":{"sse-flag":{"defaultValue":true}}}
        """
        vm.prepareFeaturesData(data: validJSON.data(using: .utf8)!)
        XCTAssertEqual(capture.successCount, 1)
        XCTAssertNotNil(capture.lastFeatures?["sse-flag"])
    }

    /// An SSE event with an invalid JSON payload must not crash and must fire featuresFetchFailed.
    func testSSEEventInvalidJsonPayloadProducesError() {
        let capture = Capture()
        let vm = makeVM(delegate: capture)
        vm.prepareFeaturesData(data: "not-json".data(using: .utf8)!)
        XCTAssertGreaterThan(capture.failCount, 0)
        XCTAssertEqual(capture.lastError, .failedParsedData)
    }

    // MARK: - retry classification

    private func httpError(_ status: Int) -> NSError {
        NSError(domain: Constants.httpErrorDomain, code: status)
    }

    private func urlError(_ code: Int) -> NSError {
        NSError(domain: NSURLErrorDomain, code: code)
    }

    func testPermanentFailuresAreNotRetryable() {
        for status in [400, 401, 403, 404, 410, 422, 501] {
            XCTAssertFalse(FeaturesViewModel.isRetryable(httpError(status)),
                           "HTTP \(status) cannot be fixed by asking again")
        }
        for code in [NSURLErrorCancelled, NSURLErrorBadURL, NSURLErrorUnsupportedURL,
                     NSURLErrorUserAuthenticationRequired, NSURLErrorClientCertificateRejected] {
            XCTAssertFalse(FeaturesViewModel.isRetryable(urlError(code)),
                           "URLError \(code) is deliberate or impossible, not transient")
        }
    }

    func testTransientFailuresAreRetryable() {
        for status in [408, 429, 500, 502, 503, 504] {
            XCTAssertTrue(FeaturesViewModel.isRetryable(httpError(status)),
                          "HTTP \(status) means 'not now', so the backoff applies")
        }
        for code in [NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet,
                     NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed,
                     NSURLErrorCannotConnectToHost] {
            XCTAssertTrue(FeaturesViewModel.isRetryable(urlError(code)),
                          "URLError \(code) never reached an answer")
        }
    }

    /// Unrecognised failures keep the previous behaviour rather than silently giving up.
    func testUnknownErrorDomainStaysRetryable() {
        XCTAssertTrue(FeaturesViewModel.isRetryable(NSError(domain: "EmptyResponse", code: -2)))
    }

    /// The point of the classification: an auth or configuration failure must reach the caller
    /// straight away instead of after five backoff rounds.
    func testPermanentFailureReportsImmediatelyWithoutRetrying() {
        let capture = Capture()
        let vm = makeVM(error: httpError(401), delegate: capture)

        vm.fetchFeatures(apiUrl: "https://example.com")

        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1,
                       "A permanent failure must complete the refresh on the first attempt")
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments.first?.error?.code, .failedToFetchData)
    }

    /// The mirror case: a retryable failure must not report completion yet, because another attempt
    /// is already scheduled. Asserting the absence of the callback keeps this free of wall-clock
    /// waiting for the backoff itself.
    func testRetryableFailureDefersCompletion() {
        let capture = Capture()
        let vm = makeVM(error: httpError(503), delegate: capture)

        vm.fetchFeatures(apiUrl: "https://example.com")

        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 0,
                       "A retryable failure must wait for the scheduled attempt before reporting")
    }

    // MARK: - fetchFeatures is not stale reports featuresAreUpToDate to the delegate

    func testFetchFeaturesReportIfNotStale() {
        // GIVEN
        let capture = Capture()
        let vm = makeVM(response: MockResponse().successResponse, delegate: capture, ttlSeconds: 100)
        // first successful fetch
        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true)
        XCTAssertGreaterThan(capture.successCount, 0)
        // no featuresAreUpToDate callse
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 1)
        XCTAssertNil(capture.featuresUpdateIsCompleteArguments[0].error)
        XCTAssertTrue(capture.featuresUpdateIsCompleteArguments[0].isRemote)

        // WHEN
        // trying to fetch while cache is not expired
        vm.fetchFeatures(apiUrl: "https://example.com", remoteEval: true)

        // THEN
        XCTAssertEqual(capture.featuresUpdateIsCompleteCallCount, 2, "Expected to call featuresAreUpToDate delegate method")
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[1].error, nil)
        XCTAssertEqual(capture.featuresUpdateIsCompleteArguments[1].isRemote, true)
    }
}

/// Fails remote-eval POSTs with the scripted errors in order, then answers with the mock's success
/// response, or holds the reply forever when `holdAfterFailures` is set.
/// Holds every POST until the test answers it, so a test can order replies against new rounds.
private class HeldPostClient: MockNetworkClient {
    private let lock = NSLock()
    private var pending: [(success: (Data) -> Void, failure: (Error) -> Void)] = []
    var postCount: Int { lock.lock(); defer { lock.unlock() }; return pending.count }

    init() { super.init(successResponse: MockResponse().successResponse, error: nil as Error?) }

    override func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (any Error) -> Void) {
        lock.lock(); pending.append((successResult, errorResult)); lock.unlock()
    }

    func reply(_ index: Int, with error: Error) {
        lock.lock(); let request = pending[index]; lock.unlock()
        request.failure(error)
    }
}

private class ScriptedPostClient: MockNetworkClient {
    private let lock = NSLock()
    private var failures: [Error]
    private let holdAfterFailures: Bool
    private var _postCount = 0
    var postCount: Int { lock.lock(); defer { lock.unlock() }; return _postCount }

    init(failures: [Error], holdAfterFailures: Bool = false) {
        self.failures = failures
        self.holdAfterFailures = holdAfterFailures
        super.init(successResponse: MockResponse().successResponse, error: nil as Error?)
    }

    override func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (any Error) -> Void) {
        lock.lock()
        _postCount += 1
        let failure = failures.isEmpty ? nil : failures.removeFirst()
        lock.unlock()
        if let failure {
            errorResult(failure)
        } else if !holdAfterFailures {
            super.consumePOSTRequest(url: url, params: params, successResult: successResult, errorResult: errorResult)
        }
    }
}
