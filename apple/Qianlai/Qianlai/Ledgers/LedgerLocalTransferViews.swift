//
//  LedgerLocalTransferViews.swift
//  Qianlai
//

import SwiftUI
import UniformTypeIdentifiers

/// The local ledger's transfer surfaces (T3): the backup export (T3.4),
/// the「导入为本地账本」landing (T3.3), and the upgrade-to-cloud flow
/// (T3.2). Mirrors the cloud transfer sheets' structure so the two
/// flavors read as one feature; the differences are the flow's substance:
/// the export is a local zip build, the import decodes locally (no
/// server preview exists for a local ledger), the upgrade posts through
/// the server's transfers endpoints and deletes the local copy after.

// MARK: - Backup export (T3.4)

/// The local backup sheet: one format (the archive), one toggle
/// (receipts). No workbook option — the xlsx render is a server skill.
struct LocalLedgerExportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalTransferStore.self) private var localTransfer

    let ledger: QianlaiLedger

    @State private var includePhotos = true

    private var optionSignature: String {
        "backup-\(includePhotos)"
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

                Section {
                    switch localTransfer.exportPhase {
                    case .exporting:
                        HStack {
                            ProgressView()
                            Text(L10n.string("transfer.exporting", defaultValue: "Preparing your file…"))
                                .foregroundStyle(.secondary)
                        }
                    case .ready(let url):
                        ShareExport(url: url, title: L10n.string("transfer.export.share", defaultValue: "Share or save"))
                    case .failed(let message):
                        Text(message)
                            .foregroundStyle(.red)
                    case .idle:
                        EmptyView()
                    }
                } footer: {
                    Text(
                        L10n.string(
                            "localTransfer.export.hint",
                            defaultValue: "备份包含本账本全部数据（科目、流水、项目、预算与照片）。同一备份文件可用于「导入为本地账本」完整还原。"
                        )
                    )
                }
            }
            .navigationTitle(L10n.string("transfer.export.title", defaultValue: "Export Ledger"))
            .inlineTitleCompat()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("common.done", defaultValue: "Done")) { dismiss() }
                }
            }
        }
        .task(id: optionSignature) {
            await localTransfer.exportBackup(ledger, includePhotos: includePhotos)
        }
    }
}

/// The share affordance — same shape as the cloud export's (ShareLink on
/// macOS, the activity sheet on iOS).
private struct ShareExport: View {
    let url: URL
    let title: String

    var body: some View {
        #if canImport(UIKit)
        ShareSheet(items: [url])
            .frame(height: 44)
            .overlay(alignment: .leading) {
                Text(title)
            }
        #else
        ShareLink(item: url) {
            Label(title, systemImage: "square.and.arrow.up")
        }
        #endif
    }
}

// MARK: - Import as local ledger (T3.3)

/// The「导入为本地账本」sheet: a picked backup archive is decoded locally
/// — the summary on screen IS the preview (nothing server-side exists
/// for a local ledger) — and the confirm tap creates the new ledger.
struct LedgerLocalImportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalTransferStore.self) private var localTransfer
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(AuthManager.self) private var authManager
    @Environment(ToastCenter.self) private var toast

    @State private var isPickingFile = false
    @State private var isCommitting = false

    private static let importableTypes: [UTType] = [.zip, .json]

    var body: some View {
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
                                defaultValue: "本应用的备份包（.zip）或 data.json。云账本导出的备份可直接导入为本地账本。"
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
            importerEmail: authManager.currentUser?.email,
            importerName: authManager.currentUser?.name,
            existingNames: existingNames
        ) else { return }
        await ledgerStore.load()
        ledgerStore.setActive(outcome.ledgerId)
        toast.show(L10n.string("localTransfer.import.success", defaultValue: "已导入为本地账本"))
    }
}

// MARK: - Upgrade to cloud (T3.2)

