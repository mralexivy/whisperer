//
//  ShareViewController.swift
//  WhispererShare
//
//  Share extension: copies the shared audio or video file(s) into the App Group inbox and closes.
//  The app imports and transcribes them on next launch / foreground (`AudioImporter.drainShareInbox`).
//  Self-contained on purpose: the extension cannot use the app's code or storage.
//
//  Inbox layout: `Inbox/<uuid>/<original name>`. Each item is written into a hidden
//  `Inbox/.incoming-<uuid>/` folder and renamed into place when complete, so the app never
//  imports a half-copied file.
//

import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private static let appGroupID = "group.com.ivy.whisperer"
    private static let maxItems = 10

    private let card = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let icon = UIImageView()
    private let label = UILabel()
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.25)

        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.tintColor = .systemGreen
        icon.contentMode = .scaleAspectFit
        icon.isHidden = true
        icon.isAccessibilityElement = false

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.textAlignment = .center
        label.text = String(localized: "Adding to Whisperer…")

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()

        let stack = UIStackView(arrangedSubviews: [spinner, icon, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        view.addSubview(card)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.leadingAnchor),
            card.trailingAnchor.constraint(lessThanOrEqualTo: view.layoutMarginsGuide.trailingAnchor),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            icon.widthAnchor.constraint(equalToConstant: 36),
            icon.heightAnchor.constraint(equalToConstant: 36),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await self.run() }
    }

    // MARK: - Work

    private func run() async {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { Self.mediaType(of: $0) != nil }
            .prefix(Self.maxItems)

        guard let inbox = Self.inboxURL(), !providers.isEmpty else {
            finish(added: 0)
            return
        }
        var added = 0
        for provider in providers {
            guard let type = Self.mediaType(of: provider) else { continue }
            if await Self.copy(provider, type: type, into: inbox) { added += 1 }
        }
        finish(added: added)
    }

    private func finish(added: Int) {
        spinner.stopAnimating()
        spinner.isHidden = true
        icon.isHidden = false
        if added > 0 {
            icon.image = UIImage(systemName: "checkmark.circle.fill")
            icon.tintColor = .systemGreen
            label.text = String(localized: "Added to Whisperer — open the app to transcribe")
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            icon.image = UIImage(systemName: "exclamationmark.triangle.fill")
            icon.tintColor = .systemOrange
            label.text = String(localized: "Whisperer couldn't add this file. Only audio and video files can be added.")
        }
        UIAccessibility.post(notification: .announcement, argument: label.text)
        let delay: Duration = added > 0 ? .milliseconds(1200) : .milliseconds(2500)
        Task {
            try? await Task.sleep(for: delay)
            self.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
        }
    }

    // MARK: - Helpers

    private static func mediaType(of provider: NSItemProvider) -> UTType? {
        for type in [UTType.movie, UTType.audio, UTType.audiovisualContent]
        where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            // Prefer the provider's own concrete type so the copy keeps its real extension.
            let concrete = provider.registeredContentTypes.first { $0.conforms(to: type) }
            return concrete ?? type
        }
        return nil
    }

    private static func inboxURL() -> URL? {
        guard let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else { return nil }
        let inbox = base.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return inbox
    }

    /// Copies inside the completion handler: the provided file is deleted when it returns.
    private static func copy(_ provider: NSItemProvider, type: UTType, into inbox: URL) async -> Bool {
        let suggestedName = provider.suggestedName
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                guard let url, error == nil else {
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: place(url, suggestedName: suggestedName, type: type, in: inbox))
            }
        }
    }

    nonisolated private static func place(_ file: URL, suggestedName: String?, type: UTType, in inbox: URL) -> Bool {
        let fm = FileManager.default
        let id = UUID().uuidString
        let staging = inbox.appendingPathComponent(".incoming-\(id)", isDirectory: true)
        var name = file.lastPathComponent
        if let suggestedName, !suggestedName.isEmpty {
            let ext = file.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "") : file.pathExtension
            name = (suggestedName as NSString).pathExtension.isEmpty && !ext.isEmpty ? "\(suggestedName).\(ext)" : suggestedName
        }
        name = name.replacingOccurrences(of: "/", with: "-")
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try fm.copyItem(at: file, to: staging.appendingPathComponent(name))
            try fm.moveItem(at: staging, to: inbox.appendingPathComponent(id, isDirectory: true))
            return true
        } catch {
            try? fm.removeItem(at: staging)
            return false
        }
    }
}
