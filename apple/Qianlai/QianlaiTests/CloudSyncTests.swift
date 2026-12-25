//
//  CloudSyncTests.swift
//  QianlaiTests
//
//  The sync layer's offline-testable contracts (T2.3): the C4 record
//  mapping round-trips every row type through a real CKRecord (fields,
//  optionals, timestamps), the outbox drains deletions before sends with
//  stable dedup, and the external-content FTS index stays aligned with
//  the entry table (insert/update/delete triggers) so a future MATCH-based
//  search reads the same rows the LIKE search does.
//

import CloudKit
import GRDB
import XCTest
@testable import Qianlai

final class CloudSyncTests: XCTestCase {
    private let zoneID = CKRecordZone.ID(zoneName: "qianlai-ledger-test", ownerName: CKCurrentUserDefaultName)

    private func makeDatabase() throws -> LocalDatabase {
        try LocalDatabase(inMemory: true)
    }

    // MARK: - Mapping round trips (C4)

    func testLedgerRowRoundTripsThroughRecord() {
        let row = LocalLedgerRow(
            id: "l1", ownerId: "u1", name: "本地账本", description: "备注",
            currency: "CNY", status: "active", isDefault: true, lastEntryNo: 7,
            budgetExcludedAccountIds: "[\"food\"]",
            createdAt: LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_000)),
            updatedAt: LocalValues.timestamp(from: Date(timeIntervalSince1970: 2_000))
        )
        let record = CloudSyncMapping.encode(row, zoneID: zoneID)
        XCTAssertEqual(record.recordType, "ledger")
        XCTAssertEqual(record.recordID.recordName, "l1")
        XCTAssertEqual(record.recordID.zoneID, zoneID)
        XCTAssertEqual((record["schemaVersion"] as? NSNumber)?.int64Value, 1)
        let decoded = CloudSyncMapping.decodeLedger(record)
        XCTAssertEqual(decoded, row)
    }

    func testJournalEntryRowRoundTripsThroughRecord() {
        let row = LocalJournalEntryRow(
            id: "e1", ledgerId: "l1", entryNo: 3,
            date: LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_760_000_000)),
            dateDayKey: "2026-01-15", memo: "午餐", status: "posted",
            countsInLedger: true, guestCreated: false, excludedFromBudget: true,
            createdById: "me", paidById: "me", projectId: nil,
            address: " somewhere ", addressName: "全家",
            latitude: 31.23, longitude: 121.47, merchant: "全家",
            createdAt: LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_760_000_100))
        )
        let record = CloudSyncMapping.encode(row, zoneID: zoneID)
        XCTAssertEqual(record.recordType, "journalEntry")
        // The typed fields land as CloudKit natives.
        XCTAssertEqual(record["entryNo"] as? Int, 3)
        XCTAssertNotNil(record["date"] as? Date, "timestamps ride CKRecord's native Date")
        XCTAssertEqual(record["countsInLedger"] as? Bool ?? false, true)
        XCTAssertNil(record["projectId"], "optional nil fields stay absent")
        XCTAssertEqual(CloudSyncMapping.decodeJournalEntry(record), row)
    }

    func testJournalLineAndParticipantRoundTrip() {
        let line = LocalJournalLineRow(
            id: "line1", entryId: "e1", accountId: "food",
            debitCents: 4_200, creditCents: 0, memo: nil
        )
        XCTAssertEqual(CloudSyncMapping.decodeJournalLine(CloudSyncMapping.encode(line, zoneID: zoneID)), line)
        let participant = LocalEntryParticipantRow(
            id: "p1", entryId: "e1", userId: "me",
            createdAt: LocalValues.timestamp(from: Date())
        )
        XCTAssertEqual(
            CloudSyncMapping.decodeEntryParticipant(CloudSyncMapping.encode(participant, zoneID: zoneID)),
            participant
        )
    }

    func testAccountAndBudgetAndProjectRowsRoundTrip() {
        let account = LocalBookAccountRow(
            id: "a1", ledgerId: "l1", name: nil, code: "food", type: "expense",
            sortOrder: 200, parentId: nil, status: "active", icon: "🍜",
            flags: "[\"builtin\"]", meta: nil, realAccountId: nil,
            createdAt: LocalValues.timestamp(from: Date()), updatedAt: LocalValues.timestamp(from: Date())
        )
        XCTAssertEqual(CloudSyncMapping.decodeBookAccount(CloudSyncMapping.encode(account, zoneID: zoneID)), account)

        let year = LocalBudgetYearRow(id: "y1", ledgerId: "l1", year: 2026, cents: 60_000)
        XCTAssertEqual(CloudSyncMapping.decodeBudgetYear(CloudSyncMapping.encode(year, zoneID: zoneID)), year)
        let override = LocalBudgetMonthOverrideRow(id: "m1", budgetYearId: "y1", month: 3, cents: 40_000)
        XCTAssertEqual(
            CloudSyncMapping.decodeBudgetMonthOverride(CloudSyncMapping.encode(override, zoneID: zoneID)),
            override
        )
        let category = LocalCategoryBudgetRow(id: "c1", ledgerId: "l1", accountId: "a1", year: 2026, cents: 90_000)
        XCTAssertEqual(
            CloudSyncMapping.decodeCategoryBudget(CloudSyncMapping.encode(category, zoneID: zoneID)),
            category
        )

        let project = LocalProjectRow(
            id: "p1", ledgerId: "l1", name: "旅行", description: nil, status: "active",
            startDate: nil, endDate: nil,
            createdAt: LocalValues.timestamp(from: Date()), updatedAt: LocalValues.timestamp(from: Date())
        )
        XCTAssertEqual(CloudSyncMapping.decodeProject(CloudSyncMapping.encode(project, zoneID: zoneID)), project)
        let member = LocalProjectMemberRow(
            id: "pm1", projectId: "p1", userId: "me", createdAt: LocalValues.timestamp(from: Date())
        )
        XCTAssertEqual(
            CloudSyncMapping.decodeProjectMember(CloudSyncMapping.encode(member, zoneID: zoneID)),
            member
        )

        let real = LocalRealAccountRow(
            id: "r1", ownerId: "me", name: "工资卡", type: "asset", status: "active",
            icon: "💳", meta: nil,
            createdAt: LocalValues.timestamp(from: Date()), updatedAt: LocalValues.timestamp(from: Date())
        )
        XCTAssertEqual(CloudSyncMapping.decodeRealAccount(CloudSyncMapping.encode(real, zoneID: zoneID)), real)

        let preference = LocalPreferenceRow(
            id: "pref1", userId: "me", scopeType: "ledger", scopeId: "l1",
            data: "{\"quickEntry\":{\"chipFields\":[]}}",
            createdAt: LocalValues.timestamp(from: Date()), updatedAt: LocalValues.timestamp(from: Date())
        )
        XCTAssertEqual(
            CloudSyncMapping.decodeUserPreference(CloudSyncMapping.encode(preference, zoneID: zoneID)),
            preference
        )

        let receipt = LocalAttachmentRow(
            id: "at1", entryId: "e1", mimeType: "image/jpeg", size: 42,
            hash: "deadbeef", filePath: "at1.jpg",
            createdAt: LocalValues.timestamp(from: Date()), pendingSync: true
        )
        let receiptRecord = CloudSyncMapping.encode(receipt, zoneID: zoneID)
        XCTAssertEqual(receiptRecord.recordType, "attachment")
        XCTAssertNil(receiptRecord["file"] as? CKAsset, "no asset on encode without bytes — the engine supplies it")
        XCTAssertEqual(CloudSyncMapping.decodeAttachment(receiptRecord), receipt)
    }

    func testDecodeRejectsForeignRecords() {
        // A record of another type must not decode as a ledger.
        let record = CKRecord(recordType: "someOtherType", recordID: CloudSyncMapping.recordID("x", zoneID: zoneID))
        XCTAssertNil(CloudSyncMapping.decodeLedger(record))
    }

    // MARK: - Outbox

    func testOutboxDrainsDeletionsBeforeSendsAndDedupes() {
        let outbox = CloudSyncOutbox.shared
        // Order the drain asserts rely on: start from a clean slate —
        // earlier tests' detached enqueues can still be in flight, so
        // drain once first. (The engine no longer drains here at all:
        // its activation is gated off in the test host, ISSUE-235 —
        // but cross-test residue from the write paths' own detached
        // tasks remains, hence the pre-drain.)
        _ = outbox.drain()
        outbox.enqueue(zoneName: "z1", recordType: "journalEntry", recordName: "e1")
        outbox.enqueue(zoneName: "z1", recordType: "journalEntry", recordName: "e1") // duplicate
        outbox.enqueue(zoneName: "z1", recordType: "journalLine", recordName: "l1")
        outbox.enqueueDeletion(zoneName: "z1", recordType: "journalEntry", recordName: "e2")
        outbox.enqueueZoneDeletion("z2")

        let drained = outbox.drain()
        XCTAssertEqual(drained.zoneDeletions, ["z2"], "zone deletions ride first")
        XCTAssertEqual(drained.recordDeletions.map(\.recordName), ["e2"])
        XCTAssertEqual(drained.changes.map(\.recordName), ["e1", "l1"], "deduped in order")
        // Everything is consumed.
        let second = outbox.drain()
        XCTAssertTrue(second.zoneDeletions.isEmpty)
        XCTAssertTrue(second.recordDeletions.isEmpty)
        XCTAssertTrue(second.changes.isEmpty)
    }

    func testZoneDeletionSweepsPendingSendsForThatZone() {
        let outbox = CloudSyncOutbox.shared
        _ = outbox.drain()
        outbox.enqueue(zoneName: "qianlai-ledger-gone", recordType: "journalEntry", recordName: "e1")
        outbox.enqueueZoneDeletion("qianlai-ledger-gone")
        let drained = outbox.drain()
        XCTAssertTrue(drained.changes.isEmpty, "sends for a deleted zone drop out")
        XCTAssertEqual(drained.zoneDeletions, ["qianlai-ledger-gone"])
    }

    // MARK: - FTS alignment (external-content index)

    func testFTSIndexStaysAlignedWithEntryWrites() async throws {
        let database = try makeDatabase()
        let write = LocalJournalWriteRepository(database: database)
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: "me"
        )
        let accounts = try await LocalReportRepository(database: database).accounts(ledgerId: ledger.id)
        let meals = try XCTUnwrap(accounts.first { $0.code == "meals" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let draft = LocalJournalWriteRepository.EntryDraft(
            date: Date(), memo: "中午吃面",
            lines: [(meals.id, 12.0, 0, nil), (pocket.id, 0, 12.0, nil)],
            participantUserIds: nil, paidByUserId: nil, projectId: nil,
            countsInLedger: true, excludedFromBudget: false,
            location: nil, merchant: "面馆", attachmentIds: nil
        )
        let entry = try await write.createEntry(ledgerId: ledger.id, creatorId: "me", draft: draft)

        // The external-content index aligns with the row — but ONLY by
        // whole token: unicode61 makes one contiguous CJK run a single
        // token, so the full memo matches while a single character does
        // not. This is the R4 evaluation's answer: unicode61 provides NO
        // per-character Chinese recall; the read path's LIKE search is
        // load-bearing for Chinese (AC2.4's allowed degradation), and a
        // future MATCH-based search would need a CJK-aware tokenizer.
        let wholeToken = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM journal_entry_fts
                    WHERE journal_entry_fts MATCH ?
                    """,
                arguments: ["中午吃面"]
            ) ?? -1
        }
        XCTAssertEqual(wholeToken, 1, "whole-token match hits (the index is aligned)")
        let singleChar = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM journal_entry_fts WHERE journal_entry_fts MATCH ?",
                arguments: ["面"]
            ) ?? -1
        }
        XCTAssertEqual(singleChar, 0, "unicode61 does not split CJK: per-char recall needs the LIKE path")

        // Delete removes the index row (the trigger pair holds).
        try await write.deleteEntry(ledgerId: ledger.id, entryId: entry.id)
        let afterDelete = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM journal_entry_fts WHERE journal_entry_fts MATCH ?",
                arguments: ["中午吃面"]
            ) ?? -1
        }
        XCTAssertEqual(afterDelete, 0, "the delete trigger cleaned the index")
    }

    // MARK: - Deletion tombstones (the 重复账本 fix)

    func testTombstonedLedgerDoesNotResurrectFromFetchedReplay() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "旧账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: "old-install"
        )
        // Delete — the tombstone lands with the row.
        try await ledgerRepository.delete(ledger.id)

        // The delete/fetch race replays the ledger record (and a child).
        let zoneID = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.ledgerZone(ledger.id), ownerName: CKCurrentUserDefaultName
        )
        let row = try await ledgerRepository.ledger(id: ledger.id) // nil — gone locally
        XCTAssertNil(row)
        let record = CKRecord(
            recordType: CloudSyncMapping.RecordType.ledger,
            recordID: CloudSyncMapping.recordID(ledger.id, zoneID: zoneID)
        )
        record["ownerId"] = "old-install"
        record["name"] = "旧账本"
        record["currency"] = "CNY"
        record["status"] = "active"
        record["createdAt"] = Date()
        record["updatedAt"] = Date()

        let resurrected: Bool = try await database.writer.write { db in
            let tombstones = try SyncTombstone.allIds(db)
            // The gate the engine's fetched-apply runs.
            if tombstones.contains(record.recordID.recordName) {
                return false
            }
            if let decoded = CloudSyncMapping.decodeLedger(record) {
                try decoded.save(db)
                return true
            }
            return false
        }
        XCTAssertFalse(resurrected, "the tombstone blocks the replayed ledger")
        let afterReplay = try await ledgerRepository.ledger(id: ledger.id)
        XCTAssertNil(afterReplay, "the replayed record must not re-insert the ledger")
    }

    func testNonTombstonedFetchedLedgerStillLands() async throws {
        // AC3.1's channel stays open: a ledger synced from ANOTHER device
        // (no tombstone) must land through the same fetched-apply path.
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let zoneID = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.ledgerZone("remote-1"), ownerName: CKCurrentUserDefaultName
        )
        let record = CKRecord(
            recordType: CloudSyncMapping.RecordType.ledger,
            recordID: CloudSyncMapping.recordID("remote-1", zoneID: zoneID)
        )
        record["ownerId"] = "other-device"
        record["name"] = "另一台的账本"
        record["currency"] = "CNY"
        record["status"] = "active"
        record["createdAt"] = Date()
        record["updatedAt"] = Date()

        try await database.writer.write { db in
            let tombstones = try SyncTombstone.allIds(db)
            XCTAssertFalse(tombstones.contains(record.recordID.recordName))
            if let decoded = CloudSyncMapping.decodeLedger(record) {
                try decoded.save(db)
            }
        }
        let landed = try await ledgerRepository.ledger(id: "remote-1")
        XCTAssertEqual(landed?.name, "另一台的账本")
        XCTAssertTrue(landed?.canPost ?? false)
    }
}


// MARK: - Out-of-order fetched replay (the 条目没有 fix)

extension CloudSyncTests {
    /// Builds a record for one row on the ledger's zone (the same shape
    /// the engine's fetched-apply consumes).
    private func ledgerRecord(
        _ type: String, name: String, set: (CKRecord) -> Void
    ) -> CKRecord {
        let record = CKRecord(
            recordType: type,
            recordID: CloudSyncMapping.recordID(name, zoneID: zoneID)
        )
        set(record)
        return record
    }

    func testOutOfOrderFetchedChildrenStillLand() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "远端账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "other-device"
        )
        // Replay records deliberately OUT of order: the journal LINE
        // first (its parent entry and account don't exist yet), then the
        // entry, then the account. The server can deliver any order; the
        // FK constraints must not silently eat children.
        let accountRecord = ledgerRecord(
            CloudSyncMapping.RecordType.bookAccount, name: "acc-1"
        ) {
            $0["ledgerId"] = ledger.id
            $0["type"] = "expense"
            $0["status"] = "active"
            $0["createdAt"] = Date()
            $0["updatedAt"] = Date()
        }
        let entryRecord = ledgerRecord(
            CloudSyncMapping.RecordType.journalEntry, name: "entry-1"
        ) {
            $0["ledgerId"] = ledger.id
            $0["entryNo"] = 1
            $0["date"] = Date()
            $0["dateDayKey"] = "2026-01-15"
            $0["status"] = "posted"
            $0["countsInLedger"] = true
            $0["createdAt"] = Date()
        }
        let lineRecord = ledgerRecord(
            CloudSyncMapping.RecordType.journalLine, name: "line-1"
        ) {
            $0["entryId"] = "entry-1"
            $0["accountId"] = "acc-1"
            $0["debitCents"] = 1_200
            $0["creditCents"] = 0
        }

        // The engine's apply loop (tombstone gate + ordering + retries),
        // mirroring the event handler.
        try await database.writer.write { db in
            let tombstones = try SyncTombstone.allIds(db)
            let ordered = [lineRecord, entryRecord, accountRecord]
            var remaining = ordered
            var rounds = 0
            while !remaining.isEmpty, rounds < 5 {
                rounds += 1
                var failed: [CKRecord] = []
                for record in remaining {
                    do {
                        try SelfApplyTestHook.apply(record, db: db, tombstones: tombstones)
                    } catch {
                        failed.append(record)
                    }
                }
                remaining = failed
                if rounds > 1, remaining.count == failed.count, !failed.isEmpty { break }
            }
        }

        // Everything landed: the account, the entry, and the line.
        let accounts = try await LocalReportRepository(database: database)
            .accounts(ledgerId: ledger.id)
        XCTAssertEqual(accounts.count, 1)
        let result = try await LocalJournalRepository(database: database)
            .entries(
                ledgerId: ledger.id, filter: .unfiltered,
                sort: .dateNewestFirst, limit: 10, offset: 0
            )
        XCTAssertEqual(result.total, 1)
        XCTAssertEqual(result.entries.first?.lines.count, 1)
        XCTAssertEqual(result.entries.first?.lines.first?.debit, 12.0)
    }
}

/// The engine's applyRecord is private; the test drives the same gate +
/// dispatch through this bridge.
nonisolated enum SelfApplyTestHook {
    static func apply(_ record: CKRecord, db: Database, tombstones: Set<String>) throws {
        try CloudSyncEngine.applyRecord(record, db: db, tombstones: tombstones)
    }
}


// MARK: - Zone deletion propagation + entryNo counter advance

extension CloudSyncTests {
    /// iOS 删除账本 → mac 端 zone 级删除交付 → 本地账本与全部子数据级联
    /// 消失，且墓碑防回放复活（AC7.1 全端删除的 mac 侧）。
    func testZoneDeletionPropagationWipesLocalLedger() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "要删的账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: "ios-device"
        )
        let accountsBefore = try await LocalReportRepository(database: database)
            .accounts(ledgerId: ledger.id)
        XCTAssertEqual(accountsBefore.count, 29, "seeded chart present before deletion")

        // Zone name inversion (the deletion event only carries the zone).
        let zoneName = CloudSyncOutbox.ledgerZone(ledger.id)
        XCTAssertEqual(
            CloudSyncEngine.ledgerId(fromZoneName: zoneName), ledger.id
        )
        XCTAssertNil(
            CloudSyncEngine.ledgerId(fromZoneName: CloudSyncOutbox.profileZone),
            "the profile zone is not a ledger zone"
        )

        // The zone-deletion apply steps (mirroring the engine's handler):
        // tombstone first, then the FK-cascading ledger row delete.
        try await database.writer.write { db in
            try SyncTombstone.record(ledgerId: ledger.id).insert(db)
            _ = try LocalLedgerRow.deleteOne(db, key: ledger.id)
        }

        let accountsAfter = try await LocalReportRepository(database: database)
            .accounts(ledgerId: ledger.id)
        XCTAssertTrue(accountsAfter.isEmpty, "FK cascade wiped the chart")
        let ledgerAfter = try await ledgerRepository.ledger(id: ledger.id)
        XCTAssertNil(ledgerAfter)
        let tombstoned = try await database.writer.read { db in
            SyncTombstone.contains(db, ledgerId: ledger.id)
        }
        XCTAssertTrue(tombstoned, "tombstone armed against replay resurrection")
    }

    /// Fetch-landed entries must advance the ledger's monotonic counter —
    /// the applyByType journalEntry case now bumps `lastEntryNo` — or the
    /// next local post collides on UNIQUE(ledger_id, entry_no) (the
    /// observed mac 记一笔 crash).
    func testFetchedEntryAdvancesEntryNoCounter() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: "me"
        )
        // Pre-fix state: the counter sits at 0 while synced entries
        // already occupy entryNos 1..2.
        var ledgerRow = try await database.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledger.id)
        }
        XCTAssertEqual(ledgerRow?.lastEntryNo, 0)

        // A fetched journalEntry record with entryNo 5 arrives.
        let record = CKRecord(
            recordType: CloudSyncMapping.RecordType.journalEntry,
            recordID: CloudSyncMapping.recordID(
                "fetched-5", zoneID: CKRecordZone.ID(zoneName: CloudSyncOutbox.ledgerZone(ledger.id), ownerName: CKCurrentUserDefaultName)
            )
        )
        record["ledgerId"] = ledger.id
        record["entryNo"] = 5
        record["date"] = Date()
        record["dateDayKey"] = "2026-01-15"
        record["status"] = "posted"
        record["countsInLedger"] = true
        record["createdAt"] = Date()

        try await database.writer.write { db in
            try SelfApplyTestHook.apply(record, db: db, tombstones: [])
        }

        ledgerRow = try await database.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledger.id)
        }
        XCTAssertEqual(
            ledgerRow?.lastEntryNo, 5,
            "the fetched entryNo advances the counter past the synced entries"
        )

        // The next local post takes 6 — no collision.
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await LocalReportRepository(database: database).accounts(ledgerId: ledger.id)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let nextDraft = LocalJournalWriteRepository.EntryDraft(
            date: Date(), memo: nil,
            lines: [(food.id, 9.0, 0, nil), (pocket.id, 0, 9.0, nil)],
            participantUserIds: nil, paidByUserId: nil, projectId: nil,
            countsInLedger: true, excludedFromBudget: false,
            location: nil, merchant: nil, attachmentIds: nil
        )
        let posted = try await write.createEntry(
            ledgerId: ledger.id, creatorId: "me", draft: nextDraft
        )
        XCTAssertEqual(posted.entryNo, 6)
    }
}


// MARK: - Fetched attachment bytes (D-141-2: the landed flag is the
// local bytes state; failures stay diagnosable, never swallowed)

extension CloudSyncTests {
    /// The ledger + parent entry the attachment rows claim onto (the FK
    /// chain the fetched apply walks: ledger → entry → attachment).
    private func makeLedgerAndEntry(database: LocalDatabase, entryId: String) async throws {
        let ledger = try await LocalLedgerRepository(database: database).create(
            name: "附件账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "other-device"
        )
        let entryRecord = CKRecord(
            recordType: CloudSyncMapping.RecordType.journalEntry,
            recordID: CloudSyncMapping.recordID(entryId, zoneID: zoneID)
        )
        entryRecord["ledgerId"] = ledger.id
        entryRecord["entryNo"] = 1
        entryRecord["date"] = Date()
        entryRecord["dateDayKey"] = "2026-01-15"
        entryRecord["status"] = "posted"
        entryRecord["countsInLedger"] = true
        entryRecord["createdAt"] = Date()
        try await database.writer.write { db in
            try SelfApplyTestHook.apply(entryRecord, db: db, tombstones: [])
        }
    }

    /// The failure path: an attachment record whose bytes are not on
    /// this delivery (no asset) must NOT land as synced — the row keeps
    /// `pending_sync = 1` (the diagnostics surfaces see a pending photo)
    /// and the bytes read back nil.
    func testFetchedAttachmentWithoutBytesStaysPending() async throws {
        let database = try makeDatabase()
        let entryId = "entry-att-1"
        try await makeLedgerAndEntry(database: database, entryId: entryId)
        let filePath = "\(UUID().uuidString).jpg"
        let row = LocalAttachmentRow(
            id: "at-att-1", entryId: entryId, mimeType: "image/jpeg", size: 42,
            hash: "deadbeef", filePath: filePath,
            createdAt: LocalValues.timestamp(from: Date()), pendingSync: false
        )
        // The wire claims clean (pendingSync: false) and carries no asset.
        let record = CloudSyncMapping.encode(row, zoneID: zoneID)
        try await database.writer.write { db in
            try SelfApplyTestHook.apply(record, db: db, tombstones: [])
        }
        let landed = try await database.writer.read { db in
            try LocalAttachmentRow.fetchOne(db, key: row.id)
        }
        XCTAssertEqual(landed?.pendingSync, true, "no bytes ⇒ NOT marked synced")
        let store = LocalAttachmentStore(database: database)
        XCTAssertNil(store.data(forId: row.id), "bytes never landed")
    }

    /// The success path: bytes persisted ⇒ the row lands CLEAN — the
    /// local bytes state decides, the wire's pendingSync (the SENDER's
    /// upload state) does not.
    func testFetchedAttachmentBytesLandedCleanDespiteWirePending() async throws {
        let database = try makeDatabase()
        let entryId = "entry-att-2"
        try await makeLedgerAndEntry(database: database, entryId: entryId)
        let bytes = Data("收据字节".utf8)
        let filePath = "\(UUID().uuidString).jpg"
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let row = LocalAttachmentRow(
            id: "at-att-2", entryId: entryId, mimeType: "image/jpeg", size: bytes.count,
            hash: LocalAttachmentStore.sha256Hex(bytes), filePath: filePath,
            createdAt: LocalValues.timestamp(from: Date()), pendingSync: true
        )
        // The wire says pending (the sender's upload state) but the asset
        // rides along — the local write decides.
        let record = CloudSyncMapping.encode(row, zoneID: zoneID, asset: CKAsset(fileURL: source))
        try await database.writer.write { db in
            try SelfApplyTestHook.apply(record, db: db, tombstones: [])
        }
        let target = try LocalAttachmentStore.directory().appendingPathComponent(filePath)
        defer { try? FileManager.default.removeItem(at: target) }
        let landed = try await database.writer.read { db in
            try LocalAttachmentRow.fetchOne(db, key: row.id)
        }
        XCTAssertEqual(landed?.pendingSync, false, "bytes persisted ⇒ clean, wire state ignored")
        let store = LocalAttachmentStore(database: database)
        XCTAssertEqual(store.data(forId: row.id), bytes)
    }
}


// MARK: - Edit-sync orphan fix (ISSUE-167): the ghost sweep's judgment
// matrix and the apply/delete propagation

extension CloudSyncTests {
    private func sweepChild(
        _ name: String, entryId: String,
        type: String = CloudSyncMapping.RecordType.journalLine
    ) -> CloudSyncEngine.SweepObservedChild {
        CloudSyncEngine.SweepObservedChild(
            zoneName: zoneID.zoneName, recordType: type, recordName: name, entryId: entryId
        )
    }

    /// The DM design's judgment matrix (pure function, no engine needed):
    /// - an orphan of a REGISTERED entry whose local row exists → candidate;
    /// - a child of an entry outside the register → never a candidate;
    /// - a cloud child matching a local row (in the snapshot) → not a candidate;
    /// - an entry whose local row is GONE (registered but absent from the
    ///   snapshot) → its children are never candidates;
    /// - a converged state (no cloud children beyond the snapshot) → the
    ///   empty set, so re-running the sweep deletes nothing (idempotent).
    func testGhostDeletionCandidateMatrix() {
        let authority: Set<String> = ["e1"]
        let snapshot: [String: Set<String>] = ["e1": ["keep-1", "keep-2"]]
        let inventory: Set<CloudSyncEngine.SweepObservedChild> = [
            sweepChild("ghost-1", entryId: "e1"),
            sweepChild("keep-1", entryId: "e1"),
            sweepChild("foreign-1", entryId: "e9"),
            sweepChild("gone-child", entryId: "e2", type: CloudSyncMapping.RecordType.entryParticipant),
        ]

        let candidates = CloudSyncEngine.ghostDeletionCandidates(
            authority: authority, snapshot: snapshot, inventory: inventory
        )
        XCTAssertEqual(
            candidates,
            [sweepChild("ghost-1", entryId: "e1")],
            "only the registered entry's cloud-minus-local child is a candidate"
        )

        // 条目本地已消失 → 不删: e2 is judged (it holds the register) but
        // has no snapshot entry — its child must not be touched.
        let withGoneEntry = CloudSyncEngine.ghostDeletionCandidates(
            authority: ["e2"], snapshot: snapshot, inventory: inventory
        )
        XCTAssertTrue(withGoneEntry.isEmpty)

        // 已收敛 → 空集 (the sweep's idempotency): once the ghost is gone
        // from the cloud, the diff is empty and a re-run deletes nothing.
        let converged = CloudSyncEngine.ghostDeletionCandidates(
            authority: authority,
            snapshot: snapshot,
            inventory: inventory.subtracting([sweepChild("ghost-1", entryId: "e1")])
        )
        XCTAssertTrue(converged.isEmpty)
    }

    /// AC1's L1 face (123 → 122): the fetched batch's two halves — the
    /// NEW line's save and the OLD line's deletion — land on the entry's
    /// other-device copy, and the entry ends up with exactly one line
    /// whose amount is the latest edit's (no more 123 + 122 = 245).
    func testEditConvergesEntryToOneLineThroughApplyAndDeletion() async throws {
        let database = try makeDatabase()
        let ledger = try await LocalLedgerRepository(database: database).create(
            name: "金额账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "other-device"
        )
        // The account + entry the lines claim onto (the FK chain).
        let accountRecord = CKRecord(
            recordType: CloudSyncMapping.RecordType.bookAccount,
            recordID: CloudSyncMapping.recordID("acc-1", zoneID: zoneID)
        )
        accountRecord["ledgerId"] = ledger.id
        accountRecord["type"] = "expense"
        accountRecord["status"] = "active"
        accountRecord["createdAt"] = Date()
        accountRecord["updatedAt"] = Date()
        let entryRecord = CKRecord(
            recordType: CloudSyncMapping.RecordType.journalEntry,
            recordID: CloudSyncMapping.recordID("entry-122", zoneID: zoneID)
        )
        entryRecord["ledgerId"] = ledger.id
        entryRecord["entryNo"] = 1
        entryRecord["date"] = Date()
        entryRecord["dateDayKey"] = "2026-01-15"
        entryRecord["status"] = "posted"
        entryRecord["countsInLedger"] = true
        entryRecord["createdAt"] = Date()

        func lineRecord(name: String, debitCents: Int) -> CKRecord {
            let record = CKRecord(
                recordType: CloudSyncMapping.RecordType.journalLine,
                recordID: CloudSyncMapping.recordID(name, zoneID: zoneID)
            )
            record["entryId"] = "entry-122"
            record["accountId"] = "acc-1"
            record["debitCents"] = debitCents
            record["creditCents"] = 0
            return record
        }

        // Device B's starting state carries the OLD line (123) — the
        // cloud orphan a pre-fix edit left behind. The fix's delivery is
        // the fetched batch's exact halves: the new line's save rides the
        // modifications, the old line's deletion rides applyDeletion.
        let oldLine = lineRecord(name: "line-old-123", debitCents: 12_300)
        let newLine = lineRecord(name: "line-new-122", debitCents: 12_200)
        let oldLineID = CloudSyncMapping.recordID("line-old-123", zoneID: zoneID)
        try await database.writer.write { db in
            let tombstones = try SyncTombstone.allIds(db)
            try CloudSyncEngine.applyRecord(accountRecord, db: db, tombstones: tombstones)
            try CloudSyncEngine.applyRecord(entryRecord, db: db, tombstones: tombstones)
            try CloudSyncEngine.applyRecord(oldLine, db: db, tombstones: tombstones)
            CloudSyncEngine.applyDeletion(recordID: oldLineID, db: db)
            try CloudSyncEngine.applyRecord(newLine, db: db, tombstones: tombstones)
        }

        let result = try await LocalJournalRepository(database: database).entries(
            ledgerId: ledger.id, filter: .unfiltered, sort: .dateNewestFirst, limit: 10, offset: 0
        )
        XCTAssertEqual(result.total, 1)
        let entry = try XCTUnwrap(result.entries.first)
        XCTAssertEqual(entry.lines.count, 1, "the replaced line's deletion removed its local twin")
        XCTAssertEqual(entry.valueCents, 12_200, "122 unique — no more 245")
    }

    /// AC2/AC3's L1 face, same shape: a replaced participant and a pruned
    /// receipt converge through the same apply + deletion halves — the
    /// other device keeps exactly one participant and one receipt.
    func testEditReplacesParticipantAndReceiptThroughApplyAndDeletion() async throws {
        let database = try makeDatabase()
        let ledger = try await LocalLedgerRepository(database: database).create(
            name: "成员账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "other-device"
        )
        let entryRecord = CKRecord(
            recordType: CloudSyncMapping.RecordType.journalEntry,
            recordID: CloudSyncMapping.recordID("entry-members", zoneID: zoneID)
        )
        entryRecord["ledgerId"] = ledger.id
        entryRecord["entryNo"] = 1
        entryRecord["date"] = Date()
        entryRecord["dateDayKey"] = "2026-01-15"
        entryRecord["status"] = "posted"
        entryRecord["countsInLedger"] = true
        entryRecord["createdAt"] = Date()

        let oldParticipant = CKRecord(
            recordType: CloudSyncMapping.RecordType.entryParticipant,
            recordID: CloudSyncMapping.recordID("participant-old", zoneID: zoneID)
        )
        oldParticipant["entryId"] = "entry-members"
        oldParticipant["userId"] = "ghost-member"
        oldParticipant["createdAt"] = Date()
        let newParticipant = CKRecord(
            recordType: CloudSyncMapping.RecordType.entryParticipant,
            recordID: CloudSyncMapping.recordID("participant-new", zoneID: zoneID)
        )
        newParticipant["entryId"] = "entry-members"
        newParticipant["userId"] = "current-member"
        newParticipant["createdAt"] = Date()

        let oldReceipt = CloudSyncMapping.encode(
            LocalAttachmentRow(
                id: "receipt-old", entryId: "entry-members", mimeType: "image/jpeg",
                size: 3, hash: "aa", filePath: "\(UUID().uuidString).jpg",
                createdAt: LocalValues.timestamp(from: Date()), pendingSync: false
            ),
            zoneID: zoneID
        )
        let newReceipt = CloudSyncMapping.encode(
            LocalAttachmentRow(
                id: "receipt-new", entryId: "entry-members", mimeType: "image/jpeg",
                size: 3, hash: "bb", filePath: "\(UUID().uuidString).jpg",
                createdAt: LocalValues.timestamp(from: Date()), pendingSync: false
            ),
            zoneID: zoneID
        )

        try await database.writer.write { db in
            let tombstones = try SyncTombstone.allIds(db)
            try CloudSyncEngine.applyRecord(entryRecord, db: db, tombstones: tombstones)
            try CloudSyncEngine.applyRecord(oldParticipant, db: db, tombstones: tombstones)
            try CloudSyncEngine.applyRecord(oldReceipt, db: db, tombstones: tombstones)
            // The edit's delivery: new rows apply, replaced rows delete.
            try CloudSyncEngine.applyRecord(newParticipant, db: db, tombstones: tombstones)
            try CloudSyncEngine.applyRecord(newReceipt, db: db, tombstones: tombstones)
            CloudSyncEngine.applyDeletion(
                recordID: CloudSyncMapping.recordID("participant-old", zoneID: zoneID), db: db
            )
            CloudSyncEngine.applyDeletion(
                recordID: CloudSyncMapping.recordID("receipt-old", zoneID: zoneID), db: db
            )
        }

        let participants = try await database.writer.read { db in
            try LocalEntryParticipantRow
                .filter(Column("entry_id") == "entry-members")
                .fetchAll(db)
        }
        XCTAssertEqual(participants.map(\.userId), ["current-member"], "no ghost member remains")
        let receipts = try await database.writer.read { db in
            try LocalAttachmentRow
                .filter(Column("entry_id") == "entry-members")
                .fetchAll(db)
        }
        XCTAssertEqual(receipts.map(\.id), ["receipt-new"], "no removed receipt remains")
    }

    // MARK: - Fetched-batch notification seam (ISSUE-173)

    /// The fetched batch's UI notification is keyed off the batch's own
    /// zone: a ledger zone posts exactly once with that ledger's id —
    /// delete-only batches included, since the zone rides the event's
    /// records rather than its modifications alone.
    func testPostLocalDataChangeNotifiesLedgerZoneWithLedgerId() {
        let zone = CKRecordZone.ID(
            zoneName: "qianlai-ledger-led-9", ownerName: CKCurrentUserDefaultName
        )
        var posted: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: LocalDataChangeCenter.name, object: nil, queue: nil
        ) { notification in
            if let ledgerId = notification.userInfo?[LocalDataChangeCenter.ledgerIdKey] as? String {
                posted.append(ledgerId)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        CloudSyncEngine.postLocalDataChange(zoneID: zone)

        XCTAssertEqual(posted, ["led-9"], "one post, carrying the batch's ledger id")
    }

    /// The profile zone posts exactly once under the shared key,
    /// carrying the profile zone constant (real accounts and
    /// preferences land there — the asset tab's refresh signal,
    /// ISSUE-254); any other unknown zone stays silent — the sync
    /// stack's own records must never drive stats reloads.
    func testPostLocalDataChangeNotifiesProfileZoneAndUnknownZonesStaySilent() {
        var posted: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: LocalDataChangeCenter.name, object: nil, queue: nil
        ) { notification in
            if let ledgerId = notification.userInfo?[LocalDataChangeCenter.ledgerIdKey] as? String {
                posted.append(ledgerId)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let profileZone = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.profileZone, ownerName: CKCurrentUserDefaultName
        )
        CloudSyncEngine.postLocalDataChange(zoneID: profileZone)
        XCTAssertEqual(
            posted, [CloudSyncOutbox.profileZone],
            "the profile batch posts exactly once, carrying the profile constant"
        )

        CloudSyncEngine.postLocalDataChange(
            zoneID: CKRecordZone.ID(zoneName: "another-zone", ownerName: CKCurrentUserDefaultName)
        )
        XCTAssertEqual(posted, [CloudSyncOutbox.profileZone], "unknown zones stay silent")
    }
}

// MARK: - Second-device member rows (the 分摊 0.00 fix's sync face)

extension CloudSyncTests {
    /// The write path's self-seeded member row rides the wire shape the
    /// engine already speaks (C4's ledgerMember record): applying it on
    /// the other device lands the roster row, and a replay of the SAME
    /// recordName is a no-op — per-recordName idempotence, one row.
    func testLedgerMemberRecordAppliesIdempotently() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "同步账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "device-a"
        )
        let memberZone = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.ledgerZone(ledger.id), ownerName: CKCurrentUserDefaultName
        )
        let member = LocalLedgerMemberRow(
            id: "member-device-b", ledgerId: ledger.id, userId: "device-b",
            role: "member", createdAt: LocalValues.timestamp(from: Date())
        )
        let record = CloudSyncMapping.encode(member, zoneID: memberZone)

        for _ in 0..<2 {
            try await database.writer.write { db in
                try CloudSyncEngine.applyRecord(record, db: db, tombstones: [])
            }
        }
        let rows = try await database.writer.read { db in
            try LocalLedgerMemberRow
                .filter(Column("ledger_id") == ledger.id)
                .fetchAll(db)
        }
        XCTAssertEqual(rows.count, 2, "owner + the fetched member — the replay added nothing")
        XCTAssertEqual(Set(rows.map(\.userId)), ["device-a", "device-b"])
        XCTAssertEqual(rows.first { $0.userId == "device-b" }?.role, "member")
    }

    /// The archived roster row + inline avatar bytes (ISSUE-639): encode
    /// carries archivedAt (Date), avatar (file name) and avatarData
    /// (Data); applying it on the other device lands the row ARCHIVED
    /// with the bytes written under the referenced name, and a replay is
    /// still a no-op — per-recordName idempotence, one row, same bytes.
    func testLedgerMemberArchiveAndAvatarApplyIdempotently() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "头像同步账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "device-a"
        )
        let memberZone = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.ledgerZone(ledger.id), ownerName: CKCurrentUserDefaultName
        )
        let archivedAt = LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_760_000_000))
        let member = LocalLedgerMemberRow(
            id: "member-archived", ledgerId: ledger.id, userId: "member-b",
            role: "viewer", createdAt: archivedAt,
            archivedAt: archivedAt,
            avatar: LocalAvatarStore.fileName(memberRowId: "member-archived")
        )
        let avatarBytes = Data("avatar-jpeg".utf8)
        let record = CloudSyncMapping.encode(member, zoneID: memberZone, avatarData: avatarBytes)

        for _ in 0..<2 {
            try await database.writer.write { db in
                try CloudSyncEngine.applyRecord(record, db: db, tombstones: [])
            }
        }
        let rows = try await database.writer.read { db in
            try LocalLedgerMemberRow
                .filter(Column("ledger_id") == ledger.id)
                .fetchAll(db)
        }
        let landed = try XCTUnwrap(rows.first { $0.userId == "member-b" })
        XCTAssertEqual(landed.archivedAt, archivedAt, "the archive stamp rides the record")
        XCTAssertEqual(landed.avatar, LocalAvatarStore.fileName(memberRowId: landed.id))
        XCTAssertEqual(LocalAvatarStore().data(fileName: landed.avatar ?? ""), avatarBytes, "the inline bytes landed on disk")
        XCTAssertEqual(rows.count, 2, "the replay added nothing")

        // The cleared-avatar record (nil reference): applying it removes
        // the local file and the reference — a remote clearing stays
        // cleared.
        let cleared = LocalLedgerMemberRow(
            id: "member-archived", ledgerId: ledger.id, userId: "member-b",
            role: "viewer", createdAt: archivedAt, archivedAt: archivedAt, avatar: nil
        )
        let clearedRecord = CloudSyncMapping.encode(cleared, zoneID: memberZone)
        try await database.writer.write { db in
            try CloudSyncEngine.applyRecord(clearedRecord, db: db, tombstones: [])
        }
        let afterClear = try await database.writer.read { db in
            try LocalLedgerMemberRow.fetchOne(db, key: "member-archived")
        }
        XCTAssertNil(afterClear?.avatar)
        XCTAssertNil(LocalAvatarStore().data(fileName: LocalAvatarStore.fileName(memberRowId: "member-archived")), "the cleared file went with the record")
    }

    /// The 对端补回 chain at the seams that exist: a MEMBER-ONLY fetched
    /// batch — just the second device's roster row landing on this
    //  device — (a) posts exactly one data-change notification for its
    //  ledger (the stats epoch bump, 《本地账本同步一致性》's passive-batch
    //  invariant) and (b) flips every existing entry's member share from
    //  0 to full without touching a single entry row — the roster is
    //  re-read per aggregation, so the 存量 0.00 heals on the row's
    //  arrival.
    func testMemberOnlyBatchNotifiesOnceAndRebuildsMemberShares() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "对端账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "device-a"
        )
        let ledgerId = ledger.id
        // A pre-fix entry paid by device-b, whose roster row never landed
        // here: the shape that reads 分摊 0.00 on this device.
        let timestamp = LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_760_000_000))
        try await database.writer.write { db in
            // The lines' FK targets the account chart — seed the two rows.
            for (id, type, sortOrder) in [("food", "expense", 200), ("pocket", "asset", 5)] {
                try LocalBookAccountRow(
                    id: id, ledgerId: ledgerId, name: nil, code: nil, type: type,
                    sortOrder: sortOrder, parentId: nil, status: "active", icon: nil,
                    flags: "[]", meta: nil, realAccountId: nil,
                    createdAt: timestamp, updatedAt: timestamp
                ).insert(db)
            }
            try LocalJournalEntryRow(
                id: "legacy-b", ledgerId: ledgerId, entryNo: 1,
                date: timestamp,
                dateDayKey: LocalAggregation.localDayKey(
                    Date(timeIntervalSince1970: 1_760_000_000), tzOffsetMinutes: 480
                ),
                memo: nil, status: "posted", countsInLedger: true,
                guestCreated: false, excludedFromBudget: false,
                createdById: "device-b", paidById: "device-b", projectId: nil,
                address: nil, addressName: nil, latitude: nil, longitude: nil,
                merchant: nil, createdAt: timestamp
            ).insert(db)
            try LocalJournalLineRow(
                id: "line-b-1", entryId: "legacy-b", accountId: "food",
                debitCents: 10_000, creditCents: 0, memo: nil
            ).insert(db)
            try LocalJournalLineRow(
                id: "line-b-2", entryId: "legacy-b", accountId: "pocket",
                debitCents: 0, creditCents: 10_000, memo: nil
            ).insert(db)
        }

        func roster() async throws -> Set<String> {
            try await database.writer.read { db in
                Set(try String.fetchAll(
                    db, sql: "SELECT user_id FROM qianlai_ledger_member WHERE ledger_id = ?",
                    arguments: [ledgerId]
                ))
            }
        }
        func assembledShare(rosterIds: Set<String>) async throws -> Int {
            let rows = try await database.writer.read { db in
                try LocalJournalEntryRow.fetchOne(db, key: "legacy-b")
            }
            let entry = try XCTUnwrap(rows)
            let lines = try await database.writer.read { db in
                try LocalJournalLineRow
                    .filter(Column("entry_id") == "legacy-b")
                    .fetchAll(db)
            }
            return LocalAggregation.memberSharesCents(
                lines: lines.map { line in
                    JournalLine(
                        id: line.id,
                        accountId: line.accountId,
                        account: JournalLineAccountRef(
                            id: line.accountId, name: nil, code: nil,
                            type: line.debitCents >= line.creditCents ? .expense : .asset,
                            sortOrder: 0, icon: nil, flags: nil, parent: nil
                        ),
                        debit: Double(line.debitCents) / 100,
                        credit: Double(line.creditCents) / 100,
                        memo: line.memo
                    )
                },
                participantUserIds: [],
                paidById: entry.paidById,
                memberUserIds: rosterIds
            )
        }

        let rosterBefore = try await roster()
        XCTAssertEqual(rosterBefore, ["device-a"])
        let shareBefore = try await assembledShare(rosterIds: rosterBefore)
        XCTAssertEqual(shareBefore, 0,
                       "the pre-fix shape shares zero on this device")

        // The fetched batch: ONE ledgerMember record. The engine posts
        // once per batch after the apply transaction commits — the seam
        // its event handler calls.
        let memberZone = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.ledgerZone(ledgerId), ownerName: CKCurrentUserDefaultName
        )
        let record = CloudSyncMapping.encode(
            LocalLedgerMemberRow(
                id: "member-device-b", ledgerId: ledgerId, userId: "device-b",
                role: "member", createdAt: LocalValues.timestamp(from: Date())
            ),
            zoneID: memberZone
        )
        var posts: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: LocalDataChangeCenter.name, object: nil, queue: nil
        ) { notification in
            if let postedLedger = notification.userInfo?[LocalDataChangeCenter.ledgerIdKey] as? String {
                posts.append(postedLedger)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        try await database.writer.write { db in
            try CloudSyncEngine.applyRecord(record, db: db, tombstones: [])
        }
        CloudSyncEngine.postLocalDataChange(zoneID: memberZone)

        XCTAssertEqual(posts, [ledgerId], "the member-only batch posts exactly once, for its ledger")
        let rosterAfter = try await roster()
        XCTAssertEqual(rosterAfter, ["device-a", "device-b"])
        let shareAfter = try await assembledShare(rosterIds: rosterAfter)
        XCTAssertEqual(shareAfter, 10_000,
                       "the 存量 entry's share is full again — roster row only, no entry rewrite")
    }
}

// MARK: - The profile zone's asset face (ISSUE-254: 资产跨设备同步后不显示)

extension CloudSyncTests {
    /// The asset card another device created rides the profile zone:
    /// applying its record lands the row with the SENDER's owner id,
    /// the batch's notification chain — the seam the engine's event
    /// handler (and the probe's fetch) calls — posts exactly once with
    /// the profile constant, and the owner-agnostic read side returns
    /// the landed card with its linked pocket. A replay of the SAME
    /// recordName is a no-op — per-recordName idempotence, one row.
    func testProfileZoneRealAccountBatchLandsAndNotifies() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "对端账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "device-a"
        )
        let ledgerId = ledger.id
        let timestamp = LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_760_000_000))

        // The wire shape: device B stamped its own owner id — the row
        // that the owner-filtered read side used to drop.
        let profileZone = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.profileZone, ownerName: CKCurrentUserDefaultName
        )
        let record = CloudSyncMapping.encode(
            LocalRealAccountRow(
                id: "real-device-b", ownerId: "device-b", name: "招商卡",
                type: "asset", status: "active", icon: "💳", meta: nil,
                createdAt: timestamp, updatedAt: timestamp
            ),
            zoneID: profileZone
        )
        for _ in 0..<2 {
            try await database.writer.write { db in
                try CloudSyncEngine.applyRecord(record, db: db, tombstones: [])
            }
        }

        // The pocket this device already has, linked to the landed real
        // account — the FK chain the read side resolves.
        try await database.writer.write { db in
            try LocalBookAccountRow(
                id: "pocket-b", ledgerId: ledgerId, name: "招行口袋", code: nil,
                type: "asset", sortOrder: 5, parentId: nil, status: "active",
                icon: nil, flags: "[]", meta: nil, realAccountId: "real-device-b",
                createdAt: timestamp, updatedAt: timestamp
            ).insert(db)
        }

        var posts: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: LocalDataChangeCenter.name, object: nil, queue: nil
        ) { notification in
            if let postedLedger = notification.userInfo?[LocalDataChangeCenter.ledgerIdKey] as? String {
                posts.append(postedLedger)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        CloudSyncEngine.postLocalDataChange(zoneID: profileZone)

        XCTAssertEqual(
            posts, [CloudSyncOutbox.profileZone],
            "the profile batch posts exactly once, carrying the profile constant"
        )
        let reportRepository = LocalReportRepository(database: database)
        let (accounts, totals) = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertEqual(accounts.count, 1, "the replay added nothing — one card")
        XCTAssertEqual(accounts.first?.name, "招商卡")
        XCTAssertEqual(accounts.first?.type, .asset)
        XCTAssertEqual(accounts.first?.pockets.map(\.id), ["pocket-b"],
                       "the landed card resolves its pocket on this device")
        XCTAssertEqual(totals.assets, 0.0)
    }

    /// Cross-device real-account maintenance (ISSUE-254): rename,
    /// archive, and delete records applied from the other device's wire
    /// shape propagate to the owner-agnostic read side — the device B
    /// lifecycle lands here without any owner filtering.
    func testRealAccountRecordApplyPropagatesToReadSide() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "维护账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: "device-a"
        )
        let ledgerId = ledger.id
        let reportRepository = LocalReportRepository(database: database)
        let profileZone = CKRecordZone.ID(
            zoneName: CloudSyncOutbox.profileZone, ownerName: CKCurrentUserDefaultName
        )
        let timestamp = LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_760_000_000))

        func record(name: String, status: String) -> CKRecord {
            CloudSyncMapping.encode(
                LocalRealAccountRow(
                    id: "real-device-b", ownerId: "device-b", name: name,
                    type: "asset", status: status, icon: "💳", meta: nil,
                    createdAt: timestamp, updatedAt: timestamp
                ),
                zoneID: profileZone
            )
        }
        func apply(_ record: CKRecord) async throws {
            try await database.writer.write { db in
                try CloudSyncEngine.applyRecord(record, db: db, tombstones: [])
            }
        }

        // Land → rename → archive: each wire shape lands and reads back.
        try await apply(record(name: "招商卡", status: "active"))
        var (accounts, _) = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertEqual(accounts.map(\.name), ["招商卡"])

        try await apply(record(name: "招行主卡", status: "active"))
        (accounts, _) = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertEqual(accounts.map(\.name), ["招行主卡"])

        try await apply(record(name: "招行主卡", status: "archived"))
        (accounts, _) = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertEqual(accounts.map(\.status), ["archived"])

        // The delete-only half: the same recordName deleted on the
        // other device disappears here too.
        try await database.writer.write { db in
            CloudSyncEngine.applyDeletion(
                recordID: CKRecord.ID(recordName: "real-device-b", zoneID: profileZone),
                db: db
            )
        }
        let (empty, _) = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertTrue(empty.isEmpty)
    }
}
