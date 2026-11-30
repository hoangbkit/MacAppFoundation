import Foundation
import Observation
import OSLog
import StoreKit

private enum EntitlementCacheMutation {
    case none
    case write(VerifiedEntitlementCache)
    case remove
}

private struct EntitlementAccessResolution {
    let state: PurchaseAccessState
    let cacheMutation: EntitlementCacheMutation
    let shouldRetry: Bool
}

private struct ReconciledCacheResult {
    let cache: VerifiedEntitlementCache?
    let hadUnavailableLookup: Bool
}

@MainActor
@Observable
public final class PurchaseManager {
    public private(set) var products: [StoreProduct] = []
    public private(set) var productLoadingState: ProductLoadingState = .idle
    public private(set) var entitlementState: EntitlementState = .checking
    public private(set) var accessState: PurchaseAccessState = .inactive
    public private(set) var activity: PurchaseActivity = .idle

    public let configuration: PurchaseConfiguration

    @ObservationIgnored private var service: any PurchaseServing
    @ObservationIgnored private var serviceGeneration = 0
    @ObservationIgnored private var simulatedConfiguration: PurchaseConfiguration
    @ObservationIgnored private var simulatedProducts: [StoreProduct]
    @ObservationIgnored private let defaultSimulatedConfiguration: PurchaseConfiguration
    @ObservationIgnored private let defaultSimulatedProducts: [StoreProduct]
    @ObservationIgnored private let simulatedPersistenceKey: String?
    @ObservationIgnored private var simulatedOperationDelay: Duration
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    @ObservationIgnored private var subscriptionStatusUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var entitlementRetryTask: Task<Void, Never>?
    @ObservationIgnored private var entitlementRetryNeeded = false
    @ObservationIgnored private var restoreTask: Task<RestoreOutcome, Never>?
    @ObservationIgnored private var restoreGeneration = 0
    @ObservationIgnored private var entitlementRefreshGeneration = 0
    @ObservationIgnored private var completedEntitlementRefreshGeneration = 0
    @ObservationIgnored private var latestEntitlementRecords: [EntitlementRecord] = []
    @ObservationIgnored private var entitlementRefreshWaiters: [
        Int: [CheckedContinuation<[EntitlementRecord], Never>]
    ] = [:]
    @ObservationIgnored private var productLoadGeneration = 0
    @ObservationIgnored private var hasPrepared = false
    @ObservationIgnored private var entitlementStore: (any VerifiedEntitlementStoring)?
    @ObservationIgnored private var entitlementContext: PurchaseEntitlementContext?
    @ObservationIgnored private let entitlementRetryDelays: [Duration]
    @ObservationIgnored private let entitlementRetryInterval: Duration
    @ObservationIgnored private let now: () -> Date

    @ObservationIgnored private static let logger = Logger(
        subsystem: "com.macappfoundation.purchases",
        category: "restore"
    )

    /// Creates a purchase manager backed by live StoreKit by default.
    ///
    /// Set `simulated` to `true` in a Debug build to use MacAppFoundation's
    /// in-process simulator. Release builds always fall back to live StoreKit.
    public init(
        configuration: PurchaseConfiguration,
        simulated: Bool = false,
        simulatedProducts: [StoreProduct] = [],
        simulatedPersistenceKey: String? = nil,
        simulatedOperationDelay: Duration = .milliseconds(250)
    ) {
        self.configuration = configuration
        self.simulatedConfiguration = configuration
        self.simulatedProducts = simulatedProducts
        self.defaultSimulatedConfiguration = configuration
        self.defaultSimulatedProducts = simulatedProducts
        self.simulatedPersistenceKey = simulatedPersistenceKey
        self.simulatedOperationDelay = simulatedOperationDelay
        self.entitlementRetryDelays = [.seconds(2), .seconds(5), .seconds(15), .seconds(60)]
        self.entitlementRetryInterval = .seconds(300)

        let service = PurchaseServiceFactory.make(
            mode: simulated ? .simulated : .live,
            simulatedProducts: simulatedProducts,
            simulatedPersistenceKey: simulatedPersistenceKey,
            simulatedOperationDelay: simulatedOperationDelay
        )
        self.service = service
        self.now = { .now }
        if configuration.offlineEntitlements.verifiedCachePolicy != nil {
            self.entitlementStore = KeychainVerifiedEntitlementStore(
                service: VerifiedEntitlementCachePolicy.resolvedKeychainService()
            )
        } else {
            self.entitlementStore = nil
        }
        self.entitlementContext = nil
    }

