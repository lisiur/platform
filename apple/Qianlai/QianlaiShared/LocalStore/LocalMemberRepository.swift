//
//  LocalMemberRepository.swift
//  Qianlai
//

import Foundation
import GRDB

/// One member's resolved display facts — the shape the assemble chain,
/// member turnover, and the settlement card all render from (ISSUE-639's
/// single resolution point: roster row's avatar + the name side table's
/// name → raw id; the install identity always renders「我」).
nonisolated struct LocalResolvedMember: Equatable {
    var userId: String
    var name: String
    var avatarFile: String?
    var role: String
    var isArchived: Bool
}

/// The read-side half of the single resolution point: names and avatar
/// files by user id, loaded once per assembly and queried synchronously
/// by every ref builder. One instance per read snapshot — no live
/// database, safe to hold while mapping rows.
nonisolated struct LocalMemberResolver {
    private let nameByUserId: [String: String]
    private let avatarByUserId: [String: String]
    private let archivedUserIds: Set<String>
    private let roleByUserId: [String: String]

    init(
        nameByUserId: [String: String],
        avatarByUserId: [String: String],
        archivedUserIds: Set<String>,
        roleByUserId: [String: String]
    ) {
        self.nameByUserId = nameByUserId
        self.avatarByUserId = avatarByUserId
        self.archivedUserIds = archivedUserIds
        self.roleByUserId = roleByUserId
    }

    /// The display name: the install identity is always「我」; everyone
    /// else resolves name side table → raw id (the v5 fallback).
    func displayName(for userId: String) -> String {
        if userId == LocalIdentity.userId { return LocalIdentity.displayName }
        return nameByUserId[userId] ?? userId
    }

    /// The avatar file reference (a `LocalAvatarStore` file name), nil
    /// when the member has no photo.
    func avatarFile(for userId: String) -> String? {
        avatarByUserId[userId]
    }

    /// The user ref the entry payloads and settlement cards embed.
    func userRef(for userId: String) -> EntryUserRef {
        EntryUserRef(
            id: userId,
            name: displayName(for: userId),
            email: nil,
            avatar: avatarFile(for: userId),
            isVirtual: userId != LocalIdentity.userId
        )
    }

    func isArchived(userId: String) -> Bool {
        archivedUserIds.contains(userId)
    }
}

