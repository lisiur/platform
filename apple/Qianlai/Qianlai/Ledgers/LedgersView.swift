//
//  LedgersView.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import SwiftUI

/// Ledger management: create, join by share code, edit, set default,
/// archive/unarchive, delete, leave, and open the members manager.
struct LedgersView: View {
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    @Environment(LedgerTransferStore.self) private var transferStore
    @Environment(LocalTransferStore.self) private var localTransfer
    @Environment(AuthManager.self) private var authManager
    @Environment(ToastCenter.self) private var toast
    @State private var editingLedger: QianlaiLedger?
    /// The import sheet's destination, fixed by where it was opened from:
    /// the toolbar restores into a new ledger (cloud or local — the
    /// landing menu picks), a row merges into that one.
    @State private var importTarget: ImportTarget?
    @State private var exportingLedger: QianlaiLedger?
    @State private var localExportingLedger: QianlaiLedger?
    @State private var upgradingLedger: QianlaiLedger?
    @State private var isShowingCreate = false
    @State private var membersLedger: QianlaiLedger?
    @State private var ledgerPendingDelete: QianlaiLedger?
    @State private var ledgerPendingLeave: QianlaiLedger?
    @State private var projectPendingLeave: QianlaiProject?

    /// When true, every guest-ledger row is replaced by one row per project
    /// the user was invited to in that ledger — the project name replaces
    /// the ledger name. Used by the toolbar switcher so project-scoped
    /// guests never see ledger names for ledgers they've only been invited
    /// to a project of.
    private let expandGuestLedgers: Bool

    init(expandGuestLedgers: Bool = false) {
        self.expandGuestLedgers = expandGuestLedgers
    }

    /// Where an import sheet lands. Distinct from the store's own
    /// `LedgerImportTarget` so the sheet binding stays `Identifiable`
    /// without teaching the store about SwiftUI. `.newLocal` is T3.3's
    /// landing extension; `.mergeLocal` is ISSUE-477's — a local ledger
    /// row's merge runs locally, the cloud new/merge pair is untouched
    /// (AC6.2).
    private enum ImportTarget: Identifiable {
        case new
        case newLocal
        case merge(QianlaiLedger)
        case mergeLocal(QianlaiLedger)

        var id: String {
            switch self {
            case .new: return "new"
            case .newLocal: return "newLocal"
            case .merge(let ledger): return "merge-\(ledger.id)"
            case .mergeLocal(let ledger): return "mergeLocal-\(ledger.id)"
            }
        }

        var transferTarget: LedgerImportTarget? {
            switch self {
            case .new: return .new(name: nil)
            case .newLocal: return nil
            case .merge(let ledger): return .merge(ledgerId: ledger.id)
            case .mergeLocal: return nil
            }
        }
    }

    /// One row in the manage list — either a ledger or a project. The enum
    /// lets `ForEach` render ledger and project rows side-by-side without
    /// needing two `Section`s.
    private enum Entry: Identifiable {
        case ledger(QianlaiLedger)
        case project(QianlaiProject, ledger: QianlaiLedger)

        var id: String {
            switch self {
            case .ledger(let ledger): return "l-\(ledger.id)"
            case .project(let project, _): return "p-\(project.id)"
            }
        }

        var ledger: QianlaiLedger {
            switch self {
            case .ledger(let ledger): return ledger
            case .project(_, let ledger): return ledger
            }
        }
    }

    /// Active ledgers the user owns (`LedgerPolicy.isOwner`). Rendered in the
    /// "My Ledgers" section.
    private var ownActiveLedgers: [QianlaiLedger] {
        ledgerStore.activeLedgers.filter { LedgerPolicy.isOwner($0.myRole) }
    }

    /// Active ledgers / projects the user joined but doesn't own. Editor /
    /// viewer roles stay as ledger rows; guest-ledger rows explode into the
    /// projects the user was invited to (when `expandGuestLedgers` is on).
    private var joinedActiveEntries: [Entry] {
        ledgerStore.activeLedgers.flatMap { ledger -> [Entry] in
            if LedgerPolicy.isOwner(ledger.myRole) {
                return []
            }
            if ledger.isGuest {
                if expandGuestLedgers {
                    let projects = projectStore.projects(for: ledger.id)
                    if projects.isEmpty {
                        return [.ledger(ledger)]
                    }
                    return projects.map { Entry.project($0, ledger: ledger) }
                }
                return [.ledger(ledger)]
            }
            return [.ledger(ledger)]
        }
    }

