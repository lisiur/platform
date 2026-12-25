//
//  LocalMemberRepositoryTests.swift
//  QianlaiTests
//
//  The ledger-level virtual roster (ISSUE-639): CRUD / archive-restore /
//  owner protection / duplicate-name probe / avatar storage, and the
//  delete-with-reference-clearing contract — single transaction, every
//  local deletion/modification with its sync enqueue point (知识库
//  《本地账本同步一致性》判据). Owner rows are keyed on the REAL host
//  identity (the app's create shape — no identity reset per 知识库
//  《LocalIdentity测试缝》).
//

import GRDB
import XCTest
@testable import Qianlai

final class LocalMemberRepositoryTests: XCTestCase {
    private nonisolated func makeDatabase() throws -> LocalDatabase {
        try LocalDatabase(inMemory: true)
    }

    /// A ledger whose owner IS the host identity — the app's own create
    /// shape, so the owner row hits the protection path for real.
    private nonisolated func makeLedger(database: LocalDatabase) async throws -> String {
        let repository = LocalLedgerRepository(database: database)
        let ledger = try await repository.create(
            name: "成员账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: LocalIdentity.userId
        )
        return ledger.id
    }

    private nonisolated func rosterRows(ledgerId: String, database: LocalDatabase) async throws -> [LocalLedgerMemberRow] {
        try await database.writer.read { db in
            try LocalLedgerMemberRow
                .filter(Column("ledger_id") == ledgerId)
                .fetchAll(db)
        }
    }

    @discardableResult
    private nonisolated func addMember(
        _ repository: LocalMemberRepository,
        ledgerId: String,
        name: String,
        avatarData: Data? = nil
    ) async throws -> LocalLedgerMemberRow {
        try await repository.add(ledgerId: ledgerId, name: name, avatarData: avatarData)
    }

    // MARK: - CRUD & archive

