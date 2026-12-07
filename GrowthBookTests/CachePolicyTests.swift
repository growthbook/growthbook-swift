import XCTest

@testable import GrowthBook

final class CachePolicyTests: XCTestCase, FeaturesFlowDelegate {

    private let url = "https://cdn.growthbook.io/api/features/key"
    /// In memory, so nothing is left on disk after the suite.
    private var cache = InMemoryCache()

    private var appliedFeatures: [Features] = []
    private var completions: [SDKError?] = []
    /// Runs after each completion is recorded, like an app's refresh handler.
    private var onCompletion: (() -> Void)?

    override func setUp() {
        super.setUp()
        cache = InMemoryCache()
        appliedFeatures = []
        completions = []
        onCompletion = nil
    }

    override func tearDown() {
        onCompletion = nil
        cache.clearCache()
        super.tearDown()
    }

    private func makeVM(policy: CachePolicy, mock: MockNetworkClient, ttl: Int = 60) -> FeaturesViewModel {
        let vm = FeaturesViewModel(
            delegate: self,
            dataSource: FeaturesDataSource(dispatcher: mock),
            cachingManager: cache,
            ttlSeconds: ttl,
            cachePolicy: policy
        )
        vm.maxRetryAttempts = 0
        return vm
    }

    /// Writes features to the cache the way a previous run would have.
    private func seedCache(_ features: Features) throws {
        let envelope = CachedFeaturesEnvelope(features: features, cachedAt: Date().timeIntervalSince1970)
        cache.saveContent(fileName: Constants.featureCache, content: try JSONEncoder().encode(envelope))
    }

    private let cachedFeatures: Features = ["cached": Feature(json: ["defaultValue": true])]

    private func failingMock() -> MockNetworkClient {
        MockNetworkClient(successResponse: nil, error: NSError(domain: Constants.httpErrorDomain, code: 503))
    }

    // MARK: - FeaturesViewModel-level policy logic

