//
//  WorkspaceSidebar.swift
//  Whisperer
//
//  The Workspace's left navigation. Two widths: the full sidebar (icon, name, stats) and a slim icon
//  rail that gives the room back on a small screen. The icons never move between the two, so
//  collapsing reads as the labels folding away rather than the sidebar being replaced.
//
//  A window narrower than `autoCollapseBelow` starts collapsed; the first time the user picks a
//  width themselves that choice is stored and wins from then on.
//

import SwiftUI

// MARK: - Mode

nonisolated enum WorkspaceSidebarMode {
    static let storageKey = "workspace.sidebarCollapsed"
    static let expandedWidth: CGFloat = 220
    static let railWidth: CGFloat = 68
    /// Below this window width, with no choice made yet, the sidebar starts as a rail.
    static let autoCollapseBelow: CGFloat = 1100
    /// Smallest window the Workspace is laid out for with each sidebar.
    static let minWindowWidthExpanded: CGFloat = 1060
    static let minWindowWidthRail: CGFloat = 790

    /// The user's own choice, or nil when they have never picked one.
    static func storedChoice(in defaults: UserDefaults = .standard) -> Bool? {
        defaults.object(forKey: storageKey) as? Bool
    }

    static func store(_ collapsed: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(collapsed, forKey: storageKey)
    }

    static func isCollapsed(userChoice: Bool?, windowWidth: CGFloat) -> Bool {
        userChoice ?? (windowWidth > 0 && windowWidth < autoCollapseBelow)
    }

    static func width(collapsed: Bool) -> CGFloat { collapsed ? railWidth : expandedWidth }
    static func minWindowWidth(collapsed: Bool) -> CGFloat { collapsed ? minWindowWidthRail : minWindowWidthExpanded }
}

// MARK: - Sidebar

