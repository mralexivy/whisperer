//
//  ModelResidency.swift
//  WhispererIOS
//
//  At most one large speech model is resident at a time (Whisperer V3 is ~550 MB of weights plus
//  Metal buffers). The model is leased per chunk, not per job, so a memory warning or a serious
//  thermal state can drop it between chunks; the next chunk reloads it.
//

import Foundation
import UIKit

/// The thermal reading, injectable for tests.
nonisolated struct ThermalProbe: Sendable {
    var read: @Sendable () -> ProcessInfo.ThermalState
    static let system = ThermalProbe { ProcessInfo.processInfo.thermalState }
    var isSerious: Bool { read().rawValue >= ProcessInfo.ThermalState.serious.rawValue }
}

actor ModelResidency {
    static let shared = ModelResidency()

    private var loaded: (id: String, bridge: WhisperBridge)?
    private var loading: (id: String, task: Task<WhisperBridge, Error>)?
    /// Model ids a running job uses; ModelManager must not delete these.
    private var jobsUsing: [String: Int] = [:]
    private var memoryObserver: NSObjectProtocol?
    let thermal: ThermalProbe
    /// Seconds between thermal re-checks while paused.
    let thermalPollSeconds: Double

    init(thermal: ThermalProbe = .system, thermalPollSeconds: Double = 15) {
        self.thermal = thermal
        self.thermalPollSeconds = thermalPollSeconds
    }

    // MARK: Leases

    func beginUse(_ modelID: String) { jobsUsing[modelID, default: 0] += 1 }
    func endUse(_ modelID: String) {
        let n = (jobsUsing[modelID] ?? 1) - 1
        jobsUsing[modelID] = n > 0 ? n : nil
    }
    func isInUse(_ modelID: String) -> Bool { (jobsUsing[modelID] ?? 0) > 0 }
    var residentModelID: String? { loaded?.id }

    // MARK: whisper.cpp

    /// The resident bridge for `modelID`, loading it (and unloading any other model) when needed.
    /// ggml's Metal backend cannot upload weights on the iOS Simulator: `whisper_init` traps (SIGTRAP in
    /// `_xpc_shmem_create_with_prot` under `ggml_metal_buffer_set_tensor`, the sim GPU reports no unified
    /// memory and a 0 MB working set). The simulator therefore runs whisper.cpp on the CPU; devices use Metal.
    nonisolated static let usesGPU: Bool = {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }()

    /// The load (SHA-256 of the file + whisper_init) runs off the actor.
    func whisperBridge(modelID: String, path: URL) async throws -> WhisperBridge {
        if let loaded, loaded.id == modelID { return loaded.bridge }
        if let loading, loading.id == modelID { return try await loading.task.value }
        unload(reason: "switching to \(modelID)")
        let task = Task.detached(priority: .userInitiated) { () throws -> WhisperBridge in
            try WhisperBridge(modelPath: path, useGPU: ModelResidency.usesGPU)
        }
        loading = (modelID, task)
        do {
            let bridge = try await task.value
            if loading?.id == modelID { loading = nil }
            loaded = (modelID, bridge)
            Logger.info("Model resident: \(modelID)", subsystem: .model)
            return bridge
        } catch {
            if loading?.id == modelID { loading = nil }
            Logger.error("Model load failed: \(modelID) — \(error.localizedDescription)", subsystem: .model)
            throw error
        }
    }

    /// Drops the resident model. A chunk that is decoding keeps its own reference and finishes;
    /// the context is freed when that reference goes away.
    func unload(reason: String) {
        guard let current = loaded else { return }
        loaded = nil
        Logger.info("Model unloaded (\(current.id)): \(reason)", subsystem: .model)
    }

    // MARK: Pressure

    /// Called between chunks. While the device is at `.serious` or worse, unloads the model and
    /// waits, checking again every `thermalPollSeconds`. `onPause` reports the pause state.
    func waitWhileThermalSerious(onPause: @Sendable (Bool) -> Void) async throws {
        guard thermal.isSerious else { return }
        unload(reason: "thermal state serious")
        onPause(true)
        defer { onPause(false) }
        while thermal.isSerious {
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(thermalPollSeconds))
        }
        Logger.info("Thermal state recovered; resuming", subsystem: .model)
    }

    /// Starts listening for memory warnings. Idempotent.
    func observeMemoryWarnings() async {
        guard memoryObserver == nil else { return }
        let token = await MainActor.run {
            NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { [weak self] in await self?.unload(reason: "memory warning") }
            }
        }
        memoryObserver = token
    }
}
