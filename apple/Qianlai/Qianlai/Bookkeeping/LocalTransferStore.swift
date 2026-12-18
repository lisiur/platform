//
//  LocalTransferStore.swift
//  Qianlai
//

import Foundation
import GRDB
import Observation
import os

/// The local ledger's three transfer flows (T3), one store:
///
/// - **备份导出** (T3.4): the local zip built by `LocalTransferExport`,
///   dropped in the same Documents/Exports folder the cloud export uses;
/// - **导入为本地账本** (T3.3): a picked backup archive decoded locally
///   (the "preview" is the decode itself — nothing server-side exists
///   for a local ledger), then committed into a new local ledger;
/// - **升级为云账本** (T3.2): the SAME export zip posted through the
///   existing transfers preview→commit endpoints (new mode), the local
///   copy and its iCloud zone deleted on success — the one migration
///   path, one-way by the已拍板 rule.
///
/// `client` and `database` are injectable: the upgrade tests drive a real
/// `APIClient` against a URLProtocol stub (the "测试服务端"), the transfer
/// tests build on an in-memory database.
@MainActor
@Observable
final class LocalTransferStore {
    private static let logger = Logger(subsystem: "top.hapaul.qianlai", category: "LocalTransfer")

    /// 20,000 — the upgrade's entry cap (`import.service.ts:61`,
    /// `MAX_IMPORT_ENTRIES`); the server refuses a bigger commit, so the
    /// precheck refuses first with AC5.2's message.
    static let maxUpgradableEntries = 20_000

    let client: APIClient
    /// nil = the app's gateway database (production); tests inject their own.
    private let database: LocalDatabase?

    init(client: APIClient = .shared, database: LocalDatabase? = nil) {
        self.client = client
        self.database = database
    }

    private var exportRepository: LocalTransferExport? {
        if let database {
            return LocalTransferExport(database: database)
        }
        guard let gatewayDatabase = LocalStoreGateway.shared.database else { return nil }
        return LocalTransferExport(database: gatewayDatabase)
    }

    private var importRepository: LocalTransferImport? {
        if let database {
            return LocalTransferImport(database: database)
        }
        guard let gatewayDatabase = LocalStoreGateway.shared.database else { return nil }
        return LocalTransferImport(database: gatewayDatabase)
    }

    // MARK: - Backup export (T3.4)

    enum ExportPhase: Equatable {
        case idle
        case exporting(includePhotos: Bool)
        case ready(URL)
        case failed(String)
    }

    private(set) var exportPhase: ExportPhase = .idle

    var isExporting: Bool {
        if case .exporting = exportPhase { return true }
        return false
    }

    func resetExport() {
        exportPhase = .idle
    }

    /// Builds the backup zip (same Documents/Exports home as the cloud
    /// export) and returns the file for the share sheet.
    @discardableResult
    func exportBackup(_ ledger: QianlaiLedger, includePhotos: Bool) async -> URL? {
        exportPhase = .exporting(includePhotos: includePhotos)
        guard let repository = exportRepository else {
            exportPhase = .failed("本地存储不可用")
            return nil
        }
        do {
            let data = try await repository.backupZip(
                ledgerId: ledger.id,
                includePhotos: includePhotos,
                timezoneOffsetMinutes: TimeZone.current.secondsFromGMT() / 60
            )
            let url = try Self.writeExport(data, ledgerName: ledger.name)
            exportPhase = .ready(url)
            return url
        } catch {
            Self.logger.error("Local export failed: \(String(describing: error), privacy: .public)")
            exportPhase = .failed(error.localizedDescription)
            return nil
        }
    }

    /// The cloud export's own write rule (LedgerTransferStore), mirrored
    /// so both flavors land in the same folder with the same name shape.
    nonisolated static func writeExport(_ data: Data, ledgerName: String) throws -> URL {
        let directory = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = fileStampFormatter.string(from: Date())
        let safeName = ledgerName
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = safeName.isEmpty ? "ledger" : safeName
        let url = directory.appendingPathComponent("\(name)-\(stamp).zip")
        try data.write(to: url, options: .atomic)
        return url
    }

