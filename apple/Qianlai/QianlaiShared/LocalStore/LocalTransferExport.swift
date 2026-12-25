//
//  LocalTransferExport.swift
//  Qianlai
//

import Foundation
import GRDB

/// Builds the transfer document from a local ledger (T3.1, contract C5) —
/// the mirror of the server's `export.service.buildLedgerExport`, reading
/// the same row set in the same order:
///
/// - accounts by `sort_order`, entries by date then entryNo (whole
///   history: `countsInLedger` / `excludedFromBudget` toggles both ON,
///   dropping any would make a restore quietly lose money);
/// - real accounts: only those the ledger's accounts reference;
/// - preferences: ledger-scope rows only, one entry per data key;
/// - photo receipts: `E<entryNo>-<n>.<ext>` inside `photos/`, bytes read
///   off the attachment store (the server streams them; here they're
///   file reads, capped by the same per-entry count).
///
/// The same builder serves the upgrade path (T3.2) with the local
/// identity remapped onto the signed-in account (C8 — the one moment a
/// local row's identity changes).
nonisolated final class LocalTransferExport {
    let database: LocalDatabase
    private let attachments: LocalAttachmentStore

    init(database: LocalDatabase) {
        self.database = database
        self.attachments = LocalAttachmentStore(database: database)
    }

    /// Whom member/participant rows render as. The upgrade remaps the
    /// per-install identity onto the signed-in user (name + email); the
    /// backup export keeps the local identity as-is.
    struct IdentityRemap {
        var fromUserId: String
        var toKey: String
        var toName: String
        var toEmail: String?
    }

    // MARK: - Document

    /// The whole ledger as the portable document. `includeEntries` stays
    /// parameterless — an export is always the whole history.
    func document(
        ledgerId: String,
        timezoneOffsetMinutes: Int,
        remap: IdentityRemap? = nil,
        now: Date = Date()
    ) async throws -> LedgerExportDocument {
        try await database.writer.read { db in
            guard let ledgerRow = try LocalLedgerRow.fetchOne(db, key: ledgerId) else {
                throw LocalStoreError.ledgerNotFound
            }
            let memberRows = try LocalLedgerMemberRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("created_at"), Column("id"))
                .fetchAll(db)
            let accountRows = try LocalBookAccountRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("sort_order"), Column("id"))
                .fetchAll(db)
            let entryRows = try LocalJournalEntryRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("date"), Column("entry_no"))
                .fetchAll(db)
            let projectRows = try LocalProjectRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("created_at"), Column("id"))
                .fetchAll(db)
            let budgetYearRows = try LocalBudgetYearRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("year"))
                .fetchAll(db)
            let categoryBudgetRows = try LocalCategoryBudgetRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("year"), Column("account_id"))
                .fetchAll(db)
            let realAccountRows = try LocalRealAccountRow
                .order(Column("created_at"), Column("id"))
                .fetchAll(db)
            let preferenceRows = try LocalPreferenceRow
                .filter(Column("scope_type") == "ledger")
                .filter(Column("scope_id") == ledgerId)
                .order(Column("id"))
                .fetchAll(db)
            let memberNames = try LocalMemberNameRow.fetchAll(db)

            // Entry children, batched per entry set (the assembly's shape).
            let entryIds = entryRows.map(\.id)
            let placeholders = entryIds.map { _ in "?" }.joined(separator: ",")
            let lineRows = entryIds.isEmpty ? [] : try LocalJournalLineRow.fetchAll(
                db,
                sql: "SELECT * FROM qianlai_journal_line WHERE entry_id IN (\(placeholders)) ORDER BY rowid ASC",
                arguments: StatementArguments(entryIds)
            )
            let participantRows = entryIds.isEmpty ? [] : try LocalEntryParticipantRow.fetchAll(
                db,
                sql: "SELECT * FROM qianlai_journal_entry_participant WHERE entry_id IN (\(placeholders)) ORDER BY created_at ASC, id ASC",
                arguments: StatementArguments(entryIds)
            )
            let attachmentRows = entryIds.isEmpty ? [] : try LocalAttachmentRow.fetchAll(
                db,
                sql: "SELECT * FROM qianlai_entry_attachment WHERE entry_id IN (\(placeholders)) ORDER BY created_at ASC, id ASC",
                arguments: StatementArguments(entryIds)
            )
            let projectIds = projectRows.map(\.id)
            let projectMemberRows = projectIds.isEmpty ? [] : try LocalProjectMemberRow.fetchAll(
                db,
                sql: "SELECT * FROM qianlai_project_member WHERE project_id IN (\(projectIds.map { _ in "?" }.joined(separator: ","))) ORDER BY created_at ASC, id ASC",
                arguments: StatementArguments(projectIds)
            )

            // Display names: the side table first, the local identity for
            // unknown ids (an import wrote names for everyone it carried;
            // the owner predates the table).
            let nameByUserId = Dictionary(
                memberNames.map { ($0.userId, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let displayName: (String) -> String = { userId in
                if userId == ledgerRow.ownerId, userId == LocalIdentity.userId {
                    return LocalIdentity.displayName
                }
                return nameByUserId[userId]?.name ?? userId
            }
            let displayEmail: (String) -> String? = { userId in
                nameByUserId[userId]?.email
            }

            // Owner-export email rule: the local ledger IS the owner's view
            // (shared must be cloud), so emails travel — the server's own
            // owner export includes them, and the upgrade path needs them
            // to resolve people back.
            let linesByEntry = Dictionary(grouping: lineRows, by: \.entryId)
            let participantsByEntry = Dictionary(grouping: participantRows, by: \.entryId)
            let attachmentsByEntry = Dictionary(grouping: attachmentRows, by: \.entryId)
            let membersByProject = Dictionary(grouping: projectMemberRows, by: \.projectId)

            let remappedKey: (String) -> String = { userId in
                guard let remap, userId == remap.fromUserId else { return userId }
                return remap.toKey
            }

            let accounts = accountRows.map { row in
                TransferAccount(
                    key: row.id,
                    name: row.name,
                    code: row.code,
                    type: row.type,
                    parentKey: row.parentId,
                    sortOrder: row.sortOrder,
                    icon: row.icon,
                    status: row.status,
                    flags: row.flagsList,
                    meta: TransferJSONValue.from(json: row.meta),
                    realAccountKey: row.realAccountId
                )
            }
            let accountIdsReferencingReal = Set(accountRows.compactMap(\.realAccountId))

            let entries = entryRows.map { row in
                let entryAttachments = (attachmentsByEntry[row.id] ?? []).enumerated().map { index, attachment in
                    TransferEntryAttachment(
                        file: TransferFormat.photoFileName(
                            entryNo: row.entryNo,
                            index: index + 1,
                            fileExtension: TransferFormat.fileExtension(forMimeType: attachment.mimeType)
                        ),
                        mimeType: attachment.mimeType,
                        size: attachment.size,
                        hash: attachment.hash
                    )
                }
                return TransferEntry(
                    key: row.id,
                    entryNo: row.entryNo,
                    date: row.date,
                    memo: row.memo,
                    merchant: row.merchant,
                    status: row.status,
                    countsInLedger: row.countsInLedger,
                    excludedFromBudget: row.excludedFromBudget,
                    guestCreated: row.guestCreated,
                    projectKey: row.projectId,
                    paidByKey: row.paidById.map(remappedKey),
                    createdByKey: row.createdById.map(remappedKey),
                    createdAt: row.createdAt,
                    location: (row.address == nil && row.addressName == nil && row.latitude == nil && row.longitude == nil)
                        ? nil
                        : TransferEntryLocation(
                            address: row.address,
                            addressName: row.addressName,
                            latitude: row.latitude,
                            longitude: row.longitude
                        ),
                    participants: (participantsByEntry[row.id] ?? []).map { participant in
                        TransferEntryParticipant(
                            key: remappedKey(participant.userId),
                            name: displayName(participant.userId),
                            email: displayEmail(participant.userId)
                        )
                    },
                    lines: (linesByEntry[row.id] ?? []).map { line in
                        TransferEntryLine(
                            accountKey: line.accountId,
                            debitCents: line.debitCents,
                            creditCents: line.creditCents,
                            memo: line.memo
                        )
                    },
                    attachments: entryAttachments
                )
            }

            let projects = projectRows.map { row in
                TransferProject(
                    key: row.id,
                    name: row.name,
                    description: row.description,
                    status: row.status,
                    startDate: row.startDate,
                    endDate: row.endDate,
                    memberKeys: (membersByProject[row.id] ?? []).map { remappedKey($0.userId) }
                )
            }

            var members = memberRows.map { memberRow in
                let key = remappedKey(memberRow.userId)
                let isOwnerRow = memberRow.role == "owner"
                let name: String
                let email: String?
                if let remap, memberRow.userId == remap.fromUserId {
                    // The upgrade's self row: the signed-in account.
                    name = remap.toName
                    email = remap.toEmail
                } else {
                    name = displayName(memberRow.userId)
                    email = displayEmail(memberRow.userId)
                }
                return TransferMember(
                    key: key,
                    name: name,
                    email: email,
                    role: memberRow.role,
                    // Only the owner row is a real person locally; imported
                    // members re-resolve server-side by email/name.
                    isVirtual: !isOwnerRow,
                    createdAt: memberRow.createdAt,
                    // ISSUE-639: the local roster's archive stamp and avatar
                    // file ride along — EXCEPT on the upgrade-to-cloud path
                    // (remap ≠ nil), where the cloud member face is untouched
                    // (the hard boundary) and both fields are omitted; older
                    // readers decode documents without them either way.
                    archivedAt: remap == nil ? memberRow.archivedAt : nil,
                    avatarFile: remap == nil ? memberRow.avatar : nil
                )
            }
            // The upgrade remap can collapse two member rows onto one key
            // (a stray member stamped with the install identity): dedupe.
            if remap != nil {
                var seen = Set<String>()
                members = members.filter { seen.insert($0.key).inserted }
            }

            var budgets: [TransferBudget] = []
            for yearRow in budgetYearRows {
                budgets.append(TransferBudget(kind: "year", year: yearRow.year, month: nil, accountKey: nil, cents: yearRow.cents))
                let overrides = try LocalBudgetMonthOverrideRow
                    .filter(Column("budget_year_id") == yearRow.id)
                    .order(Column("month"))
                    .fetchAll(db)
                for override in overrides {
                    budgets.append(TransferBudget(kind: "month", year: yearRow.year, month: override.month, accountKey: nil, cents: override.cents))
                }
            }
            for row in categoryBudgetRows {
                budgets.append(TransferBudget(kind: "category", year: row.year, month: nil, accountKey: row.accountId, cents: row.cents))
            }

            let realAccounts = realAccountRows
                .filter { accountIdsReferencingReal.contains($0.id) }
                .map { row in
                    TransferRealAccount(
                        key: row.id,
                        name: row.name,
                        type: row.type,
                        status: row.status,
                        icon: row.icon,
                        meta: TransferJSONValue.from(json: row.meta)
                    )
                }

            var preferences: [TransferPreference] = []
            for row in preferenceRows {
                // One entry per data key (the server flattens the JSON
                // object the same way) — only object-shaped data travels.
                guard let value = TransferJSONValue.from(json: row.data),
                      case .object(let object) = value
                else { continue }
                for (key, entry) in object.pairs {
                    preferences.append(TransferPreference(
                        scope: row.scopeType,
                        scopeKey: row.scopeId,
                        key: key,
                        value: entry
                    ))
                }
            }

            return LedgerExportDocument(
                formatVersion: TransferFormat.formatVersion,
                exportedAt: TransferFormat.instantString(from: now),
                timezoneOffsetMinutes: timezoneOffsetMinutes,
                ledger: TransferLedger(
                    key: ledgerRow.id,
                    name: ledgerRow.name,
                    description: ledgerRow.description,
                    currency: ledgerRow.currency,
                    status: ledgerRow.status,
                    isDefault: ledgerRow.isDefault,
                    createdAt: ledgerRow.createdAt
                ),
                budgetExcludedAccountKeys: ledgerRow.budgetExcludedAccountIdsList(),
                accounts: accounts,
                entries: entries,
                projects: projects,
                members: members,
                budgets: budgets,
                realAccounts: realAccounts,
                preferences: preferences
            )
        }
    }

    // MARK: - Backup archive (T3.4)

    /// The backup archive: `data.json` + `photos/*` + `members/*` (the
    /// member avatars, ISSUE-639), the exact shape the server's export zip
    /// carries (zip.ts) plus the local roster extension. Photos and
    /// avatars ride STORE — image bytes are already compressed — and both
    /// honor the same `includePhotos` switch (a no-photos export carries a
    /// roster without avatar files; the import falls back to the initial
    /// circle — the declared degradation). `remap` carries the upgrade
    /// path's identity swap (C8's one moment of change).
    func backupZip(
        ledgerId: String,
        includePhotos: Bool,
        timezoneOffsetMinutes: Int,
        remap: IdentityRemap? = nil,
        now: Date = Date()
    ) async throws -> Data {
        let document = try await document(
            ledgerId: ledgerId,
            timezoneOffsetMinutes: timezoneOffsetMinutes,
            remap: remap,
            now: now
        )
        var entries: [LocalZipArchive.WriteEntry] = [
            LocalZipArchive.WriteEntry(
                name: TransferFormat.documentEntry,
                data: try TransferFormat.documentJSON(document)
            )
        ]
        if includePhotos {
            for photo in try await photos(ledgerId: document.ledger.key) {
                entries.append(LocalZipArchive.WriteEntry(name: photo.name, data: photo.data, store: true))
            }
            for avatar in memberAvatars(document: document) {
                entries.append(LocalZipArchive.WriteEntry(name: avatar.name, data: avatar.data, store: true))
            }
        }
        return LocalZipArchive.archive(entries)
    }

    /// The member avatar bytes, named as the document references them
    /// (`members/<avatarFile>`). Deduped — members share no files (the
    /// canonical name is per roster row), but the guard costs nothing.
    private func memberAvatars(document: LedgerExportDocument) -> [(name: String, data: Data)] {
        let avatars = LocalAvatarStore()
        var seen = Set<String>()
        var result: [(name: String, data: Data)] = []
        for member in document.members {
            guard let file = member.avatarFile, seen.insert(file).inserted,
                  let data = avatars.data(fileName: file)
            else { continue }
            result.append((name: TransferFormat.memberAvatarPrefix + file, data: data))
        }
        return result
    }

    /// The receipt bytes, named as the document references them
    /// (`photos/E<entryNo>-<n>.<ext>`), entry order = document order.
    private func photos(ledgerId: String) async throws -> [(name: String, data: Data)] {
        let entryRows = try await database.writer.read { db in
            try LocalJournalEntryRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("date"), Column("entry_no"))
                .fetchAll(db)
        }
        guard !entryRows.isEmpty else { return [] }
        let directory = try LocalAttachmentStore.directory()
        var photos: [(name: String, data: Data)] = []
        for row in entryRows {
            let attachmentRows = try await database.writer.read { db in
                try LocalAttachmentRow
                    .filter(Column("entry_id") == row.id)
                    .order(Column("created_at"), Column("id"))
                    .fetchAll(db)
            }
            for (index, attachment) in attachmentRows.enumerated() {
                let data = attachments.data(forId: attachment.id) ?? (try? Data(contentsOf: directory.appendingPathComponent(attachment.filePath))) ?? Data()
                photos.append((
                    name: TransferFormat.photoPrefix + TransferFormat.photoFileName(
                        entryNo: row.entryNo,
                        index: index + 1,
                        fileExtension: TransferFormat.fileExtension(forMimeType: attachment.mimeType)
                    ),
                    data: data
                ))
            }
        }
        return photos
    }
}

nonisolated extension TransferFormat {
    /// The document's `data.json` bytes — sorted keys + no escaped
    /// slashes for byte-stable output (the golden comparison's contract).
    static func documentJSON(_ document: LedgerExportDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }

    static func decodeDocument(from data: Data) throws -> LedgerExportDocument {
        try JSONDecoder().decode(LedgerExportDocument.self, from: data)
    }
}

/// The v5 side table's row (member display names — see LocalSchema v5).
nonisolated struct LocalMemberNameRow: Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "qianlai_local_member_name"
    static var databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static var databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    var userId: String
    var name: String
    var email: String?
}
