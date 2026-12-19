//
//  LedgerSwitcher.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import SwiftUI

/// Toolbar menu that shows the active ledger and switches between ledgers
/// and their projects. Two sections: "My Ledgers" for the ledgers (the
/// install identity owns them all) and "My Projects" for the projects the
/// user created (across every ledger), so the quick-entry sheet's target
/// picker can pin a project.
struct LedgerSwitcherMenu: View {
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    /// Presentation state owned by the enclosing surface when set. A sheet
    /// attached inside `ToolbarItem` content is cancelled when the toolbar
    /// rebuilds mid-presentation — with no active ledger, the manage sheet's
    /// ledger load flips DashboardView's loading branch and dismisses it
    /// instantly — so the toolbar owner presents it from its stable surface
    /// instead. nil keeps the sheet here for toolbar-less contexts.
    var isShowingManage: Binding<Bool>? = nil
    /// Bare `arrow.left.arrow.right` icon label for surfaces that already
    /// name the active scope elsewhere — the dashboard's large title shows
    /// the ledger/project name, so a text label would repeat it. The
    /// default keeps the text label, which is the only scope indicator on
    /// other mounts (the quick-entry sheet picks its posting target here).
    var iconOnly: Bool = false
    @State private var isPresentingManageInternally = false

    private var ownLedgers: [QianlaiLedger] {
        ledgerStore.activeLedgers
    }

    /// One "My Projects" row — a project the user created, paired with its
    /// containing ledger so the tap can switch both the ledger and the
    /// project scope.
    private struct ProjectEntry: Identifiable {
        let project: QianlaiProject
        let ledger: QianlaiLedger

        var id: String { "p-\(ledger.id)-\(project.id)" }
    }

    /// The user's projects, across every active ledger — `activeProjects`:
    /// an archived project can't take new entries, and this menu is the
    /// quick-entry sheet's target picker. Ledgers whose project lists
    /// haven't loaded yet simply contribute nothing.
    private var ownProjects: [ProjectEntry] {
        ledgerStore.activeLedgers.flatMap { ledger in
            projectStore.activeProjects(for: ledger.id)
                .map { ProjectEntry(project: $0, ledger: ledger) }
        }
    }

    /// Every active ledger can contribute to "My Projects", so all of their
    /// project lists need loading. Stable key so the per-ledger projects
    /// task refires when ledgers appear or disappear (e.g. after `load()`).
    private var allLedgerIdsKey: String {
        ledgerStore.activeLedgers.map(\.id).joined(separator: "|")
    }

    var body: some View {
        // Owner-presented mode attaches no sheet: the owner shows it from a
        // surface that survives toolbar rebuilds.
        if isShowingManage != nil {
            switcher
        } else {
            switcher
                .sheet(isPresented: $isPresentingManageInternally) {
                    manageSheet
                }
        }
    }

    @ViewBuilder
    private var manageSheet: some View {
        NavigationStack {
            LedgersView()
        }
    }

    private var switcher: some View {
        Menu {
            if !ownLedgers.isEmpty {
                Section(L10n.string("ledgerSwitcher.myLedgers", defaultValue: "My Ledgers")) {
                    ForEach(ownLedgers) { ledger in
                        ledgerButton(for: ledger)
                    }
                }
            }
            if !ownProjects.isEmpty {
                Section(L10n.string("ledgerSwitcher.myProjects", defaultValue: "My Projects")) {
                    ForEach(ownProjects) { entry in
                        projectButton(for: entry.project, in: entry.ledger)
                    }
                }
            }
            Section {
                Button {
                    if let isShowingManage {
                        isShowingManage.wrappedValue = true
                    } else {
                        isPresentingManageInternally = true
                    }
                } label: {
                    Label(L10n.string("ledgerSwitcher.manage", defaultValue: "Manage Ledgers"), systemImage: "gearshape")
                }
            }
        } label: {
            if iconOnly {
                Image(systemName: "arrow.left.arrow.right")
                    .accessibilityLabel(
                        L10n.string("ledgerSwitcher.title", defaultValue: "Switch Ledger or Project")
                    )
            } else {
                HStack(spacing: 4) {
                    Image(systemName: isProjectScoped ? "folder" : "text.book.closed")
                    Text(switcherLabel)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
        .task(id: ledgerStore.activeLedger?.id) {
            // Make sure the active ledger's projects are loaded so the
            // switcher label (which reads `projectStore.scopedProject(in:)`)
            // stays in sync. Only `load` updates the mirror in `projects`;
            // the prefetch below never does.
            if let id = ledgerStore.activeLedger?.id {
                await projectStore.load(ledgerId: id)
            }
        }
        .task(id: allLedgerIdsKey) {
            // Prefetch projects for every other active ledger so "My
            // Projects" can list them across all ledgers. Prefetch only
            // fills the per-ledger cache — writing the `projects` mirror
            // here would race the active-ledger load and could surface
            // another ledger's project on the dashboard.
            let activeId = ledgerStore.activeLedger?.id
            for ledger in ledgerStore.activeLedgers where ledger.id != activeId {
                await projectStore.prefetch(ledgerId: ledger.id)
            }
        }
    }

    /// True when the toolbar label/icon should reflect project scope — an
    /// explicit selection.
    private var isProjectScoped: Bool {
        guard let ledger = ledgerStore.activeLedger else { return false }
        return projectStore.scopedProject(in: ledger.id) != nil
    }

    /// Project-scoped users see the scoped project instead of the ledger
    /// name, with a sensible fallback while the project list hasn't loaded
    /// yet. Resolved against the active ledger's cached list so background
    /// prefetches can't surface another ledger's project.
    private var switcherLabel: String {
        guard let ledger = ledgerStore.activeLedger else {
            return L10n.string("ledger.none", defaultValue: "No ledger")
        }
        if let project = projectStore.scopedProject(in: ledger.id) {
            return project.name
        }
        return ledger.name
    }

    private func ledgerButton(for ledger: QianlaiLedger) -> some View {
        Button {
            // A ledger-row tap always means ledger-wide scope — drop any
            // project selection so the user can exit a scoped project.
            projectStore.select(nil)
            ledgerStore.setActive(ledger.id)
        } label: {
            // Menu flattening rules (SwiftUI Menu docs): the first Image is
            // the row icon, the first Text the title, and the second Text
            // renders as the system-styled subtitle. Wrapping these in
            // stacks or a Label would drop the subtitle.
            Image(systemName: "text.book.closed")
            Text(ledger.name)
            Text(subtitle(for: ledger))
        }
    }

    /// The switcher row's subtitle: description, then currency.
    private func subtitle(for ledger: QianlaiLedger) -> String {
        var parts: [String] = []
        if let description = ledger.description, !description.isEmpty {
            parts.append(description)
        }
        parts.append(ledger.currency)
        return parts.joined(separator: " · ")
    }

    private func projectButton(for project: QianlaiProject, in ledger: QianlaiLedger) -> some View {
        Button {
            ledgerStore.setActive(ledger.id)
            projectStore.select(project.id)
        } label: {
            Image(systemName: "folder")
            Text(project.name)
            Text(projectSubtitle(project, in: ledger))
        }
    }

    /// The single subtitle slot for a project row: the description, else
    /// the hosting ledger's name.
    private func projectSubtitle(_ project: QianlaiProject, in ledger: QianlaiLedger) -> String {
        project.description ?? ledger.name
    }
}