/// The ledger-level virtual roster (ISSUE-639): reads (roster with and
/// without the archived partition, active ids for write validation,
/// duplicate-name probes) and writes (add / rename / avatar / archive /
/// restore / delete-with-reference-clearing). Every mutation marks the
/// touched rows dirty and feeds the sync outbox — the journal write
/// repos' convention — so the roster converges across devices like any
/// other ledger row.
nonisolated final class LocalMemberRepository {
    let database: LocalDatabase
    private let avatars = LocalAvatarStore()

    init(database: LocalDatabase) {
        self.database = database
    }

    // MARK: - The Pro gate (拍板③)

    /// The ONE gate every member-addition path consults. Always open
    /// today (no cap); the future "Pro members only" rule lands by
    /// flipping this point alone — no call-site changes.
    static var memberAdditionAllowed: Bool { true }

    // MARK: - Reads

    /// The full roster (archived included), owner row first, then
    /// creation order — the management page's sections and the member
    /// store both read this.
    func roster(ledgerId: String) async throws -> [LocalLedgerMemberRow] {
        try await database.writer.read { db in
            try Self.roster(ledgerId: ledgerId, db: db)
        }
    }

    static func roster(ledgerId: String, db: Database) throws -> [LocalLedgerMemberRow] {
        try LocalLedgerMemberRow
            .filter(Column("ledger_id") == ledgerId)
            .order(Column("created_at"), Column("id"))
            .fetchAll(db)
            .sorted { lhs, rhs in
                let lhsOwner = lhs.userId == LocalIdentity.userId
                let rhsOwner = rhs.userId == LocalIdentity.userId
                if lhsOwner != rhsOwner { return lhsOwner }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
    }

    /// The ids eligible for NEW payer/participant assignments — in-roster
    /// and not archived. The write path's roster checks read exactly this.
    static func activeUserIds(ledgerId: String, db: Database) throws -> Set<String> {
        let ids = try String.fetchAll(
            db,
            sql: """
                SELECT user_id FROM qianlai_ledger_member
                WHERE ledger_id = ? AND archived_at IS NULL
                """,
            arguments: [ledgerId]
        )
        return Set(ids)
    }

    func activeUserIds(ledgerId: String) async throws -> Set<String> {
        try await database.writer.read { db in
            try Self.activeUserIds(ledgerId: ledgerId, db: db)
        }
    }

    /// Whether another member of this ledger already carries the name —
    /// the add/rename sheet's soft warning (拍板③: duplicates allowed,
    /// warned, never blocked).
    func hasDuplicateName(ledgerId: String, name: String, excludingUserId: String? = nil) async throws -> Bool {
        try await database.writer.read { db in
            try Self.hasDuplicateName(ledgerId: ledgerId, name: name, excludingUserId: excludingUserId, db: db)
        }
    }

    static func hasDuplicateName(
        ledgerId: String, name: String, excludingUserId: String?, db: Database
    ) throws -> Bool {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return false }
        let duplicates = try Int.fetchOne(
            db,
            sql: """
                SELECT COUNT(*) FROM qianlai_ledger_member m
                JOIN qianlai_local_member_name n ON n.user_id = m.user_id
                WHERE m.ledger_id = ? AND n.name = ?
                  AND (? IS NULL OR m.user_id != ?)
                """,
            arguments: [ledgerId, wanted, excludingUserId, excludingUserId]
        ) ?? 0
        return duplicates > 0
    }

    /// The single resolution point's loader: one read snapshot carrying
    /// the ledger's roster facts plus the install-wide name table (the
    /// settle card resolves project outsiders who hold no roster row).
    func resolver(ledgerId: String) async throws -> LocalMemberResolver {
        try await database.writer.read { db in
            try Self.resolver(ledgerId: ledgerId, db: db)
        }
    }

    /// The in-transaction twin — assemble / turnover / settlement call it
    /// inside their read closures so names can't drift from the rows
    /// they decorate.
    static func resolver(ledgerId: String, db: Database) throws -> LocalMemberResolver {
        let roster = try roster(ledgerId: ledgerId, db: db)
        let names = try LocalMemberNameRow.fetchAll(db)
        return makeResolver(roster: roster, names: names)
    }

    /// Builds the resolver from raw rows (the shape every caller already
    /// has in hand).
    static func makeResolver(
        roster: [LocalLedgerMemberRow], names: [LocalMemberNameRow]
    ) -> LocalMemberResolver {
        var nameByUserId: [String: String] = [:]
        for row in names where nameByUserId[row.userId] == nil {
            nameByUserId[row.userId] = row.name
        }
        var avatarByUserId: [String: String] = [:]
        var archived: Set<String> = []
        var roles: [String: String] = [:]
        for row in roster {
            if avatarByUserId[row.userId] == nil { avatarByUserId[row.userId] = row.avatar }
            if row.isArchived { archived.insert(row.userId) }
            if roles[row.userId] == nil { roles[row.userId] = row.role }
        }
        return LocalMemberResolver(
            nameByUserId: nameByUserId,
            avatarByUserId: avatarByUserId,
            archivedUserIds: archived,
            roleByUserId: roles
        )
    }

    /// The roster plus its resolution snapshot — one read for the picker
    /// stores (the app layer needs no GRDB of its own).
    func rosterSnapshot(ledgerId: String) async throws -> (
        rows: [LocalLedgerMemberRow], resolver: LocalMemberResolver
    ) {
        try await database.writer.read { db in
            let rows = try Self.roster(ledgerId: ledgerId, db: db)
            let resolver = try Self.resolver(ledgerId: ledgerId, db: db)
            return (rows, resolver)
        }
    }

    // MARK: - Writes

    /// Adds one virtual member: fresh user-id UUID (the ledger-level
    /// anchor — cross-ledger same-name people never merge), viewer role,
    /// name on the side table, optional avatar on disk. Returns the new
    /// row. Sync: dirty flag in-transaction, outbox send after commit.
    @discardableResult
    func add(
        ledgerId: String,
        name: String,
        avatarData: Data? = nil,
        now: Date = Date()
    ) async throws -> LocalLedgerMemberRow {
        guard Self.memberAdditionAllowed else {
            throw LocalValidationError(message: L10n.string("members.gate.pro", defaultValue: "The member limit has been reached."))
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalValidationError(message: L10n.string("members.error.nameRequired", defaultValue: "Name is required"))
        }
        let rowId = UUID().uuidString
        let userId = UUID().uuidString
        var avatarFile: String?
        if let avatarData {
            avatarFile = try avatars.write(memberRowId: rowId, data: avatarData)
        }
        let timestamp = LocalValues.timestamp(from: now)
        let row = LocalLedgerMemberRow(
            id: rowId,
            ledgerId: ledgerId,
            userId: userId,
            role: "viewer",
            createdAt: timestamp,
            archivedAt: nil,
            avatar: avatarFile
        )
        try await database.writer.write { db in
            guard try LocalLedgerRow.fetchOne(db, key: ledgerId) != nil else {
                throw LocalStoreError.ledgerNotFound
            }
            try row.insert(db)
            try SyncedRecord.markDirty(recordName: row.id, db: db, now: now)
            try Self.writeNameRow(userId: userId, name: trimmed, email: nil, db: db)
        }
        CloudSyncOutbox.shared.enqueue(
            zoneName: CloudSyncOutbox.ledgerZone(ledgerId),
            recordType: CloudSyncMapping.RecordType.ledgerMember,
            recordName: row.id
        )
        return row
    }

    /// Renames one member: the LOCAL EDIT overwrites the side-table row
    /// (INSERT OR IGNORE then UPDATE) —「首写保留」gates the import/merge
    /// path only; an explicit rename here is the user's own edit and
    /// wins. The owner row refuses (its name is always「我」).
    func rename(memberRowId: String, to newName: String, now: Date = Date()) async throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalValidationError(message: L10n.string("members.error.nameRequired", defaultValue: "Name is required"))
        }
        let ledgerId: String? = try await database.writer.write { db in
            guard let row = try LocalLedgerMemberRow.fetchOne(db, key: memberRowId) else {
                throw LocalStoreError.ledgerNotFound
            }
            guard row.userId != LocalIdentity.userId else {
                throw LocalValidationError(message: L10n.string("members.error.ownerLocked", defaultValue: "The owner member cannot be changed or deleted"))
            }
            try Self.writeNameRow(userId: row.userId, name: trimmed, email: nil, db: db)
            try SyncedRecord.markDirty(recordName: row.id, db: db, now: now)
            return row.ledgerId
        }
        guard let ledgerId else { return }
        CloudSyncOutbox.shared.enqueue(
            zoneName: CloudSyncOutbox.ledgerZone(ledgerId),
            recordType: CloudSyncMapping.RecordType.ledgerMember,
            recordName: memberRowId
        )
    }

    /// Replaces (or clears, nil data) one member's avatar: file bytes
    /// land first, then the row's reference flips — a crash between the
    /// two leaves an orphan file, never a dangling reference. A replaced
    /// thumbnail reuses the same stable file name; a cleared one removes
    /// the file with the reference.
    func setAvatar(memberRowId: String, data: Data?, now: Date = Date()) async throws {
        var fileName: String?
        if let data {
            fileName = try avatars.write(memberRowId: memberRowId, data: data)
        }
        var ledgerId: String?
        var removedFile: String?
        try await database.writer.write { db in
            guard var row = try LocalLedgerMemberRow.fetchOne(db, key: memberRowId) else {
                throw LocalStoreError.ledgerNotFound
            }
            guard row.userId != LocalIdentity.userId else {
                throw LocalValidationError(message: L10n.string("members.error.ownerLocked", defaultValue: "The owner member cannot be changed or deleted"))
            }
            if data == nil {
                removedFile = row.avatar
            }
            row.avatar = fileName
            try row.update(db)
            try SyncedRecord.markDirty(recordName: row.id, db: db, now: now)
            ledgerId = row.ledgerId
        }
        if let removedFile {
            avatars.remove(fileName: removedFile)
        }
        guard let ledgerId else { return }
        CloudSyncOutbox.shared.enqueue(
            zoneName: CloudSyncOutbox.ledgerZone(ledgerId),
            recordType: CloudSyncMapping.RecordType.ledgerMember,
            recordName: memberRowId
        )
    }

    /// Archives one member: the roster row stays (history intact), only
    /// NEW payer/participant assignments exclude it from now on. The
    /// owner row refuses.
    func archive(memberRowId: String, now: Date = Date()) async throws {
        try await setArchived(memberRowId: memberRowId, archived: true, now: now)
    }

    func restore(memberRowId: String, now: Date = Date()) async throws {
        try await setArchived(memberRowId: memberRowId, archived: false, now: now)
    }

    private func setArchived(memberRowId: String, archived: Bool, now: Date) async throws {
        var ledgerId: String?
        try await database.writer.write { db in
            guard var row = try LocalLedgerMemberRow.fetchOne(db, key: memberRowId) else {
                throw LocalStoreError.ledgerNotFound
            }
            guard row.userId != LocalIdentity.userId else {
                throw LocalValidationError(message: L10n.string("members.error.ownerLocked", defaultValue: "The owner member cannot be changed or deleted"))
            }
            row.archivedAt = archived ? LocalValues.timestamp(from: now) : nil
            try row.update(db)
            try SyncedRecord.markDirty(recordName: row.id, db: db, now: now)
            ledgerId = row.ledgerId
        }
        if let ledgerId {
            CloudSyncOutbox.shared.enqueue(
                zoneName: CloudSyncOutbox.ledgerZone(ledgerId),
                recordType: CloudSyncMapping.RecordType.ledgerMember,
                recordName: memberRowId
            )
        }
    }

    /// Deletes one member (拍板① — 删除并清空引用): the roster row goes,
    /// the member's history is preserved by NEUTRALIZING the references —
    /// entries they paid for get `paid_by_id` NULL (the display chain's
    /// existing fallback applies), their participant rows and project
    /// member rows are removed (no ghost member in any picker) — and the
    /// entry BODIES, `created_by_id`, and the name side-table row stay
    /// (author history is never rewritten; the side table still resolves
    /// the creator's name).
    ///
    /// Sync contract (知识库《本地账本同步一致性》整删整建判据): every local
    /// row deletion/modification has its enqueue point — cleared payers
    /// re-send their entry records (update-shaped after markDirty),
    /// removed participant/project-member rows and the roster row itself
    /// enqueue deletions. One write transaction: a throw leaves nothing
    /// behind.
    func delete(memberRowId: String) async throws {
        struct DeletionPlan {
            var ledgerId: String
            var avatarFile: String?
            var clearedEntryIds: [String]
            var removedParticipantIds: [String]
            var removedProjectMemberIds: [String]
        }
        let plan: DeletionPlan = try await database.writer.write { db in
            guard let row = try LocalLedgerMemberRow.fetchOne(db, key: memberRowId) else {
                throw LocalStoreError.ledgerNotFound
            }
            guard row.userId != LocalIdentity.userId else {
                throw LocalValidationError(message: L10n.string("members.error.ownerLocked", defaultValue: "The owner member cannot be changed or deleted"))
            }
            let userId = row.userId
            let ledgerId = row.ledgerId
            // Entries the member paid for: clear the payer reference.
            let paidEntries = try LocalJournalEntryRow
                .filter(Column("ledger_id") == ledgerId)
                .filter(Column("paid_by_id") == userId)
                .fetchAll(db)
            for entry in paidEntries {
                var updated = entry
                updated.paidById = nil
                try updated.update(db)
                try SyncedRecord.markDirty(recordName: entry.id, db: db)
            }
            // The member's participant rows: collect BEFORE the delete.
            let participantIds = try String.fetchAll(
                db,
                sql: """
                    SELECT p.id FROM qianlai_journal_entry_participant p
                    JOIN qianlai_journal_entry e ON e.id = p.entry_id
                    WHERE e.ledger_id = ? AND p.user_id = ?
                    """,
                arguments: [ledgerId, userId]
            )
            for id in participantIds {
                _ = try LocalEntryParticipantRow.deleteOne(db, key: id)
            }
            // The member's project rows: same collect-then-delete.
            let projectMemberIds = try String.fetchAll(
                db,
                sql: """
                    SELECT pm.id FROM qianlai_project_member pm
                    JOIN qianlai_project pr ON pr.id = pm.project_id
                    WHERE pr.ledger_id = ? AND pm.user_id = ?
                    """,
                arguments: [ledgerId, userId]
            )
            for id in projectMemberIds {
                _ = try LocalProjectMemberRow.deleteOne(db, key: id)
            }
            // The roster row itself.
            _ = try LocalLedgerMemberRow.deleteOne(db, key: memberRowId)
            return DeletionPlan(
                ledgerId: ledgerId,
                avatarFile: row.avatar,
                clearedEntryIds: paidEntries.map(\.id),
                removedParticipantIds: participantIds,
                removedProjectMemberIds: projectMemberIds
            )
        }
        // Out of the transaction: every deletion/modification rides its
        // channel (deletions enqueue ahead of the saves on the drain —
        // idempotent per recordName).
        let zoneName = CloudSyncOutbox.ledgerZone(plan.ledgerId)
        let outbox = CloudSyncOutbox.shared
        for id in plan.removedParticipantIds {
            outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.entryParticipant, recordName: id)
        }
        for id in plan.removedProjectMemberIds {
            outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.projectMember, recordName: id)
        }
        outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.ledgerMember, recordName: memberRowId)
        for entryId in plan.clearedEntryIds {
            outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalEntry, recordName: entryId)
        }
        avatars.remove(fileName: plan.avatarFile)
    }

    /// Whether the member is referenced anywhere in the ledger's flows —
    /// a tagged participant or a stored payer. The delete confirmation's
    /// wording keys off this (拍板①: referenced deletes must name the
    /// reference-clearing consequence).
    func hasEntryReferences(ledgerId: String, userId: String) async throws -> Bool {
        try await database.writer.read { db in
            let paid = try Int.fetchOne(
                db,
                sql: "SELECT 1 FROM qianlai_journal_entry WHERE ledger_id = ? AND paid_by_id = ? LIMIT 1",
                arguments: [ledgerId, userId]
            )
            let tagged = try Int.fetchOne(
                db,
                sql: """
                    SELECT 1 FROM qianlai_journal_entry_participant p
                    JOIN qianlai_journal_entry e ON e.id = p.entry_id
                    WHERE e.ledger_id = ? AND p.user_id = ? LIMIT 1
                    """,
                arguments: [ledgerId, userId]
            )
            return (paid ?? 0) == 1 || (tagged ?? 0) == 1
        }
    }

    // MARK: - Helpers

    /// The side-table name write: INSERT OR IGNORE then UPDATE — a fresh
    /// member gets its row, an explicit rename overwrites the one an
    /// earlier import wrote (the sync registry's insert-if-absent rule
    /// bounds the IMPORT path only).
    static func writeNameRow(userId: String, name: String, email: String?, db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO \(LocalMemberNameRow.databaseTableName)
                    (user_id, name, email) VALUES (?, ?, ?)
                """,
            arguments: [userId, name, email]
        )
        try db.execute(
            sql: """
                UPDATE \(LocalMemberNameRow.databaseTableName)
                SET name = ? WHERE user_id = ?
                """,
            arguments: [name, userId]
        )
    }

    /// Whether the roster row is the protected owner (the install
    /// identity — 不可删、不可归档、不可改名；显示名恒「我」).
    static func isProtectedOwner(_ row: LocalLedgerMemberRow) -> Bool {
        row.userId == LocalIdentity.userId
    }
}
