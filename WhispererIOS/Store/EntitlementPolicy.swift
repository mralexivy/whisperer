//
//  EntitlementPolicy.swift
//  WhispererIOS
//
//  Pure, clock-injected rules behind `StoreKitEntitlements` so they can be unit
//  tested without StoreKit:
//  - `EntitlementCache`: the last verified entitlement in UserDefaults. A
//    non-consumable is honored until revoked; a subscription is honored until it
//    expires, or for 7 days after the last successful verification (offline grace).
//  - `FreeTierMeter`: 30 minutes of local transcription in total (spec §9).
//

import Foundation

nonisolated enum StoreProductID {
    /// Existing Mac non-consumable; universal purchase unlocks iOS too.
    static let lifetime = "com.ivy.whisperer.pro"
    /// Optional auto-renewables (group "Whisperer Pro"); may not exist in App Store Connect.
    static let monthly = "com.ivy.whisperer.ios.pro.monthly"
    static let annual = "com.ivy.whisperer.ios.pro.annual"

    static let all = [lifetime, annual, monthly]
    static let subscriptions: Set<String> = [monthly, annual]
}

/// A verified entitlement as last seen from StoreKit.
nonisolated struct CachedEntitlement: Codable, Equatable, Sendable {
    var productID: String
    /// nil for the non-consumable.
    var expiration: Date?
    var lastVerified: Date
    var isSubscription: Bool { StoreProductID.subscriptions.contains(productID) }
}

nonisolated struct EntitlementCache: @unchecked Sendable {
    static let subscriptionGrace: TimeInterval = 7 * 24 * 3600
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "ios.store.entitlementCache") {
        self.defaults = defaults
        self.key = key
    }

    func load() -> CachedEntitlement? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(CachedEntitlement.self, from: data)
    }

    func save(_ entitlement: CachedEntitlement) {
        if let data = try? JSONEncoder().encode(entitlement) { defaults.set(data, forKey: key) }
    }

    func clear() { defaults.removeObject(forKey: key) }

    /// Whether a cached entitlement may still be honored at `now` without a fresh verification.
    static func isHonored(_ cached: CachedEntitlement, now: Date) -> Bool {
        guard cached.isSubscription else { return true }
        if let expiration = cached.expiration, now < expiration { return true }
        return now < cached.lastVerified.addingTimeInterval(subscriptionGrace)
    }

    /// Combines what StoreKit reported now (`live`, nil when nothing verified) with the cache.
    /// - A live entitlement always wins.
    /// - A revoked (refunded) product removes the cached entitlement.
    /// - Otherwise the cache is honored per `isHonored`.
    /// - When `readCompleted` is true StoreKit answered successfully, so an empty result is
    ///   authoritative (signed out / switched account / lapsed): the cache and grace are ignored.
    static func resolve(live: CachedEntitlement?, cached: CachedEntitlement?,
                        revokedProductIDs: Set<String>, now: Date, readCompleted: Bool = false) -> CachedEntitlement? {
        if let live { return live }
        if readCompleted { return nil }
        guard let cached, !revokedProductIDs.contains(cached.productID) else { return nil }
        return isHonored(cached, now: now) ? cached : nil
    }
}

/// Lifetime usage of free local transcription. Pro users are never metered.
nonisolated struct FreeTierMeter: @unchecked Sendable {
    static let freeSeconds: TimeInterval = 30 * 60
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "ios.store.freeSecondsUsed") {
        self.defaults = defaults
        self.key = key
    }

    var usedSeconds: TimeInterval { max(0, defaults.double(forKey: key)) }
    var remainingSeconds: TimeInterval { max(0, Self.freeSeconds - usedSeconds) }

    /// Checked before compute starts: the whole job must fit in what is left.
    func canTranscribe(seconds: TimeInterval, isPro: Bool) -> Bool {
        if isPro { return true }
        guard seconds.isFinite, seconds >= 0 else { return false }
        return seconds <= remainingSeconds
    }

    func record(seconds: TimeInterval, isPro: Bool) {
        guard !isPro, seconds.isFinite, seconds > 0 else { return }
        defaults.set(min(Self.freeSeconds, usedSeconds + seconds), forKey: key)
    }
}
