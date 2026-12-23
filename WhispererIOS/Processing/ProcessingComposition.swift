//
//  ProcessingComposition.swift
//  WhispererIOS
//
//  One call for the composition root (App/AppComposition) to build the live processing graph:
//  engines, ModelResidency, ModelManager, JobScheduler and the background-task bridge.
//  `background.registerBackgroundTasks()` must run before launch finishes.
//

import Foundation

@MainActor
struct ProcessingGraph {
    let scheduler: JobScheduler
    let models: ModelManager
    let background: BackgroundProcessing

    static func make(store: any LibraryStore, processingState: ProcessingState, modelState: ModelCatalogState,
                     settings: AppSettings, entitlements: any EntitlementService,
                     intelligence: (any MeetingIntelligence)?) -> ProcessingGraph {
        let residency = ModelResidency.shared
        let models = ModelManager(state: modelState, store: store, settings: settings, residency: residency)
        let pauseRelay = ThermalPauseRelay()
        let whisper = WhisperCppEngine(residency: residency, onThermalPause: { paused in
            Task { @MainActor in pauseRelay.scheduler?.setThermalPause(paused) }
        })
        let engines: [String: any ASREngine] = [AppleSpeechEngine.modelID: AppleSpeechEngine(), whisper.id: whisper]
        let scheduler = JobScheduler(.init(
            store: store, state: processingState, engines: engines,
            activeModelID: { modelState.activeASRModelID },
            canTranscribe: { entitlements.canTranscribe(seconds: $0) },
            recordTranscribed: { entitlements.recordTranscribed(seconds: $0) },
            intelligence: intelligence))
        pauseRelay.scheduler = scheduler
        let background = BackgroundProcessing(scheduler: scheduler)
        Task { await residency.observeMemoryWarnings() }
        return ProcessingGraph(scheduler: scheduler, models: models, background: background)
    }
}

@MainActor
private final class ThermalPauseRelay {
    weak var scheduler: JobScheduler?
}
