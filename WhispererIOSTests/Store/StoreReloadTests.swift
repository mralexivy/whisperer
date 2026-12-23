//
//  StoreReloadTests.swift
//  WhispererIOSTests
//
//  Product retry, restore outcome and authoritative-entitlement behavior of StoreKitEntitlements.
//

import Foundation
import StoreKit
import Testing
@testable import WhispererIOS

private func freshDefaults() -> UserDefaults {
    let name = "StoreReloadTests.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
}

private struct Offline: Error {}

@MainActor
private final class Box { var failures = 0; var calls = 0; var read: EntitlementRead = .completed([]); var syncThrows = false }

@MainActor
private func make(_ box: Box, defaults: UserDefaults = freshDefaults(), now: Date = Date(timeIntervalSince1970: 1_800_000_000))
    -> (StoreKitEntitlements, EntitlementState) {
    let state = EntitlementState()
    let service = StoreKitEntitlements(
        state: state, defaults: defaults, now: { now },
        fetchProducts: { _ in
            await MainActor.run { box.calls += 1 }
            try await Task.sleep(for: .milliseconds(50))
            if await MainActor.run(body: { box.failures > 0 }) {
                await MainActor.run { box.failures -= 1 }
                throw Offline()
            }
            return []
        },
        readEntitlements: { await MainActor.run { box.read } },
        syncStore: { if await MainActor.run(body: { box.syncThrows }) { throw Offline() } })
    keep.append(service); keep.append(state)
    return (service, state)
}
@MainActor private var keep: [AnyObject] = []

@Suite @MainActor struct StoreReloadTests {
    @Test func failedLoadCanBeRetried() async {
        let box = Box(); box.failures = 1
        let (service, state) = make(box)
        await service.reloadProducts()
        #expect(state.productsFailed && state.productsLoaded)
        await service.reloadProducts()
        #expect(!state.productsFailed && state.productsLoaded)
        #expect(box.calls == 2)
    }

    @Test func startDoesNotBlockALaterRetry() async {
        let box = Box(); box.failures = 1
        let (service, state) = make(box)
        await service.start()
        #expect(state.productsFailed)
        await service.start()
        await service.reloadProducts()
        #expect(!state.productsFailed)
    }

    @Test func concurrentReloadsAreSingleFlight() async {
        let box = Box()
        let (service, _) = make(box)
        async let a: Void = service.reloadProducts()
        async let b: Void = service.reloadProducts()
        async let c: Void = service.reloadProducts()
        _ = await (a, b, c)
        #expect(box.calls == 1)
    }

    @Test func restoreWithNothingShowsAMessage() async {
        let box = Box()
        let (service, state) = make(box)
        await service.restore()
        #expect(state.purchaseStatus == .failed(String(localized: "No purchases to restore")))
    }

    @Test func restoreOfflineSaysSo() async {
        let box = Box(); box.syncThrows = true
        let (service, state) = make(box)
        await service.restore()
        if case .failed(let message) = state.purchaseStatus { #expect(message != String(localized: "No purchases to restore")) }
        else { Issue.record("expected failure") }
    }

    @Test func restoreSucceedsWhenEntitled() async {
        let box = Box()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        box.read = .completed([CachedEntitlement(productID: StoreProductID.lifetime, expiration: nil, lastVerified: t)])
        let (service, state) = make(box)
        await service.restore()
        #expect(state.isPro && state.purchaseStatus == .succeeded)
    }

    @Test func emptyCompletedReadClearsCachedLifetime() async {
        let defaults = freshDefaults()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        EntitlementCache(defaults: defaults).save(CachedEntitlement(productID: StoreProductID.lifetime, expiration: nil, lastVerified: t))
        let box = Box()
        let (service, state) = make(box, defaults: defaults, now: t)
        #expect(state.isPro) // cold launch from cache
        await service.refreshEntitlements()
        #expect(!state.isPro)
        #expect(EntitlementCache(defaults: defaults).load() == nil)
    }

    @Test func emptyCompletedReadClearsSubscriptionWithinGrace() async {
        let defaults = freshDefaults()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        EntitlementCache(defaults: defaults).save(CachedEntitlement(productID: StoreProductID.monthly, expiration: t.addingTimeInterval(-86_400), lastVerified: t.addingTimeInterval(-86_400)))
        let box = Box()
        let (service, state) = make(box, defaults: defaults, now: t)
        #expect(state.isPro) // grace at launch
        await service.refreshEntitlements()
        #expect(!state.isPro)
    }

    @Test func unavailableReadKeepsCacheAndGrace() async {
        let defaults = freshDefaults()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        EntitlementCache(defaults: defaults).save(CachedEntitlement(productID: StoreProductID.lifetime, expiration: nil, lastVerified: t))
        let box = Box(); box.read = .unavailable
        let (service, state) = make(box, defaults: defaults, now: t)
        await service.refreshEntitlements()
        #expect(state.isPro)
    }

    @Test func resolveIsAuthoritativeWhenReadCompleted() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let cached = CachedEntitlement(productID: StoreProductID.lifetime, expiration: nil, lastVerified: t)
        #expect(EntitlementCache.resolve(live: nil, cached: cached, revokedProductIDs: [], now: t, readCompleted: true) == nil)
        #expect(EntitlementCache.resolve(live: nil, cached: cached, revokedProductIDs: [], now: t, readCompleted: false) == cached)
    }
}
