//
//  EntitlementPolicyTests.swift
//  WhispererIOSTests
//
//  Free-tier accounting and the entitlement cache / offline-grace rules, with an
//  injected clock and an isolated UserDefaults suite.
//

import Foundation
import Testing
@testable import WhispererIOS

private func isolatedDefaults() -> UserDefaults {
    let name = "EntitlementPolicyTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@Suite struct FreeTierMeterTests {
    @Test func startsWithThirtyMinutes() {
        let meter = FreeTierMeter(defaults: isolatedDefaults())
        #expect(meter.remainingSeconds == 30 * 60)
        #expect(meter.canTranscribe(seconds: 30 * 60, isPro: false))
        #expect(!meter.canTranscribe(seconds: 30 * 60 + 1, isPro: false))
    }

    @Test func recordsUsageAndBlocksWhenTheJobDoesNotFit() {
        let meter = FreeTierMeter(defaults: isolatedDefaults())
        meter.record(seconds: 20 * 60, isPro: false)
        #expect(meter.remainingSeconds == 10 * 60)
        #expect(meter.canTranscribe(seconds: 10 * 60, isPro: false))
        #expect(!meter.canTranscribe(seconds: 11 * 60, isPro: false))
        meter.record(seconds: 15 * 60, isPro: false)
        #expect(meter.remainingSeconds == 0)
        #expect(meter.usedSeconds == 30 * 60)
        #expect(!meter.canTranscribe(seconds: 1, isPro: false))
    }

    @Test func proIsNeverMeteredOrBlocked() {
        let meter = FreeTierMeter(defaults: isolatedDefaults())
        meter.record(seconds: 3600, isPro: true)
        #expect(meter.remainingSeconds == 30 * 60)
        #expect(meter.canTranscribe(seconds: 10 * 3600, isPro: true))
    }

    @Test func ignoresInvalidDurations() {
        let meter = FreeTierMeter(defaults: isolatedDefaults())
        meter.record(seconds: -5, isPro: false)
        meter.record(seconds: .nan, isPro: false)
        meter.record(seconds: .infinity, isPro: false)
        #expect(meter.usedSeconds == 0)
        #expect(!meter.canTranscribe(seconds: .nan, isPro: false))
        #expect(!meter.canTranscribe(seconds: -1, isPro: false))
    }

    @Test func persistsAcrossInstances() {
        let defaults = isolatedDefaults()
        FreeTierMeter(defaults: defaults).record(seconds: 120, isPro: false)
        #expect(FreeTierMeter(defaults: defaults).usedSeconds == 120)
    }
}

@Suite struct EntitlementCacheTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 24 * 3600

    @Test func lifetimeIsHonoredIndefinitely() {
        let cached = CachedEntitlement(productID: StoreProductID.lifetime, expiration: nil, lastVerified: t0)
        #expect(EntitlementCache.isHonored(cached, now: t0.addingTimeInterval(3650 * day)))
    }

    @Test func subscriptionHonoredUntilExpiration() {
        let cached = CachedEntitlement(productID: StoreProductID.annual, expiration: t0.addingTimeInterval(300 * day), lastVerified: t0)
        // Long offline but still before expiration: honored.
        #expect(EntitlementCache.isHonored(cached, now: t0.addingTimeInterval(200 * day)))
    }

    @Test func subscriptionGetsSevenDayGraceAfterLastVerification() {
        let cached = CachedEntitlement(productID: StoreProductID.monthly, expiration: t0.addingTimeInterval(1 * day), lastVerified: t0)
        #expect(EntitlementCache.isHonored(cached, now: t0.addingTimeInterval(6.9 * day)))
        #expect(!EntitlementCache.isHonored(cached, now: t0.addingTimeInterval(7.1 * day)))
    }

    @Test func liveEntitlementWins() {
        let live = CachedEntitlement(productID: StoreProductID.monthly, expiration: t0.addingTimeInterval(30 * day), lastVerified: t0)
        let resolved = EntitlementCache.resolve(live: live, cached: nil, revokedProductIDs: [StoreProductID.monthly], now: t0)
        #expect(resolved == live)
    }

    @Test func revocationRemovesCachedLifetime() {
        let cached = CachedEntitlement(productID: StoreProductID.lifetime, expiration: nil, lastVerified: t0)
        #expect(EntitlementCache.resolve(live: nil, cached: cached, revokedProductIDs: [], now: t0) == cached)
        #expect(EntitlementCache.resolve(live: nil, cached: cached, revokedProductIDs: [StoreProductID.lifetime], now: t0) == nil)
    }

    @Test func expiredSubscriptionPastGraceResolvesToNothing() {
        let cached = CachedEntitlement(productID: StoreProductID.monthly, expiration: t0, lastVerified: t0)
        #expect(EntitlementCache.resolve(live: nil, cached: cached, revokedProductIDs: [], now: t0.addingTimeInterval(8 * day)) == nil)
    }

    @Test func cacheRoundTripsThroughUserDefaults() {
        let cache = EntitlementCache(defaults: isolatedDefaults())
        #expect(cache.load() == nil)
        let entry = CachedEntitlement(productID: StoreProductID.annual, expiration: t0, lastVerified: t0)
        cache.save(entry)
        #expect(cache.load() == entry)
        cache.clear()
        #expect(cache.load() == nil)
    }

    @MainActor @Test func serviceStartsFromCacheOfflineAndMetersFreeUse() {
        let defaults = isolatedDefaults()
        EntitlementCache(defaults: defaults).save(
            CachedEntitlement(productID: StoreProductID.monthly, expiration: t0, lastVerified: t0))
        let state = EntitlementState()
        // Within grace: Pro from the cache before StoreKit is ever asked.
        let within = StoreKitEntitlements(state: state, defaults: defaults, now: { self.t0.addingTimeInterval(2 * self.day) })
        #expect(state.isPro)
        #expect(within.canTranscribe(seconds: 5 * 3600))
        Self.keepAlive.append(within)

        let lapsedState = EntitlementState()
        let lapsed = StoreKitEntitlements(state: lapsedState, defaults: defaults, now: { self.t0.addingTimeInterval(9 * self.day) })
        #expect(!lapsedState.isPro)
        #expect(EntitlementCache(defaults: defaults).load() == nil)
        lapsed.recordTranscribed(seconds: 600)
        #expect(lapsedState.freeSecondsRemaining == 20 * 60)
        #expect(!lapsed.canTranscribe(seconds: 21 * 60))
        Self.keepAlive.append(lapsed)
        Self.keepAlive.append(contentsOf: [state, lapsedState])
    }

    /// MainActor objects built in tests are kept alive for the process (see CLAUDE.md test note).
    @MainActor static var keepAlive: [AnyObject] = []
}
