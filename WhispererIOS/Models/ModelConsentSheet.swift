//
//  ModelConsentSheet.swift
//  WhispererIOS
//
//  The iOS replacement for the macOS `ModelDownloadPrompt` alert (Guideline 4.2.3(ii)): names the
//  model, what it does, its size and the free space, and offers "Download (547 MB)" or "Not Now".
//  Pressing Download is the consent; `ModelManager.download` records it with `ModelDownloadConsent`.
//

import SwiftUI

struct ModelConsentSheet: View {
    let entry: ModelCatalogState.Entry
    let freeDiskBytes: Int64
    var onDownload: () -> Void
    var onNotNow: () -> Void

    private var hasRoom: Bool { ModelFileInstaller.hasRoom(forDownloadOf: entry.sizeBytes, free: freeDiskBytes) }
    private var freeLabel: String { ByteCountFormatter.string(fromByteCount: freeDiskBytes, countStyle: .file) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                Image(systemName: "waveform.badge.plus")
                    .font(.system(size: 40, weight: .regular))
                    .foregroundStyle(Palette.accent)
                    .accessibilityHidden(true)

                Text("Download \(entry.displayName)?")
                    .font(TypeRole.section)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("\(entry.displayName) turns speech into text on this device, with the best accuracy for long recordings and for \(entry.languages.lowercased()). Your audio never leaves your device.")
                    .font(TypeRole.body)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: Space.xs) {
                    detailRow("arrow.down.circle", "One-time download", entry.sizeLabel)
                    detailRow("internaldrive", "Free space", freeLabel)
                    detailRow("wifi", "Recommended", "Wi-Fi")
                }
                .padding(Space.md)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))

                if !entry.isSupportedOnThisDevice {
                    notice("This device does not have enough memory for \(entry.displayName). Apple on-device speech keeps working.")
                } else if !hasRoom {
                    notice("Not enough free space. Free up about \(entry.sizeLabel) and try again.")
                }

                VStack(spacing: Space.sm) {
                    Button("Download (\(entry.sizeLabel))", action: onDownload)
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(!hasRoom || !entry.isSupportedOnThisDevice)
                        .accessibilityIdentifier("modelConsent.download")
                    Button("Not Now", action: onNotNow)
                        .buttonStyle(SecondaryButtonStyle())
                        .accessibilityIdentifier("modelConsent.notNow")
                }
                .padding(.top, Space.xs)
            }
            .padding(Space.lg)
        }
        .background(Palette.canvas)
        .presentationDetents([.medium, .large])
    }

    private func detailRow(_ symbol: String, _ title: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            Label(title, systemImage: symbol)
                .font(TypeRole.body)
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: Space.sm)
            Text(value)
                .font(TypeRole.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func notice(_ text: LocalizedStringKey) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(TypeRole.metadata)
            .foregroundStyle(Palette.warning)
            .fixedSize(horizontal: false, vertical: true)
    }
}

#Preview {
    ModelConsentSheet(entry: PreviewModelManager.defaultEntries[1], freeDiskBytes: 12_000_000_000,
                      onDownload: {}, onNotNow: {})
}
