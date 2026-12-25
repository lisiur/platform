//
//  LocalWriteTests.swift
//  QianlaiTests
//
//  The phase-2 write path (T2.1/T2.4): validation mirrors the server's
//  rules line by line, the entry lifecycle keeps entryNo monotonic and
//  the update keep-rules, the balance adjustment posts a balanced entry
//  against the offset account, the budget settings writes honor the
//  server's guards, and photo receipts stage → claim → prune.
//

import CloudKit
import GRDB
import XCTest
@testable import Qianlai

final class LocalWriteTests: XCTestCase {
    private nonisolated func makeDatabase() throws -> LocalDatabase {
        try LocalDatabase(inMemory: true)
    }

    /// A ledger with the seeded chart + the local identity as its member.
    private nonisolated func makeLedger(
        database: LocalDatabase,
        ownerId: String = "me"
    ) async throws -> String {
        let repository = LocalLedgerRepository(database: database)
        let ledger = try await repository.create(
            name: "测试账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: ownerId
        )
        return ledger.id
    }

    private nonisolated func accounts(ledgerId: String, database: LocalDatabase) async throws -> [BookAccount] {
        try await LocalReportRepository(database: database).accounts(ledgerId: ledgerId)
    }

    private nonisolated func draft(
        debitAccount: String?,
        creditAccount: String?,
        amount: Double,
        memo: String? = nil
    ) -> LocalJournalWriteRepository.EntryDraft {
        LocalJournalWriteRepository.EntryDraft(
            date: Date(timeIntervalSince1970: 1_760_000_000),
            memo: memo,
            lines: [
                (debitAccount, amount, 0, nil),
                (creditAccount, 0, amount, nil),
            ],
            participantUserIds: nil,
            paidByUserId: nil,
            projectId: nil,
            countsInLedger: true,
            excludedFromBudget: false,
            location: nil,
            merchant: nil,
            attachmentIds: nil
        )
    }

    // MARK: - Validation (server mirror)

