//
//  StoreKitEntitlements.swift
//  WhispererIOS
//
//  StoreKit 2 implementation of `EntitlementService` (spec §9). Mirrors the Mac
//  `StoreManager` patterns without importing it (that one is coupled to the Mac
//  AppState). Products that do not exist in App Store Connect are simply absent:
//  only `com.ivy.whisperer.pro` is guaranteed; the iOS subscriptions are optional.
//
//  Never logs receipts, transaction ids or anything about the user's content.
//

import Foundation
import StoreKit

/// The result of reading the current entitlements. `unavailable` means the read could not
/// complete (offline / StoreKit error), so the cache and offline grace may apply.
nonisolated enum EntitlementRead: Sendable {
    case completed([CachedEntitlement])
    case unavailable
}

/// Retry hook for the paywall (the UI casts `EntitlementService` to this).
@MainActor protocol ProductReloading {
    func reloadProducts() async
}

@MainActor
final class StoreKitEntitlements: EntitlementService, ProductReloading {
    private let state: EntitlementState
    private let cache: EntitlementCache
    private let meter: FreeTierMeter
    private let now: () -> Date
    private var storeProducts: [String: Product] = [:]
    private var revoked: Set<String> = []
    private var updatesTask: Task<Void, Never>?
    private var started = false
    private var productLoad: Task<Void, Never>?
    private let fetchProducts: ([String]) async throws -> [Product]
    private let readEntitlements: (() async -> EntitlementRead)?
    private let syncStore: () async throws -> Void

    init(state: EntitlementState, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         fetchProducts: @escaping ([String]) async throws -> [Product] = { try await Product.products(for: $0) },
         readEntitlements: (() async -> EntitlementRead)? = nil,
         syncStore: @escaping () async throws -> Void = { try await AppStore.sync() }) {
        self.state = state
        self.fetchProducts = fetchProducts
        self.readEntitlements = readEntitlements
        self.syncStore = syncStore
        self.cache = EntitlementCache(defaults: defaults)
        self.meter = FreeTierMeter(defaults: defaults)
        self.now = now
        // Publish the cached view immediately so a cold, offline launch is correct.
        applyResolved(EntitlementCache.resolve(live: nil, cached: cache.load(), revokedProductIDs: [], now: now()))
    }

    // MARK: EntitlementService

    func start() async {
        guard !started else { return }
        started = true
        listenForTransactions()
        await reloadProducts()
        await refreshEntitlements()
    }

    /// Idempotent and single-flight: concurrent callers share one load; a failed load can be retried.
    func reloadProducts() async {
        if let productLoad { await productLoad.value; return }
        let task = Task<Void, Never> { [weak self] in if let self { await self.loadProducts() } }
        productLoad = task
        await task.value
        productLoad = nil
    }