/// The upgrade flow: entry-count precheck (AC5.2) → login-first gate
/// (AC9.3) → server preview → confirm → commit → local cleanup (Q3).
/// Failure after commit offers the half-ledger delete-then-retry
/// guidance (AC5.3). The copy pins AC5.4's facts (不可逆、副本清除);
/// wording polish stays with T4.2's human acceptance.
struct LocalLedgerUpgradeView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalTransferStore.self) private var localTransfer
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(AuthManager.self) private var authManager
    @Environment(ToastCenter.self) private var toast

    let ledger: QianlaiLedger

    @State private var isDeletingHalfLedger = false

    var body: some View {
        NavigationStack {
            List {
                introSection

                switch localTransfer.upgradePhase {
                case .idle:
                    Section {
                        HStack {
                            ProgressView()
                            Text(L10n.string("localTransfer.upgrade.preparing", defaultValue: "正在准备…"))
                                .foregroundStyle(.secondary)
                        }
                    }
                case .precheckFailed(let count):
                    Section {
                        Text(
                            L10n.string(
                                "localTransfer.upgrade.tooManyEntries",
                                defaultValue: "条目超过 2 万（当前 %lld 条），暂不支持升级。",
                                count
                            )
                        )
                        .foregroundStyle(.red)
                    }
                case .needsLogin:
                    loginSection
                case .ready(let preview):
                    previewSections(preview)
                case .committing:
                    Section {
                        HStack {
                            ProgressView()
                            Text(L10n.string("localTransfer.upgrade.committing", defaultValue: "正在升级…"))
                                .foregroundStyle(.secondary)
                        }
                    }
                case .failed(let message, let halfLedgerName, _):
                    failureSections(message: message, halfLedgerName: halfLedgerName)
                case .done(let newLedgerId, _):
                    doneSection(newLedgerId: newLedgerId)
                }
            }
            .navigationTitle(L10n.string("localTransfer.upgrade.title", defaultValue: "升级为云账本"))
            .inlineTitleCompat()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("common.close", defaultValue: "Close")) {
                        localTransfer.resetUpgrade()
                        dismiss()
                    }
                }
            }
        }
        .task {
            await localTransfer.prepareUpgrade(ledger: ledger, actor: authManager.currentUser)
        }
        .onChange(of: authManager.isLoggedIn) {
            // AC9.3: the login step completes → the flow continues with
            // the upgrade result unchanged by when login happened.
            if authManager.isLoggedIn, case .needsLogin = localTransfer.upgradePhase {
                Task { await localTransfer.prepareUpgrade(ledger: ledger, actor: authManager.currentUser) }
            }
        }
    }

    /// The irreversibility + cleanup warning (Q3/AC5.4's facts).
    private var introSection: some View {
        Section {
            Text(
                L10n.string(
                    "localTransfer.upgrade.intro",
                    defaultValue: "升级会把本账本全部数据迁入服务端，成为一本新的云账本（可多人共享）。升级不可逆：成功后本地副本与 iCloud 记录将一并清除。"
                )
            )
            .font(.callout)
        } footer: {
            if ledgerStore.activeLedger?.id == ledger.id {
                Text(L10n.string("localTransfer.upgrade.activeHint", defaultValue: "升级完成后将切换到新的云账本。"))
            }
        }
    }

    /// AC9.3's login-first step — sign in here, the flow resumes itself.
    private var loginSection: some View {
        Section {
            Text(
                L10n.string(
                    "localTransfer.upgrade.loginRequired",
                    defaultValue: "升级为云账本需要登录。登录后将自动继续升级。"
                )
            )
            NavigationLink {
                LoginView()
            } label: {
                Label(
                    L10n.string("profile.signIn", defaultValue: "登录 / 注册"),
                    systemImage: "person.crop.circle.badge.plus"
                )
            }
        }
    }

    @ViewBuilder
    private func previewSections(_ preview: LedgerImportPreview) -> some View {
        Section {
            LabeledContent(
                L10n.string("transfer.import.name", defaultValue: "Ledger"),
                value: preview.ledger.name ?? ledger.name
            )
            LabeledContent(
                L10n.string("transfer.import.entries", defaultValue: "Entries"),
                value: "\(preview.entries.importable)/\(preview.entries.total)"
            )
            LabeledContent(
                L10n.string("transfer.import.accounts", defaultValue: "Accounts"),
                value: "\(preview.accounts.count)"
            )
            if preview.photos.count > 0 {
                LabeledContent(
                    L10n.string("transfer.import.photos", defaultValue: "Receipts"),
                    value: "\(preview.photos.count)"
                )
            }
            if !preview.people.isEmpty {
                LabeledContent(
                    L10n.string("transfer.import.people", defaultValue: "People"),
                    value: "\(preview.people.count)"
                )
            }
            Section {
                Button {
                    Task { await commit() }
                } label: {
                    HStack {
                        Text(L10n.string("localTransfer.upgrade.confirm", defaultValue: "确认升级"))
                    }
                }
            } footer: {
                Text(
                    L10n.string(
                        "localTransfer.upgrade.confirmHint",
                        defaultValue: "确认后数据上传至服务端并创建云账本；完成后本机副本与 iCloud 记录将被删除。"
                    )
                )
            }
        }
        if !preview.blocking.isEmpty {
            Section {
                ForEach(preview.blocking, id: \.self) { problem in
                    Text(problem)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    @ViewBuilder
    private func failureSections(message: String, halfLedgerName: String?) -> some View {
        Section {
            Text(message)
                .foregroundStyle(.red)
        }
        if let halfLedgerName {
            Section {
                Text(
                    L10n.string(
                        "localTransfer.upgrade.halfLedgerHint",
                        defaultValue: "服务端可能残留了同名的半成品账本「%@」。重试前请先删除它，否则会创建出重复账本。",
                        halfLedgerName
                    )
                )
                Button(role: .destructive) {
                    Task { await deleteHalfLedger(halfLedgerName) }
                } label: {
                    HStack {
                        if isDeletingHalfLedger {
                            ProgressView()
                        }
                        Text(
                            L10n.string(
                                "localTransfer.upgrade.deleteHalfLedger",
                                defaultValue: "删除半成品账本并重试"
                            )
                        )
                    }
                }
                .disabled(isDeletingHalfLedger)
            }
        }
        Section {
            Button {
                Task { await localTransfer.prepareUpgrade(ledger: ledger, actor: authManager.currentUser) }
            } label: {
                Text(L10n.string("transfer.import.retry", defaultValue: "Try Again"))
            }
        }
    }

    private func doneSection(newLedgerId: String) -> some View {
        Section {
            Label(
                L10n.string("localTransfer.upgrade.done", defaultValue: "升级完成：数据已迁入云账本，本地副本已清除。"),
                systemImage: "checkmark.circle"
            )
        } footer: {
            if let cloud = ledgerStore.ledgers.first(where: { $0.id == newLedgerId }) {
                Text(L10n.string("localTransfer.upgrade.doneLedger", defaultValue: "新云账本：「%@」", cloud.name))
            }
        }
    }

    private func commit() async {
        let succeeded = await localTransfer.commitUpgrade(ledgerStore: ledgerStore)
        if succeeded {
            // The list now carries the new cloud ledger (and no longer the
            // deleted local one); reload + re-resolve the active scope.
            await ledgerStore.load()
            toast.show(L10n.string("localTransfer.upgrade.successToast", defaultValue: "升级完成"))
        }
    }

    private func deleteHalfLedger(_ name: String) async {
        isDeletingHalfLedger = true
        defer { isDeletingHalfLedger = false }
        let deleted = await localTransfer.deleteHalfLedger(named: name, ledgerStore: ledgerStore)
        if deleted {
            await localTransfer.prepareUpgrade(ledger: ledger, actor: authManager.currentUser)
        }
    }
}