    func testValidationRejectsUnbalancedEntry() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        // 100 out, 90 back — the server's balance check.
        var unbalanced = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 100)
        unbalanced.lines = [
            (food.id, 100, 0, nil),
            (pocket.id, 0, 90, nil),
        ]
        do {
            _ = try await write.createEntry(ledgerId: ledgerId, creatorId: "me", draft: unbalanced)
            XCTFail("unbalanced entry must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("balanced"))
        }
    }

    func testValidationRejectsForeignParticipantAndPayer() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        var foreign = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        foreign.participantUserIds = ["me", "someone-else"]
        do {
            _ = try await write.createEntry(ledgerId: ledgerId, creatorId: "me", draft: foreign)
            XCTFail("foreign participant must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("members of this ledger"))
        }

        var foreignPayer = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        foreignPayer.paidByUserId = "someone-else"
        do {
            _ = try await write.createEntry(ledgerId: ledgerId, creatorId: "me", draft: foreignPayer)
            XCTFail("foreign payer must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("payer"))
        }
    }

    func testValidationMemoLimitMirrorsSchema() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let longMemo = String(repeating: "记", count: 501)
        do {
            _ = try await write.createEntry(
                ledgerId: ledgerId, creatorId: "me",
                draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10, memo: longMemo)
            )
            XCTFail("501-char memo must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("500"))
        }
    }

    func testValidationArchivedLedgerIsAWriteFloor() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let ledgerRepository = LocalLedgerRepository(database: database)
        try await ledgerRepository.setStatus(ledgerId, status: "archived")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        do {
            _ = try await write.createEntry(
                ledgerId: ledgerId, creatorId: "me",
                draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
            )
            XCTFail("archived ledger must refuse writes")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("archived"))
        }
    }

    // MARK: - Entry lifecycle

    func testEntryNoStaysMonotonicAfterDeletingTheHighest() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        let first = try await write.createEntry(
            ledgerId: ledgerId, creatorId: "me",
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        )
        let second = try await write.createEntry(
            ledgerId: ledgerId, creatorId: "me",
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 20)
        )
        XCTAssertEqual(first.entryNo, 1)
        XCTAssertEqual(second.entryNo, 2)
        // Delete the HIGHEST; the next post must still be 3 (never reused).
        try await write.deleteEntry(ledgerId: ledgerId, entryId: second.id)
        let third = try await write.createEntry(
            ledgerId: ledgerId, creatorId: "me",
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 30)
        )
        XCTAssertEqual(third.entryNo, 3, "entryNo is the ledger counter, not MAX(rows)+1")

        // Update keeps entryNo and the creator.
        var edited = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 30)
        edited.memo = "改过"
        let updated = try await write.updateEntry(
            ledgerId: ledgerId, entryId: third.id, editorId: "me", draft: edited
        )
        XCTAssertEqual(updated.entryNo, 3)
        XCTAssertEqual(updated.createdById, "me")
        XCTAssertEqual(updated.memo, "改过")
        XCTAssertEqual(updated.lines.first?.debit, 30)
    }

    func testOfflineWriteSurvivesReopenAndFeedsReads() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-write-reopen-\(UUID().uuidString).sqlite3")
        let database = try LocalDatabase(fileURL: url)
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let meals = try XCTUnwrap(accounts.first { $0.code == "meals" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        _ = try await write.createEntry(
            ledgerId: ledgerId, creatorId: "me",
            draft: draft(debitAccount: meals.id, creditAccount: pocket.id, amount: 42, memo: "午餐")
        )
        // Reopen (the cold-restart path of AC2.3) and read.
        let reopened = try LocalDatabase(fileURL: url)
        let journal = LocalJournalRepository(database: reopened)
        let filter = LocalJournalFilter(q: "午餐")
        let result = try await journal.entries(
            ledgerId: ledgerId, filter: filter, sort: .dateNewestFirst, limit: 10, offset: 0
        )
        XCTAssertEqual(result.total, 1, "LIKE search finds the Chinese memo (AC2.4)")
        let entry = try XCTUnwrap(result.entries.first)
        XCTAssertEqual(entry.valueCents, 4_200)
        XCTAssertEqual(entry.paidById, "me", "paidBy defaults to the creator like the server")
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Balance adjustment

    func testSetBalancePostsBalancedAdjustmentAgainstOffset() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let reportRepository = LocalReportRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        // Balance 0 → set to 100: delta +100 on an asset = debit target.
        let first = try await write.setBalance(
            ledgerId: ledgerId, accountId: pocket.id,
            balance: 100, date: Date(), memo: "期初", actorId: "me"
        )
        XCTAssertEqual(first.adjusted, true)
        let adjustment = try XCTUnwrap(first.entry)
        XCTAssertEqual(adjustment.valueCents, 0, "asset↔equity nets to zero behavioral value")
        let totals = adjustment.lines.reduce(0) { $0 + Int((($1.debit - $1.credit) * 100).rounded()) }
        XCTAssertEqual(totals, 0, "the adjustment entry is balanced")
        XCTAssertEqual(adjustment.lines.count, 2)
        XCTAssertEqual(adjustment.paidById, "me")

        // As-of sums confirm the pocket now reads 100.
        let trial = try await reportRepository.trialBalance(ledgerId: ledgerId, from: nil, to: nil)
        let pocketRow = try XCTUnwrap(trial.accounts.first { $0.id == pocket.id })
        XCTAssertEqual(pocketRow.balance, 100.0)

        // Setting the SAME balance is a no-op (adjusted: false, no entry).
        let second = try await write.setBalance(
            ledgerId: ledgerId, accountId: pocket.id,
            balance: 100, date: Date(), memo: nil, actorId: "me"
        )
        XCTAssertEqual(second.adjusted, false)
        XCTAssertNil(second.entry)
    }

    // MARK: - Budget settings writes

    func testMonthOverrideRequiresTheYearRow() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        do {
            try await write.setMonthBudget(ledgerId: ledgerId, year: 2026, month: 3, cents: 10_000)
            XCTFail("override without a year row must throw (the server's guard)")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("year"))
        }
        try await write.setYearBudget(ledgerId: ledgerId, year: 2026, cents: 60_000)
        try await write.setMonthBudget(ledgerId: ledgerId, year: 2026, month: 3, cents: 40_000)
        let reportRepository = LocalReportRepository(database: database)
        let settings = try await reportRepository.budgetSettings(ledgerId: ledgerId, year: 2026)
        XCTAssertEqual(settings.cents, 60_000)
        XCTAssertEqual(settings.months, [BudgetMonthOverride(month: 3, cents: 40_000)])
        // Closing the year wipes the pin with it (the cascade).
        try await write.closeYearBudget(ledgerId: ledgerId, year: 2026)
        let cleared = try await reportRepository.budgetSettings(ledgerId: ledgerId, year: 2026)
        XCTAssertNil(cleared.cents)
        XCTAssertTrue(cleared.months.isEmpty)
    }

    func testExcludedCategoriesMustBeExpensesOfThisLedger() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let salary = try XCTUnwrap(accounts.first { $0.code == "salary" })
        do {
            try await write.setExcludedCategories(ledgerId: ledgerId, accountIds: [salary.id])
            XCTFail("income exclusion must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("expense"))
        }
        try await write.setExcludedCategories(ledgerId: ledgerId, accountIds: [food.id, food.id])
        let reportRepository = LocalReportRepository(database: database)
        let settings = try await reportRepository.budgetSettings(ledgerId: ledgerId, year: 2026)
        XCTAssertEqual(settings.excludedAccountIds, [food.id], "deduped like the server")
    }

    func testCategoryBudgetUpsertAndDelete() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        let reportRepository = LocalReportRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        try await write.upsertCategoryBudget(ledgerId: ledgerId, year: 2026, accountId: food.id, cents: 120_000)
        var settings = try await reportRepository.categoryBudgetSettings(ledgerId: ledgerId, year: 2026)
        XCTAssertEqual(settings.categories.map(\.cents), [120_000])
        XCTAssertEqual(settings.carryOver, [], "previous year has no rows")
        // Re-pin (upsert, not a second row).
        try await write.upsertCategoryBudget(ledgerId: ledgerId, year: 2026, accountId: food.id, cents: 90_000)
        settings = try await reportRepository.categoryBudgetSettings(ledgerId: ledgerId, year: 2026)
        XCTAssertEqual(settings.categories.count, 1)
        XCTAssertEqual(settings.categories.first?.cents, 90_000)
        // Next year's prefill reads this year as carry-over.
        try await write.upsertCategoryBudget(ledgerId: ledgerId, year: 2027, accountId: food.id, cents: 95_000)
        let nextYear = try await reportRepository.categoryBudgetSettings(ledgerId: ledgerId, year: 2027)
        XCTAssertEqual(nextYear.carryOver.first?.cents, 90_000)
        try await write.deleteCategoryBudget(ledgerId: ledgerId, year: 2026, accountId: food.id)
        let afterDelete = try await reportRepository.categoryBudgetSettings(ledgerId: ledgerId, year: 2026)
        XCTAssertTrue(afterDelete.categories.isEmpty)
    }

    // MARK: - Account guards

    func testAccountDeleteGuardsMirrorTheServer() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        let journalWrite = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let defaultPocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let salary = try XCTUnwrap(accounts.first { $0.code == "salary" })

        // Builtin block.
        do {
            try await write.deleteAccount(ledgerId: ledgerId, accountId: defaultPocket.id)
            XCTFail("builtin delete must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("Built-in"))
        }
        // Line guard: a seeded non-builtin income account with no lines
        // deletes cleanly (the same rule the server applies).
        try await write.deleteAccount(ledgerId: ledgerId, accountId: salary.id)
        // Create one, post against it, then refuse the delete.
        let created = try await write.createAccount(
            ledgerId: ledgerId, name: "咖啡", type: .expense,
            parentId: nil, icon: "☕️", meta: nil, realAccountId: nil
        )
        let pocket = defaultPocket
        _ = try await journalWrite.createEntry(
            ledgerId: ledgerId, creatorId: "me",
            draft: draft(debitAccount: created.id, creditAccount: pocket.id, amount: 5)
        )
        do {
            try await write.deleteAccount(ledgerId: ledgerId, accountId: created.id)
            XCTFail("delete with lines must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("archive it instead"))
        }
        // Archive then un-archive (the preferred path).
        try await write.setAccountStatus(ledgerId: ledgerId, accountId: created.id, status: "archived")
        let chart = try await self.accounts(ledgerId: ledgerId, database: database)
        XCTAssertEqual(chart.first { $0.id == created.id }?.status, "archived")
    }

    func testReorderRejectsParentMoves() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let meals = try XCTUnwrap(accounts.first { $0.code == "meals" })
        let salary = try XCTUnwrap(accounts.first { $0.code == "salary" })
        // Same parent (nil) reorder is fine.
        try await write.reorderAccounts(ledgerId: ledgerId, items: [
            (salary.id, nil, 70),
            (food.id, nil, 71),
        ])
        // Moving meals to a DIFFERENT parent (root) via reorder is refused
        // (the server rule — reorder never re-parents).
        do {
            try await write.reorderAccounts(ledgerId: ledgerId, items: [
                (meals.id, nil, 0),
            ])
            XCTFail("cross-parent reorder must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("different parent"))
        }
    }

    // MARK: - Attachments (stage → claim → prune)

    func testAttachmentStageClaimPruneRoundtrip() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let store = LocalAttachmentStore(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        // Stage two receipts (the upload-before-save flow).
        let refA = try await store.stage(data: Data("receipt-A".utf8), mimeType: "image/jpeg")
        let refB = try await store.stage(data: Data("receipt-B".utf8), mimeType: "image/png")
        var receiptDraft = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 12)
        receiptDraft.attachmentIds = [refA.id, refB.id]
        let created = try await write.createEntry(ledgerId: ledgerId, creatorId: "me", draft: receiptDraft)
        XCTAssertEqual(created.attachments?.count, 2, "claimed refs ride the entry payload")

        // Bytes are readable back.
        XCTAssertEqual(store.data(for: refA), Data("receipt-A".utf8))

        // Update to keep only refB: refA's row + file go.
        var edit = self.draft(debitAccount: food.id, creditAccount: pocket.id, amount: 12)
        edit.attachmentIds = [refB.id]
        _ = try await write.updateEntry(
            ledgerId: ledgerId, entryId: created.id, editorId: "me", draft: edit
        )
        let kept = try await store.attachments(entryId: created.id)
        XCTAssertEqual(kept.map(\.id), [refB.id])
        XCTAssertNil(store.data(for: refA), "the pruned receipt's file is gone")
        XCTAssertEqual(store.data(for: refB), Data("receipt-B".utf8))

        // Deleting the entry wipes the remaining receipt's file too.
        try await write.deleteEntry(ledgerId: ledgerId, entryId: created.id)
        XCTAssertNil(store.data(for: refB))
    }

    /// The photos-pending count (T4.2's AC3.4): receipts ride the
    /// `pending_sync` flag from stage (write path) until the engine's
    /// asset upload clears it — the quota-exceeded park uses the same
    /// flag, so the status surfaces count exactly what the engine owes.
    func testAttachmentPendingSyncCount() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let store = LocalAttachmentStore(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        let freshCount = try await store.pendingSyncCount()
        XCTAssertEqual(freshCount, 0, "fresh store: nothing owed")

        // Two claimed receipts are two owed uploads.
        let refA = try await store.stage(data: Data("receipt-A".utf8), mimeType: "image/jpeg")
        let refB = try await store.stage(data: Data("receipt-B".utf8), mimeType: "image/png")
        var receiptDraft = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 12)
        receiptDraft.attachmentIds = [refA.id, refB.id]
        _ = try await write.createEntry(ledgerId: ledgerId, creatorId: "me", draft: receiptDraft)
        let stagedCount = try await store.pendingSyncCount()
        XCTAssertEqual(stagedCount, 2, "claimed receipts await the engine's upload")

        // A successful asset upload clears the flag the way the engine
        // does — the count follows.
        try await database.writer.write { db in
            try db.execute(
                sql: "UPDATE qianlai_entry_attachment SET pending_sync = 0 WHERE id = ?",
                arguments: [refA.id]
            )
        }
        let afterUploadCount = try await store.pendingSyncCount()
        XCTAssertEqual(afterUploadCount, 1)
    }

    // MARK: - Projects & real accounts

    func testProjectLifecycleLocal() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        let reportRepository = LocalReportRepository(database: database)
        let projectId = try await write.createProject(
            ledgerId: ledgerId, creatorId: "me", name: "旅行",
            description: nil, startDate: nil, endDate: nil
        )
        var projects = try await reportRepository.projects(ledgerId: ledgerId)
        XCTAssertEqual(projects.count, 1)
        XCTAssertEqual(projects[0].members.map(\.userId), ["me"], "the creator joins as the first member")
        try await write.updateProject(
            ledgerId: ledgerId, projectId: projectId, name: nil, description: nil,
            status: "archived", startDate: nil, endDate: nil
        )
        projects = try await reportRepository.projects(ledgerId: ledgerId)
        XCTAssertEqual(projects[0].status, "archived")
        try await write.deleteProject(ledgerId: ledgerId, projectId: projectId)
        projects = try await reportRepository.projects(ledgerId: ledgerId)
        XCTAssertTrue(projects.isEmpty)
    }

    func testRealAccountLifecycleLocal() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        let reportRepository = LocalReportRepository(database: database)
        let realId = try await write.createRealAccount(
            ownerId: "me", name: "工资卡", type: .asset, icon: "💳", meta: nil
        )
        let (realAccounts, totals) = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertEqual(realAccounts.count, 1)
        XCTAssertEqual(realAccounts[0].name, "工资卡")
        XCTAssertEqual(totals.assets, 0.0)
        try await write.updateRealAccount(id: realId, name: "主卡", status: nil, icon: nil, meta: nil)
        let renamed = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertEqual(renamed.accounts[0].name, "主卡")
        try await write.deleteRealAccount(id: realId)
        let empty = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertTrue(empty.accounts.isEmpty)
    }

    /// Owner-agnostic read side (ISSUE-254 资产跨设备同步后不显示):
    /// a real account stamped by the other device (external owner
    /// literal id) and one stamped by this process's identity BOTH come
    /// back, created_at order preserved, totals unperturbed — the
    /// second-device shape per 《LocalIdentity 测试缝》: external
    /// literal id + the local process identity, no identity reset.
    func testRealAccountsOwnerAgnostic() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalSettingsWriteRepository(database: database)
        let reportRepository = LocalReportRepository(database: database)
        try await write.createRealAccount(
            ownerId: "device-b", name: "招商卡", type: .asset, icon: "💳", meta: nil
        )
        try await write.createRealAccount(
            ownerId: LocalIdentity.userId, name: "工资卡", type: .asset, icon: "💰", meta: nil
        )
        let (realAccounts, totals) = try await reportRepository.realAccounts(ledgerId: ledgerId)
        XCTAssertEqual(realAccounts.count, 2, "both owners' cards are visible")
        XCTAssertEqual(
            Set(realAccounts.map(\.name)), ["招商卡", "工资卡"],
            "the external-owner card is no longer filtered out"
        )
        XCTAssertEqual(totals.assets, 0.0, "totals 口径 unchanged — empty pockets sum to zero")
    }

    /// 分类改名跨设备同步 (ISSUE-141 field report: 分类名修改没有互相同步):
    /// device A renames a seeded category → the row rides a CKRecord →
    /// device B applies it by recordName → B's category carries the new
    /// name. Guards the whole chain (write repo → mapping → fetched
    /// apply) against a regression that drops the `name` field or
    /// mis-keys the upsert.
    func testBookAccountRenameSyncsThroughRecord() async throws {
        // Device A: ledger with the seeded chart; rename one expense category.
        let source = try makeDatabase()
        let ledgerId = try await makeLedger(database: source)
        let write = LocalSettingsWriteRepository(database: source)
        let seeded = try await accounts(ledgerId: ledgerId, database: source)
        let target = try XCTUnwrap(seeded.first { $0.type == .expense })
        try await write.updateAccount(
            ledgerId: ledgerId, accountId: target.id,
            name: "改名后的分类", icon: nil, meta: nil,
            status: nil, realAccountId: nil, linkRealAccount: false
        )

        // The records as the engine would send them: the ledger (parent,
        // FK), the category pre-rename (device B's starting point), then
        // the renamed category (the delta).
        let ledgerRow = try await source.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledgerId)
        }
        let preRenameRow = LocalBookAccountRow(
            id: target.id, ledgerId: ledgerId, name: target.name,
            code: nil, type: target.type.rawValue, sortOrder: 0,
            parentId: nil, status: "active", icon: target.icon,
            flags: "[]", meta: nil, realAccountId: nil,
            createdAt: LocalValues.timestamp(from: Date()), updatedAt: LocalValues.timestamp(from: Date())
        )
        let renamedRow = try await source.writer.read { db in
            try LocalBookAccountRow.fetchOne(db, key: target.id)
        }
        let zoneID = CKRecordZone.ID(zoneName: CloudSyncOutbox.ledgerZone(ledgerId), ownerName: CKCurrentUserDefaultName)
        let ledgerRecord = CloudSyncMapping.encode(try XCTUnwrap(ledgerRow), zoneID: zoneID)
        let preRenameRecord = CloudSyncMapping.encode(preRenameRow, zoneID: zoneID)
        let renamedRecord = CloudSyncMapping.encode(try XCTUnwrap(renamedRow), zoneID: zoneID)

        // Device B: apply parent-first, then the old name, then the rename.
        let other = try makeDatabase()
        try await other.writer.write { db in
            try CloudSyncEngine.applyRecord(ledgerRecord, db: db, tombstones: [])
            try CloudSyncEngine.applyRecord(preRenameRecord, db: db, tombstones: [])
        }
        let before = try await accounts(ledgerId: ledgerId, database: other)
        XCTAssertEqual(before.first { $0.id == target.id }?.name, target.name)
        try await other.writer.write { db in
            try CloudSyncEngine.applyRecord(renamedRecord, db: db, tombstones: [])
        }
        let after = try await accounts(ledgerId: ledgerId, database: other)
        XCTAssertEqual(after.first { $0.id == target.id }?.name, "改名后的分类")
    }

    // MARK: - Wire layer: update-shaped sends for already-synced records
    // (DM review BLOCK: edits of synced records went out tagless, got
    // rejected `serverRecordChanged`, and died silently — the real
    // 分类名不同步 mechanism).

    /// The change-tag registry end-to-end: create → sync (registry gets
    /// the server copy) → rename (write path marks dirty) → the send
    /// shape is the server copy merged with the LOCAL fields (tag
    /// preserved, local values win) → applying that shape on device B
    /// lands the rename.
    func testEditOfSyncedRecordSendsUpdateShapedWithLocalValues() async throws {
        let deviceA = try makeDatabase()
        let ledgerId = try await makeLedger(database: deviceA)
        let write = LocalSettingsWriteRepository(database: deviceA)
        let seeded = try await accounts(ledgerId: ledgerId, database: deviceA)
        let target = try XCTUnwrap(seeded.first { $0.type == .expense })
        let zoneID = CKRecordZone.ID(zoneName: CloudSyncOutbox.ledgerZone(ledgerId), ownerName: CKCurrentUserDefaultName)

        // The server copy as a successful send/fetch would have left it:
        // registry row carries the archived record (production copies
        // bring the real change tag; offline fixtures can't fabricate one
        // — the tag rides inside the archived copy either way), clean.
        let preRenameRow = LocalBookAccountRow(
            id: target.id, ledgerId: ledgerId, name: target.name,
            code: nil, type: target.type.rawValue, sortOrder: 0,
            parentId: nil, status: "active", icon: target.icon,
            flags: "[]", meta: nil, realAccountId: nil,
            createdAt: LocalValues.timestamp(from: Date()), updatedAt: LocalValues.timestamp(from: Date())
        )
        let serverCopy = CloudSyncMapping.encode(preRenameRow, zoneID: zoneID)
        try await deviceA.writer.write { db in
            try SyncedRecord.mark(
                recordName: target.id, recordType: CloudSyncMapping.RecordType.bookAccount,
                serverRecord: LocalSyncedRecordRow.archive(serverCopy), db: db
            )
        }

        // Device A renames the category — the write path must mark the
        // row dirty (the crash-before-persist heal) while the server copy
        // survives untouched.
        try await write.updateAccount(
            ledgerId: ledgerId, accountId: target.id,
            name: "云端改名", icon: nil, meta: nil,
            status: nil, realAccountId: nil, linkRealAccount: false
        )
        let registryEntry = try await deviceA.writer.read { db in
            try SyncedRecord.entry(db, recordName: target.id)
        }
        XCTAssertEqual(registryEntry?.dirty, true)
        XCTAssertEqual(registryEntry?.unarchivedServerRecord()?.recordID, serverCopy.recordID)
        // …and the startup full re-enqueue does NOT skip it anymore.
        let clean = try await deviceA.writer.read { db in try SyncedRecord.cleanNames(db) }
        XCTAssertFalse(clean.contains(target.id))

        // The wire shape: provider = fresh local row merged onto the
        // server-born copy — the copy's identity (and its change tag, in
        // production) rides through, the LOCAL field values win.
        let renamedRow = try await deviceA.writer.read { db in
            try LocalBookAccountRow.fetchOne(db, key: target.id)
        }
        let fresh = CloudSyncMapping.encode(try XCTUnwrap(renamedRow), zoneID: zoneID)
        let outbound = CloudSyncEngine.mergingLocalFields(
            fresh: fresh, onto: try XCTUnwrap(registryEntry?.unarchivedServerRecord())
        )
        XCTAssertEqual(outbound.recordID, serverCopy.recordID)
        XCTAssertEqual(outbound["name"] as? String, "云端改名")

        // Device B applies the update → the rename lands.
        let deviceB = try makeDatabase()
        let ledgerRow = try await deviceA.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledgerId)
        }
        let ledgerRecord = CloudSyncMapping.encode(try XCTUnwrap(ledgerRow), zoneID: zoneID)
        try await deviceB.writer.write { db in
            try CloudSyncEngine.applyRecord(ledgerRecord, db: db, tombstones: [])
            try CloudSyncEngine.applyRecord(
                CloudSyncMapping.encode(preRenameRow, zoneID: zoneID), db: db, tombstones: []
            )
            try CloudSyncEngine.applyRecord(outbound, db: db, tombstones: [])
        }
        let after = try await accounts(ledgerId: ledgerId, database: deviceB)
        XCTAssertEqual(after.first { $0.id == target.id }?.name, "云端改名")
    }

    /// A tagless fresh record still goes out insert-shaped (no server copy
    /// in the registry) — the shape CloudKit accepts for a NEW recordName.
    func testNeverSyncedRecordStaysInsertShaped() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let seeded = try await accounts(ledgerId: ledgerId, database: database)
        let fresh = try XCTUnwrap(seeded.first { $0.type == .expense })
        let zoneID = CKRecordZone.ID(zoneName: CloudSyncOutbox.ledgerZone(ledgerId), ownerName: CKCurrentUserDefaultName)
        let entry = try await database.writer.read { db in
            try SyncedRecord.entry(db, recordName: fresh.id)
        }
        XCTAssertNil(entry?.unarchivedServerRecord())
    }

    /// The fetch's registry write refreshes the archived server copy and
    /// clears the dirty flag (the convergence point after a healed send).
    func testFetchMarkRefreshesTagAndClearsDirty() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let seeded = try await accounts(ledgerId: ledgerId, database: database)
        let target = try XCTUnwrap(seeded.first { $0.type == .expense })
        let zoneID = CKRecordZone.ID(zoneName: CloudSyncOutbox.ledgerZone(ledgerId), ownerName: CKCurrentUserDefaultName)
        let stale = CloudSyncMapping.encode(
            LocalBookAccountRow(
                id: target.id, ledgerId: ledgerId, name: "旧名", code: nil,
                type: target.type.rawValue, sortOrder: 0, parentId: nil,
                status: "active", icon: nil, flags: "[]", meta: nil,
                realAccountId: nil,
                createdAt: LocalValues.timestamp(from: Date()),
                updatedAt: LocalValues.timestamp(from: Date())
            ),
            zoneID: zoneID
        )
        try await database.writer.write { db in
            try SyncedRecord.markDirty(recordName: target.id, db: db)
        }
        let refreshed = CloudSyncMapping.encode(
            LocalBookAccountRow(
                id: target.id, ledgerId: ledgerId, name: "服务端名", code: nil,
                type: target.type.rawValue, sortOrder: 0, parentId: nil,
                status: "active", icon: nil, flags: "[]", meta: nil,
                realAccountId: nil,
                createdAt: LocalValues.timestamp(from: Date()),
                updatedAt: LocalValues.timestamp(from: Date())
            ),
            zoneID: zoneID
        )
        try await database.writer.write { db in
            try SyncedRecord.mark(
                recordName: target.id, recordType: CloudSyncMapping.RecordType.bookAccount,
                serverRecord: LocalSyncedRecordRow.archive(refreshed), db: db
            )
        }
        let entry = try await database.writer.read { db in
            try SyncedRecord.entry(db, recordName: target.id)
        }
        XCTAssertEqual(entry?.dirty, false)
        XCTAssertEqual(entry?.unarchivedServerRecord()?["name"] as? String, "服务端名")
    }

    /// The send's registry write archives the new server tag AND settles
    /// the dirty flag (send success is the convergence point — D-141-1):
    /// the row lands clean, so the startup full re-enqueue skips it
    /// instead of re-sending what the server already has.
    func testSentMarkClearsDirtyAndSkipsStartupResend() async throws {
        let database = try makeDatabase()
        let write = LocalSettingsWriteRepository(database: database)
        let ledgerId = try await makeLedger(database: database)
        let seeded = try await accounts(ledgerId: ledgerId, database: database)
        let target = try XCTUnwrap(seeded.first { $0.type == .expense })
        let zoneID = CKRecordZone.ID(zoneName: CloudSyncOutbox.ledgerZone(ledgerId), ownerName: CKCurrentUserDefaultName)

        // The server copy as a prior send/fetch left it, then the local
        // edit: the row goes dirty (the crash-before-persist heal).
        let preEditRow = LocalBookAccountRow(
            id: target.id, ledgerId: ledgerId, name: target.name,
            code: nil, type: target.type.rawValue, sortOrder: 0,
            parentId: nil, status: "active", icon: target.icon,
            flags: "[]", meta: nil, realAccountId: nil,
            createdAt: LocalValues.timestamp(from: Date()), updatedAt: LocalValues.timestamp(from: Date())
        )
        let serverCopy = CloudSyncMapping.encode(preEditRow, zoneID: zoneID)
        try await database.writer.write { db in
            try SyncedRecord.mark(
                recordName: target.id, recordType: CloudSyncMapping.RecordType.bookAccount,
                serverRecord: LocalSyncedRecordRow.archive(serverCopy), db: db
            )
        }
        try await write.updateAccount(
            ledgerId: ledgerId, accountId: target.id,
            name: "发送中的改名", icon: nil, meta: nil,
            status: nil, realAccountId: nil, linkRealAccount: false
        )
        let dirtyEntry = try await database.writer.read { db in
            try SyncedRecord.entry(db, recordName: target.id)
        }
        XCTAssertEqual(dirtyEntry?.dirty, true)
        let cleanBefore = try await database.writer.read { db in try SyncedRecord.cleanNames(db) }
        XCTAssertFalse(cleanBefore.contains(target.id))

        // The send completes: the saved record (server-born identity +
        // local values, the wire shape) comes back carrying its new tag —
        // markSent archives it and settles the flag here.
        let renamedRow = try await database.writer.read { db in
            try LocalBookAccountRow.fetchOne(db, key: target.id)
        }
        let sent = CloudSyncEngine.mergingLocalFields(
            fresh: CloudSyncMapping.encode(try XCTUnwrap(renamedRow), zoneID: zoneID),
            onto: try XCTUnwrap(dirtyEntry?.unarchivedServerRecord())
        )
        try await database.writer.write { db in
            try SyncedRecord.markSent(
                recordName: target.id, recordType: CloudSyncMapping.RecordType.bookAccount,
                serverRecord: LocalSyncedRecordRow.archive(sent), db: db
            )
        }
        let entry = try await database.writer.read { db in
            try SyncedRecord.entry(db, recordName: target.id)
        }
        XCTAssertEqual(entry?.dirty, false)
        XCTAssertEqual(entry?.unarchivedServerRecord()?["name"] as? String, "发送中的改名")
        // …and the startup full re-enqueue now skips the converged row.
        let clean = try await database.writer.read { db in try SyncedRecord.cleanNames(db) }
        XCTAssertTrue(clean.contains(target.id))
    }

    // MARK: - Edit-sync orphan fix (ISSUE-167): the update path's
    // replaced children leave the cloud too

    /// ISSUE-235's engine-isolation tripwire: the test host must NOT have
    /// activated the sync engine. The activation gating (QianlaiApp's
    /// `.task` / the macOS cold-start path both key off
    /// `isRunningTests`) keeps `syncEngine` nil, so `tick()`'s
    /// first-line guard turns the engine into a no-op and the suites'
    /// explicit drains are the ONLY consumers of the shared outbox.
    /// Replaces the old MainActorGate (ISSUE-176): the gate could only
    /// block main-actor competitors and its 30s actor-wait was itself a
    /// new failure surface under a congested main actor. If this
    /// assertion rings, someone removed the activation gating and the
    /// engine races every outbox assertion again — fix the gate, not
    /// the assertion. Zero runtime cost.
    private nonisolated func assertEngineInactive() async {
        await MainActor.run {
            XCTAssertFalse(
                CloudSyncEngine.shared.engineActive,
                "测试宿主引擎必须未激活——激活门控失效会让引擎 tick 与 outbox 断言竞争"
            )
        }
    }

    /// The write path's child saves ride a detached async task (the
    /// re-select in `enqueueEntryRecords`) — poll-drain until the batch
    /// settles, accumulating across drains. `seed` pre-loads that
    /// accumulation with changes an earlier drain already consumed (any
    /// drain empties the shared outbox the moment it runs, so changes
    /// seen by an earlier drain would otherwise be invisible here).
    @discardableResult
    private nonisolated func drainOutboxUntilSettled(
        expecting done: @escaping (_ deletions: [CloudSyncPendingChange], _ changes: [CloudSyncPendingChange]) -> Bool,
        timeout: TimeInterval = 2,
        seed changes: [CloudSyncPendingChange] = []
    ) async -> (deletions: [CloudSyncPendingChange], changes: [CloudSyncPendingChange]) {
        var deletions: [CloudSyncPendingChange] = []
        var changes = changes
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            let drained = CloudSyncOutbox.shared.drain()
            deletions += drained.recordDeletions
            changes += drained.changes
            if done(deletions, changes) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return (deletions, changes)
    }

    /// ISSUE-167's fix (AC1): editing 123 → 122 queues the REPLACED
    /// children's cloud deletions (the bug: only the new children were
    /// re-sent, so every other device kept applying the old 123 line —
    /// 245). The outbox ends up holding exactly the replaced ids'
    /// deletions plus the new children's saves; a validation-failing edit
    /// queues nothing and registers no sweep authority.
    nonisolated func testUpdateQueuesReplacedChildDeletionsAndFailingEditQueuesNothing() async throws {
        // Engine-isolation tripwire (ISSUE-235): fails loudly if the
        // activation gating broke — the engine would drain the outbox
        // under this test's assertions again.
        await assertEngineInactive()
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        // Purge in-flight residue left by earlier tests (their detached
        // re-selects can land late): two consecutive empty drains count
        // as clean, 50ms apart, capped at 3 rounds — past the cap this
        // proceeds anyway; the zone-filtered assertions below absorb
        // whatever is left.
        var consecutiveEmpty = 0
        for _ in 0..<3 {
            let drained = CloudSyncOutbox.shared.drain()
            consecutiveEmpty = drained.zoneDeletions.isEmpty
                && drained.recordDeletions.isEmpty
                && drained.changes.isEmpty
                ? consecutiveEmpty + 1 : 0
            if consecutiveEmpty >= 2 { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        var original = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 123)
        original.participantUserIds = ["me"]
        let created = try await write.createEntry(ledgerId: ledgerId, creatorId: "me", draft: original)
        // The create's own enqueues are not this test's subject — let
        // them settle: entry + 2 lines + 1 participant. The result is
        // not discarded: the create phase MUST settle, otherwise every
        // assertion below races a half-delivered write.
        let createdSettled = await drainOutboxUntilSettled { _, changes in changes.count >= 4 }
        XCTAssertGreaterThanOrEqual(
            createdSettled.changes.count, 4,
            "the create phase must settle — entry + 2 lines + 1 participant observed"
        )

        let oldLineIds = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM qianlai_journal_line WHERE entry_id = ?", arguments: [created.id])
        }
        let oldParticipantIds = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM qianlai_journal_entry_participant WHERE entry_id = ?", arguments: [created.id])
        }
        XCTAssertEqual(oldLineIds.count, 2)
        XCTAssertEqual(oldParticipantIds.count, 1)

        // 123 → 122: full replacement of both children sets.
        var edited = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 122)
        edited.participantUserIds = ["me"]
        _ = try await write.updateEntry(ledgerId: ledgerId, entryId: created.id, editorId: "me", draft: edited)

        // The replaced children's deletions queue synchronously, into the
        // entry's zone, on the same channel deleteEntry uses. The exact
        // set is asserted on THIS ledger's zone only: the singleton may
        // carry residue from other tests' zones, and this ledger's
        // assertion stays full-strength.
        let immediate = CloudSyncOutbox.shared.drain()
        let ledgerDeletions = immediate.recordDeletions.filter {
            $0.zoneName == CloudSyncOutbox.ledgerZone(ledgerId)
        }
        XCTAssertEqual(
            Set(ledgerDeletions.map(\.recordName)),
            Set(oldLineIds + oldParticipantIds),
            "every replaced child queues a cloud deletion — no orphans left behind"
        )
        let newLineIds = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM qianlai_journal_line WHERE entry_id = ?", arguments: [created.id])
        }
        let newParticipantIds = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM qianlai_journal_entry_participant WHERE entry_id = ?", arguments: [created.id])
        }
        XCTAssertTrue(Set(newLineIds).isDisjoint(with: oldLineIds), "replacement mints fresh child ids")
        // The new children's saves ride the async re-select task — which
        // races the immediate drain above and may already have been
        // consumed by it (any drain empties the singleton the moment it
        // runs). Seed the settle loop with what that drain saw, then
        // poll for whatever lands later.
        let settled = await drainOutboxUntilSettled(
            expecting: { _, changes in
                Set(changes.map(\.recordName)).isSuperset(of: Set(newLineIds + newParticipantIds))
            },
            seed: immediate.changes
        )
        XCTAssertTrue(
            Set(settled.changes.map(\.recordName)).isSuperset(of: Set(newLineIds + newParticipantIds)),
            "missing saves after settle: \(Set(newLineIds + newParticipantIds).subtracting(Set(settled.changes.map(\.recordName))).sorted())"
        )
        // The replaced children's deletions were consumed by the
        // immediate drain above — the settle window must observe no NEW
        // deletion for THIS ledger's zone. The check lives on the
        // accumulated result, zone-scoped, not in the settle's done:
        // other tests' zones can still shed residue into the shared
        // singleton, and a cross-zone deletion used to strand the done
        // (deletions only ever accumulate) into burning the full 2s
        // budget instead of surfacing a meaningful failure.
        let lateZoneDeletions = settled.deletions.filter { $0.zoneName == CloudSyncOutbox.ledgerZone(ledgerId) }
        XCTAssertTrue(
            lateZoneDeletions.isEmpty,
            "no deletions may queue for this ledger's zone during settle — saw: \(lateZoneDeletions.map(\.recordName).sorted())"
        )
        // Local truth: one set of children, the amount unique at 122.
        let assembled = try await write.entry(id: created.id, ledgerId: ledgerId)
        XCTAssertEqual(assembled.lines.count, 2)
        XCTAssertEqual(assembled.valueCents, 12_200, "123 → 122: the entry's amount is unique")
        // The edit anchored this device as the entry's sweep baseline.
        let pending = try await database.writer.read { db in
            try SweepAuthority.pendingEntryIds(db)
        }
        XCTAssertEqual(pending, [created.id], "the edit registered the sweep authority")

        // The validation-failing edit: throws BEFORE any collection, so
        // nothing queues and the registration stays untouched.
        var broken = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        broken.lines = [(food.id, 10, 0, nil), (pocket.id, 0, 9, nil)]
        do {
            _ = try await write.updateEntry(ledgerId: ledgerId, entryId: created.id, editorId: "me", draft: broken)
            XCTFail("an unbalanced edit must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("balanced"))
        }
        let afterFailure = CloudSyncOutbox.shared.drain()
        XCTAssertTrue(
            afterFailure.recordDeletions.filter { $0.zoneName == CloudSyncOutbox.ledgerZone(ledgerId) }.isEmpty,
            "a failing edit queues nothing in this ledger's zone"
        )
        let pendingAfter = try await database.writer.read { db in
            try SweepAuthority.pendingEntryIds(db)
        }
        XCTAssertEqual(pendingAfter, [created.id], "a failing edit registers nothing")
    }

    /// ISSUE-167's fix (AC3): a pruned receipt's cloud copy deletes with
    /// the row — the store itself stays sync-agnostic (it only hands the
    /// removed ids back), the CALLER queues the deletions. `attachmentIds:
    /// nil` keeps the stored receipts and queues no attachment deletions.
    nonisolated func testPrunedReceiptQueuesAttachmentDeletion() async throws {
        // Engine-isolation tripwire (ISSUE-235): fails loudly if the
        // activation gating broke — the engine would drain the outbox
        // under this test's assertions again.
        await assertEngineInactive()
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let store = LocalAttachmentStore(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        _ = CloudSyncOutbox.shared.drain()

        let refA = try await store.stage(data: Data("receipt-A".utf8), mimeType: "image/jpeg")
        let refB = try await store.stage(data: Data("receipt-B".utf8), mimeType: "image/png")
        var receiptDraft = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 12)
        receiptDraft.attachmentIds = [refA.id, refB.id]
        let created = try await write.createEntry(ledgerId: ledgerId, creatorId: "me", draft: receiptDraft)
        _ = await drainOutboxUntilSettled { deletions, changes in
            deletions.isEmpty && Set(changes.map(\.recordName)).isSuperset(of: [refA.id, refB.id])
        }

        // Update keeping only refB: its row + file go, its cloud copy
        // queues for deletion (alongside the full line replacement's
        // deletions — the update always rebuilds the children).
        var edit = self.draft(debitAccount: food.id, creditAccount: pocket.id, amount: 12)
        edit.attachmentIds = [refB.id]
        _ = try await write.updateEntry(ledgerId: ledgerId, entryId: created.id, editorId: "me", draft: edit)
        let immediate = CloudSyncOutbox.shared.drain()
        let attachmentDeletions = immediate.recordDeletions.filter {
            $0.recordType == CloudSyncMapping.RecordType.attachment
        }
        XCTAssertEqual(attachmentDeletions.map(\.recordName), [refA.id], "the pruned receipt queues an attachment deletion")
        XCTAssertTrue(
            immediate.recordDeletions.contains {
                $0.recordType == CloudSyncMapping.RecordType.journalLine
            },
            "the full line replacement queues its deletions on the same channel"
        )
        // The store's own behavior is unchanged: row gone, file gone.
        let kept = try await store.attachments(entryId: created.id)
        XCTAssertEqual(kept.map(\.id), [refB.id])
        XCTAssertNil(store.data(for: refA), "the pruned receipt's file is gone")

        // An edit without `attachmentIds` keeps the stored receipts —
        // no attachment deletions queue (the line/participant deletions
        // of the replacement do; this edit changes nothing else).
        var keepReceipts = self.draft(debitAccount: food.id, creditAccount: pocket.id, amount: 12)
        keepReceipts.attachmentIds = nil
        _ = try await write.updateEntry(ledgerId: ledgerId, entryId: created.id, editorId: "me", draft: keepReceipts)
        let second = CloudSyncOutbox.shared.drain()
        XCTAssertTrue(
            second.recordDeletions.filter { $0.recordType == CloudSyncMapping.RecordType.attachment }.isEmpty,
            "attachmentIds nil keeps receipts — no attachment deletions"
        )
        let keptAfterKeep = try await store.attachments(entryId: created.id)
        XCTAssertEqual(keptAfterKeep.map(\.id), [refB.id])
    }

    // MARK: - Second-device writes (the 分摊 0.00 fix: 谁写账谁在册)

    /// The ledger member roster's user ids (what the roster checks and
    /// the member-share aggregation both read).
    private nonisolated func memberUserIds(
        ledgerId: String, database: LocalDatabase
    ) async throws -> Set<String> {
        try await database.writer.read { db in
            Set(try String.fetchAll(
                db, sql: "SELECT user_id FROM qianlai_ledger_member WHERE ledger_id = ?",
                arguments: [ledgerId]
            ))
        }
    }

    /// The entry's ledger-member share against a roster — the figure the
    /// 分摊 caption and the member-share stats both key off.
    private nonisolated func memberShareCents(
        _ entry: JournalEntry, roster: Set<String>
    ) -> Int {
        LocalAggregation.memberSharesCents(
            lines: entry.lines,
            participantUserIds: (entry.participants ?? []).map(\.userId),
            paidById: entry.paidById,
            memberUserIds: roster
        )
    }

    /// Writes a pre-fix 存量 entry straight into the store: the rows the
    /// fallback-payer path produced before the roster ever held the
    /// payer's identity. This is the shape the mac 记一笔 report showed —
    /// 分摊 0.00, stats missing the entry.
    private nonisolated func seedLegacyEntry(
        database: LocalDatabase,
        ledgerId: String,
        foodId: String,
        pocketId: String,
        entryNo: Int,
        amountCents: Int,
        creatorId: String,
        payerId: String?,
        now: Date = Date(timeIntervalSince1970: 1_760_000_000)
    ) async throws -> String {
        let entryId = "legacy-\(entryNo)"
        try await database.writer.write { db in
            try LocalJournalEntryRow(
                id: entryId,
                ledgerId: ledgerId,
                entryNo: entryNo,
                date: LocalValues.timestamp(from: now),
                dateDayKey: LocalAggregation.localDayKey(now, tzOffsetMinutes: AppDates.localTzOffsetMinutes),
                memo: nil,
                status: "posted",
                countsInLedger: true,
                guestCreated: false,
                excludedFromBudget: false,
                createdById: creatorId,
                paidById: payerId,
                projectId: nil,
                address: nil,
                addressName: nil,
                latitude: nil,
                longitude: nil,
                merchant: nil,
                createdAt: LocalValues.timestamp(from: now)
            ).insert(db)
            try LocalJournalLineRow(
                id: UUID().uuidString, entryId: entryId, accountId: foodId,
                debitCents: amountCents, creditCents: 0, memo: nil
            ).insert(db)
            try LocalJournalLineRow(
                id: UUID().uuidString, entryId: entryId, accountId: pocketId,
                debitCents: 0, creditCents: amountCents, memo: nil
            ).insert(db)
            // The monotonic counter advance: the write path and the sync
            // apply both maintain it — a hand-seeded row must too, or the
            // next createEntry collides on UNIQUE (ledger_id, entry_no).
            try db.execute(
                sql: "UPDATE qianlai_ledger SET last_entry_no = MAX(last_entry_no, ?) WHERE id = ?",
                arguments: [entryNo, ledgerId]
            )
        }
        return entryId
    }

    /// `LocalLedgerRepository.ensureMember`'s three faces: absent inserts
    /// (role "member", dirty-registered), present skips, and the schema's
    /// UNIQUE (ledger_id, user_id) rejects a direct duplicate — the
    /// backstop the existence check leans on.
    func testEnsureMemberSeedsAbsentSkipsPresentAndUniqueBackstops() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database, ownerId: "device-a")

        let seededId: String? = try await database.writer.write { db in
            try LocalLedgerRepository.ensureMember(ledgerId: ledgerId, userId: "device-b", db: db)
        }
        let id = try XCTUnwrap(seededId, "an absent membership inserts a row")
        let seeded = try await database.writer.read { db in
            try LocalLedgerMemberRow.fetchOne(db, key: id)
        }
        XCTAssertEqual(seeded?.role, "member", "\"owner\" stays the creation row's role")
        XCTAssertEqual(seeded?.ledgerId, ledgerId)
        XCTAssertEqual(seeded?.userId, "device-b")
        // The insert registered dirty in the same transaction (the
        // crash-before-persist heal re-sends it if the send never runs).
        let clean = try await database.writer.read { db in try SyncedRecord.cleanNames(db) }
        XCTAssertFalse(clean.contains(id))

        let again: String? = try await database.writer.write { db in
            try LocalLedgerRepository.ensureMember(ledgerId: ledgerId, userId: "device-b", db: db)
        }
        XCTAssertNil(again, "an existing membership seeds nothing")
        let pairCount = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM qianlai_ledger_member WHERE ledger_id = ? AND user_id = ?",
                arguments: [ledgerId, "device-b"]
            )
        }
        XCTAssertEqual(pairCount, 1)

        do {
            try await database.writer.write { db in
                try LocalLedgerMemberRow(
                    id: UUID().uuidString, ledgerId: ledgerId, userId: "device-b",
                    role: "member", createdAt: LocalValues.timestamp(from: Date())
                ).insert(db)
            }
            XCTFail("UNIQUE (ledger_id, user_id) must reject the duplicate row")
        } catch is DatabaseError {
            // Expected: the schema's last-line backstop rejected the insert.
        }
    }

    // MARK: - Archived members & the active-roster rule (ISSUE-639)

    /// The archived-member fixtures: a ledger owned by the host identity
    /// (the app shape — no reset per《LocalIdentity测试缝》) plus one
    /// virtual member, later archived.
    private nonisolated func makeArchivedMemberFixture(
        database: LocalDatabase
    ) async throws -> (ledgerId: String, memberRowId: String, memberUserId: String) {
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "归档成员账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: LocalIdentity.userId
        )
        let members = LocalMemberRepository(database: database)
        let member = try await members.add(ledgerId: ledger.id, name: "归档目标")
        try await members.archive(memberRowId: member.id)
        return (ledger.id, member.id, member.userId)
    }

    func testArchivedMemberRejectedAsNewAssignment() async throws {
        let database = try makeDatabase()
        let fixture = try await makeArchivedMemberFixture(database: database)
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: fixture.ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        var tagged = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        tagged.participantUserIds = [fixture.memberUserId]
        do {
            _ = try await write.createEntry(ledgerId: fixture.ledgerId, creatorId: LocalIdentity.userId, draft: tagged)
            XCTFail("an archived member cannot be tagged on a NEW entry")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("members of this ledger"))
        }

        var paid = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        paid.paidByUserId = fixture.memberUserId
        do {
            _ = try await write.createEntry(ledgerId: fixture.ledgerId, creatorId: LocalIdentity.userId, draft: paid)
            XCTFail("an archived member cannot pay a NEW entry")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("payer"))
        }
    }

    func testStoredParticipantEchoKeepsArchivedHistoryEditable() async throws {
        let database = try makeDatabase()
        // The member must be ACTIVE at write time (only new assignments
        // exclude archived), so build the ledger fresh and archive after.
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "回声账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: LocalIdentity.userId
        )
        let members = LocalMemberRepository(database: database)
        let member = try await members.add(ledgerId: ledger.id, name: "历史成员")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledger.id, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        var tagged = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        tagged.participantUserIds = [member.userId]
        let entry = try await write.createEntry(ledgerId: ledger.id, creatorId: LocalIdentity.userId, draft: tagged)

        // Archive, then edit the entry echoing the SAME participant set
        // back — the stored-echo exemption keeps the history intact and
        // the edit passes.
        try await members.archive(memberRowId: member.id)
        var echo = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 12)
        echo.participantUserIds = [member.userId]
        let updated = try await write.updateEntry(
            ledgerId: ledger.id, entryId: entry.id, editorId: LocalIdentity.userId, draft: echo
        )
        XCTAssertEqual(updated.participants?.map(\.userId), [member.userId], "the archived reference survives the edit")

        // A DIFFERENT assignment — re-tagging the archived member onto an
        // entry without them — is a new assignment and must throw.
        var reassign = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        reassign.participantUserIds = [member.userId]
        let freshEntry = try await write.createEntry(
            ledgerId: ledger.id, creatorId: LocalIdentity.userId,
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        )
        do {
            _ = try await write.updateEntry(
                ledgerId: ledger.id, entryId: freshEntry.id, editorId: LocalIdentity.userId, draft: reassign
            )
            XCTFail("re-tagging an archived member is a new assignment — refused")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("members of this ledger"))
        }
    }

    func testPayerStoredEchoRegressionHoldsForArchivedMembers() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "付款回声账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: LocalIdentity.userId
        )
        let members = LocalMemberRepository(database: database)
        let member = try await members.add(ledgerId: ledger.id, name: "付款人")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledger.id, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })

        var paid = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 10)
        paid.paidByUserId = member.userId
        let entry = try await write.createEntry(ledgerId: ledger.id, creatorId: LocalIdentity.userId, draft: paid)

        try await members.archive(memberRowId: member.id)
        // Echo the stored payer back: kept WITHOUT the roster check.
        var echo = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 11)
        echo.paidByUserId = member.userId
        let updated = try await write.updateEntry(
            ledgerId: ledger.id, entryId: entry.id, editorId: LocalIdentity.userId, draft: echo
        )
        XCTAssertEqual(updated.paidById, member.userId)
    }

    /// The report's exact scenario, L1: the ledger was created on another
    /// device (the roster holds that device alone), THIS device writes its
    /// first entry — the seed joins the roster with the write, the entry
    /// counts in full for the member share, and no 分摊 caption appears.
    /// The second write (explicit "我" payer, the quick-entry picker's
    /// seed) rides the already-present membership and seeds nothing.
    func testSecondDeviceFirstWriteJoinsRosterAndCountsInFull() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database, ownerId: "device-a")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let me = LocalIdentity.userId

        // First write: untagged, payer falls back to the creator — the
        // entry shape the report showed as 分摊 0.00.
        let entry = try await write.createEntry(
            ledgerId: ledgerId, creatorId: me,
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 100)
        )
        let roster = try await memberUserIds(ledgerId: ledgerId, database: database)
        XCTAssertEqual(roster, ["device-a", me], "the writing device joined the roster")
        let assembled = try await write.entry(id: entry.id, ledgerId: ledgerId)
        XCTAssertEqual(assembled.valueCents, 10_000)
        let memberShare = memberShareCents(assembled, roster: roster)
        XCTAssertEqual(memberShare, 10_000, "the second device's own entry counts in full")
        XCTAssertFalse(
            assembled.shareLeavesHeadline(memberShare),
            "no 分摊 caption on an untagged second-device entry"
        )

        // The picker path: an explicit payer (this device's identity) on
        // the foreign-owned ledger — threw before the fix, passes now.
        var explicit = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 30)
        explicit.paidByUserId = me
        let second = try await write.createEntry(
            ledgerId: ledgerId, creatorId: me, draft: explicit
        )
        let rosterAfterSecondWrite = try await memberUserIds(ledgerId: ledgerId, database: database)
        XCTAssertEqual(rosterAfterSecondWrite, roster)
        let rowCount = try await database.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM qianlai_ledger_member WHERE ledger_id = ?",
                arguments: [ledgerId]
            )
        }
        XCTAssertEqual(rowCount, 2, "the second write seeded nothing — no duplicate rows")
        XCTAssertEqual(memberShareCents(second, roster: roster), 3_000)
    }

    /// The seed's send rides the outbox exactly once: the first write
    /// queues the member row's save (same zone as the entry's records),
    /// a second write — membership already present — queues no member
    /// send at all.
    nonisolated func testSeededMemberRowRidesTheOutboxOnce() async throws {
        // Engine-isolation tripwire (ISSUE-235): fails loudly if the
        // activation gating broke — the engine would drain the outbox
        // under this test's assertions again.
        await assertEngineInactive()
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database, ownerId: "device-a")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        _ = CloudSyncOutbox.shared.drain()

        _ = try await write.createEntry(
            ledgerId: ledgerId, creatorId: LocalIdentity.userId,
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 100)
        )
        let settled = await drainOutboxUntilSettled { _, changes in
            changes.contains { $0.recordType == CloudSyncMapping.RecordType.ledgerMember }
        }
        let memberChanges = settled.changes.filter {
            $0.recordType == CloudSyncMapping.RecordType.ledgerMember
        }
        XCTAssertEqual(memberChanges.count, 1, "exactly one member-row send for the seed")
        XCTAssertEqual(memberChanges.first?.zoneName, CloudSyncOutbox.ledgerZone(ledgerId))
        let seededRows = try await database.writer.read { db in
            try LocalLedgerMemberRow
                .filter(Column("ledger_id") == ledgerId)
                .filter(Column("user_id") == LocalIdentity.userId)
                .fetchAll(db)
        }
        let seededId = try XCTUnwrap(seededRows.first?.id)
        XCTAssertEqual(memberChanges.first?.recordName, seededId)

        _ = try await write.createEntry(
            ledgerId: ledgerId, creatorId: LocalIdentity.userId,
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 50)
        )
        let after = await drainOutboxUntilSettled { _, changes in changes.count >= 3 }
        XCTAssertFalse(
            after.changes.contains { $0.recordType == CloudSyncMapping.RecordType.ledgerMember },
            "the second write's seed is a no-op — no member-row resend"
        )
    }

    /// The update path's payer branches mirror the server's
    /// `paidByIdUpdate` ternary on a 存量 entry whose payer ("ghost" — a
    /// device whose roster row never landed) is outside the roster:
    /// echo kept WITHOUT the check, foreign reassignment throws, nil
    /// falls back to the creator, and a reassignment to a roster member
    /// (this device, seeded by the edits themselves) moves the payer.
    nonisolated func testUpdatePayerBranchesMirrorTheServer() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database, ownerId: "device-a")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let me = LocalIdentity.userId
        let entryId = try await seedLegacyEntry(
            database: database, ledgerId: ledgerId, foodId: food.id, pocketId: pocket.id,
            entryNo: 1, amountCents: 5_000, creatorId: "device-a", payerId: "ghost"
        )

        func edit(_ mutate: (inout LocalJournalWriteRepository.EntryDraft) -> Void) -> LocalJournalWriteRepository.EntryDraft {
            var draft = self.draft(debitAccount: food.id, creditAccount: pocket.id, amount: 50)
            mutate(&draft)
            return draft
        }

        // a. Echo (== stored): kept without the roster check — the parity
        //    gap this fix closes; the same edit threw before it.
        let echoed = try await write.updateEntry(
            ledgerId: ledgerId, entryId: entryId, editorId: me,
            draft: edit { $0.paidByUserId = "ghost" }
        )
        XCTAssertEqual(echoed.paidById, "ghost", "echoing history back is not a reassignment")

        // c. Reassign to a foreign id: throws like the server, payer
        //    untouched.
        do {
            _ = try await write.updateEntry(
                ledgerId: ledgerId, entryId: entryId, editorId: me,
                draft: edit { $0.paidByUserId = "someone-else" }
            )
            XCTFail("a foreign reassignment must throw")
        } catch let error as LocalValidationError {
            XCTAssertTrue(error.message.contains("payer"))
        }
        let afterThrow = try await write.entry(id: entryId, ledgerId: ledgerId)
        XCTAssertEqual(afterThrow.paidById, "ghost", "a failing edit changes nothing")

        // d. nil: falls back to the creator (current semantics kept).
        let cleared = try await write.updateEntry(
            ledgerId: ledgerId, entryId: entryId, editorId: me,
            draft: edit { $0.paidByUserId = nil }
        )
        XCTAssertEqual(cleared.paidById, "device-a", "nil payer falls back to the creator")

        // b. Reassign to a roster member — this device, whose membership
        //    the earlier successful edits seeded.
        let moved = try await write.updateEntry(
            ledgerId: ledgerId, entryId: entryId, editorId: me,
            draft: edit { $0.paidByUserId = me }
        )
        XCTAssertEqual(moved.paidById, me)
    }

    /// 存量 recovery (AC4's 研发侧 half): a pre-fix entry paid by this
    /// device's own identity reads 分摊 0.00; the user-action recovery —
    /// re-edit once — saves, keeps the payer, seeds the roster, and the
    /// entry's share is full again. No entry data rewritten beyond the
    /// edit itself, no new in-app entry point.
    func testLegacyOwnPayerEntryEditRecoversMemberShare() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database, ownerId: "device-a")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let me = LocalIdentity.userId
        let legacyId = try await seedLegacyEntry(
            database: database, ledgerId: ledgerId, foodId: food.id, pocketId: pocket.id,
            entryNo: 1, amountCents: 10_000, creatorId: me, payerId: me
        )

        // Before: the legacy shape shares zero against the foreign-only
        // roster — the reported 0.00.
        let rosterBefore = try await memberUserIds(ledgerId: ledgerId, database: database)
        XCTAssertEqual(rosterBefore, ["device-a"])
        let before = try await write.entry(id: legacyId, ledgerId: ledgerId)
        XCTAssertEqual(memberShareCents(before, roster: rosterBefore), 0)

        // The recovery edit: everything echoed back (the edit form's
        // shape) — and it must go through.
        var recovery = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 100)
        recovery.paidByUserId = me
        let saved = try await write.updateEntry(
            ledgerId: ledgerId, entryId: legacyId, editorId: me, draft: recovery
        )
        XCTAssertEqual(saved.paidById, me, "the recovery edit keeps the payer")
        XCTAssertEqual(saved.valueCents, 10_000)
        let rosterAfter = try await memberUserIds(ledgerId: ledgerId, database: database)
        XCTAssertEqual(rosterAfter, ["device-a", me], "the recovery edit seeded this device")
        let share = memberShareCents(saved, roster: rosterAfter)
        XCTAssertEqual(share, 10_000, "the legacy entry counts in full after the recovery")
        XCTAssertFalse(saved.shareLeavesHeadline(share), "the 分摊 0.00 caption is gone")
    }

    /// The balance adjustment (mac 触面): `setBalance` stamps the actor
    /// as the adjustment's payer — on a foreign-owned ledger the actor's
    /// membership comes from the seed inside `createEntry`, so the
    /// adjustment posts instead of throwing on the roster check.
    func testSecondDeviceBalanceAdjustmentPosts() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database, ownerId: "device-a")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let me = LocalIdentity.userId

        let (adjusted, entry) = try await write.setBalance(
            ledgerId: ledgerId, accountId: pocket.id, balance: 88,
            date: nil, memo: nil, actorId: me
        )
        XCTAssertTrue(adjusted)
        XCTAssertEqual(try XCTUnwrap(entry).paidById, me)
        let roster = try await memberUserIds(ledgerId: ledgerId, database: database)
        XCTAssertEqual(roster, ["device-a", me])
    }

    /// The convergence matrix (AC3's L1): A 记、B 记 in one ledger — the
    /// member share totals are the SAME full-value figure either device
    /// computes (the roster is the ledger's, not the viewer's), and the
    /// viewer share is deterministic: the payer carries their own entry
    /// in full, the other device's viewer sees 0, a tagged entry across
    /// both splits evenly and still sums to full.
    func testMemberShareConvergenceAcrossBothDevices() async throws {
        let database = try makeDatabase()
        let ledgerId = try await makeLedger(database: database, ownerId: "device-a")
        let write = LocalJournalWriteRepository(database: database)
        let accounts = try await accounts(ledgerId: ledgerId, database: database)
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let pocket = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let me = LocalIdentity.userId

        // Device A's entry (untagged, payer = its owner identity) and
        // this device's — the second write seeds B's membership.
        let aEntryId = try await seedLegacyEntry(
            database: database, ledgerId: ledgerId, foodId: food.id, pocketId: pocket.id,
            entryNo: 1, amountCents: 10_000, creatorId: "device-a", payerId: "device-a"
        )
        let bEntry = try await write.createEntry(
            ledgerId: ledgerId, creatorId: me,
            draft: draft(debitAccount: food.id, creditAccount: pocket.id, amount: 30)
        )
        let roster = try await memberUserIds(ledgerId: ledgerId, database: database)
        XCTAssertEqual(roster, ["device-a", me])
        let aEntry = try await write.entry(id: aEntryId, ledgerId: ledgerId)

        XCTAssertEqual(memberShareCents(aEntry, roster: roster), 10_000,
                       "device A's entry counts in full on either device")
        XCTAssertEqual(memberShareCents(bEntry, roster: roster), 3_000,
                       "device B's entry counts in full on either device")

        // Viewer share: per-device determinism, same entry, same roster.
        XCTAssertEqual(LocalAggregation.viewerShareCents(
            lines: aEntry.lines, participantUserIds: [], paidById: aEntry.paidById,
            viewerUserId: "device-a"
        ), 10_000, "the payer carries their own entry in full")
        XCTAssertEqual(LocalAggregation.viewerShareCents(
            lines: aEntry.lines, participantUserIds: [], paidById: aEntry.paidById,
            viewerUserId: me
        ), 0, "the other device's viewer carries none of it")
        XCTAssertEqual(LocalAggregation.viewerShareCents(
            lines: bEntry.lines, participantUserIds: [], paidById: bEntry.paidById,
            viewerUserId: me
        ), 3_000)
        XCTAssertEqual(LocalAggregation.viewerShareCents(
            lines: bEntry.lines, participantUserIds: [], paidById: bEntry.paidById,
            viewerUserId: "device-a"
        ), 0)

        // A tagged entry across both devices: member share sums to full,
        // each device's slice is the even half.
        var tagged = draft(debitAccount: food.id, creditAccount: pocket.id, amount: 20)
        tagged.participantUserIds = ["device-a", me]
        let taggedEntry = try await write.createEntry(
            ledgerId: ledgerId, creatorId: me, draft: tagged
        )
        XCTAssertEqual(memberShareCents(taggedEntry, roster: roster), 2_000)
        XCTAssertEqual(LocalAggregation.viewerShareCents(
            lines: taggedEntry.lines,
            participantUserIds: taggedEntry.participants?.map(\.userId) ?? [],
            paidById: taggedEntry.paidById,
            viewerUserId: me
        ), 1_000)
        XCTAssertEqual(LocalAggregation.viewerShareCents(
            lines: taggedEntry.lines,
            participantUserIds: taggedEntry.participants?.map(\.userId) ?? [],
            paidById: taggedEntry.paidById,
            viewerUserId: "device-a"
        ), 1_000)
    }
}
