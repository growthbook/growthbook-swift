![](https://docs.growthbook.io/images/hero-swift-sdk.png)

# GrowthBook - SDK

![](https://camo.githubusercontent.com/1fec6f0d044c5e1d73656bfceed9a78fd4121b17e82a2705d2a47f6fd1f0e3e5/687474703a2f2f696d672e736869656c64732e696f2f62616467652f706c6174666f726d2d696f732d4344434443442e7376673f7374796c653d666c6174) ![](https://camo.githubusercontent.com/4ac08d7fb1bcb8ef26388cd2bf53b49626e1ab7cbda581162a946dd43e6a2726/687474703a2f2f696d672e736869656c64732e696f2f62616467652f706c6174666f726d2d74766f732d3830383038302e7376673f7374796c653d666c6174) ![](https://camo.githubusercontent.com/135dbadae40f9cabe7a3a040f9380fb485cff36c90909f3c1ae36b81c304426b/687474703a2f2f696d672e736869656c64732e696f2f62616467652f706c6174666f726d2d77617463686f732d4330433043302e7376673f7374796c653d666c6174)

![](https://img.shields.io/badge/Swift_Package_Manager-compatible-orange?style=flat-square)




- **Lightweight and fast**
- **Supports native Apple platforms**
  - **macOS version 10.15 & Above**
  - **iOS version 12.0 & Above**
  - **Apple tvOS version 12.0 & Above**
  - **Apple watchOS version 5.0 & Above**
  - **Apple visionOS version 1.0 & Above**
- **Adjust variation weights and targeting without deploying new code**
- **Latest spec version: 0.11.3 [View Changelog](https://docs.growthbook.io/lib/build-your-own#changelog)**



## Installation

GrowthBook is distributed with the [Swift Package Manager](https://swift.org/package-manager/).

In Xcode, choose **File → Add Package Dependencies…**, enter `https://github.com/growthbook/growthbook-swift`, choose "Up to Next Major Version" from `2.0.0`, and add the `GrowthBook-IOS` library to your target.

In a `Package.swift`, add the package and the product:

```swift
dependencies: [
    .package(url: "https://github.com/growthbook/growthbook-swift.git", from: "2.0.0")
],
targets: [
    .target(
        name: "YourTarget",
        dependencies: [.product(name: "GrowthBook-IOS", package: "growthbook-swift")]
    )
]
```

Then `import GrowthBook`.

### Migrating from CocoaPods

CocoaPods Trunk becomes read-only on December 2, 2026, and `GrowthBook-IOS` 1.3.4 is the last version published there. To move to the Swift Package Manager:

1. Remove `pod 'GrowthBook-IOS'` from your `Podfile` and run `pod install` (or `pod deintegrate` if it was your only pod).
2. Add the package as described above.
3. Build. The module is still named `GrowthBook`, so your `import GrowthBook` statements don't change.

## Integration

Integration is super easy:

1. Create a Growth Book with a few methods: with the API key and host URL, only host URL, only JSON
2. At the start of your app, do SDK Initialization as per below

Now you can start/stop tests, adjust coverage and variation weights, and apply a winning variation to 100% of traffic, all within the Growth Book App without deploying code changes to your site.

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(apiHost: <GrowthBook/API_HOST>,
    clientKey: <GrowthBook/Client_KEY>,
    attributes: <[String: Any]>,
    trackingCallback: { experiment, experimentResult in 

    }, backgroundSync: Bool?).initializer()
```
You must also provide the encryption key if you intend to use data encryption.

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(apiHost: <GrowthBook/API_HOST>,
    clientKey: <GrowthBook/Client_KEY>,
    attributes: <[String: Any]>,
    trackingCallback: { experiment, experimentResult in 

    }).initializer()
```

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(apiHost: <GrowthBook/API_HOST>,
    clientKey: <GrowthBook/Client_KEY>,
    attributes: <[String: Any]>,
    trackingCallback: { experiment, experimentResult in 

    }).initializer()
```

There are additional properties which can be setup at the time of initialization

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(apiHost: <GrowthBook/API_HOST>,
    clientKey: <GrowthBook/Client_KEY>,
    attributes: <[String: Any]>,
    trackingCallback: { experiment, experimentResult in 

    })
    .setRefreshHandler { isRefreshed in
        
    } // Get Callbacks when SDK refreshed its cache
    .setNetworkDispatcher(networkDispatcher: <Network Dispatcher>) // Pass Network client to be used for API Calls
    .setEnabled(isEnabled: true) // Enable / Disable experiments
    .setQAMode(isEnabled: true) // Enable / Disable QA Mode
    .setForcedVariations(forcedVariations: <[String: Int]>) // Pass Forced Variations
    .setLogLevel(<LoggerLevel>) // Set log level for SDK Logger, by default log level is set to `info`
    .setCacheDirectory(<CacheDirectory>) // This function configures the cache directory used by the application to the designated directory type. Subsequent cache-related operations will target this directory.
    .setCachePolicy(<CachePolicy>) // Whether a refresh goes to the network: .cacheFirst (default), .networkFirst or .cacheOnly — see Cache Policy below
    .setStickyBucketService(stickyBucketService: StickyBucketService()) // This function creates a sticky bucket service.
    .initializer()
```


## Usage

- Initialization returns SDK instance - GrowthBookSDK

  ###### Use sdkInstance to consume below features -
  
- The feature method takes a single string argument, which is the unique identifier for the feature and returns a FeatureResult object.

```swift
func evalFeature(id: String) -> FeatureResult
```
  
- The run method takes an Experiment object and returns an experiment result

```swift
func run(experiment: Experiment) -> ExperimentResult
```

- Manually Refresh Cache

```swift
func refreshCache()
```

- Get Context

```swift
func getGBContext() -> Context
```

- Get Features

```swift
func getFeatures() -> Features
```

- Get the value of the feature with a fallback
```swift
func getFeatureValue(feature id: String, defaultValue: JSON) -> JSON
```

- The isOn method takes a single string argument, which is the unique identifier for the feature and returns the feature state on/off

```swift
func isOn(feature id: String) -> Bool
```

- The setEncryptedFeatures method takes an encrypted string with an encryption key and then decrypts it with the default method of decrypting or with a method of decrypting from the user.

```swift
func setEncryptedFeatures(encryptedString: String, encryptionKey: String, subtle: CryptoProtocol? = nil)
```


## Models

```swift
/// Defines the GrowthBook context.
class Context {
    /// api host
    public let apiHost: String?
    /// unique client key
    public let clientKey: String?
    /// Encryption key for encrypted features.
    let encryptionKey: String?
    /// Switch to globally disable all experiments. Default true.
    let isEnabled: Bool
    /// Map of user attributes that are used to assign variations
    var attributes: JSON
    /// Force specific experiments to always assign a specific variation (used for QA)
    let forcedVariations: JSON?
    /// If true, random assignment is disabled and only explicitly forced variations are used.
    let isQaMode: Bool
    /// A function that takes experiment and result as arguments.
    let trackingCallback: (Experiment, ExperimentResult) -> Void

    // Keys are unique identifiers for the features and the values are Feature objects.
    // Feature definitions - To be pulled from API / Cache
    var features: Features
}
```



```swift
/// A Feature object consists of possible values plus rules for how to assign values to users.
class Feature {
    /// The default value (should use null if not specified)
    let defaultValue: JSON?
    /// Array of Rule objects that determine when and how the defaultValue gets overridden
    let rules: [FeatureRule]?
}

/// Rule object consists of various definitions to apply to calculate feature value
struct FeatureRule {
    /// Optional targeting condition
    let condition: JSON?
    /// What percent of users should be included in the experiment (between 0 and 1, inclusive)
    let coverage: Double?
    /// Immediately force a specific value (ignore every other option besides condition and coverage)
    let force: JSON?
    /// Run an experiment (A/B test) and randomly choose between these variations
    let variations: [JSON]?
    /// The globally unique tracking key for the experiment (default to the feature key)
    let key: String?
    /// How to weight traffic between variations. Must add to 1.
    let weights: [Double]?
    /// A tuple that contains the namespace identifier, plus a range of coverage for the experiment.
    let namespace: [JSON]?
    /// What user attribute should be used to assign variations (defaults to id)
    let hashAttribute: String?
    /// Hash version of hash function
    let hashVersion: Float?
    /// A more precise version of `coverage`
    let range: BucketRange?
    /// Ranges for experiment variations
    let ranges: [BucketRange]?
    /// Meta info about the experiment variations
    let meta: [VariationMeta]?
    /// Array of filters to apply to the rule
    let filters: [Filter]?
    /// Seed to use for hashing
    let seed: String?
    /// Human-readable name for the experiment
    let name: String?
    /// The phase id of the experiment
    let phase: String?
    /// Array of tracking calls to fire
    let tracks: [TrackData]?
}

/// Enum For defining feature value source
enum FeatureSource: String {
    /// Queried Feature doesn't exist in GrowthBook
    case unknownFeature
    /// Default Value for the Feature is being processed
    case defaultValue
    /// Forced Value for the Feature is being processed
    case force
    /// Experiment Value for the Feature is being processed
    case experiment
}

 /// Result for Feature
class FeatureResult {
    /// The assigned value of the feature
    let value: JSON?
    /// The assigned value cast to a boolean
    public var isOn: Bool = false
    /// The assigned value cast to a boolean and then negated
    public var isOff: Bool = true
    /// One of "unknownFeature", "defaultValue", "force", or "experiment"
    let source: String
    /// When source is "experiment", this will be the Experiment object used
    let experiment: Experiment?
    /// When source is "experiment", this will be an ExperimentResult object
    let experimentResult: ExperimentResult?
}
```



```swift
/// Defines a single experiment
class Experiment {
    /// The globally unique tracking key for the experiment
    let key: String
    /// The different variations to choose between
    let variations: [JSON]
    /// A tuple that contains the namespace identifier, plus a range of coverage for the experiment
    let namespace: [JSON]?
    /// All users included in the experiment will be forced into the specific variation index
    let hashAttribute: String?
    /// How to weight traffic between variations. Must add to 1.
    var weights: [Double]?
    /// If set to false, always return the control (first variation)
    var isActive: Bool
    /// What percent of users should be included in the experiment (between 0 and 1, inclusive)
    var coverage: Double?
    /// Optional targeting condition
    var condition: JSON?
    /// All users included in the experiment will be forced into the specific variation index
    var force: Int?
    /// Array of ranges, one per variation
    let ranges: [BucketRange]?
    /// Meta info about the variations
    let meta: [VariationMeta]?
    /// Array of filters to apply
    let filters: [Filter]?
    /// The hash seed to use
    let seed: String?
    /// Human-readable name for the experiment
    let name: String?
    /// Id of the current experiment phase
    let phase: String?
}

/// The result of running an Experiment given a specific Context
class ExperimentResult {
    /// Whether or not the user is part of the experiment
    let inExperiment: Bool
    /// The array index of the assigned variation
    let variationId: Int
    /// The array value of the assigned variation
    let value: JSON
    /// The user attribute used to assign a variation
    let hashAttribute: String?
    /// The value of that attribute
    let valueHash: String?
    /// The unique key for the assigned variation
    let key: String
    /// The human-readable name of the assigned variation
    let name: String?
    /// The hash value used to assign a variation (from `0` to `1`)
    let bucket: Double?
    /// Used for holdout groups
    let passthrough: Bool?
    /// Variation weights a contextual bandit applied
    let variationWeights: [Double]?
}

/// Meta info about the variations
public struct VariationMeta {
    /// Used to implement holdout groups
    let passthrough: Bool?
    /// A unique key for this variation
    let key: String?
    /// A human-readable name for this variation
    let name: String?
}

///Used for remote feature evaluation to trigger the `TrackingCallback`
public struct TrackData {
    let experiment: Experiment
    let result: ExperimentResult
}

```


## Cache Policy

The SDK keeps the last payload it fetched on disk. **That cache is read and applied first**, whatever the policy — so features are available straight away, before any network call finishes. The policy only decides whether a network fetch follows. The one exception is a forced fetch: in remote-eval mode, changing attributes or forced values refetches without re-applying the cache, which holds the evaluation for the old inputs.

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(apiHost: <API_HOST>,
    clientKey: <CLIENT_KEY>,
    attributes: <[String: Any]>,
    trackingCallback: { experiment, result in })
    .setCachePolicy(.networkFirst)
    .initializer()
```

| Policy | When the network is used |
|---|---|
| `.cacheFirst` (default) | Only when the cache has expired, `refreshCache()` included. This is what the SDK has always done. |
| `.networkFirst` | Every time, ignoring the TTL. If the fetch fails, the cache that was already applied stays in place. |
| `.cacheOnly` | Never, including on `refreshCache()`. |

"Expired" is decided by `ttlSeconds`, the builder parameter that says how long a fetched payload stays fresh (60 seconds by default). It applies to `refreshCache()` as well, so calling it while the cache is fresh does not fetch under `.cacheFirst`.

Worth knowing before choosing:

- **`.cacheOnly` applies to `refreshCache()` too**, not just to initialization. An explicit refresh only re-reads the cache, so features come solely from whatever a previous run persisted. If you want to control fetching yourself rather than disable it, see [Offline Mode](#offline-mode) instead.
- **`.cacheOnly` also disables `backgroundSync`** — no streaming connection is opened, since a streamed payload would come from the network. With an empty cache (first launch, or after `clearCache()`) the refresh handler receives an error rather than success.
- **`.cacheOnly` is not supported with `remoteEval`** and is treated as `.cacheFirst`, with an error logged. A remote evaluation is computed on the server for the attributes sent, so serving only the cache would keep showing the previous user's features after `setAttributes` switches user.
- **`.networkFirst` makes `ttlSeconds` irrelevant** for refreshes. Every `refreshCache()` and every initialization goes to the network, so a short-lived app that re-initialises often will fetch every time.
- **`.networkFirst` revalidates; it does not wait for the network.** The cache is still applied first, so evaluations before the reply arrives use cached features. With `stableSession`, that cached payload is what locks the session, and the network reply is only saved for the next one.
- **Refreshes don't overlap.** Without `remoteEval`, one features request is out at a time, so fetch replies are applied in the order they were requested. A refresh made while one is out is sent as soon as its reply is in, so it still sees anything published after the call; further refreshes in the meantime share it. Under `.cacheFirst` that follow-up is skipped when the reply has already renewed the cache. A refresh while the SDK waits to retry a failed fetch shares that retry, so the backoff is kept, and if the retries run out it shares the failure. A refresh made from the refresh handler after a failure is sent. The refresh handler is called once per outcome, not once per `refreshCache()` call. A custom `NetworkProtocol` must call one of its two callbacks for every request, or later refreshes wait for it. (A payload streamed by `backgroundSync` is applied as it arrives, independently of this ordering.)

## Offline Mode

When you supply a pre-fetched features payload directly to the builder, the SDK uses it immediately — no network call is made on initialization and no disk round-trip occurs. This is the right choice when your app controls when it fetches features (for example, as part of app launch sequencing) and you want to drive updates explicitly.

```swift
// Fetch your payload however you like — from your own cache, a bundled file,
// a prior API call, etc. — then hand it to the builder.
let featuresData: Data = ... // your pre-fetched payload

var sdkInstance = GrowthBookBuilder(
    apiHost: "https://cdn.growthbook.io",
    clientKey: "sdk-abc123",
    attributes: userAttributes,
    features: featuresData,           // supply pre-fetched payload
    trackingCallback: { _, _ in },
    backgroundSync: false             // no automatic background sync
)
.initializer()

// Features are immediately available — no async wait required.
let isEnabled = sdkInstance.isOn(feature: "my-feature")

// When you decide it's time to get the latest features, call refreshCache()
// explicitly. It will fetch, cache, and apply the new payload right away.
sdkInstance.refreshCache()
```

## Stable Session Mode

In stable session mode (`stableSession: true`), features are locked in at the moment the SDK is initialized and will not change for the lifetime of that SDK instance — even if `refreshCache()` is called or a streaming update arrives. The updated payload is cached silently and applied the next time the SDK is initialized (i.e. the next app cold start).

This is the right choice for apps where mid-session UI changes are unacceptable — for example, when feature flags control which UI components are rendered on launch.

```swift
var sdkInstance = GrowthBookBuilder(
    apiHost: "https://cdn.growthbook.io",
    clientKey: "sdk-abc123",
    attributes: userAttributes,
    features: featuresData,           // optional: pre-fetched fallback payload
    trackingCallback: { _, _ in },
    backgroundSync: false
)
.setStableSession(true)               // lock features for this session
.setRefreshHandler { _ in
    // Called when a refresh completes. In stableSession mode the new payload
    // has been written to cache but is NOT yet active. It will become active
    // on the next SDK initialization (next app cold start).
    print("New features cached — will apply on next launch")
}
.initializer()

// Features are stable here. You can call refreshCache() at any safe moment
// (e.g. when the app goes to background) to warm the cache for the next session.
NotificationCenter.default.addObserver(
    forName: UIApplication.didEnterBackgroundNotification,
    object: nil, queue: .main
) { _ in
    sdkInstance.refreshCache()
    // fetches latest → writes to cache → does NOT change live features
}

// On the next cold start, the SDK reads the cache written above and the
// user sees fresh features consistently from the very first frame — with
// no mid-session surprises.
```

> **Note:** `.setStableSession(true)` works with `backgroundSync: true` as well. SSE-pushed updates will keep the cache fresh in the background, and each new session starts with the latest payload.

## Streaming updates

To enable streaming updates set backgroundSync variable to "true"

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(apiHost: <GrowthBook/API_KEY>, clientKey: <GrowthBook/ClientKey>, attributes: <[String: Any]>, trackingCallback: { experiment, experimentResult in
    }, refreshHandler: { error in
    }, backgroundSync: true)
    .initializer()
```

## Remote Evaluation

This mode brings the security benefits of a backend SDK to the front end by evaluating feature flags exclusively on a private server. Using Remote Evaluation ensures that any sensitive information within targeting rules or unused feature variations are never seen by the client. Note that Remote Evaluation should not be used in a backend context.

You must enable Remote Evaluation in your SDK Connection settings. Cloud customers are also required to self-host a GrowthBook Proxy Server or custom remote evaluation backend.

To use Remote Evaluation, add the `remoteEval: true` property to your SDK instance. A new evaluation API call will be made any time a user attribute or other dependency changes. You may optionally limit these API calls to specific attribute changes by setting the `cacheKeyAttributes` property (an array of attribute names that, when changed, trigger a new evaluation call).

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(apiHost: <GrowthBook/API_KEY>, clientKey: <GrowthBook/ClientKey>, attributes: <[String: Any]>, trackingCallback: { experiment, experimentResult in 
    }, refreshHandler: { error in
    }, remoteEval: true)
    .initializer()
```

**note**

If you would like to implement Sticky Bucketing while using Remote Evaluation, you must configure your remote evaluation backend to support Sticky Bucketing. You will not need to provide a StickyBucketService instance to the client side SDK.


## Saved Groups

A saved group is a reusable audience defined once in GrowthBook and targeted from many rules — either an **ID list** (a set of attribute values) or a **condition group** (a targeting condition). Nothing needs to be enabled in code: groups arrive in the features payload alongside `features`, plain or encrypted, and the SDK resolves them while evaluating targeting.

How they reach the SDK depends on the **Saved Groups** setting on the SDK Connection, which is negotiated against the capabilities of the SDK version registered for that connection — a format the SDK cannot read steps down to the next one. There are three:

- **Inline** — no `savedGroups` field; the group's contents are copied into every rule that uses it.
- **References (ID lists only)** — rules carry `$inGroup` / `$notInGroup`, and `savedGroups` holds one shared array per group. Condition groups are still inlined.
- **References (all types)** — every group travels by reference, through a single `$savedGroup` operator.

The third is the one this SDK gained most recently. Its `savedGroups` entries are typed, and rules point at them by id:

```json
{
  "savedGroups": {
    "grp_beta": { "type": "list", "attributeKey": "id", "values": ["u_1", "u_2"] },
    "grp_pro":  { "type": "condition", "condition": { "plan": "pro" } }
  },
  "features": {
    "new-checkout": {
      "defaultValue": false,
      "rules": [
        { "condition": { "$and": [ { "$savedGroup": { "id": "grp_pro" } }, { "country": "US" } ] }, "force": true }
      ]
    }
  }
}
```

Unlike `$inGroup`, `$savedGroup` is not attached to an attribute — it sits alongside `$and` / `$or` / `$not` — so the entry decides what membership means. A condition group is evaluated in full and may reference further groups; an optional `attributeKey` on the reference overrides the attribute a list entry names.

Reference resolution is deliberately conservative. A reference the SDK cannot make sense of — an id absent from the payload, a group type introduced after your SDK version, a malformed entry — matches nobody rather than throwing, so a payload may safely be newer than the SDK reading it. A group that references itself, directly or around a cycle, resolves the same way instead of recursing.

The same caution applies to `$inGroup` / `$notInGroup` when they meet an entry they cannot read: **both** are false, including the exclusion. Substituting an empty list would be the loud failure, since `$notInGroup` would then pass everyone through a rule meant to keep them out. An id merely absent from the payload still resolves to an empty list, so `$notInGroup` keeps passing for one.

Reference formats reduce payload size by shipping each group once instead of per rule. They do **not** keep a group's members off the client: the contents still travel in the payload. Only [Remote Evaluation](#remote-evaluation) and remote saved groups do that.

### Remote saved groups

A **remote** saved group keeps its members outside the payload, for lists too large to ship (millions of ids). The payload only says which attribute the group is about, `{"type": "remote", "attributeKey": "account_id"}`, so the SDK can't work out membership itself: your app resolves the user's groups, typically from its own back end, and passes their ids.

```swift
let sdk = GrowthBookBuilder(/* ... */)
    .setRemoteGroupIds(["grp_vip"])
    .initializer()

// Later, when the user or their groups change
sdk.setRemoteGroupIds(["grp_vip", "grp_beta"])
```

Conditions read the ids as the `__gb_remoteGroupIds` attribute, and remote evaluation sends them too. Setting them here wins over an attribute of that name, which also works on its own.

Leave the ids unset (or pass `nil`) while they are unresolved: rules that use remote groups then fail, including "not in group" rules, and one warning is logged. Pass an empty array only when the user is in no group, because that is what lets "not in group" rules match.


## Contextual Bandits

Contextual bandits reallocate experiment traffic toward the best-performing variation *per user segment*. All of the optimisation happens on the GrowthBook backend — the SDK only consumes the ready weights, so no configuration is required. Support is automatic as soon as your payload contains contextual bandits.

The feature payload gains a `contextualBandits` map (or `encryptedContextualBandits` when the endpoint is encrypted), keyed by bandit ref:

```json
{
  "features": { "...": {} },
  "contextualBandits": {
    "bandit_abc123": {
      "banditVersion": 4,
      "contexts": [
        { "leafId": 0, "condition": { "country": "US" }, "weights": [0.7, 0.3] },
        { "leafId": 1, "condition": { "country": "CA" }, "weights": [0.2, 0.8] }
      ]
    }
  }
}
```

A feature rule opts in with `contextualBanditRef` and carries its variations under `contextualVariations`. At evaluation time the SDK walks the bandit's `contexts` in order, picks the first leaf whose `condition` matches the user's attributes, applies that leaf's `weights`, and then buckets the user through the normal hashing mechanism.

The selection is reported on `ExperimentResult` so it can be attributed in your tracking callback:

```swift
var sdkInstance: GrowthBookSDK = GrowthBookBuilder(
    apiHost: <GrowthBook/API_KEY>,
    clientKey: <GrowthBook/ClientKey>,
    attributes: <[String: Any]>,
    trackingCallback: { experiment, experimentResult in
        // nil unless the experiment is a contextual bandit
        let leafId = experimentResult.leafId
        let weights = experimentResult.variationWeights
        let banditVersion = experimentResult.banditVersion
    },
    refreshHandler: { error in })
    .initializer()
```

`leafId`, `variationWeights` and `banditVersion` are only set when the user was actually hash-bucketed into the experiment — a forced variation, a QA-mode assignment or a user filtered out by coverage leaves them `nil`.

**Fallback behaviour**

- No leaf condition matches the user → `leafId` is `-1` and the rule's own (aggregate) weights are used, or equal weights if the rule has none.
- `contextualBanditRef` points at a definition missing from the payload → the rule is evaluated as a plain experiment with its own weights, and no bandit metadata is reported.

Aggregate (non-contextual) bandits need nothing from this: they are delivered as ordinary experiments with server-computed weights and work through the existing bucketing and sticky bucketing paths.


## Sticky Bucketing

Sticky bucketing ensures that users see the same experiment variant, even when user session, user login status, or experiment parameters change. See the [Sticky Bucketing docs](/app/sticky-bucketing) for more information. If your organization and experiment supports sticky bucketing, you must implement an instance of the `StickyBucketService` to use Sticky Bucketing. For simple bucket persistence using the browser's LocalStorage (can be polyfilled for other environments).


## Plugins

A plugin receives the SDK's lifecycle and evaluation events. Register as many as you like on the builder; each is called after your own `trackingCallback` has run.

```swift
let sdk = GrowthBookBuilder(url: url, attributes: attrs, trackingCallback: { _, _ in })
    .addPlugin(GrowthBookTrackingPlugin())
    .initializer()
```

Implement `GrowthBookPlugin` for your own. Every method has a default no-op, so override only what you need:

| Method | Called when |
| --- | --- |
| `initialize(clientKey:)` | Once, at SDK init |
| `onExperimentViewed(experiment:result:attributes:)` | A user is exposed to a variation |
| `onFeatureEvaluated(featureKey:result:attributes:)` | A feature is evaluated |
| `logEvent(eventName:properties:attributes:)` | The app called `sdk.logEvent(...)` |
| `flush()` | Deliver buffered data, keep running |
| `close()` | Shut down for good |

### GrowthBookTrackingPlugin

Batches experiment exposures and feature evaluations and POSTs them to the GrowthBook ingest endpoint.

```swift
let plugin = GrowthBookTrackingPlugin(config: .init(
    ingestorHost: "https://us1.gb-ingest.com",
    batchSize: 100,
    batchTimeout: 10,
    dedupeCacheSize: 1000,
    enableFeatureUsageEvents: true
))
```

| Option | Default | Meaning |
| --- | --- | --- |
| `ingestorHost` | `https://us1.gb-ingest.com` | Ingest endpoint |
| `batchSize` | `100` | Send once this many events are buffered |
| `batchTimeout` | `10` | Seconds between timed sends; also caps how long `flush`/`close` block |
| `dedupeCacheSize` | `1000` | Recent events remembered when suppressing duplicates; `0` disables deduping |
| `enableFeatureUsageEvents` | `true` | When false, stop reporting feature evaluations |

**Deduplication.** A flag read on every screen produces the same event over and over, so identical exposures and evaluations are suppressed. The key is the event name plus the event's own fields — deliberately not the attributes, since a feature evaluation carries no unit identity and keying on attributes would defeat deduping for any app that updates them. Events from `logEvent` are never deduplicated: the app chose to send each one.

> **Switching users.** Because attributes are outside the key, calling `setAttributes` to switch user does not reset deduplication: an evaluation already seen for the previous user is suppressed for the next one, for as long as it stays in the cache. This matches the JS SDK. If your app signs users in and out and you need every user's first evaluation recorded, set `dedupeCacheSize: 0` to send everything.

**Turning off usage events.** `enableFeatureUsageEvents: false` drops feature evaluations only. Experiment exposures and custom events still send, so you keep your experiment data while shedding the much larger volume of usage events.

### Custom events

```swift
sdk.logEvent("checkout_completed", properties: ["total": 42])
```

The event is buffered and batched like any other, and carries whatever attributes are set at the time it is logged.

### Flushing

Events are buffered for up to `batchTimeout` seconds. `deinit` does not run when the system kills a suspended app — which is how most iOS apps end — so **call `flush()` when your app goes to the background**, or those events are lost:

```swift
func applicationDidEnterBackground(_ application: UIApplication) {
    sdk.flush()
}
```

`flush()` delivers the buffer and waits for it to leave the device, then leaves the plugins running so recording resumes when the app returns.

**Returning is not proof of delivery.** The wait is capped at `batchTimeout`, so a request slower than that is still in flight when `flush()` returns and is lost if the app is killed straight afterwards.

`close()` also delivers the buffer, but ends the plugins: nothing is recorded afterwards and later evaluations are dropped rather than buffered. Calling it more than once is harmless, and the SDK calls it on deallocation anyway — call it yourself when you want the timing to be yours.

### Objective-C

`GrowthBookPlugin` carries `JSON` and the SDK's Swift model types, so the protocol itself cannot cross the bridge. The built-in plugin has its own entry point; a custom plugin still has to be written in Swift.

```objc
GrowthBookTrackingPlugin *plugin = [[GrowthBookTrackingPlugin alloc] init];
GrowthBookSDK *sdk = [[builder addTrackingPlugin:plugin] initializer];

[sdk logEvent:@"checkout_completed" properties:@{@"total": @42}];
[sdk flush];
```


## License

This project uses the MIT license. The core GrowthBook app will always remain open and free, although we may add some commercial enterprise add-ons in the future.