    private static let fileStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter
    }()

    // MARK: - Import as local ledger (T3.3)

    /// What the decoded file will do — the local import's preview.
    struct ImportSummary: Equatable {
        var name: String?
        var currency: String
        var entries: Int
        var accounts: Int
        var projects: Int
        var people: Int
        var photos: Int
    }

    struct ImportOutcome: Equatable {
        var ledgerId: String
        var createdAccounts: Int
        var createdProjects: Int
        var createdPeople: Int
        var createdEntries: Int
        var createdPhotos: Int
        var skippedEntries: Int
        var issues: [String]
    }

    enum ImportPhase: Equatable {
        case idle
        case ready(summary: ImportSummary)
        case committing
        case failed(String)
        case done(ImportOutcome)
    }

    private(set) var importPhase: ImportPhase = .idle
    /// The decoded source held between preview and commit — the commit
    /// runs on exactly the bytes the preview described.
    private var pendingImport: LocalTransferImport.Source?

    func resetImport() {
        pendingImport = nil
        importPhase = .idle
    }

    /// Decodes a picked file into the preview summary. Nothing is written.
    func previewImportAsLocal(fileURL: URL) async {
        importPhase = .idle
        pendingImport = nil
        do {
            // A picked file is security-scoped; reading it outside the
            // callback that opened the picker fails.
            let accessed = fileURL.startAccessingSecurityScopedResource()
            defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: fileURL)
            let source = try LocalTransferImport.readSource(data: data, fileName: fileURL.lastPathComponent)
            pendingImport = source
            importPhase = .ready(summary: Self.summary(of: source.document))
        } catch {
            Self.logger.error("Local import read failed: \(String(describing: error), privacy: .public)")
            importPhase = .failed(error.localizedDescription)
        }
    }

    nonisolated static func summary(of document: LedgerExportDocument) -> ImportSummary {
        ImportSummary(
            name: document.ledger.name,
            currency: document.ledger.currency,
            entries: document.entries.count,
            accounts: document.accounts.count,
            projects: document.projects.count,
            people: document.members.count,
            photos: document.entries.reduce(0) { $0 + $1.attachments.count }
        )
    }

    /// Creates the new local ledger from the previewed source.
    func commitImportAsLocal(importerEmail: String?, importerName: String?, existingNames: Set<String>) async -> ImportOutcome? {
        guard let source = pendingImport else {
            importPhase = .failed("请重新选择文件预览")
            return nil
        }
        guard let repository = importRepository else {
            importPhase = .failed("本地存储不可用")
            return nil
        }
        importPhase = .committing
        do {
            let outcome = try await repository.importAsLocalLedger(
                source: source,
                nameOverride: nil,
                ownerId: LocalIdentity.userId,
                importerEmail: importerEmail,
                importerName: importerName,
                existingNames: existingNames
            )
            pendingImport = nil
            // The new ledger's zone rides the sync engine (the create
            // flow's bootstrap); the registry refresh follows in the
            // view's reload path.
            await CloudSyncEngine.shared.enqueueLedgerZone(ledgerId: outcome.ledgerId)
            let result = ImportOutcome(
                ledgerId: outcome.ledgerId,
                createdAccounts: outcome.resolution.createdAccounts,
                createdProjects: outcome.resolution.createdProjects,
                createdPeople: outcome.resolution.createdPeople,
                createdEntries: outcome.resolution.createdEntries,
                createdPhotos: outcome.resolution.createdPhotos,
                skippedEntries: outcome.resolution.skippedEntries,
                issues: outcome.resolution.issues
            )
            importPhase = .done(result)
            return result
        } catch {
            Self.logger.error("Local import commit failed: \(String(describing: error), privacy: .public)")
            importPhase = .failed(error.localizedDescription)
            return nil
        }
    }

    // MARK: - Merge into an existing local ledger (ISSUE-477)

    /// What a merge into an existing local ledger will do — the preview.
    /// Content counts follow the new-import summary's semantics; the
    /// entries line carries the review's split (可导入/总数) and the
    /// duplicates the fingerprint round catches (拍板①).
    struct ImportMergeSummary: Equatable {
        var targetLedgerName: String
        var currency: String
        var entriesTotal: Int
        var importableEntries: Int
        var duplicates: Int
        var accounts: Int
        var projects: Int
        var people: Int
        var photos: Int
        var blocking: [String]
        var issues: [String]
    }

    /// What the merge did — the outcome reports the review's two skip
    /// buckets separately (跳过 N 条重复 / 跳过 M 条坏行).
    struct ImportMergeOutcome: Equatable {
        var ledgerId: String
        var createdAccounts: Int
        var createdProjects: Int
        var createdPeople: Int
        var createdEntries: Int
        var createdPhotos: Int
        var duplicateEntries: Int
        var skippedEntries: Int
        var issues: [String]
    }

    enum MergePhase: Equatable {
        case idle
        case ready(summary: ImportMergeSummary)
        case committing
        case failed(String)
        case done(ImportMergeOutcome)
    }

    private(set) var mergePhase: MergePhase = .idle
    /// The decoded source + its target held between preview and commit —
    /// the commit runs on exactly the bytes the preview described.
    private var pendingMerge: (source: LocalTransferImport.Source, ledgerId: String)?

    func resetMerge() {
        pendingMerge = nil
        mergePhase = .idle
    }

    /// Decodes a picked file and derives the merge preview against the
    /// target ledger — read-only, nothing is written.
    func previewMergeAsLocal(fileURL: URL, ledger: QianlaiLedger) async {
        mergePhase = .idle
        pendingMerge = nil
        guard let repository = importRepository else {
            mergePhase = .failed("本地存储不可用")
            return
        }
        do {
            // A picked file is security-scoped; reading it outside the
            // callback that opened the picker fails.
            let accessed = fileURL.startAccessingSecurityScopedResource()
            defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: fileURL)
            let source = try LocalTransferImport.readSource(data: data, fileName: fileURL.lastPathComponent)
            let plan = try await repository.planMerge(
                source: source,
                ledgerId: ledger.id,
                ownerId: LocalIdentity.userId
            )
            pendingMerge = (source, ledger.id)
            mergePhase = .ready(summary: ImportMergeSummary(
                targetLedgerName: ledger.name,
                currency: ledger.currency,
                entriesTotal: plan.entriesTotal,
                importableEntries: plan.importable,
                duplicates: plan.duplicates,
                accounts: plan.accountsInFile,
                projects: plan.projectsInFile,
                people: plan.peopleInFile,
                photos: plan.photosInFile,
                blocking: plan.blocking,
                issues: plan.issues
            ))
        } catch {
            Self.logger.error("Local merge preview failed: \(String(describing: error), privacy: .public)")
            mergePhase = .failed(error.localizedDescription)
        }
    }

    /// Merges the previewed source into its target ledger. The target's
    /// own row is untouched; its content rides the sync engine's enqueue
    /// and the change broadcast reloads any store already showing it
    /// (merge lands in a ledger the user may be looking at).
    func commitMergeAsLocal(importerEmail: String?, importerName: String?) async -> ImportMergeOutcome? {
        guard let pending = pendingMerge else {
            mergePhase = .failed("请重新选择文件预览")
            return nil
        }
        guard let repository = importRepository else {
            mergePhase = .failed("本地存储不可用")
            return nil
        }
        mergePhase = .committing
        do {
            let resolution = try await repository.mergeIntoLocalLedger(
                source: pending.source,
                ledgerId: pending.ledgerId,
                ownerId: LocalIdentity.userId,
                importerEmail: importerEmail,
                importerName: importerName
            )
            pendingMerge = nil
            await CloudSyncEngine.shared.enqueueLedgerZone(ledgerId: pending.ledgerId)
            LocalDataChangeCenter.post(ledgerId: pending.ledgerId)
            let outcome = ImportMergeOutcome(
                ledgerId: pending.ledgerId,
                createdAccounts: resolution.createdAccounts,
                createdProjects: resolution.createdProjects,
                createdPeople: resolution.createdPeople,
                createdEntries: resolution.createdEntries,
                createdPhotos: resolution.createdPhotos,
                duplicateEntries: resolution.duplicates,
                skippedEntries: resolution.skippedEntries,
                issues: resolution.issues
            )
            mergePhase = .done(outcome)
            return outcome
        } catch {
            Self.logger.error("Local merge commit failed: \(String(describing: error), privacy: .public)")
            mergePhase = .failed(error.localizedDescription)
            return nil
        }
    }

    // MARK: - Upgrade to cloud (T3.2)

    enum UpgradePhase: Equatable {
        case idle
        /// The precheck refused — `tooManyEntries` carries AC5.2's rule.
        case precheckFailed(count: Int)
        /// Login-first flow: the sheet shows the sign-in step (AC9.3).
        case needsLogin
        /// The server preview is on screen, waiting for the confirm tap.
        case ready(LedgerImportPreview)
        case committing
        /// A commit failure — `halfLedgerName` is the same-named cloud
        /// ledger the retry guidance offers to delete (AC5.3).
        case failed(message: String, halfLedgerName: String?, pendingName: String?)
        case done(newLedgerId: String, deletedLocalLedgerId: String)
    }

    /// What stays pending between preview and commit: the exact zip the
    /// server hashed (a retry must be byte-identical), its target name,
    /// the local ledger it replaces, and the preview's token.
    private struct PendingUpgrade {
        var zip: Data
        var name: String
        var ledgerId: String
        var previewToken: String
    }

    private(set) var upgradePhase: UpgradePhase = .idle
    private var pendingUpgrade: PendingUpgrade?

    /// Counts the ledger's entries for the precheck display.
    func entryCount(ledgerId: String) async -> Int {
        guard let gateway = database ?? LocalStoreGateway.shared.database else { return 0 }
        return (try? await gateway.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM qianlai_journal_entry WHERE ledger_id = ?",
                arguments: [ledgerId]
            )
        }) ?? 0
    }

    func resetUpgrade() {
        pendingUpgrade = nil
        upgradePhase = .idle
    }

    /// Runs the entry-count precheck (AC5.2) and, passing it, builds the
    /// transfer zip — the install identity remapped onto the signed-in
    /// account (C8) — and posts the preview. AC9.3: 未登录发起升级先引导
    /// 登录，`actor` 为空即落到 `needsLogin`，登录后原样继续。
    func prepareUpgrade(ledger: QianlaiLedger, actor: User?) async {
        upgradePhase = .idle
        pendingUpgrade = nil
        guard let repository = exportRepository else {
            upgradePhase = .failed(message: "本地存储不可用", halfLedgerName: nil, pendingName: ledger.name)
            return
        }
        let count = await entryCount(ledgerId: ledger.id)
        if count > Self.maxUpgradableEntries {
            upgradePhase = .precheckFailed(count: count)
            return
        }
        guard let actor else {
            upgradePhase = .needsLogin
            return
        }
        do {
            let remap = LocalTransferExport.IdentityRemap(
                fromUserId: LocalIdentity.userId,
                toKey: actor.id,
                toName: actor.name ?? actor.email ?? LocalIdentity.displayName,
                toEmail: actor.email
            )
            let zip = try await repository.backupZip(
                ledgerId: ledger.id,
                includePhotos: true,
                timezoneOffsetMinutes: TimeZone.current.secondsFromGMT() / 60,
                remap: remap
            )
            let preview: LedgerImportPreview = try await client.postMultipart(
                "bookkeeping/transfers/preview",
                fileData: zip,
                fileName: "\(ledger.name).zip",
                mimeType: "application/zip",
                fields: targetFields(name: ledger.name)
            )
            pendingUpgrade = PendingUpgrade(
                zip: zip, name: ledger.name,
                ledgerId: ledger.id, previewToken: preview.previewToken
            )
            upgradePhase = .ready(preview)
        } catch {
            Self.logger.error("Upgrade preview failed: \(String(describing: error), privacy: .public)")
            upgradePhase = .failed(message: error.localizedDescription, halfLedgerName: nil, pendingName: ledger.name)
        }
    }

    private func targetFields(name: String) -> [(name: String, value: String)] {
        var fields: [(name: String, value: String)] = [("target", "new")]
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            fields.append((name: "ledgerName", value: trimmed))
        }
        return fields
    }

    /// Commits the previewed upgrade. Success deletes the local copy and
    /// its iCloud zone (Q3: 升级即迁移 — the delete writes the tombstone
    /// and queues the zone deletion, the phase 2 machinery) and reloads
    /// the ledger list. Failure keeps the zip pending — the server only
    /// accepts the exact bytes that were previewed — and reports any
    /// same-named cloud ledger for the AC5.3 guidance.
    @discardableResult
    func commitUpgrade(ledgerStore: LedgerStore) async -> Bool {
        guard let pending = pendingUpgrade else {
            upgradePhase = .failed(message: "请重新发起升级", halfLedgerName: nil, pendingName: nil)
            return false
        }
        // Retry-able from both the fresh preview and a failed commit — the
        // pending zip is byte-identical either way (AC5.3's delete-then-
        // retry walks the failed state). A fresh preview with blocking
        // findings still refuses.
        if case .ready(let preview) = upgradePhase, !preview.canCommit {
            return false
        }
        upgradePhase = .committing
        let localLedgerId = pending.ledgerId
        do {
            let result: LedgerImportResult = try await client.postMultipart(
                "bookkeeping/transfers/commit",
                fileData: pending.zip,
                fileName: "\(pending.name).zip",
                mimeType: "application/zip",
                fields: targetFields(name: pending.name) + [
                    (name: "previewToken", value: pending.previewToken)
                ]
            )
            // 迁移收尾: the local copy goes with its zone — the
            // repository's delete (tombstone + zone deletion), the
            // registry refresh. The caller reloads the ledger list.
            let database = self.database ?? LocalStoreGateway.shared.database
            if let database {
                try await LocalLedgerRepository(database: database).delete(localLedgerId)
                await LocalStoreGateway.shared.refreshRegistry()
            }
            if ledgerStore.activeLedger?.id == localLedgerId {
                ledgerStore.setActive(nil)
            }
            upgradePhase = .done(newLedgerId: result.ledgerId, deletedLocalLedgerId: localLedgerId)
            pendingUpgrade = nil
            return true
        } catch {
            Self.logger.error("Upgrade commit failed: \(String(describing: error), privacy: .public)")
            let halfLedger = Self.halfLedgerCandidate(named: pending.name, in: ledgerStore.ledgers)
            upgradePhase = .failed(
                message: error.localizedDescription,
                halfLedgerName: halfLedger?.name,
                pendingName: pending.name
            )
            return false
        }
    }

    /// The same-named active CLOUD ledger a failed commit may have left
    /// half-built (AC5.3) — pure so the guidance logic is testable
    /// without a live ledger store.
    nonisolated static func halfLedgerCandidate(named name: String, in ledgers: [QianlaiLedger]) -> QianlaiLedger? {
        ledgers.first { candidate in
            !candidate.isLocal
                && candidate.isActive
                && candidate.name.trimmingCharacters(in: .whitespacesAndNewlines) == name
        }
    }

    /// Deletes the half-made cloud ledger a failed commit may have left
    /// (AC5.3's retry guidance — the server's chunked write can strand a
    /// partial ledger; retrying without deleting it would land on
    /// "name (2)" and leave two).
    @discardableResult
    func deleteHalfLedger(named name: String, ledgerStore: LedgerStore) async -> Bool {
        guard let ledger = Self.halfLedgerCandidate(named: name, in: ledgerStore.ledgers) else {
            return false
        }
        do {
            try await ledgerStore.delete(ledger)
            return true
        } catch {
            Self.logger.error("Half-ledger delete failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
