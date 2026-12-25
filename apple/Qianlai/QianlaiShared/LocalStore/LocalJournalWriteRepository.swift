//
//  LocalJournalWriteRepository.swift
//  Qianlai
//

import Foundation
import GRDB

/// The local journal's write path (T2.1): post, update, delete, and the
/// balance adjustment — the server's journal.service / balance.service
/// flows mirrored transaction for transaction:
///
/// - every write re-validates through `LocalValidation` (the same rules,
///   the same messages);
/// - `entryNo` comes from the ledger row's monotonic counter bumped
///   inside the write transaction (`postEntryInTransaction`'s lock
///   discipline; SQLite's write transaction IS the lock);
/// - the draft's unselected line side falls back to the flagged default
///   pocket exactly like the server;
/// - updates keep `entryNo` and the original creator;
/// - deletes wipe the entry's photo files with its rows.
nonisolated final class LocalJournalWriteRepository {
    let database: LocalDatabase
    private let journal: LocalJournalRepository
    private let attachments: LocalAttachmentStore

    init(database: LocalDatabase) {
        self.database = database
        self.journal = LocalJournalRepository(database: database)
        self.attachments = LocalAttachmentStore(database: database)
    }

    /// The write draft — one shape for create and update, mirroring
    /// `CreateEntryBody`'s fields (the store maps `QuickEntryDraft` onto
    /// it; the tuple line keeps the optional account side that the
    /// default-pocket fallback resolves).
    nonisolated struct EntryDraft {
        var date: Date
        var memo: String?
        var lines: [(accountId: String?, debit: Double, credit: Double, memo: String?)]
        var participantUserIds: [String]?
        var paidByUserId: String?
        var projectId: String?
        var countsInLedger: Bool?
        var excludedFromBudget: Bool?
        /// nil = keep (create: no location); non-nil = replace; `.clear`
        /// on update strips it.
        var location: LocationWrite?
        /// nil = keep; non-nil = the counterparty (empty clears).
        var merchant: String?
        /// The receipts' final id set (staged refs claimed onto the entry;
        /// already-claimed ids are idempotent no-ops). nil on update keeps
        /// the stored receipts untouched.
        var attachmentIds: [String]? = nil

        /// The location's three wire states (`EntryLocationPayload`'s
        /// local twin): keep / replace / strip.
        nonisolated enum LocationWrite {
            case replace(EntryLocationBody)
            case clear
        }
    }

    /// Posts one entry and returns it assembled (the create endpoint's
    /// return contract).
    @discardableResult
    func createEntry(
        ledgerId: String,
        creatorId: String,
        draft: EntryDraft,
        now: Date = Date()
    ) async throws -> JournalEntry {
        // Validation inputs + the whole write share one transaction; the
        // reads inside `write` see a consistent snapshot under SQLite's
        // write lock.
        let written: (entryId: String, seededMemberRowId: String?) = try await database.writer.write { db in
            guard let ledgerRow = try LocalLedgerRow.fetchOne(db, key: ledgerId) else {
                throw LocalStoreError.ledgerNotFound
            }
            guard ledgerRow.status == "active" else {
                throw LocalValidationError(message: "This ledger is archived")
            }
            // 自种入册 (the 分摊 0.00 fix): the writing device's identity
            // joins the roster BEFORE the roster is read — 谁写账谁在册,
            // offline included, so the second device's first write passes
            // the payer/participant checks on its own books. Rides this
            // transaction; its send enqueues after commit.
            let seededMemberRowId = try LocalLedgerRepository.ensureMember(
                ledgerId: ledgerId, userId: LocalIdentity.userId, db: db, now: now
            )
            let accountRows = try LocalBookAccountRow
                .filter(Column("ledger_id") == ledgerId)
                .fetchAll(db)
            let accounts = accountRows.map(\.domainAccount)
            let lines = try LocalJournalValidation.lines(draft.lines, accounts: accounts)
            // NEW assignments must land on ACTIVE members only (ISSUE-639):
            // archived members stay in the roster for their history but no
            // new entry may tag them.
            let rosterUserIds = try LocalMemberRepository.activeUserIds(ledgerId: ledgerId, db: db)
            let participants = try LocalJournalValidation.participants(draft.participantUserIds, roster: rosterUserIds)
            let paidById = try LocalJournalValidation.paidById(draft.paidByUserId, creatorId: creatorId, roster: rosterUserIds)
            let memo = try LocalJournalValidation.memo(draft.memo)

            // Project target: must belong to this ledger when given.
            var projectId = draft.projectId
            if let wanted = projectId {
                let project = try LocalProjectRow.fetchOne(db, key: wanted)
                guard let project, project.ledgerId == ledgerId else {
                    throw LocalValidationError(message: "Project not found in this ledger")
                }
            }

            // entryNo: the ledger row's monotonic counter, bumped in this
            // transaction — delete the highest entry and the number is
            // never reused.
            let entryNo = ledgerRow.lastEntryNo + 1
            var ledger = ledgerRow
            ledger.lastEntryNo = entryNo
            ledger.updatedAt = LocalValues.timestamp(from: now)
            try ledger.update(db)

            let id = UUID().uuidString
            let timestamp = LocalValues.timestamp(from: now)
            var locationBody: EntryLocationBody?
            if case .replace(let body)? = draft.location {
                locationBody = body
            }
            try LocalJournalEntryRow(
                id: id,
                ledgerId: ledgerId,
                entryNo: entryNo,
                date: LocalValues.timestamp(from: draft.date),
                dateDayKey: LocalAggregation.localDayKey(draft.date, tzOffsetMinutes: AppDates.localTzOffsetMinutes),
                memo: memo,
                status: "posted",
                countsInLedger: draft.countsInLedger ?? true,
                guestCreated: false,
                excludedFromBudget: draft.excludedFromBudget ?? false,
                createdById: creatorId,
                paidById: paidById,
                projectId: projectId,
                address: locationBody?.address,
                addressName: locationBody?.addressName,
                latitude: locationBody?.latitude,
                longitude: locationBody?.longitude,
                merchant: draft.merchant,
                createdAt: timestamp
            ).insert(db)
            for line in lines {
                try LocalJournalLineRow(
                    id: UUID().uuidString,
                    entryId: id,
                    accountId: line.accountId,
                    debitCents: line.debitCents,
                    creditCents: line.creditCents,
                    memo: line.memo
                ).insert(db)
            }
            for userId in participants ?? [] {
                try LocalEntryParticipantRow(
                    id: UUID().uuidString,
                    entryId: id,
                    userId: userId,
                    createdAt: timestamp
                ).insert(db)
            }
            return (id, seededMemberRowId)
        }
        let entryId = written.entryId
        // Sync outbox: the entry's records (T2.3 — the write path feeds
        // the engine's pending changes; idempotent sends).
        enqueueEntryRecords(ledgerId: ledgerId, entryId: entryId)
        // The self-seeded member row rides the same channel (its dirty
        // flag registered in-transaction; the startup full enqueue would
        // pick the row up regardless — this makes the send immediate).
        if let memberRowId = written.seededMemberRowId {
            CloudSyncOutbox.shared.enqueue(
                zoneName: CloudSyncOutbox.ledgerZone(ledgerId),
                recordType: CloudSyncMapping.RecordType.ledgerMember,
                recordName: memberRowId
            )
        }
        // Attachments claim onto the entry (file I/O already done at
        // stage time; the ids ride the draft).
        try await attachments.claim(ids: draft.attachmentIds ?? [], entryId: entryId)
        enqueueAttachments(ledgerId: ledgerId, entryId: entryId)
        return try await entry(id: entryId, ledgerId: ledgerId)
    }

    /// Enqueues the entry's own record plus its lines' and participants'
    /// (re-selected after the write, so replaced children ride too). All
    /// of them are marked dirty in the change-tag registry (v6) — an edit
    /// to a synced entry re-sends the whole touched tree update-shaped,
    /// even across a crash before the engine drains the outbox.
    private func enqueueEntryRecords(ledgerId: String, entryId: String) {
        let zoneName = CloudSyncOutbox.ledgerZone(ledgerId)
        let outbox = CloudSyncOutbox.shared
        outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalEntry, recordName: entryId)
        Task { [database] in
            do {
                let childIds: (lines: [String], participants: [String]) = try await database.writer.write { db in
                    let lines = try String.fetchAll(
                        db, sql: "SELECT id FROM qianlai_journal_line WHERE entry_id = ?",
                        arguments: [entryId]
                    )
                    let participants = try String.fetchAll(
                        db, sql: "SELECT id FROM qianlai_journal_entry_participant WHERE entry_id = ?",
                        arguments: [entryId]
                    )
                    for name in [entryId] + lines + participants {
                        try SyncedRecord.markDirty(recordName: name, db: db)
                    }
                    return (lines, participants)
                }
                for id in childIds.lines {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalLine, recordName: id)
                }
                for id in childIds.participants {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.entryParticipant, recordName: id)
                }
            } catch {
                // The full-enqueue healing pass covers missed children.
            }
        }
    }

    /// Enqueues the entry's receipt records (their bytes ride the record's
    /// CKAsset at send time).
    private func enqueueAttachments(ledgerId: String, entryId: String) {
        let zoneName = CloudSyncOutbox.ledgerZone(ledgerId)
        let outbox = CloudSyncOutbox.shared
        Task { [database] in
            do {
                let ids = try await database.writer.read { db in
                    try String.fetchAll(
                        db, sql: "SELECT id FROM qianlai_entry_attachment WHERE entry_id = ?",
                        arguments: [entryId]
                    )
                }
                for id in ids {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.attachment, recordName: id)
                }
            } catch {
                // The full-enqueue healing pass covers missed receipts.
            }
        }
    }

    /// Fetches one assembled entry by id (the update/delete returns).
    func entry(id: String, ledgerId: String) async throws -> JournalEntry {
        let assembled = try await database.writer.read { db in
            guard let row = try LocalJournalEntryRow.fetchOne(db, key: id) else {
                throw LocalStoreError.ledgerNotFound
            }
            return try journal.assemble([row], ledgerId: ledgerId, db: db).first
        }
        guard let assembled else { throw LocalStoreError.ledgerNotFound }
        return assembled
    }

    /// Replaces an entry's editable surface from the draft — the update
    /// endpoint's keep-rules: `entryNo`, creator, and `createdAt` stay.
    ///
    /// Sync contract (ISSUE-167): the full replacement's replaced children
    /// (old lines / participants / pruned receipts) leave the cloud too —
    /// each replaced id rides `enqueueDeletion` on the same channel
    /// `deleteEntry` uses, or every other device keeps applying the orphan
    /// records forever (123 + 122 = 245). The edit also registers this
    /// device as the entry's sweep authority and requests the ghost sweep,
    /// so 存量 orphans from pre-fix edits converge on this edit.
    @discardableResult
    func updateEntry(
        ledgerId: String,
        entryId: String,
        editorId: String,
        draft: EntryDraft,
        now: Date = Date()
    ) async throws -> JournalEntry {
        let zoneName = CloudSyncOutbox.ledgerZone(ledgerId)
        // The write closure returns the ids the two DELETEs are about to
        // remove — collected AFTER every validation passed and BEFORE the
        // deletes, so an early-throwing edit queues nothing.
        let replaced: (lines: [String], participants: [String], seededMemberRowId: String?) = try await database.writer.write { db in
            guard let existing = try LocalJournalEntryRow.fetchOne(db, key: entryId),
                  existing.ledgerId == ledgerId
            else {
                throw LocalStoreError.ledgerNotFound
            }
            // 归档只读 (AC7.2): the server guards update with
            // assertLedgerWritable — the local path mirrors it.
            let ledgerRow = try LocalLedgerRow.fetchOne(db, key: ledgerId)
            guard ledgerRow?.status == "active" else {
                throw LocalValidationError(message: "This ledger is archived")
            }
            // 自种入册 (the 分摊 0.00 fix), same as createEntry: the
            // editor's device identity joins the roster before the roster
            // is read — an edit is a write, and the recovery action
            // (re-edit a 存量 entry once) must never be blocked by its
            // own editor's missing membership.
            let seededMemberRowId = try LocalLedgerRepository.ensureMember(
                ledgerId: ledgerId, userId: LocalIdentity.userId, db: db, now: now
            )
            let accountRows = try LocalBookAccountRow
                .filter(Column("ledger_id") == ledgerId)
                .fetchAll(db)
            let lines = try LocalJournalValidation.lines(draft.lines, accounts: accountRows.map(\.domainAccount))
            // Same active-roster rule as create (ISSUE-639), plus the
            // stored-echo exemption for the participant set: an edit
            // echoing the entry's OWN participants back keeps them even
            // when one has since been archived (or otherwise left the
            // active roster) — echoing history is not a reassignment.
            let rosterUserIds = try LocalMemberRepository.activeUserIds(ledgerId: ledgerId, db: db)
            let storedParticipantIds = (try? String.fetchAll(
                db, sql: "SELECT user_id FROM qianlai_journal_entry_participant WHERE entry_id = ?",
                arguments: [entryId]
            )) ?? []
            let participants = try LocalJournalValidation.participantsForUpdate(
                draft.participantUserIds,
                storedParticipantIds: storedParticipantIds,
                roster: rosterUserIds
            )
            // The payer's update branches (the server's paidByIdUpdate,
            // missing locally until now): echoing the STORED payer back is
            // kept WITHOUT the roster check — that echo is not a
            // reassignment, and it's what lets a 存量 payer outside the
            // roster stop blocking every future edit. A different explicit
            // payer is roster-checked; nil falls back to the creator
            // (both unchanged).
            let paidById = try LocalJournalValidation.paidByIdForUpdate(
                draft.paidByUserId,
                storedPayerId: existing.paidById,
                creatorId: existing.createdById ?? editorId,
                roster: rosterUserIds
            )
            let memo = try LocalJournalValidation.memo(draft.memo)

            var projectId = draft.projectId
            if let wanted = projectId {
                let project = try LocalProjectRow.fetchOne(db, key: wanted)
                guard let project, project.ledgerId == ledgerId else {
                    throw LocalValidationError(message: "Project not found in this ledger")
                }
            }

            var row = existing
            row.date = LocalValues.timestamp(from: draft.date)
            row.dateDayKey = LocalAggregation.localDayKey(draft.date, tzOffsetMinutes: AppDates.localTzOffsetMinutes)
            row.memo = memo
            row.countsInLedger = draft.countsInLedger ?? row.countsInLedger
            row.excludedFromBudget = draft.excludedFromBudget ?? row.excludedFromBudget
            row.paidById = paidById
            row.projectId = projectId
            // Location: omitted keeps, .clear strips, a body replaces.
            switch draft.location {
            case .replace(let body)?:
                row.address = body.address
                row.addressName = body.addressName
                row.latitude = body.latitude
                row.longitude = body.longitude
            case .clear?:
                row.address = nil
                row.addressName = nil
                row.latitude = nil
                row.longitude = nil
            case nil:
                break
            }
            if let merchant = draft.merchant {
                row.merchant = merchant.isEmpty ? nil : merchant
            }
            try row.update(db)

            // Lines: full replacement (the server deletes and recreates).
            // The replaced rows' ids leave with the closure — their cloud
            // records must go with them.
            let replacedLineIds = try String.fetchAll(
                db, sql: "SELECT id FROM qianlai_journal_line WHERE entry_id = ?",
                arguments: [entryId]
            )
            try db.execute(
                sql: "DELETE FROM qianlai_journal_line WHERE entry_id = ?",
                arguments: [entryId]
            )
            for line in lines {
                try LocalJournalLineRow(
                    id: UUID().uuidString,
                    entryId: entryId,
                    accountId: line.accountId,
                    debitCents: line.debitCents,
                    creditCents: line.creditCents,
                    memo: line.memo
                ).insert(db)
            }
            // Participants: full replacement.
            let replacedParticipantIds = try String.fetchAll(
                db, sql: "SELECT id FROM qianlai_journal_entry_participant WHERE entry_id = ?",
                arguments: [entryId]
            )
            try db.execute(
                sql: "DELETE FROM qianlai_journal_entry_participant WHERE entry_id = ?",
                arguments: [entryId]
            )
            let timestamp = LocalValues.timestamp(from: now)
            for userId in participants ?? [] {
                try LocalEntryParticipantRow(
                    id: UUID().uuidString,
                    entryId: entryId,
                    userId: userId,
                    createdAt: timestamp
                ).insert(db)
            }
            // Sweep authority: this edit makes this device the entry's
            // baseline — the 存量 ghost sweep judges against these rows.
            // Atomic with the edit: a thrown validation registered nothing.
            try SweepAuthority.register(entryId: entryId, db: db)
            return (replacedLineIds, replacedParticipantIds, seededMemberRowId)
        }
        // Sync outbox: the entry's records ride their writes.
        enqueueEntryRecords(ledgerId: ledgerId, entryId: entryId)
        // The self-seeded member row rides the same channel (see
        // createEntry — a no-op whenever this device is already in the
        // roster, the steady state after the first write).
        if let memberRowId = replaced.seededMemberRowId {
            CloudSyncOutbox.shared.enqueue(
                zoneName: zoneName,
                recordType: CloudSyncMapping.RecordType.ledgerMember,
                recordName: memberRowId
            )
        }
        // The replaced children's cloud copies go too (the deletions ride
        // ahead of the saves on the drain — idempotent per recordName).
        let outbox = CloudSyncOutbox.shared
        for id in replaced.lines {
            outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalLine, recordName: id)
        }
        for id in replaced.participants {
            outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.entryParticipant, recordName: id)
        }
        // Attachments: the final id set claims (idempotent) and everything
        // not in it prunes — the update endpoint's set semantics. The
        // pruned receipts' cloud copies delete through the same channel.
        if let kept = draft.attachmentIds {
            try await attachments.claim(ids: kept, entryId: entryId)
            let prunedReceiptIds = try await attachments.prune(entryId: entryId, keeping: kept)
            for id in prunedReceiptIds {
                outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.attachment, recordName: id)
            }
        }
        enqueueAttachments(ledgerId: ledgerId, entryId: entryId)
        // 存量清理: the registration above is pending — ask the engine for
        // one ghost sweep (no-op when the engine isn't running or a sweep
        // is already in flight).
        CloudSyncEngine.requestSweep()
        return try await entry(id: entryId, ledgerId: ledgerId)
    }

    /// Deletes one entry (its receipts' files go with it — the rows
    /// cascade through the FK).
    func deleteEntry(ledgerId: String, entryId: String) async throws {
        let zoneName = CloudSyncOutbox.ledgerZone(ledgerId)
        let childIds: (lines: [String], participants: [String], receipts: [String]) = try await database.writer.read { db in
            (
                try String.fetchAll(db, sql: "SELECT id FROM qianlai_journal_line WHERE entry_id = ?", arguments: [entryId]),
                try String.fetchAll(db, sql: "SELECT id FROM qianlai_journal_entry_participant WHERE entry_id = ?", arguments: [entryId]),
                try String.fetchAll(db, sql: "SELECT id FROM qianlai_entry_attachment WHERE entry_id = ?", arguments: [entryId])
            )
        }
        try await database.writer.write { db in
            guard let row = try LocalJournalEntryRow.fetchOne(db, key: entryId),
                  row.ledgerId == ledgerId
            else {
                throw LocalStoreError.ledgerNotFound
            }
            // 归档只读 (AC7.2): delete is a write too — the server's
            // deleteEntry guard mirrored.
            let ledgerRow = try LocalLedgerRow.fetchOne(db, key: ledgerId)
            guard ledgerRow?.status == "active" else {
                throw LocalValidationError(message: "This ledger is archived")
            }
            _ = try LocalJournalEntryRow.deleteOne(db, key: entryId)
        }
        try await attachments.deleteAll(entryId: entryId)
        // Sync outbox: the entry and its children leave the cloud too.
        let outbox = CloudSyncOutbox.shared
        outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalEntry, recordName: entryId)
        for id in childIds.lines {
            outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalLine, recordName: id)
        }
        for id in childIds.participants {
            outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.entryParticipant, recordName: id)
        }
        for id in childIds.receipts {
            outbox.enqueueDeletion(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.attachment, recordName: id)
        }
    }

    /// The balance adjustment (`setAccountBalance`): the account's signed
    /// balance as of the date, the delta to the target, and a two-line
    /// entry against the adjustment-offset account. `adjusted == false`
    /// when the balance already matches (no entry, like the server).
    func setBalance(
        ledgerId: String,
        accountId: String,
        balance: Double,
        date: Date?,
        memo: String?,
        actorId: String,
        now: Date = Date()
    ) async throws -> (adjusted: Bool, entry: JournalEntry?) {
        let entryDate = date ?? now
        let adjustmentDraft = try await database.writer.write { db -> EntryDraft? in
            guard let ledgerRow = try LocalLedgerRow.fetchOne(db, key: ledgerId) else {
                throw LocalStoreError.ledgerNotFound
            }
            guard ledgerRow.status == "active" else {
                throw LocalValidationError(message: "This ledger is archived")
            }
            guard
                let accountRow = try LocalBookAccountRow.fetchOne(db, key: accountId),
                accountRow.ledgerId == ledgerId
            else {
                throw LocalValidationError(message: "Account not found")
            }
            guard accountRow.type == "asset" || accountRow.type == "liability" else {
                throw LocalValidationError(message: "Only asset and liability accounts can have their balance set")
            }
            guard accountRow.status == "active" else {
                throw LocalValidationError(message: "Account \(accountRow.name ?? accountRow.code ?? "") is archived")
            }
            let accountType = AccountType(rawValue: accountRow.type) ?? .asset

            // The as-of balance: line sums over entries dated ≤ the day's
            // end (`to` is inclusive — the client sends local end-of-day).
            let toBound = LocalValues.timestamp(from: AppDates.localEndOfDay(entryDate))
            let sums = try Row.fetchOne(
                db,
                sql: """
                    SELECT COALESCE(SUM(l.debit_cents), 0) AS debit,
                           COALESCE(SUM(l.credit_cents), 0) AS credit
                    FROM qianlai_journal_line l
                    JOIN qianlai_journal_entry e ON e.id = l.entry_id
                    WHERE l.account_id = ? AND e.date <= ?
                    """,
                arguments: [accountId, toBound]
            )
            let debit: Int = sums?["debit"] ?? 0
            let credit: Int = sums?["credit"] ?? 0
            let currentCents = accountType == .asset ? debit - credit : credit - debit
            let targetCents = LocalValues.cents(fromYuan: balance)
            let deltaCents = targetCents - currentCents
            if deltaCents == 0 {
                return nil
            }
            if abs(deltaCents) > LocalValidation.maxLineCents {
                throw LocalValidationError(message: "Line amounts cannot exceed 9,999,999,999.99")
            }

            // The offset account: flagged adjustmentOffset, else the first
            // active equity, else create the balanceAdjustment builtin.
            let offsetRow = try (LocalBookAccountRow.fetchOne(
                db,
                sql: """
                    SELECT * FROM qianlai_book_account
                    WHERE ledger_id = ? AND status = 'active'
                      AND flags LIKE '%adjustmentOffset%'
                    LIMIT 1
                    """,
                arguments: [ledgerId]
            ) ?? LocalBookAccountRow.fetchOne(
                db,
                sql: "SELECT * FROM qianlai_book_account WHERE ledger_id = ? AND status = 'active' AND type = 'equity' ORDER BY sort_order LIMIT 1",
                arguments: [ledgerId]
            ))
            let offset: LocalBookAccountRow
            if let offsetRow {
                offset = offsetRow
            } else {
                offset = LocalBookAccountRow(
                    id: UUID().uuidString,
                    ledgerId: ledgerId,
                    name: nil,
                    code: "balanceAdjustment",
                    type: "equity",
                    sortOrder: 61,
                    parentId: nil,
                    status: "active",
                    icon: "⚖️",
                    flags: LocalBookAccountRow.build(flags: [
                        LocalValidation.builtinFlag, LocalValidation.adjustmentOffsetFlag,
                    ]),
                    meta: nil,
                    realAccountId: nil,
                    createdAt: LocalValues.timestamp(from: now),
                    updatedAt: LocalValues.timestamp(from: now)
                )
                try offset.insert(db)
            }

            // Debit-normal target (asset): delta up ⇒ debit the target.
            // Credit-normal (liability): delta up ⇒ credit the target.
            let targetOnDebit = accountType == .asset ? deltaCents > 0 : deltaCents < 0
            let amount = Double(abs(deltaCents)) / 100
            var draft = EntryDraft(
                date: entryDate,
                memo: memo,
                lines: [
                    (
                        accountId: accountId,
                        debit: targetOnDebit ? amount : 0,
                        credit: targetOnDebit ? 0 : amount,
                        memo: nil as String?
                    ),
                    (
                        accountId: offset.id,
                        debit: targetOnDebit ? 0 : amount,
                        credit: targetOnDebit ? amount : 0,
                        memo: nil as String?
                    ),
                ],
                participantUserIds: nil,
                paidByUserId: actorId,
                projectId: nil,
                countsInLedger: true,
                excludedFromBudget: false,
                location: nil,
                merchant: nil
            )
            // The offset may be the ONLY equity account; the balance rule
            // creates it above — either way the two lines balance.
            _ = try LocalJournalValidation.lines(draft.lines, accounts: (try LocalBookAccountRow
                .filter(Column("ledger_id") == ledgerId)
                .fetchAll(db)).map(\.domainAccount))
            return draft
        }
        guard let adjustmentDraft else {
            return (adjusted: false, entry: nil)
        }
        let entry = try await createEntry(
            ledgerId: ledgerId, creatorId: actorId, draft: adjustmentDraft, now: now
        )
        return (adjusted: true, entry: entry)
    }
}

extension LocalBookAccountRow {
    /// The API shape the validation and display layers read.
    var domainAccount: BookAccount {
        BookAccount(
            id: id,
            ledgerId: ledgerId,
            name: name,
            code: code,
            type: AccountType(rawValue: type) ?? .expense,
            sortOrder: sortOrder,
            parentId: parentId,
            status: status,
            icon: icon,
            flags: flagsList,
            meta: LocalValues.metaDictionary(fromJSON: meta),
            createdAt: LocalValues.date(fromTimestamp: createdAt) ?? .distantPast
        )
    }
}
