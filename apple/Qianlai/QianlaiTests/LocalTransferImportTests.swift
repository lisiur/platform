//
//  LocalTransferImportTests.swift
//  QianlaiTests
//
//  T3.3 (F6, AC6.1/AC6.2): a transfer document imports into a new local
//  ledger with content identical — entries renumbered from the counter,
//  photos restored byte-for-byte, accounts by code, projects/budgets/
//  preferences landing like the server's new-mode import. AC6.2's
//  "existing new/merge behavior zero change" is the cloud path's own
//  tests (LedgerTransferTests) plus zero cloud-code movement (C3).
//

import GRDB
import XCTest
@testable import Qianlai

final class LocalTransferImportTests: XCTestCase {
    private let ownerId = "install-identity"
    private let importerEmail = "me@example.com"
    private let importerName: String? = nil

    /// Builds a source document shaped like a server export: two accounts
    /// (one seeded-code, one named), three entries (valid / unbalanced /
    /// unknown-account), a photo on the first, a project, budgets, an
    /// excluded key and the quickEntry preference.
    private func makeSource(assetId: String = "srv-asset", foodId: String = "srv-food") -> LocalTransferImport.Source {
        let photoBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 9, 8, 7, 6])
        let document = LedgerExportDocument(
            formatVersion: 1,
            exportedAt: "2026-02-02T03:20:00.000Z",
            timezoneOffsetMinutes: 480,
            ledger: TransferLedger(
                key: "srv-ledger", name: "云上的账本", description: "from the cloud",
                currency: "CNY", status: "active", isDefault: true,
                createdAt: "2026-01-01T00:00:00.000Z"
            ),
            budgetExcludedAccountKeys: [foodId, "srv-ghost"],
            accounts: [
                TransferAccount(
                    key: assetId, name: nil, code: "defaultAccount",
                    type: "asset", parentKey: nil, sortOrder: 5, icon: "👛",
                    status: "active", flags: ["builtin"], meta: nil, realAccountKey: nil
                ),
                TransferAccount(
                    key: foodId, name: "餐饮", code: "food", type: "expense",
                    parentKey: nil, sortOrder: 200, icon: "🍜", status: "active",
                    flags: [], meta: nil, realAccountKey: nil
                ),
            ],
            entries: [
                TransferEntry(
                    key: "srv-e1", entryNo: 7,
                    date: "2026-01-15T02:30:00.000Z",
                    memo: "晚饭", merchant: nil, status: "posted",
                    countsInLedger: true, excludedFromBudget: false,
                    guestCreated: false, projectKey: nil,
                    paidByKey: "usr_owner",
                    createdByKey: "usr_owner",
                    createdAt: "2026-01-15T02:30:00.000Z",
                    location: nil,
                    participants: [
                        TransferEntryParticipant(key: "usr_owner", name: "我", email: importerEmail)
                    ],
                    lines: [
                        TransferEntryLine(accountKey: foodId, debitCents: 1280, creditCents: 0, memo: nil),
                        TransferEntryLine(accountKey: assetId, debitCents: 0, creditCents: 1280, memo: nil),
                    ],
                    attachments: [
                        TransferEntryAttachment(
                            file: "E000007-1.jpg", mimeType: "image/jpeg",
                            size: photoBytes.count,
                            hash: LocalAttachmentStore.sha256Hex(photoBytes)
                        )
                    ]
                ),
                // Unbalanced — skipped with an issue, never fatal.
                TransferEntry(
                    key: "srv-e2", entryNo: 8,
                    date: "2026-01-16T02:30:00.000Z",
                    memo: "坏账", merchant: nil, status: "posted",
                    countsInLedger: true, excludedFromBudget: false,
                    guestCreated: false, projectKey: nil,
                    paidByKey: nil, createdByKey: nil,
                    createdAt: "2026-01-16T02:30:00.000Z",
                    location: nil, participants: [],
                    lines: [
                        TransferEntryLine(accountKey: foodId, debitCents: 100, creditCents: 0, memo: nil),
                        TransferEntryLine(accountKey: assetId, debitCents: 0, creditCents: 90, memo: nil),
                    ],
                    attachments: []
                ),
                // Unknown account key — skipped with an issue.
                TransferEntry(
                    key: "srv-e3", entryNo: 9,
                    date: "2026-01-17T02:30:00.000Z",
                    memo: "幽灵账户", merchant: nil, status: "posted",
                    countsInLedger: true, excludedFromBudget: false,
                    guestCreated: false, projectKey: "srv-prj",
                    paidByKey: nil, createdByKey: nil,
                    createdAt: "2026-01-17T02:30:00.000Z",
                    location: nil, participants: [],
                    lines: [
                        TransferEntryLine(accountKey: "srv-ghost", debitCents: 500, creditCents: 0, memo: nil),
                        TransferEntryLine(accountKey: assetId, debitCents: 0, creditCents: 500, memo: nil),
                    ],
                    attachments: []
                ),
            ],
            projects: [
                TransferProject(
                    key: "srv-prj", name: "旅行", description: nil,
                    status: "active", startDate: nil, endDate: nil,
                    memberKeys: ["usr_owner", "usr_unknown"]
                )
            ],
            members: [
                TransferMember(
                    key: "usr_owner", name: "我", email: importerEmail,
                    role: "owner", isVirtual: false, createdAt: "2026-01-01T00:00:00.000Z"
                ),
                TransferMember(
                    key: "usr_alice", name: "Alice", email: "alice@example.com",
                    role: "viewer", isVirtual: true, createdAt: "2026-01-01T00:00:00.000Z"
                ),
            ],
            budgets: [
                TransferBudget(kind: "year", year: 2026, month: nil, accountKey: nil, cents: 10_000_00),
                TransferBudget(kind: "month", year: 2026, month: 2, accountKey: nil, cents: 2_000_00),
                TransferBudget(kind: "category", year: 2026, month: nil, accountKey: foodId, cents: 3_000_00),
                TransferBudget(kind: "category", year: 2026, month: nil, accountKey: "srv-ghost", cents: 9_999_00),
            ],
            realAccounts: [
                TransferRealAccount(
                    key: "srv-real", name: "工资卡", type: "asset",
                    status: "active", icon: "🏦", meta: nil
                )
            ],
            preferences: [
                TransferPreference(
                    scope: "ledger", scopeKey: "srv-ledger", key: "quickEntry",
                    value: .object(TransferJSONObject(pairs: [
                        ("chipFields", .array([.string("amount"), .string("category"), .string("date")]))
                    ]))
                ),
                // Non-ledger scope or non-chip keys never travel.
                TransferPreference(
                    scope: "app", scopeKey: "", key: "stray", value: .string("nope")
                ),
            ]
        )
        return LocalTransferImport.Source(
            document: document,
            photos: ["E000007-1.jpg": photoBytes],
            kind: "archive"
        )
    }

    private func makeDatabase() throws -> LocalDatabase {
        try LocalDatabase(inMemory: true)
    }

    // MARK: - Source reading

    func testReadSourceClassifiesArchiveAndBareDocument() throws {
        let source = makeSource()
        let json = try TransferFormat.documentJSON(source.document)
        // Bare data.json: document kind, no photos.
        let bare = try LocalTransferImport.readSource(data: json, fileName: "data.json")
        XCTAssertEqual(bare.kind, "document")
        XCTAssertEqual(bare.photos.count, 0)
        XCTAssertEqual(bare.document.ledger.name, "云上的账本")
        // The zip: document + photos (the archive kind).
        let zip = LocalZipArchive.archive([
            LocalZipArchive.WriteEntry(name: TransferFormat.documentEntry, data: json),
            LocalZipArchive.WriteEntry(name: "photos/E000007-1.jpg", data: source.photos["E000007-1.jpg"]!, store: true),
        ])
        let fromZip = try LocalTransferImport.readSource(data: zip, fileName: "backup.zip")
        XCTAssertEqual(fromZip.kind, "archive")
        XCTAssertEqual(fromZip.photos["E000007-1.jpg"], source.photos["E000007-1.jpg"])
        // An xlsx is not a local-import source.
        XCTAssertThrowsError(try LocalTransferImport.readSource(data: Data([1, 2, 3]), fileName: "账本.xlsx"))
    }

    func testReadSourceRefusesNewerFormatVersion() throws {
        var source = makeSource()
        source.document.formatVersion = 2
        let json = try TransferFormat.documentJSON(source.document)
        XCTAssertThrowsError(try LocalTransferImport.readSource(data: json, fileName: "data.json")) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("版本"),
                "the refusal names the version rule: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - The import (AC6.1)

    func testImportCreatesContentIdenticalLocalLedger() async throws {
        let database = try makeDatabase()
        let importer = LocalTransferImport(database: database)
        let source = makeSource()

        let (ledgerId, resolution) = try await importer.importAsLocalLedger(
            source: source, nameOverride: nil, ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )

        XCTAssertEqual(resolution.createdAccounts, 2)
        XCTAssertEqual(resolution.createdEntries, 1, "the balanced entry lands; the other two are skipped")
        XCTAssertEqual(resolution.skippedEntries, 2)
        XCTAssertEqual(resolution.createdPhotos, 1)
        XCTAssertEqual(resolution.createdProjects, 1)
        XCTAssertEqual(resolution.issues.count, 2, "unbalanced + unknown-account notes")

        // The ledger row: the document's name, no seed (the file brought
        // the chart), storage .local.
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = (try? await ledgerRepository.ledger(id: ledgerId)) ?? nil
        XCTAssertEqual(ledger?.name, "云上的账本")
        XCTAssertEqual(ledger?.currency, "CNY")
        XCTAssertEqual(ledger?.storage, .local)
        let accounts = try await LocalReportRepository(database: database).accounts(ledgerId: ledgerId)
        XCTAssertEqual(accounts.count, 2, "no seed on an import: the document's chart only")

        // Entries: fresh ids, entryNo from the counter (1, not the
        // server's 7), creator stamped with the install identity, payer
        // resolved onto the importer (email match), photo bytes restored.
        let journal = LocalJournalRepository(database: database)
        let (entries, total) = try await journal.entries(
            ledgerId: ledgerId, filter: .unfiltered,
            sort: .dateOldestFirst, limit: 50, offset: 0
        )
        XCTAssertEqual(total, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.entryNo, 1)
        XCTAssertEqual(entry.memo, "晚饭")
        XCTAssertEqual(entry.createdById, ownerId)
        XCTAssertEqual(entry.paidById, ownerId, "the importer's own email resolves to the install identity")
        XCTAssertEqual(entry.participants?.map(\.userId), [ownerId])
        XCTAssertEqual(entry.attachments?.count, 1)
        let restoredPhoto = try XCTUnwrap(
            LocalAttachmentStore(database: database).data(for: entry.attachments!.first!)
        )
        XCTAssertEqual(restoredPhoto, source.photos["E000007-1.jpg"], "photo bytes identical (AC6.1)")
        let row = try await database.writer.read { db in
            try LocalAttachmentRow.fetchOne(db, key: entry.attachments!.first!.id)
        }
        XCTAssertEqual(row?.mimeType, "image/jpeg")

        // Counter advanced past the imported entry.
        let ledgerRow = try await database.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledgerId)
        }
        XCTAssertEqual(ledgerRow?.lastEntryNo, 1)

        // Budgets + excluded keys + the quickEntry preference.
        let excluded = try await ledgerRepository.budgetExcludedAccountIds(ledgerId: ledgerId)
        XCTAssertEqual(excluded, [accounts.first { $0.code == "food" }?.id ?? ""], "the ghost key drops, the food key maps")
        let budgetRow = try await database.writer.read { db in
            try LocalBudgetYearRow.filter(Column("ledger_id") == ledgerId && Column("year") == 2026).fetchOne(db)
        }
        XCTAssertEqual(budgetRow?.cents, 10_000_00)
        let overrideRow = try await database.writer.read { db in
            try LocalBudgetMonthOverrideRow.filter(Column("budget_year_id") == budgetRow?.id).fetchOne(db)
        }
        XCTAssertEqual(overrideRow?.month, 2)
        XCTAssertEqual(overrideRow?.cents, 2_000_00)
        let categoryBudgets = try await database.writer.read { db in
            try LocalCategoryBudgetRow.filter(Column("ledger_id") == ledgerId).fetchAll(db)
        }
        XCTAssertEqual(categoryBudgets.count, 1, "the ghost account's category budget drops")

        let preference = try await database.writer.read { db in
            try LocalPreferenceRow.filter(
                Column("scope_type") == "ledger" && Column("scope_id") == ledgerId
            ).fetchOne(db)
        }
        XCTAssertEqual(preference?.data, "{\"quickEntry\":{\"chipFields\":[\"amount\",\"category\",\"date\"]}}")

        // People: the importer matches onto the identity (no extra row);
        // Alice keeps her id + name/email (the round trip's roster).
        let memberRows = try await database.writer.read { db in
            try LocalLedgerMemberRow.filter(Column("ledger_id") == ledgerId).fetchAll(db)
        }
        XCTAssertEqual(Set(memberRows.map(\.userId)), [ownerId, "usr_alice"])
        let nameRow = try await database.writer.read { db in
            try LocalMemberNameRow.fetchOne(db, key: "usr_alice")
        }
        XCTAssertEqual(nameRow?.name, "Alice")
        XCTAssertEqual(nameRow?.email, "alice@example.com")

        // The project exists with the resolvable member.
        let reportRepository = LocalReportRepository(database: database)
        let projects = try await reportRepository.projects(ledgerId: ledgerId)
        XCTAssertEqual(projects.count, 1)
        XCTAssertEqual(projects.first?.name, "旅行")
    }

    func testImportNameDedupesAgainstExistingLedgers() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        _ = try await ledgerRepository.create(
            name: "云上的账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: ownerId
        )
        let importer = LocalTransferImport(database: database)
        let (ledgerId, _) = try await importer.importAsLocalLedger(
            source: makeSource(), nameOverride: nil, ownerId: ownerId,
            existingNames: ["云上的账本", "别的账本"]
        )
        let ledger = (try? await ledgerRepository.ledger(id: ledgerId)) ?? nil
        XCTAssertEqual(ledger?.name, "云上的账本 (2)")
    }

    func testRoundTripExportImportExportIsContentStable() async throws {
        // AC8.1's core: backup → restore → backup again, the content
        // matches (ids regenerate, but the document's content tree —
        // accounts/entries/projects/budgets/photos — compares equal).
        let database = try makeDatabase()
        let seed = LocalSeedTestsSeeder(database: database, ownerId: ownerId)
        let originalLedgerId = try await seed.seedLedgerWithContent()
        let export = LocalTransferExport(database: database)
        let first = try await export.backupZip(
            ledgerId: originalLedgerId, includePhotos: true, timezoneOffsetMinutes: 480
        )
        let source = try LocalTransferImport.readSource(data: first, fileName: "backup.zip")
        let importer = LocalTransferImport(database: database)
        let (restoredId, resolution) = try await importer.importAsLocalLedger(
            source: source, nameOverride: "往返账本", ownerId: ownerId,
            importerEmail: nil, importerName: nil
        )
        XCTAssertEqual(resolution.skippedEntries, 0, "a valid backup imports whole")
        XCTAssertEqual(resolution.issues, [], "a valid backup carries no issues")

        let second = try await export.backupZip(
            ledgerId: restoredId, includePhotos: true, timezoneOffsetMinutes: 480
        )
        let firstDocument = try TransferFormat.decodeDocument(
            from: LocalZipArchive.readEntries(from: first).first { $0.name == TransferFormat.documentEntry }!.data
        )
        let secondDocument = try TransferFormat.decodeDocument(
            from: LocalZipArchive.readEntries(from: second).first { $0.name == TransferFormat.documentEntry }!.data
        )
        // Compare content, not ids: exportedAt/ledger differ by design.
        // (Tuple arrays aren't Equatable for XCTest — compare as strings.)
        let accountKey: (TransferAccount) -> String = {
            [$0.code ?? "-", $0.name ?? "-", $0.type, String($0.sortOrder), $0.flags.joined(separator: ",")].joined(separator: "|")
        }
        XCTAssertEqual(secondDocument.accounts.count, firstDocument.accounts.count)
        XCTAssertEqual(secondDocument.accounts.map(accountKey), firstDocument.accounts.map(accountKey))
        let entryKey: (TransferEntry) -> String = {
            [$0.memo ?? "-", $0.countsInLedger ? "1" : "0", $0.excludedFromBudget ? "1" : "0",
             $0.lines.map(\.debitCents).map(String.init).joined(separator: ",")].joined(separator: "|")
        }
        XCTAssertEqual(secondDocument.entries.count, firstDocument.entries.count)
        XCTAssertEqual(secondDocument.entries.map(entryKey), firstDocument.entries.map(entryKey))
        XCTAssertEqual(
            secondDocument.entries.compactMap { $0.attachments.first?.hash },
            firstDocument.entries.compactMap { $0.attachments.first?.hash },
            "the photo survives the round trip"
        )
        let budgetKey: (TransferBudget) -> String = {
            [$0.kind, String($0.year), $0.month.map(String.init) ?? "-", $0.cents.description].joined(separator: "|")
        }
        XCTAssertEqual(secondDocument.budgets.map(budgetKey), firstDocument.budgets.map(budgetKey))
        XCTAssertEqual(secondDocument.projects.count, firstDocument.projects.count)
    }
}