    func purchase(_ productID: String) async {
        guard let product = storeProducts[productID] else {
            state.purchaseStatus = .failed(String(localized: "This purchase isn't available right now. Check your connection and try again."))
            Logger.warning("Purchase requested for unavailable product", subsystem: .ui)
            return
        }
        state.purchaseStatus = .purchasing
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    await refreshEntitlements()
                    state.purchaseStatus = state.isPro ? .succeeded : .failed(String(localized: "The purchase completed but could not be confirmed. Try Restore purchases."))
                    Logger.info("Purchase verified", subsystem: .ui)
                case .unverified(_, let error):
                    state.purchaseStatus = .failed(String(localized: "The App Store could not verify this purchase. You were not charged twice; try Restore purchases."))
                    Logger.warning("Purchase unverified: \(type(of: error))", subsystem: .ui)
                }
            case .pending:
                // Ask to Buy / SCA. Delivered later through Transaction.updates.
                state.purchaseStatus = .pending
                Logger.info("Purchase pending approval", subsystem: .ui)
            case .userCancelled:
                state.purchaseStatus = .idle
            @unknown default:
                state.purchaseStatus = .idle
            }
        } catch {
            state.purchaseStatus = .failed(String(localized: "The purchase didn't go through. Please try again."))
            Logger.warning("Purchase failed: \(type(of: error))", subsystem: .ui)
        }
    }

    func restore() async {
        state.purchaseStatus = .purchasing
        var syncFailed = false
        do {
            try await syncStore()
        } catch {
            syncFailed = true
            Logger.warning("AppStore.sync failed: \(type(of: error))", subsystem: .ui)
        }
        await refreshEntitlements()
        if state.isPro {
            state.purchaseStatus = .succeeded
        } else if syncFailed {
            state.purchaseStatus = .failed(String(localized: "Couldn't reach the App Store. Check your connection and try again."))
        } else {
            state.purchaseStatus = .failed(String(localized: "No purchases to restore"))
        }
    }

    func canTranscribe(seconds: TimeInterval) -> Bool {
        meter.canTranscribe(seconds: seconds, isPro: state.isPro)
    }

    func recordTranscribed(seconds: TimeInterval) {
        meter.record(seconds: seconds, isPro: state.isPro)
        state.freeSecondsRemaining = meter.remainingSeconds
    }

    // MARK: Products

    private func loadProducts() async {
        do {
            let products = try await fetchProducts(StoreProductID.all)
            storeProducts = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
            var mapped: [EntitlementState.Product] = []
            for id in StoreProductID.all {
                guard let product = storeProducts[id] else { continue }
                mapped.append(await Self.describe(product))
            }
            state.products = mapped
            state.productsFailed = false
            state.productsLoaded = true
            Logger.info("Loaded \(mapped.count) of \(StoreProductID.all.count) products", subsystem: .ui)
        } catch {
            state.productsFailed = true
            state.productsLoaded = true
            Logger.warning("Product load failed: \(type(of: error))", subsystem: .ui)
        }
    }

    private static func describe(_ product: Product) async -> EntitlementState.Product {
        guard let subscription = product.subscription else {
            return .init(id: product.id, displayName: product.displayName, displayPrice: product.displayPrice,
                         detail: String(localized: "One-time purchase. Unlocks Whisperer Pro on iPhone, iPad and Mac with the same Apple Account."),
                         isSubscription: false, introOffer: nil)
        }
        let priceLine = Self.priceLine(product.displayPrice, subscription.subscriptionPeriod)
        var intro: String?
        if let offer = subscription.introductoryOffer, await subscription.isEligibleForIntroOffer {
            let offerPeriod = periodText(offer.period, count: offer.periodCount)
            switch offer.paymentMode {
            case .freeTrial:
                intro = String(localized: "\(offerPeriod) free, then \(priceLine).")
            default:
                intro = String(localized: "\(offer.displayPrice) for \(offerPeriod), then \(priceLine).")
            }
        }
        let detail = String(localized: "\(priceLine). Renews automatically until canceled. Cancel anytime in Settings at least 24 hours before the renewal date.")
        return .init(id: product.id, displayName: product.displayName, displayPrice: product.displayPrice,
                     detail: detail, isSubscription: true, introOffer: intro)
    }

    /// A localized length such as "1 week" or "3 months" (the system formatter owns plural rules).
    nonisolated static func periodText(_ period: Product.SubscriptionPeriod, count: Int = 1) -> String {
        let value = period.value * max(1, count)
        var components = DateComponents()
        switch period.unit {
        case .day: if value == 7 { components.weekOfMonth = 1 } else { components.day = value }
        case .week: components.weekOfMonth = value
        case .month: components.month = value
        case .year: components.year = value
        @unknown default: components.day = value
        }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.day, .weekOfMonth, .month, .year]
        return formatter.string(from: components) ?? "\(value)"
    }

    /// "$4.99 per month" / "$12.99 every 3 months", fully localized (no string concatenation).
    nonisolated static func priceLine(_ price: String, _ period: Product.SubscriptionPeriod) -> String {
        let value = period.value
        switch period.unit {
        case .day: return value == 7 ? String(localized: "\(price) per week") : (value == 1 ? String(localized: "\(price) per day") : String(localized: "\(price) every \(value) days"))
        case .week: return value == 1 ? String(localized: "\(price) per week") : String(localized: "\(price) every \(value) weeks")
        case .month: return value == 1 ? String(localized: "\(price) per month") : String(localized: "\(price) every \(value) months")
        case .year: return value == 1 ? String(localized: "\(price) per year") : String(localized: "\(price) every \(value) years")
        @unknown default: return price
        }
    }

    // MARK: Entitlements

    private func listenForTransactions() {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                guard let self else { return }
                if case .verified(let transaction) = update {
                    if transaction.revocationDate != nil {
                        self.revoked.insert(transaction.productID)
                        Logger.info("Entitlement revoked", subsystem: .ui)
                    } else {
                        self.revoked.remove(transaction.productID)
                    }
                    await transaction.finish()
                    if self.state.purchaseStatus == .pending { self.state.purchaseStatus = .succeeded }
                }
                await self.refreshEntitlements()
            }
        }
    }

    func refreshEntitlements() async {
        let read: EntitlementRead
        if let readEntitlements { read = await readEntitlements() } else { read = await Self.readStoreKit(now: now()) }
        var best: CachedEntitlement?
        var completed = false
        if case .completed(let entitlements) = read {
            completed = true
            for candidate in entitlements {
                // Prefer the lifetime unlock, then the later-expiring subscription.
                if best == nil || !candidate.isSubscription
                    || (best!.isSubscription && (candidate.expiration ?? .distantPast) > (best!.expiration ?? .distantPast)) {
                    best = candidate
                }
            }
        }
        if best == nil, !completed, readEntitlements == nil, let cached = cache.load(),
           let latest = await Transaction.latest(for: cached.productID),
           case .verified(let transaction) = latest, transaction.revocationDate != nil {
            revoked.insert(cached.productID)
        }
        applyResolved(EntitlementCache.resolve(live: best, cached: cache.load(), revokedProductIDs: revoked,
                                               now: now(), readCompleted: completed))
    }

    private static func readStoreKit(now: Date) async -> EntitlementRead {
        var found: [CachedEntitlement] = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  StoreProductID.all.contains(transaction.productID),
                  transaction.revocationDate == nil, !transaction.isUpgraded else { continue }
            found.append(CachedEntitlement(productID: transaction.productID,
                                           expiration: transaction.expirationDate, lastVerified: Date()))
        }
        // A cancelled iteration is not a real answer.
        return Task.isCancelled ? .unavailable : .completed(found)
    }

    private func applyResolved(_ entitlement: CachedEntitlement?) {
        if let entitlement { cache.save(entitlement) } else { cache.clear() }
        state.isPro = entitlement != nil
        state.lastVerified = entitlement?.lastVerified
        state.freeSecondsRemaining = meter.remainingSeconds
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
