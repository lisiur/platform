//
//  ProjectsView.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import SwiftUI

/// Projects of the active ledger: a list that drills into a project detail
/// with the income/expense statement and the equal-split settlement.
struct ProjectsView: View {
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    @State private var isShowingNewProject = false

    var body: some View {
        Group {
            if let ledger = ledgerStore.activeLedger {
                projectList(ledger)
            } else {
                EmptyStateView(
                    message: L10n.string("dashboard.selectLedger", defaultValue: "Select a ledger to get started"),
                    systemImage: "folder"
                )
            }
        }
        .navigationTitle(Text(L10n.string("projects.title", defaultValue: "Projects")))
        .sheet(isPresented: $isShowingNewProject) {
            if ledgerStore.activeLedger != nil {
                NavigationStack {
                    ProjectFormView(project: nil)
                }
            }
        }
    }

    @ViewBuilder
    private func projectList(_ ledger: QianlaiLedger) -> some View {
        List {
            if projectStore.isLoading && projectStore.projects.isEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .appCardRow()
            } else if projectStore.projects.isEmpty {
                EmptyStateView(
                    message: L10n.string("projects.empty", defaultValue: "No projects yet. Create one to start recording together."),
                    systemImage: "folder.badge.plus"
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(projectStore.projects) { project in
                    NavigationLink {
                        ProjectDetailView(projectId: project.id)
                    } label: {
                        ProjectListRow(project: project)
                    }
            .appCardRow()
                }
            }
        }
        .appBackgroundSink()
        .toolbar {
            if ledger.isActive {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        isShowingNewProject = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .refreshable {
            await projectStore.load(ledgerId: ledger.id, force: true)
        }
        .task(id: ledger.id) {
            await projectStore.load(ledgerId: ledger.id)
        }
    }
}

private struct ProjectListRow: View {
    let project: QianlaiProject

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(project.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if project.isArchived {
                    Text(L10n.string("projects.archived", defaultValue: "Archived"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                }
            }
            HStack(spacing: 12) {
                Label("\(project.entryCount)", systemImage: "list.bullet")
                if let start = project.startDate {
                    Text(start, style: .date)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// One project: statement, settlement, and management actions. Re-resolves
/// the project from the store so edits stay live.
struct ProjectDetailView: View {
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    @Environment(ReportStore.self) private var reportStore
    @Environment(ToastCenter.self) private var toast
    @Environment(\.locale) private var locale

    let projectId: String

    /// When true, sets no title of its own — not even an empty inline
    /// one, which would override the enclosing page. The Dashboard uses
    /// this so its large title (the active scope's name) covers project
    /// scope too, while the Projects tab (where this view is also
    /// reachable) still gets the project name in the title.
    var hidesNavigationTitle: Bool = false

    @State private var isEditPresented = false
    @State private var confirmation: DetailAction?
    @State private var isLoadingReport = false
    /// The composition card's drill push payload — everything captured at
    /// tap time, pushed through the page-level destination below (a List
    /// row never registers destinations itself).
    @State private var statementDrill: ProjectEntryScope?

    private enum DetailAction: Hashable {
        case delete
    }

    /// Re-resolves the project from the active ledger's cached list so
    /// edits stay live — and background prefetches of other ledgers can
    /// never satisfy the lookup with a foreign project.
    private var project: QianlaiProject? {
        guard let ledgerId = ledgerStore.activeLedger?.id else { return nil }
        return projectStore.projects(for: ledgerId).first { $0.id == projectId }
    }

    private var ledger: QianlaiLedger? { ledgerStore.activeLedger }

    private var canManage: Bool {
        ledgerStore.activeLedger?.isActive == true
    }

    /// Single-user semantics: the install identity owns every ledger.
    private var isOwner: Bool {
        ledgerStore.activeLedger != nil
    }

    var body: some View {
        // The hidden-title variant must skip both the title and the
        // inline display mode so the enclosing Dashboard's large
        // scope-name title applies instead.
        if hidesNavigationTitle {
            detail
        } else {
            detail
                .navigationTitle(Text(project?.name ?? ""))
                .inlineNavigationBarTitle()
        }
    }

    private var detail: some View {
        Group {
            if let project, let ledger {
                content(project, ledger)
            } else {
                EmptyStateView(
                    message: L10n.string("projects.gone", defaultValue: "This project no longer exists."),
                    systemImage: "folder"
                )
            }
        }
        .toolbar {
            if let project {
                ToolbarItem(placement: .primaryAction) {
                    managementMenu(project)
                }
            }
        }
        .sheet(isPresented: $isEditPresented) {
            if let project {
                NavigationStack {
                    ProjectFormView(project: project)
                }
            }
        }
        .alert(
            Text(L10n.string("common.areYouSure", defaultValue: "Are you sure?")),
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            )
        ) {
            if let confirmation {
                switch confirmation {
                case .delete:
                    Button(L10n.string("projects.delete", defaultValue: "Delete Project"), role: .destructive) {
                        Task { await deleteProject() }
                    }
                }
            }
            Button(L10n.string("common.cancel", defaultValue: "Cancel"), role: .cancel) {}
        } message: {
            switch confirmation {
            case .delete:
                Text(L10n.string("projects.removeFooter", defaultValue: "Its records are kept but become unassigned."))
            case .none:
                Text("")
            }
        }
        .task(id: projectId) {
            guard let ledger else { return }
            isLoadingReport = true
            defer { isLoadingReport = false }
            await projectStore.loadReport(ledgerId: ledger.id, projectId: projectId)
        }
        // A post/update/delete elsewhere (quick-entry sheet, Journal tab)
        // bumps this epoch; this view's report lives in the shared project
        // store, invisible to those callers, so refetch it here — same
        // pattern as ProjectEntriesDetailView.
        .onChange(of: reportStore.journalEpoch) { _, _ in
            guard let ledger else { return }
            Task {
                isLoadingReport = true
                defer { isLoadingReport = false }
                await projectStore.loadReport(ledgerId: ledger.id, projectId: projectId)
            }
        }
        .navigationDestination(item: $statementDrill) { scope in
            if let ledger {
                ProjectEntriesDetailView(ledger: ledger, scope: scope)
            }
        }
    }

    @ViewBuilder
    private func content(_ project: QianlaiProject, _ ledger: QianlaiLedger) -> some View {
        List {
            if let report = projectStore.report, report.project.id == project.id {
                statementSection(project, ledger, report)
                settlementSection(project, ledger, report)
            } else if isLoadingReport {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            }
        }
        .appBackgroundSink()
        .refreshable {
            await projectStore.load(ledgerId: ledger.id, force: true)
            await projectStore.loadReport(ledgerId: ledger.id, projectId: project.id)
        }
    }

    /// The income & expense statement, presented as the composition card:
    /// the report's per-category rows reshaped into the donut + legend,
    /// with the card's own expense/income picker replacing the old
    /// two-block row list. A legend row or slice drills into that
    /// category's entries exactly as the old rows did.
    private func statementSection(
        _ project: QianlaiProject,
        _ ledger: QianlaiLedger,
        _ report: ProjectReport
    ) -> some View {
        Section {
            CategoryBreakdownCard(
                summary: Self.compositionSummary(report.statement),
                currency: ledger.currency,
                locale: locale,
                onSelectCategory: { drill in
                    statementDrill = .statement(
                        projectId: project.id,
                        type: drill.kind == .income ? .income : .expense,
                        accountId: drill.accountId,
                        parentAccountId: drill.parentAccountId,
                        title: drill.categoryLabel ?? flowTitle(drill.kind)
                    )
                },
                // The center total opens the whole flow's entries — the
                // total rows the card replaced used to drill the same
                // surface.
                onSelectTotal: { kind in
                    statementDrill = .statement(
                        projectId: project.id,
                        type: kind == .income ? .income : .expense,
                        accountId: nil,
                        parentAccountId: nil,
                        title: flowTitle(kind)
                    )
                }
            )
            // The card paints its own surface (the stats pages' rhythm):
            // clear row background, zero insets, and the vertical 8pt
            // that keeps iOS 26's section corner mask off the card's rim.
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .padding(.vertical, 8)
        }
    }

    /// A flow's display name — the total drill's pushed title and the
    /// category drill's fallback title.
    private func flowTitle(_ kind: QuickEntryKind?) -> String {
        kind == .income
            ? L10n.string("projects.totalIncome", defaultValue: "Income")
            : L10n.string("projects.totalExpense", defaultValue: "Expenses")
    }

    /// The statement rows reshaped for the composition card: the card runs
    /// on the category-summary row shape, so each statement row maps
    /// one-to-one (see `CategoryAmountRow.init(statementRow:)`).
    private static func compositionSummary(_ statement: IncomeStatement) -> CategorySummaryResponse {
        CategorySummaryResponse(
            expense: statement.expense.map { CategoryAmountRow(statementRow: $0) },
            income: statement.income.map { CategoryAmountRow(statementRow: $0) }
        )
    }

    private func settlementSection(
        _ project: QianlaiProject,
        _ ledger: QianlaiLedger,
        _ report: ProjectReport
    ) -> some View {
        Section {
            ForEach(report.settlement) { row in
                NavigationLink {
                    ProjectEntriesDetailView(
                        ledger: ledger,
                        scope: .settlement(projectId: project.id, userId: row.userId, name: row.name)
                    )
                } label: {
                    SettlementSummaryLabel(row: row, ledger: ledger)
                }
            .appCardRow()
            }
        } header: {
            Text(L10n.string("projects.settlement", defaultValue: "Settlement"))
        } footer: {
            Text(L10n.string(
                "projects.settlementFooter",
                defaultValue: "Entries tagged with people split among them; untagged entries split across everyone."
            ))
        }
    }

    @ViewBuilder
    private func managementMenu(_ project: QianlaiProject) -> some View {
        Menu {
            if canManage {
                Button {
                    isEditPresented = true
                } label: {
                    Label(L10n.string("projects.edit", defaultValue: "Edit"), systemImage: "pencil")
                }
                Button {
                    Task { await toggleArchive(project) }
                } label: {
                    if project.isActive {
                        Label(L10n.string("projects.archive", defaultValue: "Archive"), systemImage: "archivebox")
                    } else {
                        Label(L10n.string("projects.unarchive", defaultValue: "Unarchive"), systemImage: "arrow.up.bin")
                    }
                }
            }
            if isOwner {
                Button(role: .destructive) {
                    confirmation = .delete
                } label: {
                    Label(L10n.string("projects.delete", defaultValue: "Delete Project"), systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    private func toggleArchive(_ project: QianlaiProject) async {
        guard let ledger else { return }
        do {
            try await projectStore.setStatus(
                ledgerId: ledger.id,
                project,
                active: !project.isActive
            )
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func deleteProject() async {
        guard let ledger, let project else { return }
        do {
            try await projectStore.delete(ledgerId: ledger.id, project)
            toast.show(L10n.string("projects.deleteSuccess", defaultValue: "Project deleted"))
        } catch {
            toast.show(error.localizedDescription)
        }
    }

}

/// One person's settlement summary row, shared by the project page's
/// settlement rows and the person settlement detail page's header card:
/// avatar, name, and paid/share figures on the left, the signed balance as
/// the hero figure on the right — status caption above it
/// (receives/owes/settled), both tinted by the balance's sign. Chrome-free;
/// mounts carry the card surface.
struct SettlementSummaryLabel: View {
    let row: ProjectSettlementRow
    let ledger: QianlaiLedger

    var body: some View {
        HStack(spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.string("projects.paid", defaultValue: "Paid"))
                        Text(Money.format(abs(row.paid), currency: ledger.currency))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.string("projects.share", defaultValue: "Share"))
                        Text(Money.format(abs(row.share), currency: ledger.currency))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(balanceStatus)
                    .font(.caption)
                Text(Money.format(abs(row.balance), currency: ledger.currency))
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .monospacedDigit()
            }
            .foregroundStyle(row.balance > 0 ? Color.income : row.balance < 0 ? Color.expense : .secondary)
        }
    }

    /// Caption for the signed balance: positive means the member is owed,
    /// negative means they owe, zero means settled up.
    private var balanceStatus: String {
        if row.balance > 0 { return L10n.string("projects.balanceReceives", defaultValue: "Receives") }
        if row.balance < 0 { return L10n.string("projects.balanceOwes", defaultValue: "Owes") }
        return L10n.string("projects.balanceSettled", defaultValue: "Settled up")
    }

    /// Rounded monogram circle from the settlement rows.
    private var avatar: some View {
        let initial = String(row.name.prefix(1)).uppercased()
        return Text(initial)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(Circle().fill(Color.accentColor.opacity(0.85)))
            .clipShape(Circle())
    }
}

/// Creates or edits a project. Pass a project to edit it.
struct ProjectFormView: View {    @Environment(\.dismiss) private var dismiss
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    @Environment(ToastCenter.self) private var toast

    let project: QianlaiProject?

    @State private var name = ""
    @State private var description = ""
    @State private var hasStartDate = false
    @State private var startDate = Date()
    @State private var hasEndDate = false
    @State private var endDate = Date()
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(project: QianlaiProject?) {
        self.project = project
        _name = State(initialValue: project?.name ?? "")
        _description = State(initialValue: project?.description ?? "")
        _hasStartDate = State(initialValue: project?.startDate != nil)
        _startDate = State(initialValue: project?.startDate ?? Date())
        _hasEndDate = State(initialValue: project?.endDate != nil)
        _endDate = State(initialValue: project?.endDate ?? Date())
    }

    var body: some View {
        Form {
            Section {
                TextField(
                    L10n.string("projects.namePlaceholder", defaultValue: "e.g. Hawaii Trip"),
                    text: $name
                )
                TextField(
                    L10n.string("projects.descriptionPlaceholder", defaultValue: "What is this project about?"),
                    text: $description,
                    axis: .vertical
                )
                .lineLimit(3...)
            } header: {
                Text(L10n.string("projects.details", defaultValue: "Details"))
            }

            Section {
                Toggle(isOn: $hasStartDate) {
                    Text(L10n.string("projects.startDate", defaultValue: "Start Date"))
                }
                if hasStartDate {
                    DatePicker(
                        L10n.string("projects.startDate", defaultValue: "Start Date"),
                        selection: $startDate,
                        displayedComponents: [.date]
                    )
                }
                Toggle(isOn: $hasEndDate) {
                    Text(L10n.string("projects.endDate", defaultValue: "End Date"))
                }
                if hasEndDate {
                    DatePicker(
                        L10n.string("projects.endDate", defaultValue: "End Date"),
                        selection: $endDate,
                        in: (hasStartDate ? startDate : .distantPast)...,
                        displayedComponents: [.date]
                    )
                }
            } header: {
                Text(L10n.string("projects.schedule", defaultValue: "Schedule"))
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }
        }
        .navigationTitle(Text(project == nil ? L10n.string("projects.create", defaultValue: "New Project") : L10n.string("projects.edit", defaultValue: "Edit Project")))
        .inlineNavigationBarTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L10n.string("common.cancel", defaultValue: "Cancel")) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await save() }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L10n.string("common.save", defaultValue: "Save"))
                    }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
            }
        }
    }

    private func save() async {
        guard let ledger = ledgerStore.activeLedger else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = hasStartDate ? Calendar.current.startOfDay(for: startDate) : nil
            var end: Date?
            if let endOfDay = hasEndDate ? Calendar.current.startOfDay(for: endDate) : nil {
                end = Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: endOfDay)
            }
            if let project {
                try await projectStore.update(
                    ledgerId: ledger.id,
                    project,
                    name: trimmedName,
                    description: trimmedDescription.isEmpty ? nil : trimmedDescription,
                    startDate: start,
                    endDate: end
                )
                toast.show(L10n.string("projects.updateSuccess", defaultValue: "Project updated"))
            } else {
                try await projectStore.create(
                    ledgerId: ledger.id,
                    name: trimmedName,
                    description: trimmedDescription.isEmpty ? nil : trimmedDescription,
                    startDate: start,
                    endDate: end
                )
                toast.show(L10n.string("projects.createSuccess", defaultValue: "Project created"))
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
