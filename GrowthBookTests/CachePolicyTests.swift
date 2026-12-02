import XCTest

@testable import GrowthBook

final class CachePolicyTests: XCTestCase, FeaturesFlowDelegate {

    private let url = "https://cdn.growthbook.io/api/features/key"
    /// In memory, so nothing is left on disk after the suite.
    private var cache = InMemoryCache()

    private var appliedFeatures: [Features] = []
    private var completions: [SDKError?] = []

    override func setUp() {
        super.setUp()
        cache = InMemoryCache()
        appliedFeatures = []
        completions = []
    }

    override func tearDown() {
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

    /// The cache is the only source under `.cacheOnly`, so even a forced fetch reads it.
    func testCacheOnlyForcedFetchDoesNotReapplyTheCache() throws {
        let vm = makeVM(policy: .cacheOnly, mock: MockNetworkClient(successResponse: nil, error: nil))
        try seedCache(cachedFeatures)  // after init, which reads the cache itself

        vm.fetchFeatures(apiUrl: url, force: true)

        XCTAssertTrue(appliedFeatures.isEmpty, "a forced fetch re-applies nothing, under any policy")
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
    func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool) { completions.append(error) }
}

/// Holds each remote-eval reply until the test sends it, so replies can arrive out of order.
private class HeldPostClient: MockNetworkClient {
    var held: [(success: (Data) -> Void, failure: (any Error) -> Void)] = []

    override func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (any Error) -> Void) {
        held.append((successResult, errorResult))
    }
}
