//
//  BackgroundProcessing.swift
//  WhispererIOS
//
//  Two system hooks for long transcriptions:
//  - BGContinuedProcessingTask (iOS 26): submitted when the *user* starts processing (Stop,
//    Import, Retry), so the job keeps running with a system progress Live Activity if the app is
//    backgrounded. Identifier `com.ivy.whisperer.continued.<uuid>` (wildcard-permitted, registered
//    just before submit). Requests background GPU when the device supports it — whisper.cpp runs
//    on Metal and needs the `com.apple.developer.background-tasks.continued-processing.gpu`
//    entitlement for that.
//  - BGProcessingTask `com.ivy.whisperer.processing`: opportunistic pickup of queued work.
//
//  Expiration (system pressure or the user stopping it in the Live Activity) suspends the job: it
//  stays at its checkpoint and the recording stays `.queued`, so nothing is lost.
//

import BackgroundTasks
import Foundation
import UIKit

/// Which recordings already have a continued-processing request in flight, and the unique identifier of each
/// submission. `BGTaskScheduler.register` raises an exception for an identifier registered twice, so every
/// submission gets a fresh `…continued.<uuid>` (permitted by the wildcard) and a recording never has two at once.
nonisolated struct ContinuedSubmissions {
    private(set) var pending: Set<UUID> = []

    /// The identifier to register and submit, or nil when this recording already has a request in flight.
    mutating func begin(_ recordingID: UUID, prefix: String, newID: () -> UUID = { UUID() }) -> String? {
        guard pending.insert(recordingID).inserted else { return nil }
        return prefix + newID().uuidString
    }

    /// The system started the task (or the request was abandoned).
    mutating func finish(_ recordingID: UUID) { pending.remove(recordingID) }
}

@MainActor
final class BackgroundProcessing {
    static let processingIdentifier = "com.ivy.whisperer.processing"
    static let continuedPrefix = "com.ivy.whisperer.continued."

    private weak var scheduler: JobScheduler?
    private var continued: [UUID: BGContinuedProcessingTask] = [:]
    private var registered = false
    private var submissions = ContinuedSubmissions()
    private var opportunisticPending = false

    init(scheduler: JobScheduler) {
        self.scheduler = scheduler
        scheduler.background = self
    }

    /// Call once at launch, before the app finishes launching (BGTaskScheduler requirement).
    func registerBackgroundTasks() {
        guard !registered else { return }
        registered = true
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.processingIdentifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated { self?.handleProcessing(task) }
        }
        if !ok { Logger.warning("BGProcessingTask not registered (missing from BGTaskSchedulerPermittedIdentifiers?)", subsystem: .transcription) }
    }

    /// Asks for an opportunistic run later. The app calls this when it enters the background; it is idempotent
    /// (one request stays pending until the system runs it).
    func scheduleOpportunistic() {
        guard !opportunisticPending else { return }
        opportunisticPending = true
        scheduleOpportunisticProcessing()
    }

    /// Submits the request (also from the expiration handler). Prefer `scheduleOpportunistic()`.
    func scheduleOpportunisticProcessing() {
        opportunisticPending = true
        let request = BGProcessingTaskRequest(identifier: Self.processingIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        do { try BGTaskScheduler.shared.submit(request) } catch {
            opportunisticPending = false
            Logger.warning("BGProcessingTask submit failed: \(error.localizedDescription)", subsystem: .transcription)
        }
    }

    // MARK: Scheduler hooks

    func userStartedProcessing(_ recordingID: UUID) {
        guard UIApplication.shared.applicationState == .active, continued[recordingID] == nil,
              let identifier = submissions.begin(recordingID, prefix: Self.continuedPrefix) else { return }
        let registeredOK = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                self?.submissions.finish(recordingID)
                guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                self?.attach(task, recordingID: recordingID)
            }
        }
        guard registeredOK else {
            submissions.finish(recordingID)
            Logger.warning("Continued-processing identifier not permitted", subsystem: .transcription)
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Transcribing", subtitle: "Starting…")
        request.strategy = .queue
        if BGTaskScheduler.supportedResources.contains(.gpu) { request.requiredResources = .gpu }
        do { try BGTaskScheduler.shared.submit(request) } catch {
            submissions.finish(recordingID)
            Logger.warning("Continued-processing submit failed: \(error.localizedDescription)", subsystem: .transcription)
        }
    }

    func progress(_ recordingID: UUID, fraction: Double?) {
        guard let task = continued[recordingID] else { return }
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = Int64((fraction ?? 0) * 1000)
        if let fraction { task.updateTitle(task.title, subtitle: String(localized: "\(Int(fraction * 100))% transcribed")) }
    }

    func jobEnded(_ recordingID: UUID) {
        // A request that never started (app left the foreground first) is abandoned with its job.
        submissions.finish(recordingID)
        guard let task = continued.removeValue(forKey: recordingID) else { return }
        task.progress.completedUnitCount = task.progress.totalUnitCount
        task.setTaskCompleted(success: true)
    }

    func queueDrained() {}

    // MARK: Handlers

    private func attach(_ task: BGContinuedProcessingTask, recordingID: UUID) {
        guard let scheduler, scheduler.activeRecordingID == recordingID || !scheduler.isIdle else {
            task.setTaskCompleted(success: true)
            return
        }
        continued[recordingID] = task
        task.progress.totalUnitCount = 1000
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.continued[recordingID] = nil
                await self.scheduler?.suspendCurrent()
                self.scheduleOpportunisticProcessing()
                task.setTaskCompleted(success: false)
            }
        }
    }

    private func handleProcessing(_ task: BGTask) {
        opportunisticPending = false
        guard let scheduler else { task.setTaskCompleted(success: false); return }
        let work = Task { @MainActor in
            await scheduler.resumePending()
            await scheduler.waitUntilIdle()
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = {
            Task { @MainActor in
                await scheduler.suspendCurrent()
                work.cancel()
                BackgroundProcessing.resubmit()
            }
        }
    }

    private static func resubmit() {
        let request = BGProcessingTaskRequest(identifier: processingIdentifier)
        try? BGTaskScheduler.shared.submit(request)
    }
}
