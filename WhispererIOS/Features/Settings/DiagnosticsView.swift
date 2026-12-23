//
//  DiagnosticsView.swift
//  WhispererIOS
//
//  Shows the sanitized support report before anything is shared. It never
//  includes transcripts, titles or audio.
//

import SwiftUI

struct DiagnosticsView: View {
    @Environment(AppServices.self) private var services
    @State private var report: String?

    var body: some View {
        List {
            Section {
                Label("This report has no transcripts, titles, audio or file names. Read it before you share it.",
                      systemImage: "hand.raised")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
            }
            Section("Report") {
                if let report {
                    Text(report)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ProgressView()
                }
            }
        }
        .scrollContentBackground(.hidden)
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle("Diagnostics")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let report {
                    ShareLink(item: report, subject: Text("Whisperer diagnostics"),
                              preview: SharePreview("Whisperer diagnostics")) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .task { report = await services.diagnostics.supportBundle() }
        .refreshable { report = await services.diagnostics.supportBundle() }
    }
}

#Preview {
    NavigationStack { DiagnosticsView() }
        .environment(AppServices.preview())
}
