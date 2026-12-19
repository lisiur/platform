//
//  LedgerLocalTransferViews.swift
//  Qianlai
//

import SwiftUI
import UniformTypeIdentifiers

/// The local ledger's transfer surfaces (T3): the backup export (T3.4)
/// and the「导入为本地账本」landing (T3.3, plus ISSUE-477's merge form).
/// The export is a local zip build, the import decodes locally (no
/// server exists in the loop at all).

// MARK: - Backup export (T3.4)

/// The local backup sheet: one format (the archive), one toggle
/// (receipts). No workbook option — the xlsx render is a server skill.
struct LocalLedgerExportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalTransferStore.self) private var localTransfer

    let ledger: QianlaiLedger

    @State private var includePhotos = true

    /// Owns the share/save presentation at the page level — outside the
    /// List, so a lazy teardown of the actions section can't reset the
    /// presented sheet's item back to nil (ISSUE-386 复验日志定位).
    @State private var exportPresentation: ExportPresentation?

    /// Hosts the actions' tap flow (the pending tap and the finished-
    /// file cache) at the page level, outside the List, for the same
    /// reason as `exportPresentation`: a lazy teardown of the actions
    /// section must not drop an in-flight export's completion or the
    /// cache (ISSUE-404).
    @State private var exportTapFlow = ExportTapFlow()

    private var optionSignature: String {
        "backup-\(includePhotos)"
    }

    private var failureMessage: String? {
        if case .failed(let message) = localTransfer.exportPhase {
            return message
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(
                        L10n.string("transfer.export.photos", defaultValue: "Include photo receipts"),
                        isOn: $includePhotos
                    )
                } footer: {
                    Text(
                        L10n.string(
                            "transfer.export.photosHint",
                            defaultValue: "Receipts are most of a backup's size. Leave this on to keep them; turn it off for a smaller file."
                        )
                    )
                }

                ExportTapSection(
                    isExporting: localTransfer.isExporting,
                    failureMessage: failureMessage,
                    signature: { optionSignature },
                    export: {
                        await localTransfer.exportBackup(ledger, includePhotos: includePhotos)
                    },
                    saveContentType: { .zip },
                    footer: L10n.string(
                        "localTransfer.export.hint",
                        defaultValue: "备份包含本账本全部数据（科目、流水、项目、预算与照片）。同一备份文件可用于「导入为本地账本」完整还原。"
                    ),
                    onPresent: { exportPresentation = $0 },
                    flow: $exportTapFlow
                )
            }
            .navigationTitle(L10n.string("transfer.export.title", defaultValue: "Export Ledger"))
            .inlineTitleCompat()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("common.done", defaultValue: "Done")) { dismiss() }
                }
            }
        }
        .modifier(ExportPresentations(presentation: $exportPresentation))
    }
}

// MARK: - Import as local ledger (T3.3)

