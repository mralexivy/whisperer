//
//  NewMeetingSetupView.swift
//  WhispererIOS
//
//  S03 New meeting setup (sheet). Optional title, language, template, collapsed
//  options, on-device indicator, one-time consent reminder, Start. The microphone is
//  requested only by `capture.start` (the user's Start tap).
//

import SwiftUI

struct NewMeetingSetupView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var language: LanguageChoice = .auto
    @State private var template: MeetingTemplate = .general
    @State private var quality: RecordingQuality = .standard
    @State private var livePreview = true
    @State private var optionsExpanded = false
    @State private var isStarting = false
    @State private var error: WhispererErrorCode?
    @State private var didLoadDefaults = false

    var body: some View {
        @Bindable var settings = services.settings
        NavigationStack {
            Form {
                Section {
                    TextField("Title (optional)", text: $title)
                        .textInputAutocapitalization(.sentences)
                        .submitLabel(.done)
                        .accessibilityIdentifier("setup.title")
                    Picker("Language", selection: $language) {
                        ForEach(languageChoices, id: \.self) { choice in
                            Text(LanguageNames.name(for: choice.rawValue)).tag(choice)
                        }
                    }
                    Picker("Template", selection: $template) {
                        ForEach(MeetingTemplate.allCases) { Text($0.title).tag($0) }
                    }
                }

                Section {
                    DisclosureGroup("Options", isExpanded: $optionsExpanded) {
                        Picker("Quality", selection: $quality) {
                            Text("Standard (about 115 MB per hour)").tag(RecordingQuality.standard)
                            Text("High (about 330 MB per hour)").tag(RecordingQuality.high)
                        }
                        .pickerStyle(.inline)
                        Toggle("Live preview", isOn: $livePreview)
                    }
                    .accessibilityIdentifier("setup.options")
                }

                Section {
                    Label("Processed on this \(CaptureFlowCopy.deviceName())", systemImage: "lock.shield")
                        .foregroundStyle(Palette.textSecondary)
                        .accessibilityLabel("Processed on this \(CaptureFlowCopy.deviceName()). Nothing is uploaded.")
                }

                if !settings.consentReminderAcknowledged {
                    Section {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Label("Make sure everyone agrees to be recorded. Laws vary by place.", systemImage: "person.2.wave.2")
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Got it") { settings.consentReminderAcknowledged = true }
                                .frame(minHeight: minTouchTarget)
                                .accessibilityIdentifier("setup.consentAck")
                        }
                    }
                }

                if error == .microphoneDenied {
                    Section {
                        MicrophoneDeniedView { services.router.sheet = .importPicker }
                            .listRowInsets(EdgeInsets())
                    }
                } else if let error {
                    Section {
                        Label(CaptureFlowCopy.message(for: error), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Palette.warning)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .canvasBackground()
            .navigationTitle("New meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("setup.cancel")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task { await start() }
                } label: {
                    if isStarting { ProgressView() } else { Label("Start recording", systemImage: "record.circle") }
                }
                .buttonStyle(PrimaryButtonStyle(tint: Palette.recording))
                .disabled(isStarting || services.captureState.isActive)
                .padding(.horizontal, Space.md)
                .padding(.vertical, Space.sm)
                .background(.bar)
                .accessibilityIdentifier("setup.start")
            }
            .onAppear(perform: loadDefaults)
        }
    }

    private var languageChoices: [LanguageChoice] {
        var codes = ["auto"]
        for code in services.settings.preferredLanguages where !codes.contains(code) { codes.append(code) }
        return codes.map(LanguageChoice.init(rawValue:))
    }

    private func loadDefaults() {
        guard !didLoadDefaults else { return }
        didLoadDefaults = true
        quality = services.settings.recordingQuality
        livePreview = services.settings.livePreviewEnabled
    }

    private func start() async {
        guard !isStarting else { return }
        isStarting = true
        error = nil
        defer { isStarting = false }
        services.settings.consentReminderAcknowledged = true
        services.settings.livePreviewEnabled = livePreview
        services.settings.recordingQuality = quality
        let request = CaptureRequest(kind: .meeting,
                                     title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                     language: language, template: template, quality: quality,
                                     livePreview: livePreview)
        do {
            _ = try await services.capture.start(request)
            Haptics.recordingStarted()
            Logger.info("Meeting capture started (template=\(template.rawValue))", subsystem: .ui)
            // RootView presents the full-screen capture once this sheet is gone.
            services.router.sheet = nil
        } catch let code as WhispererErrorCode {
            Haptics.warning()
            Logger.warning("Meeting capture failed to start: \(code.rawValue)", subsystem: .ui)
            error = code
        } catch {
            Haptics.warning()
            Logger.warning("Meeting capture failed to start", subsystem: .ui)
            self.error = .audioSessionFailed
        }
    }
}

/// Localized language names for codes like "en", "he"; "auto" → "Auto-detect".
enum LanguageNames {
    static func name(for code: String) -> String {
        if code == "auto" { return String(localized: "Auto-detect") }
        return Locale.current.localizedString(forLanguageCode: code)?.localizedCapitalized ?? code
    }
}

#Preview {
    Color.clear.sheet(isPresented: .constant(true)) {
        NewMeetingSetupView()
    }
    .environment(AppServices.preview())
}
