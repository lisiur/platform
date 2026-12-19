//
//  LedgersView.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import SwiftUI

/// Ledger management: create, edit, set default, archive/unarchive,
/// delete, export a backup, and import — all local operations.
struct LedgersView: View {
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(LocalTransferStore.self) private var localTransfer
    @Environment(ToastCenter.self) private var toast
    @State private var editingLedger: QianlaiLedger?
    /// The import sheet's destination, fixed by where it was opened from:
    /// the toolbar imports into a new ledger, a row merges into that one.
    @State private var importTarget: ImportTarget?
    @State private var localExportingLedger: QianlaiLedger?
    @State private var isShowingCreate = false
    @State private var ledgerPendingDelete: QianlaiLedger?

    /// Where an import sheet lands. Distinct from the store's own
    /// `LedgerImportTarget` so the sheet binding stays `Identifiable`
    /// without teaching the store about SwiftUI. `.newLocal` is T3.3's
    /// landing; `.mergeLocal` is ISSUE-477's — a row's merge runs locally.
    private enum ImportTarget: Identifiable {
        case newLocal
        case mergeLocal(QianlaiLedger)

        var id: String {
            switch self {
            case .newLocal: return "newLocal"
            case .mergeLocal(let ledger): return "mergeLocal-\(ledger.id)"
            }
        }
    }

    /// Every active ledger — the install identity owns them all. Rendered
    /// in the "My Ledgers" section.
    private var ownActiveLedgers: [QianlaiLedger] {
        ledgerStore.activeLedgers
    }

    /// Archived rows.
    private var archivedEntries: [QianlaiLedger] {
        ledgerStore.archivedLedgers
    }

    private var hasVisibleContent: Bool {
        !ownActiveLedgers.isEmpty || !archivedEntries.isEmpty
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
                    message: L10n.string("ledgers.empty", defaultValue: "还没有账本，创建一个开始记账。"),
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
                if !archivedEntries.isEmpty {
                    Section(L10n.string("status.archived", defaultValue: "Archived")) {
                        ForEach(archivedEntries) { ledger in
                            row(ledger)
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
                // one row. The landing is T3.3's「导入为本地账本」; merge
                // stays row-level (ISSUE-477: the row's local merge).
                Button {
                    localTransfer.resetImport()
                    importTarget = .newLocal
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .accessibilityLabel(Text(L10n.string("transfer.import.title", defaultValue: "Import Ledger")))
            }
        }
        .task {
            await ledgerStore.load()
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
        .sheet(item: $localExportingLedger) { ledger in
            LocalLedgerExportView(ledger: ledger)
        }
        .sheet(item: $importTarget) { target in
            switch target {
            case .newLocal:
                LedgerLocalImportView()
            case .mergeLocal(let ledger):
                LedgerLocalImportView(mode: .merge(ledger))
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
                // The delete cascades through the ledger's iCloud zone, so
                // the ledger disappears on every signed-in device — the
                // copy says so before the destructive tap.
                Text(L10n.string(
                    "ledgers.deleteConfirm.local",
                    defaultValue: "删除「%@」？本账本数据将从本机与 iCloud 一并移除，并在此账本登录的所有设备上消失。此操作不可逆。",
                    ledger.name
                ))
            }
        }
    }

    private func row(_ ledger: QianlaiLedger) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if ledger.isDefault {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
                Text(ledger.name)
                    .font(.body.weight(.medium))
                Spacer()
                RowMoreMenu {
                    ledgerRowMenuItems(ledger)
                }
            }
            HStack(spacing: 8) {
                Text(ledger.currency)
                    .font(.caption.monospaced())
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
            editingLedger = ledger
        }
        .contextMenu {
            ledgerRowMenuItems(ledger)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            editAction(ledger)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            deleteAction(ledger)
            archiveAction(ledger)
        }
        .appCardRow()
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

    /// The backup export (T3.4): built locally — read-only, archived
    /// ledgers export too.
    private func exportAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            localTransfer.resetExport()
            localExportingLedger = ledger
        } label: {
            Label(
                L10n.string("transfer.export.title", defaultValue: "Export Ledger"),
                systemImage: "square.and.arrow.up"
            )
        }
        .tint(.blue)
    }

    /// Merging an import writes entries into this ledger, so it needs an
    /// active ledger the user edits. The merge runs locally against the
    /// ledger's GRDB rows (ISSUE-477).
    private func importIntoAction(_ ledger: QianlaiLedger) -> some View {
        Button {
            localTransfer.resetMerge()
            importTarget = .mergeLocal(ledger)
        } label: {
            Label(
                L10n.string("transfer.import.intoLedger", defaultValue: "Import into This Ledger"),
                systemImage: "square.and.arrow.down"
            )
        }
        .tint(.blue)
    }

    /// Menu items for a ledger row, shared by the long-press context menu
    /// and the trailing more button — never empty (export is always
    /// offered).
    @ViewBuilder
    private func ledgerRowMenuItems(_ ledger: QianlaiLedger) -> some View {
        exportAction(ledger)
        // The merge write runs locally (ISSUE-477) and needs an active
        // ledger to write into.
        if ledger.isActive {
            importIntoAction(ledger)
        }
        editAction(ledger)
        archiveAction(ledger)
        deleteAction(ledger)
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
    @State private var nameError: String?
    @State private var isSaving = false

    private let currencies = ["CNY", "USD", "EUR", "JPY", "GBP", "HKD", "TWD", "SGD", "KRW", "AUD", "CAD", "CHF"]

    init(ledger: QianlaiLedger?) {
        self.ledger = ledger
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
                    currency: currency
                )
                toast.show(L10n.string("ledgers.createSuccess", defaultValue: "Ledger created"))
            }
            dismiss()
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}
