//
//  PaywallView.swift
//  WhispererIOS
//
//  S14 Paywall. Prices always come from StoreKit (`displayPrice`); nothing is
//  hardcoded. No countdowns or fake urgency. Always dismissible. Callers must
//  never present it on the recovery path or before the first value moment.
//

import SwiftUI

struct PaywallView: View {
    let reason: String

    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?

    private var state: EntitlementState { services.entitlementState }
    private var products: [EntitlementState.Product] {
        // Lifetime first, then subscriptions in the order StoreKit gave them.
        state.products.sorted { !$0.isSubscription && $1.isSubscription }
    }
    private var selected: EntitlementState.Product? {
        products.first(where: { $0.id == selectedID }) ?? products.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.lg) {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text("Make every meeting useful")
                            .font(TypeRole.largeTitle)
                            .foregroundStyle(Palette.textPrimary)
                            .accessibilityAddTraits(.isHeader)
                        if !state.isPro {
                            Text(freeLine)
                                .font(TypeRole.body)
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                    bullets
                    if state.isPro {
                        Label("Whisperer Pro is active. Thank you!", systemImage: "checkmark.seal.fill")
                            .font(TypeRole.bodyEmphasis)
                            .foregroundStyle(Palette.accent)
                    } else {
                        plans
                        purchaseArea
                    }
                    footer
                }
                .padding(Space.md)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .canvasBackground()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .accessibilityIdentifier("paywall.close")
                }
            }
            .task {
                Logger.info("Paywall shown (reason=\(DiagnosticsLog.sanitize(reason)))", subsystem: .ui)
                await services.entitlements.start()
                if state.products.isEmpty { await reloadProducts() }
            }
            .onChange(of: state.purchaseStatus) { _, status in
                if status == .succeeded, state.isPro {
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        dismiss()
                    }
                }
            }
        }
    }

    private var freeLine: String {
        let remaining = state.freeSecondsRemaining
        return remaining > 0
            ? String(localized: "You have \(Formatters.shortDuration(remaining)) of free transcription left. Everything you've recorded stays readable and exportable.")
            : String(localized: "You've used your 30 free minutes. Everything you've recorded stays readable and exportable.")
    }

    private var bullets: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            bullet("infinity", "Unlimited local transcription", "Record and import as much as you like, transcribed on this device.")
            bullet("quote.bubble", "Evidence-backed meeting notes", "Every decision and action links to the moment it was said.")
            bullet("lock", "Private by default", "No account, no uploads. Your audio never leaves your device.")
        }
    }

    private func bullet(_ icon: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            Image(systemName: icon).foregroundStyle(Palette.accent).frame(minWidth: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(TypeRole.bodyEmphasis)
                Text(detail).font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func reloadProducts() async {
        if let reloader = services.entitlements as? ProductReloading { await reloader.reloadProducts() }
    }

    // MARK: Plans

    @ViewBuilder private var plans: some View {
        if products.isEmpty, state.productsFailed {
            // Never leave the paywall on an endless spinner: say what happened and offer a retry.
            VStack(spacing: Space.sm) {
                Text("Prices couldn't be loaded. Check your connection and try again.")
                    .font(TypeRole.body).foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                Button("Try again") { Task { await reloadProducts() } }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityIdentifier("paywall.retry")
            }
        } else if products.isEmpty {
            HStack(spacing: Space.sm) {
                ProgressView()
                Text("Loading prices from the App Store…").font(TypeRole.body).foregroundStyle(Palette.textSecondary)
            }
        } else {
            VStack(spacing: Space.sm) {
                ForEach(products) { product in planRow(product) }
            }
        }
    }

    private func planRow(_ product: EntitlementState.Product) -> some View {
        let isSelected = product.id == selected?.id
        return Button { selectedID = product.id } label: {
            HStack(alignment: .top, spacing: Space.sm) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Palette.accent : Palette.textSecondary)
                    .font(.title3)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(product.displayName).font(TypeRole.bodyEmphasis)
                        Spacer()
                        Text(product.displayPrice).font(TypeRole.bodyEmphasis.monospacedDigit())
                    }
                    if let intro = product.introOffer {
                        Text(intro).font(TypeRole.metadata.weight(.semibold)).foregroundStyle(Palette.accent)
                    }
                    Text(product.detail).font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Space.sm)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .strokeBorder(isSelected ? Palette.accent : Palette.separator, lineWidth: isSelected ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Purchase

    @ViewBuilder private var purchaseArea: some View {
        VStack(spacing: Space.sm) {
            switch state.purchaseStatus {
            case .pending:
                Label("Waiting for approval. You'll get Pro as soon as the purchase is approved.", systemImage: "hourglass")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.warning)
            case .succeeded:
                Label("Purchase complete.", systemImage: "checkmark.circle").foregroundStyle(Palette.accent)
            case .idle, .purchasing:
                EmptyView()
            }
            Button {
                guard let product = selected else { return }
                Task { await services.entitlements.purchase(product.id) }
            } label: {
                if state.purchaseStatus == .purchasing {
                    ProgressView()
                } else {
                    Text(purchaseTitle)
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(selected == nil || state.purchaseStatus == .purchasing)
            .accessibilityIdentifier("paywall.purchase")

            Button("Restore purchases") { Task { await services.entitlements.restore() } }
                .frame(minHeight: minTouchTarget)
                .disabled(state.purchaseStatus == .purchasing)
                .accessibilityIdentifier("paywall.restore")
        }
    }

    private var purchaseTitle: String {
        guard let product = selected else { return String(localized: "Continue") }
        if product.isSubscription {
            return product.introOffer?.localizedCaseInsensitiveContains("free") == true ? String(localized: "Start free trial") : String(localized: "Subscribe for \(product.displayPrice)")
        }
        return String(localized: "Buy once for \(product.displayPrice)")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Whisperer Pro is a universal purchase: buy it once and it unlocks iPhone, iPad and Mac with the same Apple Account. If you already bought Pro on the Mac, tap Restore purchases.")
            if products.contains(where: \.isSubscription) {
                Text("Subscriptions renew automatically at the price shown unless canceled at least 24 hours before the end of the current period. Your Apple Account is charged at confirmation, or when a free trial ends. Manage or cancel in Settings › Apple Account › Subscriptions.")
            }
            HStack(spacing: Space.md) {
                Link("Terms of Use", destination: URL(string: "https://whispererapp.com/terms")!)
                Link("Privacy Policy", destination: URL(string: "https://whispererapp.com/privacy")!)
            }
            .font(TypeRole.metadata.weight(.semibold))
            .frame(minHeight: minTouchTarget)
        }
        .font(TypeRole.metadata)
        .foregroundStyle(Palette.textSecondary)
    }
}

#Preview {
    Color.clear.sheet(isPresented: .constant(true)) {
        PaywallView(reason: "preview")
    }
    .environment(AppServices.preview())
}