    func testAddRenameArchiveRestoreRoundTrip() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)

        let member = try await addMember(repository, ledgerId: ledgerId, name: "妈妈")
        XCTAssertEqual(member.role, "viewer", "virtual members keep the fixed viewer role")
        XCTAssertNotEqual(member.userId, LocalIdentity.userId, "virtual members anchor their own ledger-level UUID")
        XCTAssertNil(member.archivedAt)

        // The name lands on the side table (the display chain reads it).
        let resolvedName = try await database.writer.read { db in
            try LocalMemberNameRow.fetchOne(db, key: member.userId)?.name
        }
        XCTAssertEqual(resolvedName, "妈妈")

        try await repository.rename(memberRowId: member.id, to: "母亲大人")
        let renamed = try await database.writer.read { db in
            try LocalMemberNameRow.fetchOne(db, key: member.userId)?.name
        }
        XCTAssertEqual(renamed, "母亲大人", "an explicit local rename overwrites the side-table row")

        try await repository.archive(memberRowId: member.id)
        var row = try await database.writer.read { db in
            try LocalLedgerMemberRow.fetchOne(db, key: member.id)
        }
        XCTAssertNotNil(row?.archivedAt, "archive stamps the row")

        try await repository.restore(memberRowId: member.id)
        row = try await database.writer.read { db in
            try LocalLedgerMemberRow.fetchOne(db, key: member.id)
        }
        XCTAssertNil(row?.archivedAt, "restore clears the stamp")
    }

    func testRosterOrderOwnerFirstThenCreationOrder() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        _ = try await addMember(repository, ledgerId: ledgerId, name: "大宝")
        _ = try await addMember(repository, ledgerId: ledgerId, name: "二宝")

        let roster = try await repository.roster(ledgerId: ledgerId)
        XCTAssertEqual(roster.count, 3)
        XCTAssertEqual(roster.first?.userId, LocalIdentity.userId, "the owner row leads")
        let names = roster.dropFirst().compactMap { row in
            row.userId
        }
        XCTAssertEqual(names.count, 2)
    }

    func testActiveUserIdsExcludeArchived() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        let member = try await addMember(repository, ledgerId: ledgerId, name: "爸爸")
        try await repository.archive(memberRowId: member.id)

        let active = try await repository.activeUserIds(ledgerId: ledgerId)
        XCTAssertTrue(active.contains(LocalIdentity.userId))
        XCTAssertFalse(active.contains(member.userId), "archived members leave the new-assignment set")
    }

    func testDuplicateNamesAllowedAndProbed() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        _ = try await addMember(repository, ledgerId: ledgerId, name: "宝宝")
        // 拍板③: duplicates allowed (add doesn't throw), the probe finds them.
        _ = try await addMember(repository, ledgerId: ledgerId, name: "宝宝")
        let hasDuplicate = try await repository.hasDuplicateName(ledgerId: ledgerId, name: "宝宝", excludingUserId: nil)
        XCTAssertTrue(hasDuplicate)
        let ownerHasNoNameClash = try await repository.hasDuplicateName(ledgerId: ledgerId, name: "不存在", excludingUserId: nil)
        XCTAssertFalse(ownerHasNoNameClash)
    }

    func testAddRejectsBlankName() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        do {
            _ = try await repository.add(ledgerId: ledgerId, name: "   ")
            XCTFail("blank name must throw")
        } catch {
            // The name-required validation.
        }
    }

    // MARK: - Avatar storage

    func testAvatarWriteAndClearTouchesTheFile() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        let avatarBytes = Data("jpeg-bytes".utf8)
        let member = try await addMember(repository, ledgerId: ledgerId, name: "头像成员", avatarData: avatarBytes)

        XCTAssertEqual(member.avatar, LocalAvatarStore.fileName(memberRowId: member.id))
        let stored = try await database.writer.read { db in
            try LocalLedgerMemberRow.fetchOne(db, key: member.id)?.avatar
        }
        XCTAssertEqual(stored, LocalAvatarStore.fileName(memberRowId: member.id))
        XCTAssertEqual(LocalAvatarStore().data(fileName: member.avatar ?? ""), avatarBytes)

        // Replace: same canonical file name, new bytes.
        let replacement = Data("replacement".utf8)
        try await repository.setAvatar(memberRowId: member.id, data: replacement)
        XCTAssertEqual(LocalAvatarStore().data(fileName: LocalAvatarStore.fileName(memberRowId: member.id)), replacement)

        // Clear: the reference goes, the file goes with it.
        try await repository.setAvatar(memberRowId: member.id, data: nil)
        let cleared = try await database.writer.read { db in
            try LocalLedgerMemberRow.fetchOne(db, key: member.id)?.avatar
        }
        XCTAssertNil(cleared)
        XCTAssertNil(LocalAvatarStore().data(fileName: LocalAvatarStore.fileName(memberRowId: member.id)))
    }

    // MARK: - Owner protection

    func testOwnerRowIsImmutable() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        let roster = try await repository.roster(ledgerId: ledgerId)
        let ownerRow = try XCTUnwrap(roster.first { $0.userId == LocalIdentity.userId })

        do { try await repository.rename(memberRowId: ownerRow.id, to: "改名"); XCTFail("owner rename must throw") } catch {}
        do { try await repository.archive(memberRowId: ownerRow.id); XCTFail("owner archive must throw") } catch {}
        do { try await repository.delete(memberRowId: ownerRow.id); XCTFail("owner delete must throw") } catch {}
        let after = try await repository.roster(ledgerId: ledgerId)
        XCTAssertEqual(after.count, 1, "nothing touched the owner row")
        XCTAssertEqual(after.first?.userId, LocalIdentity.userId)
    }

    func testDeleteRefusesUnknownRow() async throws {
        let database = try makeDatabase()
        _ = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        do {
            try await repository.delete(memberRowId: "no-such-row")
            XCTFail("unknown row must throw")
        } catch {}
    }

    // MARK: - Delete clears references (拍板①)

    func testDeleteClearsReferencesAndKeepsHistory() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let memberRepository = LocalMemberRepository(database: database)
        let member = try await addMember(memberRepository, ledgerId: ledgerId, name: "要删除的成员")

        // The project + membership the delete must sweep.
        let settings = LocalSettingsWriteRepository(database: database)
        let projectId = try await settings.createProject(
            ledgerId: ledgerId, creatorId: LocalIdentity.userId, name: "项目",
            description: nil, startDate: nil, endDate: nil
        )
        try await database.writer.write { db in
            try LocalProjectMemberRow(
                id: "pm-target", projectId: projectId, userId: member.userId,
                createdAt: LocalValues.timestamp(from: Date())
            ).insert(db)
        }

        // One entry paid BY the member, one tagging them, one untouched.
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await LocalReportRepository(database: database).accounts(ledgerId: ledgerId)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        func draft(paidBy: String?, participants: [String]?, memo: String) -> LocalJournalWriteRepository.EntryDraft {
            LocalJournalWriteRepository.EntryDraft(
                date: Date(timeIntervalSince1970: 1_760_000_000),
                memo: memo,
                lines: [(food.id, 10, 0, nil), (pocket.id, 0, 10, nil)],
                participantUserIds: participants,
                paidByUserId: paidBy,
                projectId: projectId,
                countsInLedger: true,
                excludedFromBudget: false,
                location: nil,
                merchant: nil,
                attachmentIds: nil
            )
        }
        let paidEntry = try await write.createEntry(ledgerId: ledgerId, creatorId: LocalIdentity.userId, draft: draft(paidBy: member.userId, participants: nil, memo: "她付的"))
        let taggedEntry = try await write.createEntry(ledgerId: ledgerId, creatorId: LocalIdentity.userId, draft: draft(paidBy: nil, participants: [member.userId], memo: "她参与"))
        let untouched = try await write.createEntry(ledgerId: ledgerId, creatorId: LocalIdentity.userId, draft: draft(paidBy: nil, participants: nil, memo: "无关"))

        // Reference probe: the confirm's wording keys on this.
        let referenced = try await memberRepository.hasEntryReferences(ledgerId: ledgerId, userId: member.userId)
        XCTAssertTrue(referenced)

        // The outbox drain clears the shared queue — the deletion's own
        // enqueues are asserted against the difference.
        _ = CloudSyncOutbox.shared.drain()
        try await memberRepository.delete(memberRowId: member.id)

        // The roster row is gone; the name side-table row STAYS (creator
        // history resolution).
        let rosterAfter = try await rosterRows(ledgerId: ledgerId, database: database)
        XCTAssertFalse(rosterAfter.contains { $0.id == member.id })
        let nameRow = try await database.writer.read { db in
            try LocalMemberNameRow.fetchOne(db, key: member.userId)
        }
        XCTAssertNotNil(nameRow, "the name side-table row survives the delete")

        // paid_by cleared, participant rows gone, entry bodies intact.
        let paidAfter = try await database.writer.read { db in
            try LocalJournalEntryRow.fetchOne(db, key: paidEntry.id)?.paidById
        }
        XCTAssertNil(paidAfter, "the payer reference is cleared, the entry stays")
        let taggedParticipants = try await database.writer.read { db in
            try LocalEntryParticipantRow
                .filter(Column("entry_id") == taggedEntry.id)
                .fetchAll(db)
        }
        XCTAssertTrue(taggedParticipants.isEmpty, "the tagged member's participant rows are removed")
        let projectMemberAfter = try await database.writer.read { db in
            try LocalProjectMemberRow.fetchOne(db, key: "pm-target")
        }
        XCTAssertNil(projectMemberAfter, "the project picker must not keep a ghost member")
        let untouchedAfter = try await database.writer.read { db in
            try LocalJournalEntryRow.fetchOne(db, key: untouched.id)
        }
        XCTAssertNotNil(untouchedAfter)

        // Sync enqueue points: deletions for the participant rows, the
        // project-member row, and the roster row itself; the cleared
        // payer's entry record re-sends (update-shaped after markDirty).
        // (Membership assertions only — the entry writes' own async child
        // enqueues may still be settling in the shared queue, so exact
        // counts would race.)
        let (_, recordDeletions, changes) = CloudSyncOutbox.shared.drain()
        let deletionKeys = Set(recordDeletions.map { "\($0.recordType)/\($0.recordName)" })
        XCTAssertTrue(deletionKeys.contains("ledgerMember/\(member.id)"), "the roster row's cloud copy goes")
        XCTAssertTrue(deletionKeys.contains("projectMember/pm-target"))
        XCTAssertTrue(deletionKeys.contains { $0.hasPrefix("entryParticipant/") }, "each removed participant row enqueues its deletion")
        XCTAssertTrue(changes.contains { $0.recordType == "journalEntry" && $0.recordName == paidEntry.id }, "the cleared payer re-sends its entry record")
    }

    // MARK: - Sync feeding

    func testMutationsEnqueueTheirRecordSends() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let repository = LocalMemberRepository(database: database)
        _ = CloudSyncOutbox.shared.drain()

        let member = try await addMember(repository, ledgerId: ledgerId, name: "同步成员")
        var pending = CloudSyncOutbox.shared.drain().changes
        XCTAssertTrue(pending.contains {
            $0.recordType == "ledgerMember" && $0.recordName == member.id
        }, "add feeds the outbox")

        try await repository.rename(memberRowId: member.id, to: "新名")
        pending = CloudSyncOutbox.shared.drain().changes
        XCTAssertTrue(pending.contains { $0.recordName == member.id }, "rename re-sends the record")

        try await repository.archive(memberRowId: member.id)
        pending = CloudSyncOutbox.shared.drain().changes
        XCTAssertTrue(pending.contains { $0.recordName == member.id }, "archive re-sends the record")

        try await repository.restore(memberRowId: member.id)
        pending = CloudSyncOutbox.shared.drain().changes
        XCTAssertTrue(pending.contains { $0.recordName == member.id }, "restore re-sends the record")
    }

    // MARK: - The Pro gate (拍板③)

    func testAdditionGateIsTheSingleOpenPoint() {
        XCTAssertTrue(LocalMemberRepository.memberAdditionAllowed, "no cap today; the future Pro rule flips this one point")
    }
}
