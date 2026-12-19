//
//  LocalTransferStore.swift
//  Qianlai
//

import Foundation
import Observation
import os

/// The local ledger's transfer flows (T3), one store:
///
/// - **备份导出** (T3.4): the local zip built by `LocalTransferExport`,
///   dropped in the Documents/Exports folder;
/// - **导入为本地账本** (T3.3): a picked backup archive decoded locally
///   (the "preview" is the decode itself — nothing server-side exists),
///   then committed into a new local ledger;
/// - **导入到当前账本** (ISSUE-477): the same decode merged into an
///   existing local ledger.
///
/// `database` is injectable: the transfer tests build on an in-memory
/// database.
@MainActor
@Observable
final class LocalTransferStore {
    private static let logger = Logger(subsystem: "top.hapaul.qianlai.local", category: "LocalTransfer")

    /// nil = the app's gateway database (production); tests inject their own.
    private let database: LocalDatabase?

    init(database: LocalDatabase? = nil) {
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

    /// The backup's write rule: one Documents/Exports folder, one name
    /// shape, shared by every export flavor.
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
}