/// The「导入为本地账本」sheet: a picked backup archive is decoded locally
/// — the summary on screen IS the preview (nothing server-side exists
/// for a local ledger) — and the confirm tap creates the new ledger.
/// The same sheet shape serves ISSUE-477's「导入到当前账本」merge form.
struct LedgerLocalImportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalTransferStore.self) private var localTransfer
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ToastCenter.self) private var toast

    /// The sheet's landing: `.new` is T3.3's「导入为本地账本」(the file
    /// becomes its own ledger); `.merge` is ISSUE-477's「导入到当前账本」
    /// (the file merges into this local ledger). The two share the
    /// pick → preview → confirm shape; the phases they read are separate
    /// store state, so one flow's reset can't clobber the other's.
    enum Mode {
        case new
        case merge(QianlaiLedger)
    }

    let mode: Mode

    init(mode: Mode = .new) {
        self.mode = mode
    }

    @State private var isPickingFile = false
    @State private var isCommitting = false

    private static let importableTypes: [UTType] = [.zip, .json]

    var body: some View {
        switch mode {
        case .new:
            newImportBody
        case .merge(let ledger):
            mergeBody(ledger)
        }
    }

    private var newImportBody: some View {
        NavigationStack {
            List {
                destinationSection

                switch localTransfer.importPhase {
                case .idle:
                    Section {
                        Button {
                            isPickingFile = true
                        } label: {
                            Label(
                                L10n.string("transfer.import.chooseFile", defaultValue: "Choose File"),
                                systemImage: "doc.badge.plus"
                            )
                        }
                    } footer: {
                        Text(
                            L10n.string(
                                "localTransfer.import.supportedFiles",
                                defaultValue: "本应用的备份包（.zip）或 data.json。备份可直接导入为新的本地账本。"
                            )
                        )
                    }
                case .committing:
                    Section {
                        HStack {
                            ProgressView()
                            Text(L10n.string("transfer.import.committing", defaultValue: "Importing…"))
                                .foregroundStyle(.secondary)
                        }
                    }
                case .failed(let message):
                    Section {
                        Text(message)
                            .foregroundStyle(.red)
                    }
                    Section {
                        Button {
                            isPickingFile = true
                        } label: {
                            Text(L10n.string("transfer.import.retry", defaultValue: "Try Again"))
                        }
                    }
                case .ready(let summary):
                    summarySections(summary)
                case .done(let outcome):
                    outcomeSections(outcome)
                }
            }
            .navigationTitle(L10n.string("localTransfer.import.title", defaultValue: "导入为本地账本"))
            .inlineTitleCompat()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("common.close", defaultValue: "Close")) {
                        localTransfer.resetImport()
                        dismiss()
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isPickingFile,
            allowedContentTypes: Self.importableTypes,
            allowsMultipleSelection: false
        ) { outcome in
            switch outcome {
            case .success(let urls):
                if let url = urls.first {
                    Task { await localTransfer.previewImportAsLocal(fileURL: url) }
                }
            case .failure:
                break
            }
        }
        .task {
            // The sheet opens on the picker, like the cloud import's.
            isPickingFile = true
        }
    }

    /// The merge form (AC1–AC3): the target's name pinned at the top, the
    /// picked file's summary IS the preview (nothing server-side exists
    /// for a local ledger), and the result page reports the two skip
    /// buckets separately — the duplicates the fingerprint round caught,
    /// then the incomplete rows.
    private func mergeBody(_ ledger: QianlaiLedger) -> some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(
                        L10n.string("transfer.import.intoLedger", defaultValue: "Import into This Ledger"),
                        value: ledger.name
                    )
                }

                switch localTransfer.mergePhase {
                case .idle:
                    Section {
                        Button {
                            isPickingFile = true
                        } label: {
                            Label(
                                L10n.string("transfer.import.chooseFile", defaultValue: "Choose File"),
                                systemImage: "doc.badge.plus"
                            )
                        }
                    } footer: {
                        Text(
                            L10n.string(
                                "localTransfer.merge.supportedFiles",
                                defaultValue: "本应用的备份包（.zip）或 data.json。内容按同款语义合并进当前账本，已有的流水会自动跳过。"
                            )
                        )
                    }
                case .committing:
                    Section {
                        HStack {
                            ProgressView()
                            Text(L10n.string("transfer.import.committing", defaultValue: "Importing…"))
                                .foregroundStyle(.secondary)
                        }
                    }
                case .failed(let message):
                    Section {
                        Text(message)
                            .foregroundStyle(.red)
                    }
                    Section {
                        Button {
                            isPickingFile = true
                        } label: {
                            Text(L10n.string("transfer.import.retry", defaultValue: "Try Again"))
                        }
                    }
                case .ready(let summary):
                    mergeSummarySections(summary)
                case .done(let outcome):
                    mergeOutcomeSections(outcome)
                }
            }
            .navigationTitle(L10n.string("localTransfer.merge.title", defaultValue: "导入到当前账本"))
            .inlineTitleCompat()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("common.close", defaultValue: "Close")) {
                        localTransfer.resetMerge()
                        dismiss()
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isPickingFile,
            allowedContentTypes: Self.importableTypes,
            allowsMultipleSelection: false
        ) { outcome in
            switch outcome {
            case .success(let urls):
                if let url = urls.first {
                    Task { await localTransfer.previewMergeAsLocal(fileURL: url, ledger: ledger) }
                }
            case .failure:
                break
            }
        }
        .task {
            // The sheet opens on the picker, like the cloud import's.
            isPickingFile = true
        }
    }

    private var destinationSection: some View {
        Section {
            LabeledContent(
                L10n.string("transfer.import.newLedger", defaultValue: "Destination"),
                value: L10n.string("localTransfer.import.destinationValue", defaultValue: "新的本地账本（数据存本机 + iCloud）")
            )
        }
    }

    @ViewBuilder
    private func summarySections(_ summary: LocalTransferStore.ImportSummary) -> some View {
        Section {
            LabeledContent(
                L10n.string("transfer.import.name", defaultValue: "Ledger"),
                value: summary.name ?? L10n.string("transfer.import.unnamed", defaultValue: "(unnamed)")
            )
            LabeledContent(
                L10n.string("transfer.import.entries", defaultValue: "Entries"),
                value: "\(summary.entries)"
            )
            LabeledContent(
                L10n.string("transfer.import.accounts", defaultValue: "Accounts"),
                value: "\(summary.accounts)"
            )
            if summary.projects > 0 {
                LabeledContent(
                    L10n.string("transfer.import.projects", defaultValue: "Projects"),
                    value: "\(summary.projects)"
                )
            }
            if summary.photos > 0 {
                LabeledContent(
                    L10n.string("transfer.import.photos", defaultValue: "Receipts"),
                    value: "\(summary.photos)"
                )
            }
            Section {
                Button {
                    Task { await commit() }
                } label: {
                    HStack {
                        if isCommitting {
                            ProgressView()
                        }
                        Text(L10n.string("transfer.import.confirm", defaultValue: "Import"))
                    }
                }
                .disabled(isCommitting)
            } footer: {
                Text(
                    L10n.string(
                        "localTransfer.import.confirmHint",
                        defaultValue: "将创建一本新的本地账本，内容与文件一致。不影响既有账本。"
                    )
                )
            }
        }
    }

    @ViewBuilder
    private func outcomeSections(_ outcome: LocalTransferStore.ImportOutcome) -> some View {
        Section(L10n.string("transfer.import.done", defaultValue: "Imported")) {
            LabeledContent(L10n.string("transfer.import.entries", defaultValue: "Entries"), value: "\(outcome.createdEntries)")
            LabeledContent(L10n.string("transfer.import.accounts", defaultValue: "Accounts"), value: "\(outcome.createdAccounts)")
            LabeledContent(L10n.string("transfer.import.photos", defaultValue: "Receipts"), value: "\(outcome.createdPhotos)")
            if outcome.skippedEntries > 0 {
                LabeledContent(
                    L10n.string("localTransfer.import.skipped", defaultValue: "跳过（数据不完整）"),
                    value: "\(outcome.skippedEntries)"
                )
            }
        }
        if !outcome.issues.isEmpty {
            Section(L10n.string("transfer.import.issues", defaultValue: "Problems")) {
                ForEach(Array(outcome.issues.enumerated()), id: \.offset) { _, issue in
                    Text(issue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func commit() async {
        isCommitting = true
        defer { isCommitting = false }
        let existingNames = Set(ledgerStore.ledgers.map(\.name))
        guard let outcome = await localTransfer.commitImportAsLocal(
            importerEmail: nil,
            importerName: nil,
            existingNames: existingNames
        ) else { return }
        await ledgerStore.load()
        ledgerStore.setActive(outcome.ledgerId)
        toast.show(L10n.string("localTransfer.import.success", defaultValue: "已导入为本地账本"))
    }

    // MARK: Merge into an existing local ledger (ISSUE-477)

    /// The merge preview — the review's split (可导入/总数), the
    /// duplicates the fingerprint round caught, then the file's content
    /// counts; blocking problems disable the confirm (nothing lands).
    @ViewBuilder
    private func mergeSummarySections(_ summary: LocalTransferStore.ImportMergeSummary) -> some View {
        Section {
            LabeledContent(
                L10n.string("transfer.import.entries", defaultValue: "Entries"),
                value: "\(summary.importableEntries)/\(summary.entriesTotal)"
            )
            if summary.duplicates > 0 {
                LabeledContent(
                    L10n.string("localTransfer.merge.duplicates", defaultValue: "跳过（重复）"),
                    value: "\(summary.duplicates)"
                )
            }
            LabeledContent(
                L10n.string("transfer.import.accounts", defaultValue: "Accounts"),
                value: "\(summary.accounts)"
            )
            if summary.projects > 0 {
                LabeledContent(
                    L10n.string("transfer.import.projects", defaultValue: "Projects"),
                    value: "\(summary.projects)"
                )
            }
            if summary.photos > 0 {
                LabeledContent(
                    L10n.string("transfer.import.photos", defaultValue: "Receipts"),
                    value: "\(summary.photos)"
                )
            }
        }
        if !summary.issues.isEmpty {
            Section(L10n.string("transfer.import.issues", defaultValue: "Problems")) {
                ForEach(Array(summary.issues.enumerated()), id: \.offset) { _, issue in
                    Text(issue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        if !summary.blocking.isEmpty {
            Section {
                ForEach(summary.blocking, id: \.self) { problem in
                    Text(problem)
                        .foregroundStyle(.red)
                }
            }
        }
        Section {
            Button {
                Task { await commitMerge() }
            } label: {
                HStack {
                    if isCommitting {
                        ProgressView()
                    }
                    Text(L10n.string("transfer.import.confirm", defaultValue: "Import"))
                }
            }
            .disabled(isCommitting || !summary.blocking.isEmpty)
        } footer: {
            Text(
                L10n.string(
                    "localTransfer.merge.confirmHint",
                    defaultValue: "内容将合并进「%@」：流水以新编号追加，文件里已有的内容会跳过；单次提交，失败不留半合并状态。",
                    summary.targetLedgerName
                )
            )
        }
    }

    /// The merge result — the two skip buckets report separately
    /// (跳过 N 条重复 / 跳过 M 条坏行).
    @ViewBuilder
    private func mergeOutcomeSections(_ outcome: LocalTransferStore.ImportMergeOutcome) -> some View {
        Section(L10n.string("localTransfer.merge.done", defaultValue: "已导入")) {
            LabeledContent(L10n.string("transfer.import.entries", defaultValue: "Entries"), value: "\(outcome.createdEntries)")
            LabeledContent(L10n.string("transfer.import.accounts", defaultValue: "Accounts"), value: "\(outcome.createdAccounts)")
            LabeledContent(L10n.string("transfer.import.photos", defaultValue: "Receipts"), value: "\(outcome.createdPhotos)")
            if outcome.duplicateEntries > 0 {
                LabeledContent(
                    L10n.string("localTransfer.merge.duplicates", defaultValue: "跳过（重复）"),
                    value: "\(outcome.duplicateEntries)"
                )
            }
            if outcome.skippedEntries > 0 {
                LabeledContent(
                    L10n.string("localTransfer.import.skipped", defaultValue: "跳过（数据不完整）"),
                    value: "\(outcome.skippedEntries)"
                )
            }
        }
        if !outcome.issues.isEmpty {
            Section(L10n.string("transfer.import.issues", defaultValue: "Problems")) {
                ForEach(Array(outcome.issues.enumerated()), id: \.offset) { _, issue in
                    Text(issue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func commitMerge() async {
        isCommitting = true
        defer { isCommitting = false }
        guard await localTransfer.commitMergeAsLocal(
            importerEmail: nil,
            importerName: nil
        ) != nil else { return }
        // The target's stores reload off the change broadcast the commit
        // posts; the ledger list itself is unchanged by a merge.
        toast.show(L10n.string("localTransfer.merge.success", defaultValue: "已导入到当前账本"))
    }
}
