import XCTest

@testable import GrowthBook

final class CachePolicyTests: XCTestCase, FeaturesFlowDelegate {

    private let clientKey = "cache-policy-tests"
    private let url = "https://cdn.growthbook.io/api/features/key"
    let cachingManager: CachingLayer = CachingManager(apiKey: "cache-policy-tests")

    override func setUp() {
        super.setUp()
        cachingManager.clearCache()
    }

    private func makeVM(policy: CachePolicy, mock: MockNetworkClient, ttl: Int = 60) -> FeaturesViewModel {
        let vm = FeaturesViewModel(
            delegate: self,
            dataSource: FeaturesDataSource(dispatcher: mock),
            cachingManager: cachingManager,
            ttlSeconds: ttl
        )
        vm.cachePolicy = policy
        return vm
    }

    // MARK: - FeaturesViewModel-level policy logic

    /// `.cacheOnly` must never perform a network request — even when a refresh is forced.
    func testCacheOnlyNeverFetches() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let vm = makeVM(policy: .cacheOnly, mock: mock)
        vm.fetchFeatures(apiUrl: url, force: true)
        XCTAssertEqual(mock.callCount, 0, ".cacheOnly must not perform any network request")
    }

    /// `.networkFirst` must fetch even when the cache is still fresh (not expired).
    func testNetworkFirstFetchesEvenWhenFresh() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let vm = makeVM(policy: .networkFirst, mock: mock, ttl: 60)
        vm.fetchFeatures(apiUrl: url, force: false) // populates cache, sets expiry
        XCTAssertEqual(mock.callCount, 1)
        vm.fetchFeatures(apiUrl: url, force: false) // still fresh, but networkFirst fetches anyway
        XCTAssertEqual(mock.callCount, 2, ".networkFirst must fetch again despite a fresh cache")
    }

    /// `.cacheFirst` must serve the fresh cache without a second network call.
    func testCacheFirstSkipsFetchWhenFresh() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        let vm = makeVM(policy: .cacheFirst, mock: mock, ttl: 60)
        vm.fetchFeatures(apiUrl: url, force: false)
        XCTAssertEqual(mock.callCount, 1)
        vm.fetchFeatures(apiUrl: url, force: false) // fresh → no network
        XCTAssertEqual(mock.callCount, 1, ".cacheFirst must serve the fresh cache without another fetch")
    }

    // MARK: - Builder wiring (end-to-end)

    /// The builder must thread `.cacheOnly` through to the fetch path, suppressing the
    /// init-time network fetch that `refreshCache()` would otherwise trigger.
    func testBuilderCacheOnlyWiring() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        _ = GrowthBookBuilder(
            apiHost: "https://host.com",
            clientKey: clientKey,
            attributes: [:],
            trackingCallback: { _, _ in },
            backgroundSync: false
        )
        .setCachePolicy(.cacheOnly)
        .setNetworkDispatcher(networkDispatcher: mock)
        .initializer()

        XCTAssertEqual(mock.callCount, 0, ".cacheOnly set via the builder must prevent the init-time network fetch")
    }

    /// Sanity check: the default policy still fetches on init.
    func testDefaultPolicyFetchesOnInit() {
        let mock = MockNetworkClient(successResponse: MockResponse().successResponse, error: nil)
        _ = GrowthBookBuilder(
            apiHost: "https://host.com",
            clientKey: clientKey,
            attributes: [:],
            trackingCallback: { _, _ in },
            backgroundSync: false
        )
        .setNetworkDispatcher(networkDispatcher: mock)
        .initializer()

        XCTAssertGreaterThanOrEqual(mock.callCount, 1, "The default .cacheFirst policy should fetch on init")
    }

    // MARK: - FeaturesFlowDelegate (no-op sink)

    func featuresFetchedSuccessfully(features: Features, isRemote: Bool) {}
    func featuresAPIModelSuccessfully(model: FeaturesDataModel) {}
    func featuresFetchFailed(error: SDKError, isRemote: Bool) {}
    func savedGroupsFetchFailed(error: SDKError, isRemote: Bool) {}
    func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool) {}
    func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool) {}
    func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool) {}
    func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool) {}
}