struct WorkspaceSidebar: View {
    @Binding var selection: HistorySidebarItem
    let collapsed: Bool
    let statistics: HistoryStatistics?
    let onToggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            brandHeader
            // Taller than a short window (13 items + stats ≈ 900pt): shed the stats card first, then scroll.
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) {
                    navItems
                    Spacer(minLength: 12)
                    if let statistics, !collapsed { statsCard(statistics) }
                    footer
                }
                VStack(spacing: 0) {
                    navItems
                    Spacer(minLength: 8)
                    footer
                }
                ScrollView(.vertical, showsIndicators: false) {
                    navItems.padding(.bottom, 12)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            // Pinned: reachable however short the window is.
            CollapseToggle(collapsed: collapsed, colorScheme: colorScheme, action: onToggle)
                .padding(.horizontal, 12).padding(.bottom, 12).padding(.top, 4)
                .uiTestFrame("workspace.sidebar.toggle")
        }
        .frame(width: WorkspaceSidebarMode.width(collapsed: collapsed))
        .background(WhispererColors.sidebarBackground(colorScheme))
        .clipped()
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.88), value: collapsed)
    }

    // MARK: Items

    private var navItems: some View {
        VStack(spacing: 4) {
            ForEach(HistorySidebarItem.visibleItems) { item in
                SidebarNavItem(item: item, isSelected: selection == item, collapsed: collapsed, colorScheme: colorScheme) {
                    withAnimation(.spring(response: 0.3)) { selection = item }
                }
                .uiTestFrame("workspace.nav.\(item.rawValue)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    // MARK: Header

    private var brandHeader: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(LinearGradient(colors: [WhispererColors.accentBlue.opacity(0.18), WhispererColors.accentPurple.opacity(0.10)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 36, height: 36)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(WhispererColors.accentBlue.opacity(0.25), lineWidth: 0.5))
                    .shadow(color: WhispererColors.accentBlue.opacity(0.15), radius: 6, y: 2)
                Image(systemName: "waveform")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(LinearGradient(colors: [WhispererColors.accentBlue, WhispererColors.accentPurple],
                                                    startPoint: .top, endPoint: .bottom))
            }
            if !collapsed {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Whisperer")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundColor(WhispererColors.primaryText(colorScheme))
                    Text("Workspace")
                        .font(.system(size: 11))
                        .foregroundColor(WhispererColors.secondaryText(colorScheme))
                }
                .lineLimit(1)
                .transition(.opacity)
                Spacer(minLength: 0)
            }
        }
        // 16 leaves the 36pt mark centred in the 68pt rail; 20 is the full sidebar's inset.
        .padding(.leading, collapsed ? 16 : 20).padding(.trailing, collapsed ? 16 : 20)
        .frame(height: 84, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WhispererColors.sidebarBackground(colorScheme))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Whisperer Workspace")
    }

    // MARK: Footer

    private var footer: some View {
        Group { if !collapsed { versionLabel } }
    }

    private var versionLabel: some View {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return Text("Whisperer v\(version) (\(build))")
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(WhispererColors.secondaryText(colorScheme).opacity(0.4))
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }

    // MARK: Stats

    private func statsCard(_ stats: HistoryStatistics) -> some View {
        VStack(spacing: 14) {
            statRow("RECORDINGS", "\(stats.totalRecordings)", WhispererColors.accentBlue)
            statRow("WORDS", Self.compact(stats.totalWords), .red)
            statRow("AVG WPM", "\(stats.averageWPM)", .orange)
            statRow("DAYS", "\(stats.totalDays)", .cyan)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(LinearGradient(colors: [WhispererColors.accent.opacity(colorScheme == .dark ? 0.1 : 0.06),
                                              WhispererColors.accent.opacity(colorScheme == .dark ? 0.04 : 0.02),
                                              WhispererColors.cardBackground(colorScheme)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(LinearGradient(colors: [WhispererColors.accent.opacity(0.2), WhispererColors.accent.opacity(0.08)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
        )
        .shadow(color: WhispererColors.accent.opacity(colorScheme == .dark ? 0.08 : 0.04), radius: 8, y: 2)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func statRow(_ label: String, _ value: String, _ color: Color) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(WhispererColors.secondaryText(colorScheme))
                .tracking(0.8)
            Spacer()
            Text(value)
                .font(.system(size: 16, weight: .light, design: .rounded))
                .foregroundColor(color)
        }
    }

    static func compact(_ number: Int) -> String {
        number >= 1000 ? String(format: "%.1fK", Double(number) / 1000) : "\(number)"
    }
}

// MARK: - Collapse toggle

/// "Collapse" at the foot of the full sidebar, a bare icon in the rail. Same place, same glyph.
private struct CollapseToggle: View {
    let collapsed: Bool
    let colorScheme: ColorScheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)
                    .rotation3DEffect(.degrees(collapsed ? 180 : 0), axis: (x: 0, y: 1, z: 0))
                if !collapsed {
                    Text("Collapse").font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                    Text("⌘\\").font(.system(size: 11, weight: .medium)).opacity(0.5)
                }
            }
            .foregroundColor(hovering ? WhispererColors.primaryText(colorScheme) : WhispererColors.secondaryText(colorScheme))
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? WhispererColors.elevatedBackground(colorScheme) : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain).pointerOnHover()
        .onHover { inside in withAnimation(.easeInOut(duration: 0.15)) { hovering = inside } }
        .help(collapsed ? "Expand the sidebar (⌘\\)" : "Collapse to icons (⌘\\)")
        .accessibilityLabel(collapsed ? "Expand sidebar" : "Collapse sidebar")
    }
}

// MARK: - Navigation item

struct SidebarNavItem: View {
    let item: HistorySidebarItem
    let isSelected: Bool
    var collapsed = false
    let colorScheme: ColorScheme
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: item.icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(item.color)
                    .frame(width: 20)

                if !collapsed {
                    Text(item.rawValue)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(isSelected || isHovered ? WhispererColors.primaryText(colorScheme) : WhispererColors.secondaryText(colorScheme))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? item.color.opacity(0.15) : (isHovered ? WhispererColors.elevatedBackground(colorScheme) : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? item.color.opacity(0.3) : Color.clear, lineWidth: 1)
            )
            .shadow(color: isSelected ? item.color.opacity(0.06) : Color.clear, radius: 4, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain).pointerOnHover()
        .onHover { hovering in withAnimation(.easeInOut(duration: 0.15)) { isHovered = hovering } }
        // An icon alone says little: the rail names each item on hover and to VoiceOver.
        .help(collapsed ? item.rawValue : "")
        .accessibilityLabel(item.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
