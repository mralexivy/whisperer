//
//  SettingsView.swift
//  WhispererIOS
//
//  S15 Settings. Lives inside the shell's NavigationStack; sub-screens are pushed
//  as `Router.Destination` values.
//

import SwiftUI

struct SettingsView: View {
    @Environment(AppServices.self) private var services
    @State private var appleIntelligenceAvailable: Bool?
    @State private var isConfirmingReset = false
    @State private var isRestoring = false

    var body: some View {
        @Bindable var settings = services.settings
        Form {
            Section {
                NavigationLink {
                    LanguagesSettingsView()
                } label: {
                    LabeledContent("Languages", value: LanguageCatalog.summary(services.settings.preferredLanguages))
                }
            } header: { Text("Languages") } footer: {
                Text("Auto detects the language of each recording. Pick languages to help detection when you switch between them.")
            }

            Section("Models") {
                NavigationLink(value: Router.Destination.models) {
                    LabeledContent("Speech model", value: activeModelName)
                }
            }

            Section {
                Picker("Quality", selection: $settings.recordingQuality) {
                    Text("Standard").tag(RecordingQuality.standard)
                    Text("High").tag(RecordingQuality.high)
                }
                Toggle("Live preview while recording", isOn: $settings.livePreviewEnabled)
                Toggle("Haptics", isOn: $settings.hapticsEnabled)
                    .onChange(of: settings.hapticsEnabled) { _, on in Haptics.enabled = on }
            } header: { Text("Recording") } footer: {
                Text(settings.recordingQuality == .standard
                     ? "Standard uses about 115 MB per hour and is best for speech."
                     : "High keeps the microphone's full quality, about 330 MB per hour.")
            }

            Section {
                LabeledContent("Apple Intelligence") {
                    switch appleIntelligenceAvailable {
                    case .none: ProgressView()
                    case .some(true): Label("Available", systemImage: "checkmark.circle").foregroundStyle(Palette.accent)
                    case .some(false): Label("Not available", systemImage: "minus.circle").foregroundStyle(Palette.textSecondary)
                    }
                }
            } header: { Text("AI processing") } footer: {
                Text(appleIntelligenceAvailable == false
                     ? "Meeting notes, answers and rewrites run only on this device. Without Apple Intelligence, Whisperer writes basic notes from sentences in the transcript."
                     : "Meeting notes, answers and rewrites run only on this device with Apple Intelligence. Nothing is sent to a server.")
            }

            Section("Privacy") {
                Label("Recordings, transcripts and notes stay on this device.", systemImage: "lock")
                Label("No account needed. No analytics leave your device.", systemImage: "person.crop.circle.badge.xmark")
                Label("Files leave Whisperer only when you export or share them.", systemImage: "square.and.arrow.up")
            }
            .font(TypeRole.body)

            Section("Storage") {
                NavigationLink(value: Router.Destination.storage) { Label("Storage", systemImage: "internaldrive") }
                NavigationLink(value: Router.Destination.recovery) { Label("Recovery", systemImage: "lifepreserver") }
            }

            purchases

            Section("Support") {
                NavigationLink(value: Router.Destination.diagnostics) { Label("Diagnostics", systemImage: "stethoscope") }
                Link(destination: URL(string: "https://whispererapp.com/privacy")!) { Label("Privacy policy", systemImage: "hand.raised") }
                Link(destination: URL(string: "https://whispererapp.com/terms")!) { Label("Terms of use", systemImage: "doc.text") }
            }

            Section {
                Text("Whisperer supports VoiceOver, Dynamic Type, Reduce Motion, Increase Contrast and hardware keyboards. Recording state is always shown with text and symbols, never color alone.")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
            } header: { Text("Accessibility") }

            Section {
                Toggle(isOn: $settings.qwenExperimentEnabled) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text("Qwen3 speech engine")
                        Text("Experimental. May be slower or less accurate than the default.")
                            .font(TypeRole.metadata)
                            .foregroundStyle(Palette.textSecondary)
                    }
                }
            } header: { Text("Experimental") }

