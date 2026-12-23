//
//  HealthTypes.swift
//  Whisperer
//
//  Component health types shared by HealthManager (macOS) and the engine bridges.
//  Split out of HealthManager.swift so the iOS target can compile WhisperBridge
//  without HealthManager's AppKit dependency.
//

import Foundation

// MARK: - Shared Types

/// Component decides its own status — HealthManager only aggregates.
nonisolated enum ComponentStatus: String, Sendable {
    case healthy
    case busy     // late but still making progress — not yet alarming
    case stalled  // late AND no recent progress
}

/// Richer progress: monotonic sequence counter + fractional completeness + last update.
nonisolated struct ProgressInfo: Sendable {
    var sequence: UInt64 = 0
    var completedWork: Double = 0.0   // 0.0–1.0
    var lastUpdate: ContinuousClock.Instant = .now
}

/// Per-operation identity and timing. `deadline` is mutable — component extends it as work proceeds.
nonisolated struct OperationInfo: Sendable {
    let id: UInt64                              // monotonic, e.g. 184
    let name: String
    let started: ContinuousClock.Instant
    var deadline: ContinuousClock.Instant       // component updates this as it learns more
    let queueBacklog: Int
}

/// Full health snapshot from one component, read on every polling tick.
nonisolated struct ComponentHealth: Sendable {
    var status: ComponentStatus = .healthy
    var operation: OperationInfo?               // nil when idle
    var progress: ProgressInfo = ProgressInfo()
    var dependencies: [String] = []            // names of components this one waits on
    var metadata: [String: MetadataValue] = [:]
}

/// Any component that wants HealthManager to monitor it implements this.
nonisolated protocol HealthReportable: AnyObject {
    var componentName: String { get }
    var healthState: ComponentHealth { get }
}