    /// Archived rows: own archived ledgers stay as ledger rows, joined
    /// archived ledgers explode into their projects when
    /// `expandGuestLedgers` is on (matching the active-section rules).
    private var archivedEntries: [Entry] {
        ledgerStore.archivedLedgers.flatMap { ledger -> [Entry] in
            if expandGuestLedgers, ledger.isGuest {
                let projects = projectStore.projects(for: ledger.id)
                if projects.isEmpty {
                    return [.ledger(ledger)]
                }
                return projects.map { Entry.project($0, ledger: ledger) }
            }
            return [.ledger(ledger)]
        }
    }

    private var hasVisibleContent: Bool {
        !ownActiveLedgers.isEmpty || !joinedActiveEntries.isEmpty || !archivedEntries.isEmpty
    }

    var body: some View {
        List {
            if ledgerStore.isLoading, !hasVisibleContent {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowSeparator(.hidden)
                .appCardRow()
            } else if let error = ledgerStore.loadError, !hasVisibleContent {
                ErrorRetryView(message: error) {
                    Task { await ledgerStore.load() }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else if !hasVisibleContent {
                EmptyStateView(
                    message: L10n.string("ledgers.empty", defaultValue: "No ledgers yet. Create one or join with a share code."),
                    systemImage: "text.book.closed"
                )
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                if !ownActiveLedgers.isEmpty {
                    Section(L10n.string("ledgerSwitcher.myLedgers", defaultValue: "My Ledgers")) {
                        ForEach(ownActiveLedgers) { ledger in
                            row(ledger)
                        }
                    }
                }
                if !joinedActiveEntries.isEmpty {
                    Section(L10n.string("ledgerSwitcher.joined", defaultValue: "Joined")) {
                        ForEach(joinedActiveEntries) { entry in
                            switch entry {
                            case .ledger(let ledger):
                                row(ledger)
                            case .project(let project, let ledger):
                                projectRow(project, in: ledger)
                            }
                        }
                    }
                }
                if !archivedEntries.isEmpty {
                    Section(L10n.string("status.archived", defaultValue: "Archived")) {
                        ForEach(archivedEntries) { entry in
                            switch entry {
                            case .ledger(let ledger):
                                row(ledger)
                            case .project(let project, let ledger):
                                projectRow(project, in: ledger)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(Text(L10n.string("ledgers.title", defaultValue: "Ledgers")))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isShowingCreate = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text(L10n.string("ledgers.create", defaultValue: "Create Ledger")))
            }
            ToolbarItem(placement: .secondaryAction) {
                // Import is account-level — the file brings its own
                // ledger — so it lives on the toolbar rather than on any
                // one row. The landing menu is T3.3's extension: restore
                // as a new CLOUD ledger (the original behavior), or
                // import as a new LOCAL ledger. Merge stays row-level,
                // routed by the row's storage (ISSUE-477: local rows
                // merge locally, cloud rows keep the server merge).
                Menu {
                    Button {
                        transferStore.resetImport()
                        importTarget = .new
                    } label: {
                        Label(
                            L10n.string("transfer.import.landing.cloud", defaultValue: "恢复为新云账本"),
                            systemImage: "icloud.and.arrow.down"
                        )
                    }
                    Button {
                        localTransfer.resetImport()
                        importTarget = .newLocal
                    } label: {
                        Label(
                            L10n.string("transfer.import.landing.local", defaultValue: "导入为本地账本"),
                            systemImage: "internaldrive"
                        )
                    }
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .accessibilityLabel(Text(L10n.string("transfer.import.title", defaultValue: "Import Ledger")))
            }
        }
        .task {
            await ledgerStore.load()
            // In project mode, pre-fetch the projects for every guest ledger
            // so the rows render as project entries instead of falling back
            // to the placeholder ledger row. Prefetch only fills the
            // per-ledger cache — ledgers here may not be the active one.
            if expandGuestLedgers {
                let guestLedgers = ledgerStore.ledgers.filter { $0.isGuest }
                for ledger in guestLedgers {
                    await projectStore.prefetch(ledgerId: ledger.id)
                }
            }
        }
        .sheet(isPresented: $isShowingCreate) {
            NavigationStack {
                LedgerFormView(ledger: nil)
            }
        }
        .sheet(item: $editingLedger) { ledger in
            NavigationStack {
                LedgerFormView(ledger: ledger)
            }
        }
        .sheet(item: $membersLedger) { ledger in
            NavigationStack {
                MembersView(ledger: ledger)
            }
        }
        .sheet(item: $exportingLedger) { ledger in
            LedgerExportView(ledger: ledger)
        }
        .sheet(item: $localExportingLedger) { ledger in
            LocalLedgerExportView(ledger: ledger)
        }
        .sheet(item: $upgradingLedger) { ledger in
            LocalLedgerUpgradeView(ledger: ledger)
        }
        .sheet(item: $importTarget) { target in
            switch target {
            case .newLocal:
                LedgerLocalImportView()
            case .mergeLocal(let ledger):
                LedgerLocalImportView(mode: .merge(ledger))
            case .new, .merge:
                if let transferTarget = target.transferTarget {
                    LedgerImportView(target: transferTarget)
                }
            }
        }
        .alert(
            L10n.string("ledgers.delete", defaultValue: "Delete"),
            isPresented: Binding(
                get: { ledgerPendingDelete != nil },
                set: { if !$0 { ledgerPendingDelete = nil } }
            )
        ) {
            Button(L10n.string("common.delete", defaultValue: "Delete"), role: .destructive) {
                if let ledger = ledgerPendingDelete {
                    Task {
                        do {
                            try await ledgerStore.delete(ledger)
                            toast.show(L10n.string("ledgers.deleteSuccess", defaultValue: "Ledger deleted"))
                        } catch {
                            toast.show(error.localizedDescription)
                        }
                    }
                }
                ledgerPendingDelete = nil
            }
            Button(L10n.string("common.cancel", defaultValue: "Cancel"), role: .cancel) { ledgerPendingDelete = nil }
        } message: {
            if let ledger = ledgerPendingDelete {
                // AC7.1's pinned warning rides the LOCAL branch: the delete
                // cascades through the ledger's iCloud zone, so the ledger
                // disappears on every signed-in device — the copy says so
                // before the destructive tap. Cloud keeps its long-standing
                // copy (its removal semantics are unchanged).
                Text(
                    ledger.isLocal
                        ? L10n.string(
                            "ledgers.deleteConfirm.local",
                            defaultValue: "删除「%@」？本账本数据将从本机与 iCloud 一并移除，并在此账本登录的所有设备上消失。此操作不可逆。",
                            ledger.name
                        )
                        : L10n.string("ledgers.deleteConfirm", defaultValue: "Delete “%@”? Its accounts, entries, and members will be permanently removed.", ledger.name)
                )
            }
        }
        .alert(
            L10n.string("ledgers.leave", defaultValue: "Leave Ledger"),
            isPresented: Binding(
                get: { ledgerPendingLeave != nil },
                set: { if !$0 { ledgerPendingLeave = nil } }
            )
        ) {
            Button(L10n.string("ledgers.leave", defaultValue: "Leave"), role: .destructive) {
                if let ledger = ledgerPendingLeave {
                    Task {
                        do {
                            try await ledgerStore.leave(ledger)
                            toast.show(L10n.string("ledgers.leaveSuccess", defaultValue: "You left the ledger"))
                        } catch {
                            toast.show(error.localizedDescription)
                        }
                    }
                }
                ledgerPendingLeave = nil
            }
            Button(L10n.string("common.cancel", defaultValue: "Cancel"), role: .cancel) { ledgerPendingLeave = nil }
        } message: {
            Text(L10n.string("ledgers.leaveConfirm", defaultValue: "Leave this ledger? Rejoining requires a new share code."))
        }
        .alert(
            L10n.string("projects.leave", defaultValue: "Leave Project"),
            isPresented: Binding(
                get: { projectPendingLeave != nil },
                set: { if !$0 { projectPendingLeave = nil } }
            )
        ) {
            Button(L10n.string("projects.leave", defaultValue: "Leave"), role: .destructive) {
                if let project = projectPendingLeave {
                    let ledgerId = project.ledgerId
                    let projectId = project.id
                    Task {
                        do {
                            // Shared with the project detail page's leave:
                            // refreshes the ledger list (a guest leaving
                            // their last project loses the ledger itself),
                            // force-refreshes this ledger's project rows,
                            // and re-resolves the active scope when the
                            // left ledger was the active one.
                            try await projectStore.leaveAndReselect(
                                ledgerId: ledgerId,
                                projectId: projectId,
                                in: ledgerStore
                            )
                            toast.show(L10n.string("projects.leftProject", defaultValue: "You left the project"))
                        } catch {
                            toast.show(error.localizedDescription)
                        }
                    }
                }
                projectPendingLeave = nil
            }
            Button(L10n.string("common.cancel", defaultValue: "Cancel"), role: .cancel) { projectPendingLeave = nil }
        } message: {
            Text(L10n.string("projects.leaveConfirm", defaultValue: "Leave this project? Rejoining requires a new share code."))
        }
    }

    private func row(_ ledger: QianlaiLedger) -> some View {
        let isOwner = LedgerPolicy.isOwner(ledger.myRole)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if ledger.isDefault {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
                Text(ledger.name)
                    .font(.body.weight(.medium))
                if ledger.isLocal {
                    // AC1.1's marker: local ledgers are distinguishable at
                    // a glance from cloud ledgers — including the same-named
                    // pair (a synced-in ledger from another device or a
                    // pre-uninstall install must never read as a duplicate).
                    BadgeView(text: L10n.string("ledgers.local", defaultValue: "本地"), color: .blue)
                }
                if ledger.shared {
                    BadgeView(text: L10n.string("ledgers.shared", defaultValue: "Shared"), outlined: true)
                }
                Spacer()
                RowMoreMenu {
                    ledgerRowMenuItems(ledger)
                }
            }
            HStack(spacing: 8) {
                Text(ledger.currency)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(ledger.myRole.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label("\(ledger.membersCount)", systemImage: "person.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if ledger.isArchived {
                    BadgeView(text: L10n.string("status.archived", defaultValue: "Archived"), color: .orange)
                }
            }
            if let description = ledger.description, !description.isEmpty {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if isOwner {
                editingLedger = ledger
            }
        }
        .contextMenu {
            ledgerRowMenuItems(ledger)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            editAction(ledger)
            membersAction(ledger)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if isOwner {
                deleteAction(ledger)
                archiveAction(ledger)
            } else {
                leaveAction(ledger)
            }
        }
        .appCardRow()
    }

    /// Project row used when a guest-ledger entry explodes into its
    /// projects. Mirrors the ledger row's metadata layout but uses the
    /// project's name and member list, and only exposes the actions a
    /// guest actually has (leave, members).
    private func projectRow(_ project: QianlaiProject, in ledger: QianlaiLedger) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(project.name)
                    .font(.body.weight(.medium))
                Spacer()
                RowMoreMenu {
                    projectRowMenuItems(project, in: ledger)
                }
            }
            HStack(spacing: 8) {
                Text(ledger.currency)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(ledger.myRole.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label("\(project.members.count)", systemImage: "person.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if project.isArchived {
                    BadgeView(text: L10n.string("status.archived", defaultValue: "Archived"), color: .orange)
                }
            }
            if let description = project.description, !description.isEmpty {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .contextMenu {
            projectRowMenuItems(project, in: ledger)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            membersAction(ledger)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                projectPendingLeave = project
            } label: {
                Label(L10n.string("projects.leave", defaultValue: "Leave"), systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
        .appCardRow()
    }

    // Shared row actions used by both the context menu and the swipe actions.
    private func membersAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            membersLedger = ledger
        } label: {
            Label(
                L10n.string("ledgers.members", defaultValue: "Members"),
                systemImage: "person.2"
            )
        }
    }

    private func editAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            editingLedger = ledger
        } label: {
            Label(
                L10n.string("ledgers.edit", defaultValue: "Edit"),
                systemImage: "pencil"
            )
        }
        .tint(.indigo)
    }

    private func archiveAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            Task { await toggleArchive(ledger) }
        } label: {
            Label(
                L10n.string(
                    ledger.isActive
                        ? L10n.Entry("ledgers.archive", "Archive")
                        : .init("ledgers.unarchive", "Unarchive")
                ),
                systemImage: ledger.isActive ? "archivebox" : "archivebox.fill"
            )
        }
        .tint(.orange)
    }

    private func deleteAction(_ ledger: QianlaiLedger) -> some View {
        Button(role: .destructive) {
            ledgerPendingDelete = ledger
        } label: {
            Label(
                L10n.string("ledgers.delete", defaultValue: "Delete"),
                systemImage: "trash"
            )
        }
    }

    /// Export routes by storage (T3.4): a local ledger's backup is built
    /// locally (the server doesn't know it); a cloud ledger keeps the
    /// server export. Both read-only — archived ledgers export too.
    private func exportAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            if ledger.isLocal {
                localTransfer.resetExport()
                localExportingLedger = ledger
            } else {
                transferStore.resetExport()
                exportingLedger = ledger
            }
        } label: {
            Label(
                L10n.string("transfer.export.title", defaultValue: "Export Ledger"),
                systemImage: "square.and.arrow.up"
            )
        }
        .tint(.blue)
    }

    /// The upgrade entry (T3.2) — the local ledger's one server-facing
    /// surface: visible always on local rows, the sheet walks the
    /// login-first gate itself (AC9.3).
    private func upgradeAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            localTransfer.resetUpgrade()
            upgradingLedger = ledger
        } label: {
            Label(
                L10n.string("localTransfer.upgrade.title", defaultValue: "升级为云账本"),
                systemImage: "icloud.and.arrow.up"
            )
        }
        .tint(.indigo)
    }

    /// Merging an import writes entries into this ledger, so it needs what
    /// posting does — an active ledger the user edits (`canImportInto`).
    /// The write routes by storage: a cloud ledger's merge is the server's
    /// (a local one doesn't exist server-side); a local ledger's merge
    /// runs locally against its GRDB rows (ISSUE-477).
    private func importIntoAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            if ledger.isLocal {
                localTransfer.resetMerge()
                importTarget = .mergeLocal(ledger)
            } else {
                transferStore.resetImport()
                importTarget = .merge(ledger)
            }
        } label: {
            Label(
                L10n.string("transfer.import.intoLedger", defaultValue: "Import into This Ledger"),
                systemImage: "square.and.arrow.down"
            )
        }
        .tint(.blue)
    }

    private func leaveAction(_ ledger: QianlaiLedger) -> some View {
        Button(role: .destructive) {
            ledgerPendingLeave = ledger
        } label: {
            Label(
                L10n.string("ledgers.leave", defaultValue: "Leave"),
                systemImage: "rectangle.portrait.and.arrow.right"
            )
        }
    }

    /// Menu items for a ledger row, shared by the long-press context menu
    /// and the trailing more button — never empty, Members is always offered.
    @ViewBuilder
    private func ledgerRowMenuItems(_ ledger: QianlaiLedger) -> some View {
        membersAction(ledger)
        // Gated on the same floors the server's transfer routes enforce, so
        // an editor never sees an action that would come back 403 and a
        // guest never sees one that would leak the whole ledger.
        if LedgerPolicy.canExportLedger(ledger.myRole) {
            exportAction(ledger)
        }
        // The upgrade entry rides the local row only (T3.2).
        if ledger.isLocal {
            upgradeAction(ledger)
        }
        // The merge write routes by storage (ISSUE-477): cloud rows go to
        // the server's merge, local rows to the local merge — the same
        // floors either way, so an editor never sees an action that would
        // come back 403 and a guest never sees one that would leak the
        // whole ledger.
        if LedgerPolicy.canImportInto(role: ledger.myRole, ledgerActive: ledger.isActive) {
            importIntoAction(ledger)
        }
        if LedgerPolicy.isOwner(ledger.myRole) {
            editAction(ledger)
            archiveAction(ledger)
            deleteAction(ledger)
        } else {
            leaveAction(ledger)
        }
    }

    /// Menu items for an exploded guest project row — only the actions a
    /// guest actually has (members, leave), so also never empty.
    @ViewBuilder
    private func projectRowMenuItems(_ project: QianlaiProject, in ledger: QianlaiLedger) -> some View {
        membersAction(ledger)
        Button(role: .destructive) {
            projectPendingLeave = project
        } label: {
            Label(
                L10n.string("projects.leave", defaultValue: "Leave Project"),
                systemImage: "rectangle.portrait.and.arrow.right"
            )
        }
    }

    private func toggleArchive(_ ledger: QianlaiLedger) async {
        do {
            try await ledgerStore.archiveToggle(ledger)
            toast.show(
                ledger.isActive
                    ? L10n.string("ledgers.archiveSuccess", defaultValue: "Ledger archived")
                    : L10n.string("ledgers.unarchiveSuccess", defaultValue: "Ledger unarchived")
            )
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}

/// Create/edit ledger form. Currency is a 3-letter code (default CNY).
struct LedgerFormView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ToastCenter.self) private var toast

    let ledger: QianlaiLedger?

    @State private var name = ""
    @State private var description = ""
    @State private var currency = "CNY"
    /// The ledger's storage class — chosen once at creation, immutable
    /// after (the migration path is the upgrade flow, not a form field).
    @State private var storage: LedgerStorage = .cloud
    @State private var nameError: String?
    @State private var isSaving = false

    private let currencies = ["CNY", "USD", "EUR", "JPY", "GBP", "HKD", "TWD", "SGD", "KRW", "AUD", "CAD", "CHF"]

    /// `initialStorage` presets the type picker for callers that already
    /// know the intent — the signed-out home's「创建本地账本」entry (AC9.5)
    /// opens the form with Local preselected; every other entry point
    /// keeps the cloud default. Only applies to the create form (editing
    /// never shows the picker at all).
    init(ledger: QianlaiLedger?, initialStorage: LedgerStorage = .cloud) {
        self.ledger = ledger
        _storage = State(initialValue: initialStorage)
    }

    var body: some View {
        Form {
            Section {
                TextField(L10n.string("common.name", defaultValue: "Name"), text: $name)
                    .submitLabel(.done)
                    .onSubmit { dismissKeyboard() }
                if let nameError {
                    Label(nameError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                TextField(L10n.string("ledgers.descriptionPlaceholder", defaultValue: "Description (optional)"), text: $description, axis: .vertical)
                Picker(L10n.string("ledgers.currency", defaultValue: "Currency"), selection: $currency) {
                    ForEach(currencies, id: \.self) { code in
                        Text(code).tag(code)
                    }
                }
            } footer: {
                if ledger == nil {
                    Text(L10n.string("ledgers.createFooter", defaultValue: "A starter chart of accounts is seeded automatically."))
                }
            }
            if ledger == nil {
                storageSection
            }
        }
        .navigationTitle(Text(ledger != nil ? L10n.string("ledgers.edit", defaultValue: "Edit Ledger") : L10n.string("ledgers.create", defaultValue: "Create Ledger")))
        .inlineNavigationBarTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L10n.string("common.cancel", defaultValue: "Cancel")) { dismiss() }
                    .disabled(isSaving)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSaving ? L10n.string("common.saving", defaultValue: "Saving…") : L10n.string("common.save", defaultValue: "Save")) {
                    Task { await save() }
                }
                .disabled(isSaving)
            }
        }
        .onAppear {
            if let ledger {
                name = ledger.name
                description = ledger.description ?? ""
                currency = ledger.currency
            }
        }
    }

    /// The storage picker (F1/AC1.4's control): cloud by default (current
    /// behavior untouched), local with the offline hint. The footer copy
    /// names each class's data home — the one wording AC1.4 pins.
    private var storageSection: some View {
        Section {
            Picker(
                L10n.string("ledgers.storage", defaultValue: "Ledger Type"),
                selection: $storage
            ) {
                Text(L10n.string("ledgers.storage.cloud", defaultValue: "Cloud")).tag(LedgerStorage.cloud)
                Text(L10n.string("ledgers.storage.local", defaultValue: "Local")).tag(LedgerStorage.local)
            }
            .pickerStyle(.inline)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        } header: {
            Text(L10n.string("ledgers.storage.section", defaultValue: "Data Stored"))
        } footer: {
            Text(storage == .local
                ? L10n.string(
                    "ledgers.storage.localHint",
                    defaultValue: "数据存本机 + iCloud，离线可用，仅自己可见。"
                )
                : L10n.string(
                    "ledgers.storage.cloudHint",
                    defaultValue: "数据存服务端，可多人共享，需要联网。"
                ))
        }
    }

    private func save() async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            nameError = L10n.string("ledgers.nameRequired", defaultValue: "Ledger name is required")
            return
        }
        nameError = nil
        isSaving = true
        defer { isSaving = false }
        do {
            if let ledger {
                try await ledgerStore.update(
                    ledger,
                    name: trimmed,
                    description: description.isEmpty ? nil : description,
                    currency: currency
                )
                toast.show(L10n.string("ledgers.updateSuccess", defaultValue: "Ledger updated"))
            } else {
                try await ledgerStore.create(
                    name: trimmed,
                    description: description.isEmpty ? nil : description,
                    currency: currency,
                    storage: storage
                )
                toast.show(L10n.string("ledgers.createSuccess", defaultValue: "Ledger created"))
            }
            dismiss()
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}