/// Seeds a ledger with a full content set through the WRITE paths (the
/// round-trip test's fixture) — the same shape the golden test builds,
/// but built through the repositories a user's writes would use.
private final class LocalSeedTestsSeeder {
    private let database: LocalDatabase
    private let ownerId: String

    init(database: LocalDatabase, ownerId: String) {
        self.database = database
        self.ownerId = ownerId
    }

    func seedLedgerWithContent() async throws -> String {
        let ledgerRepository = LocalLedgerRepository(database: database)
        let created = try await ledgerRepository.create(
            name: "往返账本", description: "round trip", currency: "CNY",
            seedStarterAccounts: true, ownerId: ownerId
        )
        let settings = LocalSettingsWriteRepository(database: database)
        let journal = LocalJournalWriteRepository(database: database)
        let reportRepository = LocalReportRepository(database: database)
        let accounts = try await reportRepository.accounts(ledgerId: created.id)
        let asset = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })

        try await settings.setYearBudget(ledgerId: created.id, year: 2026, cents: 8_800_00)
        try await settings.setExcludedCategories(ledgerId: created.id, accountIds: [food.id])
        let projectId = try await settings.createProject(
            ledgerId: created.id, creatorId: ownerId, name: "周末",
            description: nil, startDate: nil, endDate: nil
        )

        let photoBytes = Data("jpeg-bytes-示例".utf8)
        let attachmentStore = LocalAttachmentStore(database: database)
        let staged = try await attachmentStore.stage(data: photoBytes, mimeType: "image/jpeg")
        _ = try await journal.createEntry(
            ledgerId: created.id, creatorId: ownerId,
            draft: .init(
                date: Date(timeIntervalSince1970: 1_768_000_000),
                memo: "买菜", lines: [
                    (accountId: food.id, debit: 56.8, credit: 0.0, memo: nil),
                    (accountId: asset.id, debit: 0.0, credit: 56.8, memo: nil),
                ],
                participantUserIds: nil, paidByUserId: nil,
                projectId: projectId, countsInLedger: true,
                excludedFromBudget: false, location: nil, merchant: "菜市场",
                attachmentIds: [staged.id]
            )
        )
        _ = try await journal.createEntry(
            ledgerId: created.id, creatorId: ownerId,
            draft: .init(
                date: Date(timeIntervalSince1970: 1_768_100_000),
                memo: "报销冲回", lines: [
                    (accountId: asset.id, debit: 10.0, credit: 0.0, memo: nil),
                    (accountId: food.id, debit: 0.0, credit: 10.0, memo: nil),
                ],
                participantUserIds: nil, paidByUserId: nil,
                projectId: nil, countsInLedger: false,
                excludedFromBudget: true, location: nil, merchant: nil
            )
        )
        return created.id
    }
}