            Section("About") {
                LabeledContent("Version", value: Self.versionString)
                Button("Show onboarding again") { isConfirmingReset = true }
            }
        }
        .scrollContentBackground(.hidden)
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle("Settings")
        .task { appleIntelligenceAvailable = await services.intelligence.isModelAvailable(language: nil) }
        .confirmationDialog("Show onboarding again?", isPresented: $isConfirmingReset, titleVisibility: .visible) {
            Button("Show onboarding") { services.settings.onboardingCompleted = false }
        } message: {
            Text("Your recordings and settings are kept.")
        }
    }

    private var purchases: some View {
        Section {
            let state = services.entitlementState
            if state.isPro {
                Label("Whisperer Pro is active", systemImage: "checkmark.seal").foregroundStyle(Palette.accent)
            } else {
                LabeledContent("Free transcription left", value: Formatters.shortDuration(state.freeSecondsRemaining))
                Button("See Whisperer Pro") { services.router.sheet = .paywall(reason: "settings") }
                    .accessibilityIdentifier("settings.seePro")
            }
            Button {
                isRestoring = true
                Task {
                    await services.entitlements.restore()
                    isRestoring = false
                }
            } label: {
                HStack {
                    Text("Restore purchases")
                    if isRestoring { Spacer(); ProgressView() }
                }
            }
            .disabled(isRestoring)
        } header: { Text("Purchases") } footer: {
            Text("A Whisperer Pro purchase on the Mac also unlocks iPhone and iPad with the same Apple Account.")
        }
    }

    private var activeModelName: String {
        let state = services.modelState
        return state.entries.first(where: { $0.id == state.activeASRModelID })?.displayName ?? state.activeASRModelID
    }

    static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}

// MARK: - Languages

enum LanguageCatalog {
    static let codes = ["en", "he", "ru", "es", "fr", "de", "it", "pt", "uk", "ar", "zh", "ja", "ko", "tr", "pl", "nl"]

    static func name(_ code: String) -> String {
        code == "auto" ? String(localized: "Auto") : (Locale.current.localizedString(forLanguageCode: code) ?? code)
    }

    static func summary(_ codes: [String]) -> String {
        let named = codes.filter { $0 != "auto" }.map { name($0) }
        if named.isEmpty { return String(localized: "Auto") }
        return codes.contains("auto") ? String(localized: "Auto") + " · " + named.joined(separator: ", ") : named.joined(separator: ", ")
    }
}

private struct LanguagesSettingsView: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        let selected = Set(services.settings.preferredLanguages)
        List {
            Section {
                Toggle("Detect automatically", isOn: Binding(
                    get: { selected.contains("auto") },
                    set: { on in update { list in
                        if on { if !list.contains("auto") { list.insert("auto", at: 0) } } else { list.removeAll { $0 == "auto" } }
                    } }))
            } footer: {
                Text("You can always change the language of a single recording and reprocess it.")
            }
            Section("Languages you speak") {
                ForEach(LanguageCatalog.codes, id: \.self) { code in
                    Button {
                        update { list in
                            if let i = list.firstIndex(of: code) { list.remove(at: i) } else { list.append(code) }
                        }
                    } label: {
                        HStack {
                            Text(LanguageCatalog.name(code)).foregroundStyle(Palette.textPrimary)
                            Spacer()
                            if selected.contains(code) {
                                Image(systemName: "checkmark").foregroundStyle(Palette.accent)
                            }
                        }
                        .frame(minHeight: minTouchTarget)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected.contains(code) ? .isSelected : [])
                }
            }
        }
        .navigationTitle("Languages")
    }

    private func update(_ body: (inout [String]) -> Void) {
        var list = services.settings.preferredLanguages
        body(&list)
        services.settings.preferredLanguages = list.isEmpty ? ["auto"] : list
    }
}

#Preview {
    NavigationStack {
        SettingsView()
            .navigationDestination(for: Router.Destination.self) { DestinationView(destination: $0) }
    }
    .environment(AppServices.preview())
}
