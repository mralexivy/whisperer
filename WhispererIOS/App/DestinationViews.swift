//
//  DestinationViews.swift
//  WhispererIOS
//
//  The single mapping from `Router.Destination` / `Router.Sheet` to views.
//
//  Placeholders below stand in for screens owned by the Library/Detail/Settings/Paywall
//  agent. Each lives in its own `// PLACEHOLDER: <Name>` … `// END PLACEHOLDER: <Name>`
//  block; delete a block when the real view lands (same name and initializer).
//  `ProcessingView` and `DictationResultView` are real and live in Features/.
//

import SwiftUI

/// Resolves a pushed destination.
struct DestinationView: View {
    let destination: Router.Destination

    var body: some View {
        switch destination {
        case .recording(let id): MeetingDetailView(recordingID: id)
        case .processing(let id): ProcessingView(recordingID: id)
        case .dictationResult(let id): DictationResultView(recordingID: id)
        case .askMeeting(let id): AskMeetingView(recordingID: id)
        case .transcriptEditor(let id): TranscriptEditorView(recordingID: id)
        case .recovery: RecoveryView()
        case .storage: StorageView()
        case .models: ModelsView()
        case .diagnostics: DiagnosticsView()
        }
    }
}

/// Resolves a presented sheet.
struct SheetView: View {
    let sheet: Router.Sheet

    var body: some View {
        switch sheet {
        case .newMeeting: NewMeetingSetupView()
        case .dictation: QuickDictationView()
        case .importPicker: ImportView()
        case .paywall(let reason): PaywallView(reason: reason)
        case .export(let id): ExportSheet(recordingID: id)
        case .modelConsent(let modelID): ModelConsentRoute(modelID: modelID)
        }
    }
}

/// Adapts `Router.Sheet.modelConsent(id)` to the size-naming consent sheet (Models/).
/// The download starts only from that sheet's button (Guideline 4.2.3(ii)).
private struct ModelConsentRoute: View {
    let modelID: String
    @Environment(AppServices.self) private var services

    var body: some View {
        if let entry = services.modelState.entries.first(where: { $0.id == modelID }) {
            ModelConsentSheet(entry: entry, freeDiskBytes: services.modelState.freeDiskBytes,
                              onDownload: {
                                  let models = services.models
                                  services.router.sheet = nil
                                  Task { await models.download(modelID) }
                              },
                              onNotNow: { services.router.sheet = nil })
        } else {
            ContentUnavailableView("Model not found", systemImage: "questionmark.circle")
        }
    }
}

/// Shared look for placeholders so they are obviously unfinished.
private struct PlaceholderScreen: View {
    let name: String
    var body: some View {
        ContentUnavailableView(name, systemImage: "hammer", description: Text("Coming soon"))
            .navigationTitle(name)
            .canvasBackground()
    }
}

#Preview("Placeholder") {
    NavigationStack { DestinationView(destination: .storage) }
        .environment(AppServices.preview())
}