#if os(iOS)
/// Join someone else's ledger by scanning their invite QR — the scanner
/// is the whole surface. Nothing is shown for a recognized payload; the
/// join request fires immediately (the scan itself is the confirmation).
/// Success dismisses the scanner right away and shows a "joined …" toast
/// on the surface underneath (the dashboard) so the user can read it
/// without dismissing a dialog first; a failed redeem keeps the camera
/// up and shows an error hint so a fresh code can simply be re-scanned.
struct JoinLedgerScanView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    @Environment(ToastCenter.self) private var toast

    @State private var isJoining = false
    @State private var errorText: String?

    var body: some View {
        QRScanScreen(onDetected: { payload in
            join(from: payload)
        }, dismissesOnDetect: false)
        .overlay {
            if isJoining {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
            }
        }
        .overlay(alignment: .bottom) {
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.red)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        .thinMaterial,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
            }
        }
    }

    /// Redeems a scanned payload directly — no result screen, no confirm
    /// step. The lenient decode accepts app-scheme QRs and bare codes, so
    /// anything unrecognized fails server-side and lands in the error hint.
    private func join(from payload: String) {
        guard !isJoining else { return }
        guard let code = InviteCode.code(from: payload) else { return }
        errorText = nil
        isJoining = true
        Task {
            defer { isJoining = false }
            do {
                let joined = try await ledgerStore.join(code: code)
                ledgerStore.setActive(joined.ledgerId)
                // Refresh the joined ledger's project cache immediately: the
                // switcher's per-ledger project task only refires when the
                // active ledger id CHANGES, so a guest joining another project
                // of a ledger they're already in would not see it until
                // relaunch. Load first, then select — `load` clears a selection
                // the fresh list doesn't contain.
                await projectStore.load(ledgerId: joined.ledgerId, force: true)
                if let projectId = joined.projectId {
                    projectStore.select(projectId)
                }
                // Resolve the display name for the toast before the scanner
                // comes down — `join` refreshed the ledger list, the load
                // above the project cache; both lookups run on fresh data.
                let name: String?
                let isProject: Bool
                if let projectId = joined.projectId {
                    isProject = true
                    name = projectStore.projects(for: joined.ledgerId)
                        .first { $0.id == projectId }?.name
                } else {
                    isProject = false
                    name = ledgerStore.ledgers.first { $0.id == joined.ledgerId }?.name
                }
                // Drop the scanner first so the toast appears on the
                // surface underneath (the dashboard) rather than overlaying
                // the alert with the still-live camera behind it.
                dismiss()
                let message: String
                if isProject {
                    message = L10n.string(
                        "ledgers.joinSuccessProject",
                        defaultValue: "Joined project “%@”",
                        name ?? ""
                    )
                } else if let name {
                    message = L10n.string(
                        "ledgers.joinSuccessLedger",
                        defaultValue: "Joined “%@”",
                        name
                    )
                } else {
                    message = L10n.string(
                        "ledgers.joinSuccess",
                        defaultValue: "Joined the ledger"
                    )
                }
                toast.show(message)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

#endif