    /// Internal service injection used by deterministic package tests.
    init(
        configuration: PurchaseConfiguration,
        service: any PurchaseServing,
        entitlementStore: (any VerifiedEntitlementStoring)? = nil,
        entitlementRetryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(60)],
        entitlementRetryInterval: Duration = .seconds(300),
        now: @escaping () -> Date = { .now }
    ) {
        self.configuration = configuration
        self.simulatedConfiguration = configuration
        self.simulatedProducts = []
        self.defaultSimulatedConfiguration = configuration
        self.defaultSimulatedProducts = []
        self.simulatedPersistenceKey = nil
        self.simulatedOperationDelay = .milliseconds(250)
        self.service = service
        self.entitlementRetryDelays = entitlementRetryDelays
        self.entitlementRetryInterval = entitlementRetryInterval
        self.now = now
        self.entitlementStore = configuration.offlineEntitlements.verifiedCachePolicy == nil
            ? nil
            : entitlementStore
        self.entitlementContext = nil
    }

    deinit {
        updateTask?.cancel()
        subscriptionStatusUpdateTask?.cancel()
        entitlementRetryTask?.cancel()
        restoreTask?.cancel()
    }

    /// The simple entitlement property apps should use for normal feature gating.
    ///
    /// Effective access is intentionally binary: Free or Pro. StoreKit verification
    /// may continue or retry in the background without introducing a third access
    /// state. When verified caching is enabled, previously verified safe entitlement
    /// evidence may keep this true while live StoreKit is unavailable.
    public var hasPro: Bool {
        accessState.isActive
    }

    public var isBusy: Bool {
        activity.isBusy
    }

    public var isPurchasing: Bool {
        if case .purchasing = activity {
            return true
        }
        return false
    }

    public var isRestoring: Bool {
        if case .restoring = activity {
            return true
        }
        return false
    }

    public var isPurchasePending: Bool {
        activity.isPending
    }

    var isEntitlementRetryScheduled: Bool {
        entitlementRetryTask != nil
    }

    public var pendingProductID: String? {
        if case .pending(let productID) = activity {
            return productID
        }
        return nil
    }

    /// Product identifiers that currently grant Pro, including Debug simulator edits.
    public var entitledProductIDs: Set<String> {
        activeConfiguration.entitledProductIDs
    }

    /// Loaded products that both grant Pro and use a supported entitlement product type.
    public var entitlementProducts: [StoreProduct] {
        products.filter {
            entitledProductIDs.contains($0.id) && $0.isSupportedProProduct
        }
    }

    public var preferredProduct: StoreProduct? {
        if let preferredProductID = activeConfiguration.preferredProductID,
           let preferredProduct = products.first(where: { $0.id == preferredProductID }) {
            return preferredProduct
        }
        return products.first
    }

    /// Preferred product restricted to the products that can actually unlock Pro.
    public var preferredEntitlementProduct: StoreProduct? {
        if let preferredProductID = activeConfiguration.preferredProductID,
           let preferredProduct = entitlementProducts.first(where: { $0.id == preferredProductID }) {
            return preferredProduct
        }
        return entitlementProducts.first
    }

    #if DEBUG
    /// Whether this manager is currently backed by the in-process purchase simulator.
    public var isUsingSimulatedPurchases: Bool {
        service is SimulatedPurchaseService
    }

    /// The configuration currently used by the Debug simulator.
    public var simulatedConfigurationSnapshot: PurchaseConfiguration {
        simulatedConfiguration
    }

    /// The app-supplied simulator configuration before Developer Tools edits.
    public var simulatedDefaultConfigurationSnapshot: PurchaseConfiguration {
        defaultSimulatedConfiguration
    }

    /// All products retained for the Debug simulator, including products disabled by its configuration.
    public var simulatedCatalogProducts: [StoreProduct] {
        simulatedProducts
    }

    /// The app-supplied simulator catalog before Developer Tools edits.
    public var simulatedDefaultCatalogProducts: [StoreProduct] {
        defaultSimulatedProducts
    }

    /// The currently active simulated entitlement product identifiers.
    public var simulatedPurchasedProductIDs: Set<String> {
        (service as? SimulatedPurchaseService)?.purchasedProductIDs ?? []
    }

    /// Artificial latency applied to simulated StoreKit operations.
    public var simulatedPurchaseOperationDelay: Duration {
        simulatedOperationDelay
    }
    #endif

    public func product(withID productID: String) -> StoreProduct? {
        products.first(where: { $0.id == productID })
    }

    /// Starts transaction observation, verifies entitlements, and loads the product catalog.
    /// Calling this method repeatedly is safe.
    public func prepare() async {
        ensureObserversStarted()
        await refreshEntitlements()
        await loadProducts()
    }

    func ensureObserversStarted() {
        guard !hasPrepared else { return }
        hasPrepared = true
        startObservingTransactions()
        startObservingSubscriptionStatus()
    }

    public func loadProducts(force: Bool = false) async {
        if !force, productLoadingState == .loaded || productLoadingState == .loading {
            return
        }

        productLoadGeneration &+= 1
        let loadGeneration = productLoadGeneration
        let configuration = activeConfiguration
        guard !configuration.productIDs.isEmpty else {
            products = []
            productLoadingState = .failed(.noProductsAvailable)
            return
        }

        productLoadingState = .loading

        do {
            guard let loadedProducts = try await fetchProducts(
                configuration: configuration,
                productLoadGeneration: loadGeneration
            ) else {
                if Task.isCancelled, loadGeneration == productLoadGeneration {
                    productLoadingState = .idle
                }
                return
            }
            guard loadGeneration == productLoadGeneration else { return }

            products = loadedProducts
            productLoadingState = .loaded
        } catch {
            guard loadGeneration == productLoadGeneration else { return }
            productLoadingState = .failed(Self.mapFailure(error))
        }
    }

    /// Refreshes StoreKit product metadata while keeping an existing catalog usable.
    ///
    /// This is intended for purchase surfaces such as the Pro paywall: cached plans remain
    /// visible while prices and introductory-offer eligibility are revalidated. If refreshing
    /// fails, an existing catalog is retained instead of replacing it with an error state.
    func refreshProductsForPresentation() async {
        guard !products.isEmpty else {
            await loadProducts(force: true)
            return
        }

        productLoadGeneration &+= 1
        let loadGeneration = productLoadGeneration
        let configuration = activeConfiguration
        guard !configuration.productIDs.isEmpty else {
            return
        }

        // Existing products are intentionally considered usable throughout this refresh.
        productLoadingState = .loaded

        do {
            guard let refreshedProducts = try await fetchProducts(
                configuration: configuration,
                productLoadGeneration: loadGeneration
            ) else {
                return
            }
            guard loadGeneration == productLoadGeneration else { return }

            products = refreshedProducts
            productLoadingState = .loaded
        } catch {
            guard loadGeneration == productLoadGeneration else { return }
            // Stale-while-revalidate: keep the previously loaded products and loaded state.
            productLoadingState = .loaded
        }
    }

    private func fetchProducts(
        configuration: PurchaseConfiguration,
        productLoadGeneration: Int
    ) async throws -> [StoreProduct]? {
        let generation = serviceGeneration
        let service = service
        var lastFailure = PurchaseFailure.noProductsAvailable

        for attempt in 1...configuration.productLoadAttempts {
            guard !Task.isCancelled else { return nil }
            do {
                let loadedProducts = try await service.products(for: configuration.productIDs)
                guard !Task.isCancelled,
                      generation == serviceGeneration,
                      productLoadGeneration == self.productLoadGeneration
                else { return nil }

                let orderedProducts = ProductCatalog.ordered(
                    loadedProducts,
                    using: configuration.productIDs
                )

                guard !orderedProducts.isEmpty else {
                    throw PurchaseFailure.noProductsAvailable
                }

                return orderedProducts
            } catch {
                guard !Task.isCancelled, generation == serviceGeneration else { return nil }
                lastFailure = Self.mapFailure(error)
                guard attempt < configuration.productLoadAttempts else {
                    break
                }

                let delay = UInt64(attempt) * 350_000_000
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return nil
                }
                guard !Task.isCancelled,
                      generation == serviceGeneration,
                      productLoadGeneration == self.productLoadGeneration
                else { return nil }
            }
        }

        throw lastFailure
    }

    public func refreshEntitlements() async {
        _ = await refreshEntitlementsWithRecords()
    }

    @discardableResult
    private func refreshEntitlementsWithRecords() async -> [EntitlementRecord] {
        entitlementRefreshGeneration &+= 1
        let refreshGeneration = entitlementRefreshGeneration
        let generation = serviceGeneration
        let service = service
        let configuration = activeConfiguration
        let entitledProductIDs = configuration.entitledProductIDs
        let usesOfflineCache =
            configuration.offlineEntitlements.verifiedCachePolicy != nil
            && shouldUseVerifiedCacheForCurrentService

        let records = await service.currentEntitlements()
        let recordContext = usesOfflineCache
            ? Self.context(from: records)
            : nil
        let verifiedContext: PurchaseEntitlementContext?
        if usesOfflineCache, recordContext == nil {
            verifiedContext = await service.entitlementContext()
        } else {
            verifiedContext = nil
        }
        let newlyVerifiedContext = recordContext ?? verifiedContext
        let persistedContext: PurchaseEntitlementContext?
        if usesOfflineCache, newlyVerifiedContext == nil {
            persistedContext = await loadLastVerifiedContext()
        } else {
            persistedContext = nil
        }

        let context = newlyVerifiedContext
            ?? persistedContext
            ?? entitlementContext
        guard generation == serviceGeneration else { return [] }

        guard refreshGeneration == entitlementRefreshGeneration else {
            return await waitForEntitlementRefresh(
                atLeast: entitlementRefreshGeneration
            )
        }

        let liveState = EntitlementEvaluator.evaluateCurrentEntitlements(
            records,
            entitledProductIDs: entitledProductIDs
        )
        let resolution = await resolveAccess(
            liveState: liveState,
            records: records,
            context: context,
            service: service,
            configuration: configuration
        )

        guard generation == serviceGeneration else { return [] }
        guard refreshGeneration == entitlementRefreshGeneration else {
            return await waitForEntitlementRefresh(
                atLeast: entitlementRefreshGeneration
            )
        }

        entitlementState = liveState
        entitlementContext = context
        accessState = resolution.state
        if case .pending(let pendingProductID) = activity,
           resolution.state.snapshot?.activeProductIDs.contains(pendingProductID) == true {
            activity = .idle
        }
        updateEntitlementRetry(shouldRetry: resolution.shouldRetry)

        if let newlyVerifiedContext {
            await persistVerifiedContext(newlyVerifiedContext)
        }
        guard generation == serviceGeneration else { return [] }
        guard refreshGeneration == entitlementRefreshGeneration else {
            return await waitForEntitlementRefresh(
                atLeast: entitlementRefreshGeneration
            )
        }

        if let context {
            await applyCacheMutation(resolution.cacheMutation, context: context)
        }
        guard generation == serviceGeneration else { return [] }
        guard refreshGeneration == entitlementRefreshGeneration else {
            return await waitForEntitlementRefresh(
                atLeast: entitlementRefreshGeneration
            )
        }

        completeEntitlementRefresh(
            generation: refreshGeneration,
            records: records
        )
        return records
    }

    private func resolveAccess(
        liveState: EntitlementState,
        records: [EntitlementRecord],
        context: PurchaseEntitlementContext?,
        service: any PurchaseServing,
        configuration: PurchaseConfiguration
    ) async -> EntitlementAccessResolution {
        guard let policy = configuration.offlineEntitlements.verifiedCachePolicy,
              shouldUseVerifiedCacheForCurrentService
        else {
            return EntitlementAccessResolution(
                state: Self.liveAccessState(from: liveState),
                cacheMutation: .none,
                shouldRetry: false
            )
        }

        if case .active(let snapshot) = liveState {
            guard let context else {
                return EntitlementAccessResolution(
                    state: .active(source: .storeKit, snapshot: snapshot),
                    cacheMutation: .none,
                    shouldRetry: false
                )
            }

            let existingCache = await loadVerifiedCache(context: context)
            let reconciliation = await reconciledCache(
                liveRecords: records,
                existingCache: existingCache,
                context: context,
                policy: policy,
                service: service,
                entitledProductIDs: configuration.entitledProductIDs
            )

            return EntitlementAccessResolution(
                state: .active(source: .storeKit, snapshot: snapshot),
                cacheMutation: reconciliation.cache.map(EntitlementCacheMutation.write) ?? .none,
                shouldRetry: false
            )
        }

        guard let context else {
            return EntitlementAccessResolution(
                state: .inactive,
                cacheMutation: .none,
                shouldRetry: true
            )
        }

        let existingCache = await loadVerifiedCache(context: context)
        let reconciliation = await reconciledCache(
            liveRecords: [],
            existingCache: existingCache,
            context: context,
            policy: policy,
            service: service,
            entitledProductIDs: configuration.entitledProductIDs
        )

        guard let reconciled = reconciliation.cache else {
            if reconciliation.hadUnavailableLookup, let existingCache {
                return EntitlementAccessResolution(
                    state: .inactive,
                    cacheMutation: .write(existingCache.touched(at: now())),
                    shouldRetry: true
                )
            }

            return EntitlementAccessResolution(
                state: .inactive,
                cacheMutation: .remove,
                shouldRetry: reconciliation.hadUnavailableLookup
            )
        }

        let cachedState = OfflineEntitlementResolver.accessState(
            cache: reconciled,
            context: context,
            policy: policy,
            now: now()
        )

        if cachedState.isActive {
            return EntitlementAccessResolution(
                state: cachedState,
                cacheMutation: .write(reconciled),
                shouldRetry: false
            )
        }

        return EntitlementAccessResolution(
            state: .inactive,
            cacheMutation: .write(reconciled),
            shouldRetry: true
        )
    }

    private func reconciledCache(
        liveRecords: [EntitlementRecord],
        existingCache: VerifiedEntitlementCache?,
        context: PurchaseEntitlementContext,
        policy: VerifiedEntitlementCachePolicy,
        service: any PurchaseServing,
        entitledProductIDs: Set<String>
    ) async -> ReconciledCacheResult {
        let date = now()
        let eligibleLiveRecords = liveRecords.filter {
            entitledProductIDs.contains($0.productID)
                && recordMatchesContext($0, context: context)
                && $0.revocationDate == nil
                && !$0.isUpgraded
                && $0.subscriptionState?.isExplicitlyInactive != true
                && ($0.productKind == .autoRenewable || $0.productKind == .nonConsumable)
        }

        var persisted = eligibleLiveRecords.map {
            PersistedEntitlementRecord($0, verifiedAt: date)
        }
        let liveProductIDs = Set(eligibleLiveRecords.map(\.productID))
        var hadUnavailableLookup = false
        var didVerifyAnyRecord = !eligibleLiveRecords.isEmpty

        if let existingCache, existingCache.matches(context) {
            for cachedRecord in existingCache.entitlements
            where entitledProductIDs.contains(cachedRecord.productID)
                && !liveProductIDs.contains(cachedRecord.productID) {
                switch await service.latestEntitlement(for: cachedRecord.productID) {
                case .verified(let record):
                    if let replacement = reconciledRecord(
                        latestRecord: record,
                        cachedRecord: cachedRecord,
                        existingCache: existingCache,
                        context: context,
                        policy: policy,
                        now: date
                    ) {
                        if replacement.verifiedAt == date {
                            didVerifyAnyRecord = true
                        }
                        persisted.append(replacement)
                    }
                case .notPurchased:
                    if cachedRecord.productKind == .nonConsumable,
                       cachedRecord.ownership == .purchased {
                        hadUnavailableLookup = true
                        persisted.append(cachedRecord)
                    }
                case .unavailable:
                    hadUnavailableLookup = true
                    if OfflineEntitlementResolver.cachedRecordIsStillUsable(
                        cachedRecord,
                        cache: existingCache,
                        policy: policy,
                        now: date
                    ) {
                        persisted.append(cachedRecord)
                    }
                }
            }
        } else if liveRecords.isEmpty {
            for productID in entitledProductIDs.sorted() {
                switch await service.latestEntitlement(for: productID) {
                case .verified(let record):
                    if let persistedRecord = freshReconciledRecord(
                        latestRecord: record,
                        context: context,
                        now: date
                    ) {
                        didVerifyAnyRecord = true
                        persisted.append(persistedRecord)
                    }
                case .notPurchased:
                    continue
                case .unavailable:
                    hadUnavailableLookup = true
                }
            }
        }

        guard !persisted.isEmpty else {
            return ReconciledCacheResult(
                cache: nil,
                hadUnavailableLookup: hadUnavailableLookup
            )
        }

        let uniquePersisted = Dictionary(
            persisted.map { ($0.productID, $0) },
            uniquingKeysWith: { _, newer in newer }
        ).values.sorted { $0.productID < $1.productID }

        if let existingCache, existingCache.matches(context) {
            return ReconciledCacheResult(
                cache: existingCache.replacingEntitlements(
                    uniquePersisted,
                    verifiedAt: didVerifyAnyRecord ? date : existingCache.verifiedAt,
                    observedAt: date
                ),
                hadUnavailableLookup: hadUnavailableLookup
            )
        }

        return ReconciledCacheResult(
            cache: VerifiedEntitlementCache(
                context: context,
                verifiedAt: date,
                entitlements: uniquePersisted
            ),
            hadUnavailableLookup: hadUnavailableLookup
        )
    }

    private func freshReconciledRecord(
        latestRecord: EntitlementRecord,
        context: PurchaseEntitlementContext,
        now: Date
    ) -> PersistedEntitlementRecord? {
        guard recordMatchesContext(latestRecord, context: context),
              latestRecord.revocationDate == nil,
              !latestRecord.isUpgraded
        else {
            return nil
        }

        switch latestRecord.productKind {
        case .nonConsumable:
            guard latestRecord.ownership == .purchased else {
                return nil
            }
            return PersistedEntitlementRecord(
                latestRecord,
                verifiedAt: now
            )

        case .autoRenewable:
            guard latestRecord.subscriptionState?.isExplicitlyInactive != true,
                  latestRecord.isActive(at: now)
            else {
                return nil
            }
            return PersistedEntitlementRecord(
                latestRecord,
                verifiedAt: now
            )

        case .unsupported, .unknown:
            return nil
        }
    }

    private func reconciledRecord(
        latestRecord: EntitlementRecord,
        cachedRecord: PersistedEntitlementRecord,
        existingCache: VerifiedEntitlementCache,
        context: PurchaseEntitlementContext,
        policy: VerifiedEntitlementCachePolicy,
        now: Date
    ) -> PersistedEntitlementRecord? {
        guard latestRecord.productID == cachedRecord.productID,
              recordMatchesContext(latestRecord, context: context),
              latestRecord.revocationDate == nil,
              !latestRecord.isUpgraded
        else {
            return nil
        }

        switch latestRecord.productKind {
        case .nonConsumable:
            if latestRecord.ownership == .purchased {
                return PersistedEntitlementRecord(
                    latestRecord,
                    verifiedAt: now
                )
            }
            return OfflineEntitlementResolver.cachedRecordIsStillUsable(
                cachedRecord,
                cache: existingCache,
                policy: policy,
                now: now
            ) ? cachedRecord : nil

        case .autoRenewable:
            guard latestRecord.subscriptionState?.isExplicitlyInactive != true,
                  latestRecord.isActive(at: now)
            else {
                return nil
            }
            return PersistedEntitlementRecord(
                latestRecord,
                verifiedAt: now
            )

        case .unsupported, .unknown:
            return nil
        }
    }

    private func recordMatchesContext(
        _ record: EntitlementRecord,
        context: PurchaseEntitlementContext
    ) -> Bool {
        if let appTransactionID = record.appTransactionID,
           appTransactionID != context.appTransactionID {
            return false
        }

        if record.environment != .unknown,
           record.environment != context.environment {
            return false
        }

        return true
    }

    private func persistVerifiedContext(
        _ context: PurchaseEntitlementContext
    ) async {
        guard let entitlementStore else { return }

        do {
            let identity = PersistedPurchaseIdentity(
                context: context,
                verifiedAt: now()
            )
            let data = try JSONEncoder().encode(identity)
            try await entitlementStore.set(
                data,
                for: context.identityStorageAccount
            )
        } catch VerifiedEntitlementStoreError.keychainError(let status) {
            Self.logger.warning(
                "Verified StoreKit account identity could not be persisted (OSStatus \(status, privacy: .public)); live entitlement state is unchanged."
            )
        } catch {
            Self.logger.warning(
                "Verified StoreKit account identity could not be persisted; live entitlement state is unchanged."
            )
        }
    }

    private func loadLastVerifiedContext() async -> PurchaseEntitlementContext? {
        guard let entitlementStore,
              let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty
        else {
            return nil
        }

        #if DEBUG
        let environments: [PurchaseStoreEnvironment] = [
            .xcode,
            .sandbox,
            .production,
        ]
        #else
        let environments: [PurchaseStoreEnvironment] = [.production]
        #endif

        do {
            var identities: [PersistedPurchaseIdentity] = []
            for environment in environments {
                let account = PurchaseEntitlementContext.identityStorageAccount(
                    bundleID: bundleID,
                    environment: environment
                )
                guard let data = try await entitlementStore.data(for: account),
                      let identity = try? JSONDecoder().decode(
                          PersistedPurchaseIdentity.self,
                          from: data
                      ),
                      identity.isValid(forBundleID: bundleID),
                      identity.environment == environment
                else {
                    continue
                }
                identities.append(identity)
            }

            return identities.max(by: { $0.verifiedAt < $1.verifiedAt })?.context
        } catch VerifiedEntitlementStoreError.keychainError(let status) {
            Self.logger.warning(
                "Last verified StoreKit account identity could not be read (OSStatus \(status, privacy: .public)); live StoreKit verification remains authoritative."
            )
            return nil
        } catch {
            Self.logger.warning(
                "Last verified StoreKit account identity could not be read; live StoreKit verification remains authoritative."
            )
            return nil
        }
    }

    private var shouldUseVerifiedCacheForCurrentService: Bool {
        #if DEBUG
        if service is SimulatedPurchaseService {
            return false
        }
        #endif
        return true
    }

    private static func context(
        from records: [EntitlementRecord]
    ) -> PurchaseEntitlementContext? {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return nil
        }
        let identified = records.compactMap { record -> PurchaseEntitlementContext? in
            guard let appTransactionID = record.appTransactionID,
                  record.environment != .unknown
            else {
                return nil
            }

            return PurchaseEntitlementContext(
                bundleID: bundleID,
                environment: record.environment,
                appTransactionID: appTransactionID
            )
        }

        guard let first = identified.first,
              identified.allSatisfy({
                  $0.appTransactionID == first.appTransactionID
                      && $0.environment == first.environment
              })
        else {
            return nil
        }

        return first
    }

    private func loadVerifiedCache(
        context: PurchaseEntitlementContext
    ) async -> VerifiedEntitlementCache? {
        guard let entitlementStore else { return nil }

        do {
            guard let data = try await entitlementStore.data(
                for: context.storageAccount
            ) else {
                return nil
            }
            let cache = try JSONDecoder().decode(
                VerifiedEntitlementCache.self,
                from: data
            )
            guard cache.matches(context) else {
                return nil
            }
            return cache
        } catch VerifiedEntitlementStoreError.keychainError(let status) {
            Self.logger.warning(
                "Verified entitlement cache could not be read (OSStatus \(status, privacy: .public)); live StoreKit verification remains authoritative."
            )
            return nil
        } catch {
            Self.logger.warning(
                "Verified entitlement cache could not be read; live StoreKit verification remains authoritative."
            )
            return nil
        }
    }

    private func applyCacheMutation(
        _ mutation: EntitlementCacheMutation,
        context: PurchaseEntitlementContext
    ) async {
        guard let entitlementStore else {
            return
        }

        do {
            switch mutation {
            case .none:
                break

            case .write(let cache):
                let data = try JSONEncoder().encode(cache)
                try await entitlementStore.set(
                    data,
                    for: context.storageAccount
                )

            case .remove:
                try await entitlementStore.removeData(
                    for: context.storageAccount
                )
            }
        } catch VerifiedEntitlementStoreError.keychainError(let status) {
            Self.logger.warning(
                "Verified entitlement cache could not be updated (OSStatus \(status, privacy: .public)); live StoreKit state is unchanged."
            )
        } catch {
            Self.logger.warning(
                "Verified entitlement cache could not be updated; live StoreKit state is unchanged."
            )
        }
    }

    private func updateEntitlementRetry(shouldRetry: Bool) {
        entitlementRetryNeeded = shouldRetry

        guard shouldRetry else {
            entitlementRetryTask?.cancel()
            entitlementRetryTask = nil
            return
        }

        guard entitlementRetryTask == nil else {
            return
        }

        startEntitlementRetry()
    }

    private func startEntitlementRetry() {
        let generation = serviceGeneration
        let delays = entitlementRetryDelays
        let interval = entitlementRetryInterval

        entitlementRetryTask = Task { [weak self] in
            for delay in delays {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }

                guard !Task.isCancelled,
                      let self,
                      generation == self.serviceGeneration,
                      self.entitlementRetryNeeded
                else {
                    return
                }

                await self.refreshEntitlements()
            }

            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }

                guard !Task.isCancelled,
                      let self,
                      generation == self.serviceGeneration,
                      self.entitlementRetryNeeded
                else {
                    return
                }

                await self.refreshEntitlements()
            }
        }
    }

    private static func liveAccessState(
        from entitlementState: EntitlementState
    ) -> PurchaseAccessState {
        switch entitlementState {
        case .checking, .inactive:
            return .inactive
        case .active(let snapshot):
            return .active(source: .storeKit, snapshot: snapshot)
        }
    }

    private func waitForEntitlementRefresh(
        atLeast generation: Int
    ) async -> [EntitlementRecord] {
        if completedEntitlementRefreshGeneration >= generation {
            return latestEntitlementRecords
        }

        return await withCheckedContinuation { continuation in
            entitlementRefreshWaiters[generation, default: []].append(continuation)
        }
    }

    private func completeEntitlementRefresh(
        generation: Int,
        records: [EntitlementRecord]
    ) {
        completedEntitlementRefreshGeneration = max(
            completedEntitlementRefreshGeneration,
            generation
        )
        latestEntitlementRecords = records

        let completedWaiterGenerations = entitlementRefreshWaiters.keys.filter {
            $0 <= completedEntitlementRefreshGeneration
        }
        for waiterGeneration in completedWaiterGenerations {
            let continuations = entitlementRefreshWaiters.removeValue(
                forKey: waiterGeneration
            ) ?? []
            for continuation in continuations {
                continuation.resume(returning: records)
            }
        }
    }

    private func cancelEntitlementRefreshWaiters() {
        let continuations = entitlementRefreshWaiters.values.flatMap { $0 }
        entitlementRefreshWaiters.removeAll()
        latestEntitlementRecords = []
        for continuation in continuations {
            continuation.resume(returning: [])
        }
    }

    /// Attempts a purchase and returns the actual StoreKit/simulator outcome.
    /// Failures are exposed through ``activity`` and return `nil`.
    @discardableResult
    public func purchase(_ product: StoreProduct) async -> PurchaseOutcome? {
        guard !isBusy, !isPurchasePending else {
            return nil
        }

        guard activeConfiguration.productIDs.contains(product.id),
              (self.product(withID: product.id) ?? product).isSupportedProProduct
        else {
            activity = .failed(.productUnavailable)
            return nil
        }

        let generation = serviceGeneration
        let service = service
        activity = .purchasing(productID: product.id)

        do {
            let outcome = try await service.purchase(productID: product.id)
            guard generation == serviceGeneration else { return nil }

            switch outcome {
            case .success:
                await refreshEntitlements()
                guard generation == serviceGeneration else { return nil }
                activity = .idle
            case .pending:
                activity = .pending(productID: product.id)
            case .userCancelled:
                activity = .idle
            }
            return outcome
        } catch {
            guard generation == serviceGeneration else { return nil }
            activity = .failed(Self.mapFailure(error))
            return nil
        }
    }

    /// Restores purchases by syncing with the App Store and re-evaluating entitlements.
    /// Concurrent restore calls coalesce into the in-flight attempt. A restore never starts
    /// while a purchase is already running.
    @discardableResult
    public func restorePurchases(timeout: Duration? = nil) async -> RestoreOutcome {
        if let restoreTask {
            return await restoreTask.value
        }
        guard !isPurchasing, !isPurchasePending else {
            return .failed(.operationInProgress)
        }

        restoreGeneration += 1
        let generation = restoreGeneration
        let capturedServiceGeneration = serviceGeneration
        activity = .restoring

        let task = Task { [weak self] () -> RestoreOutcome in
            guard let self else { return .nothingToRestore }
            return await self.performRestore(
                timeout: timeout,
                generation: generation,
                serviceGeneration: capturedServiceGeneration
            )
        }
        restoreTask = task

        defer {
            if restoreGeneration == generation {
                restoreTask = nil
            }
        }
        return await task.value
    }

    /// Stops waiting on the in-flight restore without disturbing an unrelated purchase.
    public func cancelRestore() {
        guard restoreTask != nil || isRestoring else { return }

        restoreGeneration += 1
        restoreTask?.cancel()
        restoreTask = nil
        if isRestoring {
            activity = .idle
        }
    }

    private func performRestore(
        timeout: Duration?,
        generation: Int,
        serviceGeneration: Int
    ) async -> RestoreOutcome {
        do {
            try await runSyncOperation(timeout: timeout)
            guard restoreGeneration == generation,
                  self.serviceGeneration == serviceGeneration
            else {
                return .failed(.userCancelled)
            }

            let records = await refreshEntitlementsWithRecords()
            guard restoreGeneration == generation,
                  self.serviceGeneration == serviceGeneration
            else {
                return .failed(.userCancelled)
            }

            Self.logRestoreDiagnostics(
                records,
                entitledProductIDs: activeConfiguration.entitledProductIDs
            )

            activity = .idle
            return hasPro ? .restored : .nothingToRestore
        } catch {
            guard restoreGeneration == generation,
                  self.serviceGeneration == serviceGeneration
            else {
                return .failed(.userCancelled)
            }

            let failure = Self.mapFailure(error)
            activity = failure.code == .userCancelled ? .idle : .failed(failure)
            return .failed(failure)
        }
    }

    private func runSyncOperation(timeout: Duration?) async throws {
        let service = service
        guard let timeout else {
            try await service.sync()
            return
        }

        let gate = RestoreGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                gate.activate(continuation)

                let syncTask = Task { [service, gate] in
                    do {
                        try await service.sync()
                        gate.resumeReturning()
                    } catch {
                        gate.resumeThrowing(error)
                    }
                }
                gate.attachSyncTask(syncTask)

                let timeoutTask = Task { [gate] in
                    do {
                        try await Task.sleep(for: timeout)
                        gate.resumeThrowing(PurchaseFailure.timeout)
                    } catch {
                        return
                    }
                }
                gate.attachTimeoutTask(timeoutTask)
            }
        } onCancel: {
            Task { @MainActor [gate] in
                gate.cancel()
            }
        }
    }

    @MainActor
    private final class RestoreGate {
        private var continuation: CheckedContinuation<Void, Error>?
        private var syncTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?
        private var didFinish = false
        private var didCancel = false

        func activate(_ continuation: CheckedContinuation<Void, Error>) {
            if didCancel {
                didFinish = true
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
        }

        func attachSyncTask(_ task: Task<Void, Never>) {
            guard !didFinish else {
                task.cancel()
                return
            }
            syncTask = task
        }

        func attachTimeoutTask(_ task: Task<Void, Never>) {
            guard !didFinish else {
                task.cancel()
                return
            }
            timeoutTask = task
        }

        func cancel() {
            didCancel = true
            finish { $0.resume(throwing: CancellationError()) }
        }

        func resumeReturning() {
            finish { $0.resume(returning: ()) }
        }

        func resumeThrowing(_ error: Error) {
            finish { $0.resume(throwing: error) }
        }

        private func finish(_ resume: (CheckedContinuation<Void, Error>) -> Void) {
            guard !didFinish else { return }
            syncTask?.cancel()
            syncTask = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            guard let continuation else { return }
            didFinish = true
            self.continuation = nil
            resume(continuation)
        }
    }

    private static func logRestoreDiagnostics(
        _ records: [EntitlementRecord],
        entitledProductIDs: Set<String>
    ) {
        #if DEBUG
        let returnedProductIDs = Set(records.map(\.productID))
        let matchedIDs = returnedProductIDs.intersection(entitledProductIDs)

        if matchedIDs.isEmpty, !returnedProductIDs.isEmpty {
            let returnedList = returnedProductIDs.sorted().joined(separator: ", ")
            let configuredList = entitledProductIDs.sorted().joined(separator: ", ")
            logger.fault("""
            Restore found transactions for [\(returnedList, privacy: .public)] but none match \
            the configured entitlement products [\(configuredList, privacy: .public)].
            """)
        } else if matchedIDs.count < returnedProductIDs.count {
            let unmatchedList = returnedProductIDs
                .subtracting(entitledProductIDs)
                .sorted()
                .joined(separator: ", ")
            logger.notice("""
            Restore matched \(matchedIDs.count) of \(returnedProductIDs.count) transaction(s), \
            ignoring [\(unmatchedList, privacy: .public)].
            """)
        }
        #endif
    }

    public func clearActivity() {
        guard case .failed = activity else {
            return
        }
        activity = .idle
    }

    #if DEBUG
    /// Switches this manager between live StoreKit and the in-process simulator.
    /// Switching is ignored while a purchase or restore is in progress.
    public func setSimulatedPurchasesEnabled(_ enabled: Bool) async {
        guard !isBusy, isUsingSimulatedPurchases != enabled else {
            return
        }

        invalidateServiceOperations()
        service = PurchaseServiceFactory.make(
            mode: enabled ? .simulated : .live,
            simulatedProducts: simulatedProducts,
            simulatedPersistenceKey: simulatedPersistenceKey,
            simulatedOperationDelay: simulatedOperationDelay
        )
        resetObservableStateForServiceChange()
        await prepare()
    }

    /// Replaces the Debug simulator's catalog without changing the live StoreKit configuration.
    ///
    /// Disabled products may remain in the simulator catalog; only `configuration.productIDs`
    /// are loaded by simulated purchase surfaces. Active simulator edits preserve current
    /// entitlement and failure injection for products that still exist.
    public func configureSimulatedCatalog(
        configuration: PurchaseConfiguration,
        products: [StoreProduct]
    ) async {
        guard !isBusy else { return }

        simulatedConfiguration = configuration
        simulatedProducts = products

        guard let simulatedService = service as? SimulatedPurchaseService else {
            return
        }

        invalidateServiceOperations()
        simulatedService.replaceProducts(products)
        resetObservableStateForServiceChange()
        await prepare()
    }

    /// Restores the app-supplied Debug simulator catalog and configuration.
    public func restoreSimulatedCatalogDefaults() async {
        await configureSimulatedCatalog(
            configuration: defaultSimulatedConfiguration,
            products: defaultSimulatedProducts
        )
    }

    /// Sets the simulated outcome for a product's future purchase attempts.
    public func setSimulatedPurchaseResult(
        _ result: SimulatedPurchaseResult,
        for productID: String
    ) {
        (service as? SimulatedPurchaseService)?.setPurchaseResult(result, for: productID)
    }

    /// Sets the simulated entitlement directly and refreshes observable entitlement state.
    public func setSimulatedPurchasedProductIDs(_ productIDs: Set<String>) async {
        guard !isBusy, let simulatedService = service as? SimulatedPurchaseService else {
            return
        }
        simulatedService.setPurchasedProductIDs(productIDs)
        await refreshEntitlements()
    }

    /// Injects or clears product-catalog loading failure and immediately reloads the catalog.
    public func setSimulatedProductLoadingFailure(_ failure: PurchaseFailure?) async {
        guard !isBusy, let simulatedService = service as? SimulatedPurchaseService else {
            return
        }
        simulatedService.setProductLoadingFailure(failure)
        await loadProducts(force: true)
    }

    /// Injects or clears restore failure for future simulated restore attempts.
    public func setSimulatedRestoreFailure(_ failure: PurchaseFailure?) {
        guard !isBusy else { return }
        (service as? SimulatedPurchaseService)?.setSyncFailure(failure)
    }

    /// Updates artificial latency for subsequent simulated StoreKit operations.
    public func setSimulatedOperationDelay(_ delay: Duration) {
        guard !isBusy else { return }
        simulatedOperationDelay = delay
        (service as? SimulatedPurchaseService)?.setOperationDelay(delay)
    }

    /// Clears purchase, catalog, and restore failure injection while keeping entitlement state.
    public func resetSimulatedFailures() async {
        guard !isBusy, let simulatedService = service as? SimulatedPurchaseService else {
            return
        }
        simulatedService.resetFailures()
        activity = .idle
        await loadProducts(force: true)
    }

    /// Clears simulator state and refreshes the observable entitlement and product state.
    public func resetSimulatedPurchases() async {
        guard !isBusy, let simulatedService = service as? SimulatedPurchaseService else {
            return
        }

        simulatedService.reset()
        activity = .idle
        await refreshEntitlements()
        await loadProducts(force: true)
    }
    #endif

    var activeConfiguration: PurchaseConfiguration {
        #if DEBUG
        if service is SimulatedPurchaseService {
            return simulatedConfiguration
        }
        #endif
        return configuration
    }

    private func invalidateServiceOperations() {
        serviceGeneration &+= 1
        updateTask?.cancel()
        updateTask = nil
        subscriptionStatusUpdateTask?.cancel()
        subscriptionStatusUpdateTask = nil
        entitlementRetryTask?.cancel()
        entitlementRetryTask = nil
        entitlementRetryNeeded = false
        cancelEntitlementRefreshWaiters()
    }

    private func resetObservableStateForServiceChange() {
        hasPrepared = false
        products = []
        productLoadingState = .idle
        entitlementState = .checking
        accessState = .inactive
        activity = .idle
        entitlementContext = nil
    }

    private func startObservingTransactions() {
        updateTask?.cancel()
        let generation = serviceGeneration
        let service = service
        let entitlementProductIDs = activeConfiguration.entitledProductIDs
        let updates = service.entitlementUpdates(for: entitlementProductIDs)

        updateTask = Task { [weak self] in
            for await updatedProductID in updates {
                guard !Task.isCancelled else {
                    return
                }
                guard let self, generation == self.serviceGeneration else {
                    return
                }
                await self.refreshEntitlements()
                guard generation == self.serviceGeneration else { return }
                if case .pending(let pendingProductID) = self.activity,
                   pendingProductID == updatedProductID {
                    self.activity = .idle
                }
            }
        }
    }

    private func startObservingSubscriptionStatus() {
        subscriptionStatusUpdateTask?.cancel()
        let generation = serviceGeneration
        let service = service
        let entitlementProductIDs = activeConfiguration.entitledProductIDs
        let updates = service.subscriptionStatusUpdates(for: entitlementProductIDs)

        subscriptionStatusUpdateTask = Task { [weak self] in
            for await _ in updates {
                guard !Task.isCancelled else {
                    return
                }
                guard let self, generation == self.serviceGeneration else {
                    return
                }
                await self.refreshEntitlements()
            }
        }
    }

    private static func mapFailure(_ error: Error) -> PurchaseFailure {
        if let failure = error as? PurchaseFailure {
            return failure
        }

        if error is CancellationError {
            return .userCancelled
        }

        if let storeKitError = error as? StoreKitError {
            switch storeKitError {
            case .networkError:
                return PurchaseFailure(
                    code: .networkUnavailable,
                    message: "Check your internet connection and try again."
                )
            case .notAvailableInStorefront:
                return PurchaseFailure(
                    code: .storefrontUnavailable,
                    message: "This purchase is not available in your App Store region."
                )
            case .notEntitled:
                return PurchaseFailure(
                    code: .notEntitled,
                    message: "This Apple ID is not entitled to the purchase."
                )
            case .unsupported:
                return PurchaseFailure(
                    code: .system,
                    message: "This purchase is not supported on this Mac."
                )
            case .systemError:
                return PurchaseFailure(
                    code: .system,
                    message: "The App Store could not complete the request. Please try again."
                )
            case .userCancelled:
                return .userCancelled
            case .unknown:
                return .unknown
            @unknown default:
                return .unknown
            }
        }

        if let purchaseError = error as? Product.PurchaseError {
            switch purchaseError {
            case .productUnavailable:
                return .productUnavailable
            case .purchaseNotAllowed:
                return PurchaseFailure(
                    code: .purchaseNotAllowed,
                    message: "Purchases are restricted on this Mac."
                )
            case .ineligibleForOffer:
                return PurchaseFailure(
                    code: .productUnavailable,
                    message: "This offer is not available for this Apple ID."
                )
            case .invalidOfferIdentifier,
                 .invalidOfferPrice,
                 .invalidOfferSignature,
                 .invalidQuantity,
                 .missingOfferParameters:
                return PurchaseFailure(
                    code: .productUnavailable,
                    message: "The selected offer could not be applied."
                )
            @unknown default:
                return .unknown
            }
        }

        return .unknown
    }
}