    /// `.cacheOnly` must never perform a network request — even when a fetch is forced.
    func testCacheOnlyNeverFetches() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let vm = makeVM(policy: .cacheOnly, mock: mock)
        vm.fetchFeatures(apiUrl: url, force: true)
        XCTAssertEqual(mock.callCount, 0, ".cacheOnly must not perform any network request")
    }

    /// `.cacheOnly` serves what the cache holds, and reports success.
    func testCacheOnlyServesTheCachedFeatures() throws {
        let vm = makeVM(policy: .cacheOnly, mock: MockNetworkClient(successResponse: nil, error: nil))
        try seedCache(cachedFeatures)  // after init, which reads the cache itself

        vm.fetchFeatures(apiUrl: url)

        XCTAssertEqual(appliedFeatures.last?.keys.sorted(), ["cached"])
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions.last ?? nil)
    }

    /// With nothing cached (first launch, or after clearCache()), `.cacheOnly` loaded nothing, so
    /// the refresh must report the error rather than success.
    func testCacheOnlyWithAnEmptyCacheReportsTheError() {
        let vm = makeVM(policy: .cacheOnly, mock: MockNetworkClient(successResponse: nil, error: nil))

        vm.fetchFeatures(apiUrl: url)

        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual((completions.last ?? nil)?.code, .failedToLoadData)
    }

    /// A forced fetch under `.cacheOnly` re-applies nothing: the cache could only replace newer
    /// in-memory state. Unreachable through the SDK, which never pairs `.cacheOnly` with remote eval.
    func testCacheOnlyForcedFetchDoesNotReapplyTheCache() throws {
        let vm = makeVM(policy: .cacheOnly, mock: MockNetworkClient(successResponse: nil, error: nil))
        try seedCache(cachedFeatures)  // after init, which reads the cache itself

        vm.fetchFeatures(apiUrl: url, force: true)

        XCTAssertTrue(appliedFeatures.isEmpty)
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions.last ?? nil)
    }

    /// `.networkFirst` must fetch even when the cache is still fresh (not expired).
    func testNetworkFirstFetchesEvenWhenFresh() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let vm = makeVM(policy: .networkFirst, mock: mock, ttl: 60)
        vm.fetchFeatures(apiUrl: url) // populates cache, sets expiry
        XCTAssertEqual(mock.callCount, 1)
        vm.fetchFeatures(apiUrl: url) // still fresh, but networkFirst fetches anyway
        XCTAssertEqual(mock.callCount, 2, ".networkFirst must fetch again despite a fresh cache")
    }

    /// The promise of `.networkFirst`: when the fetch fails, the cached features stay applied.
    func testNetworkFirstKeepsTheCachedFeaturesWhenTheFetchFails() throws {
        try seedCache(cachedFeatures)
        let mock = failingMock()
        let vm = makeVM(policy: .networkFirst, mock: mock)

        vm.fetchFeatures(apiUrl: url)

        XCTAssertEqual(mock.callCount, 1, "the fetch was attempted")
        XCTAssertEqual(appliedFeatures.last?.keys.sorted(), ["cached"], "the cached features stay applied")
        XCTAssertEqual((completions.last ?? nil)?.code, .failedToFetchData, "the failure is still reported")
    }

    /// Under `.networkFirst` every remote-eval refresh sends a request, so replies overlap more
    /// often; they go through the same request ordering, and an older reply arriving last is dropped.
    func testNetworkFirstRemoteEvalIgnoresAnOlderReplyArrivingLast() throws {
        let mock = HeldPostClient(successResponse: nil, error: nil as Error?)
        try seedCache(cachedFeatures)   // fresh, so .cacheFirst would send nothing
        let vm = makeVM(policy: .networkFirst, mock: mock)

        vm.fetchFeatures(apiUrl: url, remoteEval: true)
        vm.fetchFeatures(apiUrl: url, remoteEval: true)
        XCTAssertEqual(mock.held.count, 2, ".networkFirst sends both refreshes")

        mock.held[1].success(Data(#"{"features":{"flag":{"defaultValue":"new"}}}"#.utf8))
        mock.held[0].success(Data(#"{"features":{"flag":{"defaultValue":"old"}}}"#.utf8))

        XCTAssertEqual(appliedFeatures.last?["flag"]?.defaultValue?.string, "new")
    }

    /// Runs the main run loop until `condition` holds, failing after `timeout`. For work that
    /// arrives from a timer on another queue, without depending on how long it takes.
    private func waitUntil(timeout: TimeInterval = 5, _ message: String = "", _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    private func reply(_ value: String) -> Data {
        Data(#"{"features":{"flag":{"defaultValue":"\#(value)"}}}"#.utf8)
    }

    private let unavailable = NSError(domain: Constants.httpErrorDomain, code: 503)

    /// One request at a time: refreshes while one is out share a single follow-up, sent once the
    /// reply is in, so replies can't race and the follow-up still sees anything published meanwhile.
    func testRefreshesWhileARequestIsOutShareOneFollowUp() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)

        vm.fetchFeatures(apiUrl: url)
        vm.fetchFeatures(apiUrl: url)
        vm.fetchFeatures(apiUrl: url)
        XCTAssertEqual(mock.heldCount, 1, "no second request while one is out")

        mock.held[0].success(reply("first"))
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(mock.heldCount, 2, "the follow-up is sent once the reply is in")

        mock.held[1].success(reply("second"))
        XCTAssertEqual(appliedFeatures.last?["flag"]?.defaultValue?.string, "second")
        XCTAssertEqual(completions.count, 2)
        XCTAssertEqual(mock.heldCount, 2, "the refreshes shared one follow-up")
    }

    /// The request is over before its outcome is reported, so a refresh from the refresh handler is
    /// sent rather than lost.
    func testARefreshFromTheRefreshHandlerIsSent() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)
        onCompletion = { [weak self, weak vm, url] in
            self?.onCompletion = nil
            vm?.fetchFeatures(apiUrl: url)
        }

        vm.fetchFeatures(apiUrl: url)
        mock.held[0].success(reply("first"))

        XCTAssertEqual(mock.heldCount, 2)
    }

    /// Under `.cacheFirst` a refresh made while a request was out only needs a fresh cache, which
    /// the reply has just provided.
    func testCacheFirstSkipsTheFollowUpOnceTheReplyRenewedTheCache() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .cacheFirst, mock: mock)

        vm.fetchFeatures(apiUrl: url)   // empty cache, so expired
        vm.fetchFeatures(apiUrl: url)
        mock.held[0].success(reply("first"))

        XCTAssertEqual(mock.heldCount, 1)
        XCTAssertEqual(completions.count, 1)

        vm.fetchFeatures(apiUrl: url)
        XCTAssertEqual(mock.heldCount, 1, "the state is idle again: a fresh cache still serves")
    }

    /// A refresh while the SDK waits to retry shares the retry, which goes out after it, so the
    /// backoff a busy server asked for is kept.
    func testARefreshDuringTheBackoffSharesTheRetry() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)
        vm.maxRetryAttempts = 5
        vm.initialRetryDelay = 0.5

        vm.fetchFeatures(apiUrl: url)
        mock.held[0].failure(unavailable)
        vm.fetchFeatures(apiUrl: url)
        XCTAssertEqual(mock.heldCount, 1, "the refresh doesn't cut the backoff short")

        waitUntil("the retry goes out once the delay is over") { mock.heldCount == 2 }
        guard mock.heldCount == 2 else { return }
        mock.held[1].success(reply("first"))
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions.last ?? nil)
        XCTAssertEqual(mock.heldCount, 2, "the retry answered the refresh: no follow-up")
    }

    /// A refresh made while a request is out that then fails is answered by the retry, sent later.
    func testARefreshDuringAFailingRequestIsAnsweredByTheRetry() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)
        vm.maxRetryAttempts = 5
        vm.initialRetryDelay = 0.5

        vm.fetchFeatures(apiUrl: url)
        vm.fetchFeatures(apiUrl: url)
        mock.held[0].failure(unavailable)
        XCTAssertEqual(mock.heldCount, 1, "the retry keeps its backoff")

        waitUntil("the retry goes out once the delay is over") { mock.heldCount == 2 }
        guard mock.heldCount == 2 else { return }
        mock.held[1].success(reply("first"))
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(mock.heldCount, 2, "no follow-up: the retry went out after the refresh")
    }

    /// Once the retries run out, a refresh made meanwhile shares the failure rather than starting a
    /// new chain at once against a server that is failing.
    func testARefreshDuringTheLastFailingRequestSharesTheFailure() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)

        vm.fetchFeatures(apiUrl: url)
        vm.fetchFeatures(apiUrl: url)
        mock.held[0].failure(unavailable)

        XCTAssertEqual((completions.last ?? nil)?.code, .failedToFetchData)
        XCTAssertEqual(mock.heldCount, 1)

        vm.fetchFeatures(apiUrl: url)
        XCTAssertEqual(mock.heldCount, 2, "the state is idle again: the next refresh is sent")
    }

    /// A reply whose features applied but whose saved groups couldn't be decrypted still reports the
    /// error, yet the features are new, so the refresh made meanwhile is sent.
    func testAFollowUpIsSentWhenOnlyTheSavedGroupsFailed() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)

        vm.fetchFeatures(apiUrl: url)
        vm.fetchFeatures(apiUrl: url)
        mock.held[0].success(Data(#"{"features":{"flag":{"defaultValue":"new"}},"encryptedSavedGroups":"undecryptable"}"#.utf8))

        XCTAssertEqual((completions.last ?? nil)?.code, .failedEncryptedSavedGroups)
        XCTAssertEqual(appliedFeatures.last?["flag"]?.defaultValue?.string, "new")
        XCTAssertEqual(mock.heldCount, 2, "the features applied, so the follow-up goes on")
    }

    /// Once a failure is reported, a refresh from the refresh handler — an app retrying on error —
    /// is sent, unlike one made while the failing request was out.
    func testARefreshFromTheRefreshHandlerAfterAFailureIsSent() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)
        onCompletion = { [weak self, weak vm, url] in
            self?.onCompletion = nil
            vm?.fetchFeatures(apiUrl: url)
        }

        vm.fetchFeatures(apiUrl: url)
        mock.held[0].failure(unavailable)

        XCTAssertEqual(mock.heldCount, 2)
    }

    /// A 200 whose payload can't be applied is a failure too: a refresh made meanwhile shares it
    /// rather than going out at once to fail the same way.
    func testAReplyThatCantBeAppliedSharesItsFailure() {
        let mock = HeldGetClient(successResponse: nil, error: nil as Error?)
        let vm = makeVM(policy: .networkFirst, mock: mock)

        vm.fetchFeatures(apiUrl: url)
        vm.fetchFeatures(apiUrl: url)
        mock.held[0].success(Data("<html>captive portal</html>".utf8))

        XCTAssertNotNil(completions.last ?? nil)
        XCTAssertEqual(mock.heldCount, 1)
    }

    /// The default client reports an unusable URL instead of never calling back, which would hold
    /// back every later refresh.
    func testTheNetworkClientReportsAnInvalidURL() {
        let reported = expectation(description: "error reported")
        CoreNetworkClient().consumeGETRequest(url: "", successResult: { _ in
            XCTFail("an empty URL can't succeed")
        }, errorResult: { error in
            XCTAssertFalse(Thread.isMainThread, "reported asynchronously, not from within the call")
            XCTAssertEqual((error as NSError).code, NSURLErrorBadURL)
            XCTAssertEqual(error.localizedDescription, "Invalid request URL", "the URL, with its client key, stays out")
            reported.fulfill()
        })
        wait(for: [reported], timeout: 5)
    }

    /// `.cacheFirst` must serve the fresh cache without a second network call.
    func testCacheFirstSkipsFetchWhenFresh() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let vm = makeVM(policy: .cacheFirst, mock: mock, ttl: 60)
        vm.fetchFeatures(apiUrl: url)
        XCTAssertEqual(mock.callCount, 1)
        vm.fetchFeatures(apiUrl: url) // fresh → no network
        XCTAssertEqual(mock.callCount, 1, ".cacheFirst must serve the fresh cache without another fetch")
    }

    // MARK: - Builder wiring (end-to-end)

    private func makeSDK(policy: CachePolicy?, mock: MockNetworkClient, backgroundSync: Bool = false) -> GrowthBookSDK {
        var model = GrowthBookModel(apiHost: "https://host.com", clientKey: "cache-policy-tests",
                                    backgroundSync: backgroundSync)
        if let policy {
            model = GrowthBookModel(apiHost: "https://host.com", clientKey: "cache-policy-tests",
                                    backgroundSync: backgroundSync, cachePolicy: policy)
        }
        return GrowthBookBuilder(growthBookBuilderModel: model, networkDispatcher: mock, cachingManager: cache)
            .initializer()
    }

    /// The model's init must thread `.cacheOnly` through to the fetch path, suppressing the
    /// init-time network fetch that `refreshCache()` would otherwise trigger.
    func testModelCacheOnlyWiring() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        _ = makeSDK(policy: .cacheOnly, mock: mock)
        XCTAssertEqual(mock.callCount, 0, ".cacheOnly must prevent the init-time network fetch")
    }

    /// The builder's setter threads the policy through as well.
    func testBuilderCacheOnlyWiring() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        _ = GrowthBookBuilder(
            growthBookBuilderModel: GrowthBookModel(apiHost: "https://host.com", clientKey: "cache-policy-tests"),
            networkDispatcher: mock,
            cachingManager: cache
        )
        .setCachePolicy(.cacheOnly)
        .initializer()

        XCTAssertEqual(mock.callCount, 0, ".cacheOnly set via the builder must prevent the init-time network fetch")
    }

    /// Sanity check: the default policy still fetches on init.
    func testDefaultPolicyFetchesOnInit() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        _ = makeSDK(policy: nil, mock: mock)
        XCTAssertGreaterThanOrEqual(mock.callCount, 1, "The default .cacheFirst policy should fetch on init")
    }

    /// Under remote eval `.cacheOnly` would keep serving the previous user's server-side evaluation
    /// after a user switch, so it is treated as `.cacheFirst`: an attribute change re-evaluates.
    func testCacheOnlyIsTreatedAsCacheFirstUnderRemoteEval() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let model = GrowthBookModel(apiHost: "https://host.com", clientKey: "cache-policy-tests",
                                    remoteEval: true, cachePolicy: .cacheOnly)
        let sdk = GrowthBookBuilder(growthBookBuilderModel: model, networkDispatcher: mock, cachingManager: cache)
            .initializer()
        let afterInit = mock.callCount

        sdk.setForcedVariations(forcedVariations: ["exp": 1])

        XCTAssertEqual(sdk.featureVM.cachePolicy, .cacheFirst)
        XCTAssertEqual(mock.callCount, afterInit + 1, "the remote-eval input change must reach the server")
    }

    /// The replacement happens in `GlobalConfig`, so an SDK built without the builder gets it too.
    func testGlobalConfigReplacesCacheOnlyUnderRemoteEval() {
        let config = GlobalConfig(apiHost: "https://host.com", clientKey: "cache-policy-tests", encryptionKey: nil,
                                  isEnabled: true, isQaMode: false, remoteEval: true, cachePolicy: .cacheOnly,
                                  trackingClosure: { _, _ in })
        XCTAssertEqual(config.cachePolicy, .cacheFirst)
        XCTAssertTrue(config.cacheOnlyReplacedForRemoteEval)

        let local = GlobalConfig(apiHost: "https://host.com", clientKey: "cache-policy-tests", encryptionKey: nil,
                                 isEnabled: true, isQaMode: false, cachePolicy: .cacheOnly,
                                 trackingClosure: { _, _ in })
        XCTAssertEqual(local.cachePolicy, .cacheOnly, "without remote eval .cacheOnly is kept")
        XCTAssertFalse(local.cacheOnlyReplacedForRemoteEval)
    }

    /// `.networkFirst` + stableSession: the cached payload is applied first and locks the session;
    /// the network reply is only saved, for the next session.
    func testNetworkFirstWithStableSessionKeepsTheCachedPayloadAndSavesTheReply() throws {
        cache.setCacheKey("cache-policy-tests")   // the builder scopes the cache to the client key
        try seedCache(cachedFeatures)
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let model = GrowthBookModel(apiHost: "https://host.com", clientKey: "cache-policy-tests",
                                    stableSession: true, cachePolicy: .networkFirst)
        let sdk = GrowthBookBuilder(growthBookBuilderModel: model, networkDispatcher: mock, cachingManager: cache)
            .initializer()

        XCTAssertEqual(mock.callCount, 1, ".networkFirst fetches although the cache is fresh")
        XCTAssertEqual(sdk.getFeatures().keys.sorted(), ["cached"], "the cached payload locks the session")

        let data = try XCTUnwrap(cache.getContent(fileName: Constants.featureCache))
        let saved = try JSONDecoder().decode(CachedFeaturesEnvelope.self, from: data).features
        XCTAssertNil(saved["cached"], "the network reply replaced the cache, for the next session")
        XCTAssertFalse(saved.isEmpty)
    }

    /// A streamed payload comes from the network, so `.cacheOnly` opens no streaming connection.
    func testCacheOnlyOpensNoStreamingConnection() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let sdk = makeSDK(policy: .cacheOnly, mock: mock, backgroundSync: true)
        XCTAssertNil(sdk.featureVM.sseHandler, "backgroundSync must not connect under .cacheOnly")
    }

    // MARK: - FeaturesFlowDelegate

    func featuresFetchedSuccessfully(features: Features, isRemote: Bool) { appliedFeatures.append(features) }
    func featuresAPIModelSuccessfully(model: FeaturesDataModel) {}
    func featuresFetchFailed(error: SDKError, isRemote: Bool) {}
    func savedGroupsFetchFailed(error: SDKError, isRemote: Bool) {}
    func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool) {}
    func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool) {}
    func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool) {}
    func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool) {
        completions.append(error)
        onCompletion?()
    }
}

/// Holds each features GET reply until the test sends it. Locked, since a retry sends from a
/// background queue.
private class HeldGetClient: MockNetworkClient {
    private let lock = NSLock()
    private var _held: [(success: (Data) -> Void, failure: (any Error) -> Void)] = []
    var held: [(success: (Data) -> Void, failure: (any Error) -> Void)] { lock.withLock { _held } }
    var heldCount: Int { held.count }

    override func consumeGETRequest(url: String, successResult: @escaping (Data) -> Void, errorResult: @escaping (any Error) -> Void) {
        lock.withLock { _held.append((successResult, errorResult)) }
    }
}

/// Holds each remote-eval reply until the test sends it, so replies can arrive out of order.
private class HeldPostClient: MockNetworkClient {
    var held: [(success: (Data) -> Void, failure: (any Error) -> Void)] = []

    override func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (any Error) -> Void) {
        held.append((successResult, errorResult))
    }
}
