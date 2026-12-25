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
        // the chart).
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = (try? await ledgerRepository.ledger(id: ledgerId)) ?? nil
        XCTAssertEqual(ledger?.name, "云上的账本")
        XCTAssertEqual(ledger?.currency, "CNY")
        XCTAssertTrue(ledger?.canPost ?? false)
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

    func testRoundTripExportImportExportIsContentStable() async throws {        // AC8.1's core: backup → restore → backup again, the content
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

    /// The roster rides the import (ISSUE-639): members carrying the
    /// archive stamp and avatar references land archived with their bytes
    /// written under the new row's canonical name — and a document
    /// WITHOUT those fields (an older export) imports plain active
    /// faceless members.
    func testImportLandsArchivedMembersWithAvatarsAndRoundTrips() async throws {
        let database = try makeDatabase()
        let avatarBytes = Data("member-avatar-jpeg".utf8)
        let memberRowId = "src-member-row"
        let memberKey = "member-alice"
        let avatarFile = LocalAvatarStore.fileName(memberRowId: memberRowId)
        let document = LedgerExportDocument(
            formatVersion: 1,
            exportedAt: "2026-03-01T03:20:00.000Z",
            timezoneOffsetMinutes: 480,
            ledger: TransferLedger(
                key: "roster-ledger", name: "名册来源", description: nil,
                currency: "CNY", status: "active", isDefault: false,
                createdAt: "2026-01-01T00:00:00.000Z"
            ),
            budgetExcludedAccountKeys: [],
            accounts: [
                TransferAccount(
                    key: "srv-asset", name: nil, code: "defaultAccount",
                    type: "asset", parentKey: nil, sortOrder: 5, icon: nil,
                    status: "active", flags: [], meta: nil, realAccountKey: nil
                ),
                TransferAccount(
                    key: "srv-food", name: "餐饮", code: "food", type: "expense",
                    parentKey: nil, sortOrder: 200, icon: nil, status: "active",
                    flags: [], meta: nil, realAccountKey: nil
                ),
            ],
            entries: [],
            projects: [],
            members: [
                TransferMember(
                    key: ownerId, name: "机主", email: nil, role: "owner",
                    isVirtual: false, createdAt: "2026-01-01T00:00:00.000Z"
                ),
                TransferMember(
                    key: memberKey, name: "爱丽丝", email: nil, role: "viewer",
                    isVirtual: true, createdAt: "2026-01-01T00:00:00.000Z",
                    archivedAt: "2026-02-01T00:00:00.000Z", avatarFile: avatarFile
                ),
                // A member WITHOUT the roster fields (an older export's
                // shape): plain active faceless import.
                TransferMember(
                    key: "member-bob", name: "鲍勃", email: nil, role: "viewer",
                    isVirtual: true, createdAt: "2026-01-01T00:00:00.000Z"
                ),
            ],
            budgets: [],
            realAccounts: [],
            preferences: []
        )
        let source = LocalTransferImport.Source(
            document: document,
            photos: [:],
            avatars: [avatarFile: avatarBytes],
            kind: "archive"
        )
        let importer = LocalTransferImport(database: database)
        let (ledgerId, resolution) = try await importer.importAsLocalLedger(
            source: source, nameOverride: nil, ownerId: ownerId
        )
        // Alice + Bob: the owner person resolves onto the install
        // identity (no second row), the two members land as rows.
        XCTAssertEqual(resolution.createdPeople, 2)

        let rows = try await database.writer.read { db in
            try LocalLedgerMemberRow
                .filter(Column("ledger_id") == ledgerId)
                .fetchAll(db)
        }
        let alice = try XCTUnwrap(rows.first { $0.userId == memberKey })
        XCTAssertEqual(alice.archivedAt, "2026-02-01T00:00:00.000Z", "the archive stamp lands with the row")
        XCTAssertEqual(LocalAvatarStore().data(fileName: alice.avatar ?? ""), avatarBytes, "the avatar bytes land under the new row's canonical name")
        let bob = try XCTUnwrap(rows.first { $0.userId == "member-bob" })
        XCTAssertNil(bob.archivedAt)
        XCTAssertNil(bob.avatar, "a pre-roster document imports faceless")

        // The round trip: export → import → export, the member tree
        // compares equal (name/role/archived/avatar bytes).
        let export = LocalTransferExport(database: database)
        let firstZip = try await export.backupZip(ledgerId: ledgerId, includePhotos: true, timezoneOffsetMinutes: 480)
        let roundSource = try LocalTransferImport.readSource(data: firstZip, fileName: "backup.zip")
        let secondDocument = roundSource.document
        let roundAlice = try XCTUnwrap(secondDocument.members.first { $0.key == memberKey })
        XCTAssertEqual(roundAlice.archivedAt, alice.archivedAt)
        XCTAssertEqual(roundAlice.avatarFile, alice.avatar)
        let roundAvatarBytes = try XCTUnwrap(roundSource.avatars[roundAlice.avatarFile ?? ""])
        XCTAssertEqual(roundAvatarBytes, avatarBytes, "the bytes survive the round trip")
    }

    // MARK: - Merge into an existing local ledger (ISSUE-477)

    /// A merge source shaped like the shared fixture: two accounts that
    /// hit the starter chart by code (reuse) plus one the target doesn't
    /// have (create), one good entry carrying a photo, the same two bad
    /// rows, a project, budgets and the quickEntry chips.
    private func makeMergeSource() -> LocalTransferImport.Source {
        let photoBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4])
        let document = LedgerExportDocument(
            formatVersion: 1,
            exportedAt: "2026-03-01T03:20:00.000Z",
            timezoneOffsetMinutes: 480,
            ledger: TransferLedger(
                key: "m-ledger", name: "别处的账本", description: nil,
                currency: "CNY", status: "active", isDefault: false,
                createdAt: "2026-01-01T00:00:00.000Z"
            ),
            budgetExcludedAccountKeys: ["m-hobby"],
            accounts: [
                TransferAccount(
                    key: "m-asset", name: nil, code: "defaultAccount",
                    type: "asset", parentKey: nil, sortOrder: 5, icon: "👛",
                    status: "active", flags: ["builtin"], meta: nil, realAccountKey: nil
                ),
                TransferAccount(
                    key: "m-food", name: "餐饮", code: "food",
                    type: "expense", parentKey: nil, sortOrder: 200, icon: "🍜",
                    status: "active", flags: [], meta: nil, realAccountKey: nil
                ),
                // No code, no name match on the starter chart — created.
                TransferAccount(
                    key: "m-hobby", name: "手办收藏", code: nil,
                    type: "expense", parentKey: nil, sortOrder: 400, icon: "🧸",
                    status: "active", flags: [], meta: nil, realAccountKey: nil
                ),
            ],
            entries: [
                TransferEntry(
                    key: "m-e1", entryNo: 3,
                    date: "2026-03-01T02:30:00.000Z",
                    memo: "合并进来的一笔", merchant: "手办店", status: "posted",
                    countsInLedger: true, excludedFromBudget: false,
                    guestCreated: false, projectKey: "m-prj",
                    paidByKey: "usr_owner",
                    createdByKey: "usr_owner",
                    createdAt: "2026-03-01T02:30:00.000Z",
                    location: nil,
                    participants: [
                        TransferEntryParticipant(key: "usr_owner", name: "我", email: importerEmail)
                    ],
                    lines: [
                        TransferEntryLine(accountKey: "m-hobby", debitCents: 6_800, creditCents: 0, memo: nil),
                        TransferEntryLine(accountKey: "m-asset", debitCents: 0, creditCents: 6_800, memo: nil),
                    ],
                    attachments: [
                        TransferEntryAttachment(
                            file: "E000001-1.jpg", mimeType: "image/jpeg",
                            size: photoBytes.count,
                            hash: LocalAttachmentStore.sha256Hex(photoBytes)
                        )
                    ]
                ),
                // Unbalanced — skipped with an issue.
                TransferEntry(
                    key: "m-e2", entryNo: 4,
                    date: "2026-03-02T02:30:00.000Z",
                    memo: "坏账", merchant: nil, status: "posted",
                    countsInLedger: true, excludedFromBudget: false,
                    guestCreated: false, projectKey: nil,
                    paidByKey: nil, createdByKey: nil,
                    createdAt: "2026-03-02T02:30:00.000Z",
                    location: nil, participants: [],
                    lines: [
                        TransferEntryLine(accountKey: "m-food", debitCents: 100, creditCents: 0, memo: nil),
                        TransferEntryLine(accountKey: "m-asset", debitCents: 0, creditCents: 90, memo: nil),
                    ],
                    attachments: []
                ),
                // Unknown account key — skipped with an issue.
                TransferEntry(
                    key: "m-e3", entryNo: 5,
                    date: "2026-03-03T02:30:00.000Z",
                    memo: "幽灵账户", merchant: nil, status: "posted",
                    countsInLedger: true, excludedFromBudget: false,
                    guestCreated: false, projectKey: nil,
                    paidByKey: nil, createdByKey: nil,
                    createdAt: "2026-03-03T02:30:00.000Z",
                    location: nil, participants: [],
                    lines: [
                        TransferEntryLine(accountKey: "m-ghost", debitCents: 500, creditCents: 0, memo: nil),
                        TransferEntryLine(accountKey: "m-asset", debitCents: 0, creditCents: 500, memo: nil),
                    ],
                    attachments: []
                ),
            ],
            projects: [
                TransferProject(
                    key: "m-prj", name: "旅行计划", description: nil,
                    status: "active", startDate: nil, endDate: nil,
                    memberKeys: ["usr_owner"]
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
                TransferBudget(kind: "year", year: 2026, month: nil, accountKey: nil, cents: 50_000_00),
                TransferBudget(kind: "category", year: 2026, month: nil, accountKey: "m-food", cents: 12_000_00),
            ],
            realAccounts: [],
            preferences: [
                TransferPreference(
                    scope: "ledger", scopeKey: "m-ledger", key: "quickEntry",
                    value: .object(TransferJSONObject(pairs: [
                        ("chipFields", .array([.string("amount"), .string("category")]))
                    ]))
                ),
            ]
        )
        return LocalTransferImport.Source(
            document: document,
            photos: ["E000001-1.jpg": photoBytes],
            kind: "archive"
        )
    }

    /// The merge target: a seeded local ledger with one posted entry —
    /// the counter sits at 1, so the merge must continue from it.
    private func makeMergeTarget(database: LocalDatabase) async throws -> (ledgerId: String, assetId: String, foodId: String) {
        let repository = LocalLedgerRepository(database: database)
        let ledger = try await repository.create(
            name: "目标账本", description: nil, currency: "CNY",
            seedStarterAccounts: true, ownerId: ownerId
        )
        let accounts = try await LocalReportRepository(database: database).accounts(ledgerId: ledger.id)
        let asset = try XCTUnwrap(accounts.first { $0.code == "defaultAccount" })
        let food = try XCTUnwrap(accounts.first { $0.code == "food" })
        let journal = LocalJournalWriteRepository(database: database)
        _ = try await journal.createEntry(
            ledgerId: ledger.id, creatorId: ownerId,
            draft: .init(
                date: Date(timeIntervalSince1970: 1_768_000_000),
                memo: "既有的一笔", lines: [
                    (accountId: food.id, debit: 12.0, credit: 0.0, memo: nil),
                    (accountId: asset.id, debit: 0.0, credit: 12.0, memo: nil),
                ],
                participantUserIds: nil, paidByUserId: nil,
                projectId: nil, countsInLedger: true,
                excludedFromBudget: false, location: nil, merchant: nil
            )
        )
        return (ledger.id, asset.id, food.id)
    }

    func testMergeResolvesAgainstTargetAndContinuesEntryNo() async throws {
        let database = try makeDatabase()
        let importer = LocalTransferImport(database: database)
        let (ledgerId, assetId, foodId) = try await makeMergeTarget(database: database)

        let resolution = try await importer.mergeIntoLocalLedger(
            source: makeMergeSource(), ledgerId: ledgerId, ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )

        // Accounts: both coded hits reuse the starter rows, the hobby
        // account is the only creation.
        XCTAssertEqual(resolution.createdAccounts, 1)
        XCTAssertEqual(resolution.createdEntries, 1, "the balanced entry lands; the bad rows skip")
        XCTAssertEqual(resolution.skippedEntries, 2)
        XCTAssertEqual(resolution.duplicates, 0, "nothing in the target matches yet")
        XCTAssertEqual(resolution.createdPhotos, 1)
        XCTAssertEqual(resolution.createdPeople, 1, "Alice has no roster row yet — a viewer row")

        // entryNo continues the target's counter (the seed entry took 1).
        let rows = try await database.writer.read { db in
            try LocalJournalEntryRow
                .filter(Column("ledger_id") == ledgerId)
                .order(Column("entry_no"))
                .fetchAll(db)
        }
        XCTAssertEqual(rows.count, 2)
        let merged = try XCTUnwrap(rows.last)
        XCTAssertEqual(merged.entryNo, 2)
        XCTAssertEqual(merged.memo, "合并进来的一笔")
        XCTAssertEqual(merged.merchant, "手办店")
        XCTAssertEqual(merged.createdById, ownerId, "C8 stamps the install identity")
        XCTAssertEqual(merged.paidById, ownerId, "the importer's own email resolves to the identity")
        XCTAssertEqual(merged.projectId != nil, true, "the project resolves")
        let ledgerRow = try await database.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledgerId)
        }
        XCTAssertEqual(ledgerRow?.lastEntryNo, 2)

        // Lines: the coded accounts ride their EXISTING ids (reuse), the
        // created hobby account rides its new one.
        let hobbyId = try await database.writer.read { db in
            try LocalBookAccountRow
                .filter(Column("ledger_id") == ledgerId && Column("name") == "手办收藏")
                .fetchOne(db)?.id
        }
        let lineRows = try await database.writer.read { db in
            try LocalJournalLineRow.filter(Column("entry_id") == merged.id).fetchAll(db)
        }
        XCTAssertEqual(
            Set(lineRows.map(\.accountId)),
            [try XCTUnwrap(hobbyId), assetId],
            "code match reuses the seeded asset; only the hobby account is new"
        )

        // Budgets upsert (the target had none — rows land); the category
        // budget maps through the REUSED food id.
        let budgetRow = try await database.writer.read { db in
            try LocalBudgetYearRow.filter(
                Column("ledger_id") == ledgerId && Column("year") == 2026
            ).fetchOne(db)
        }
        XCTAssertEqual(budgetRow?.cents, 50_000_00)
        let categoryBudget = try await database.writer.read { db in
            try LocalCategoryBudgetRow.filter(
                Column("ledger_id") == ledgerId && Column("year") == 2026
            ).fetchOne(db)
        }
        XCTAssertEqual(categoryBudget?.accountId, foodId)
        XCTAssertEqual(categoryBudget?.cents, 12_000_00)
        XCTAssertEqual(ledgerRow?.budgetExcludedAccountIdsList(), [try XCTUnwrap(hobbyId)])

        // The quickEntry preference landed for the (owner, ledger) scope.
        let preference = try await database.writer.read { db in
            try LocalPreferenceRow.filter(
                Column("scope_type") == "ledger" && Column("scope_id") == ledgerId
            ).fetchOne(db)
        }
        XCTAssertEqual(preference?.data, "{\"quickEntry\":{\"chipFields\":[\"amount\",\"category\"]}}")

        // The photo restored byte-for-byte.
        let photo = try await database.writer.read { db in
            try LocalAttachmentRow.filter(Column("entry_id") == merged.id).fetchOne(db)
        }
        let restored = try Data(
            contentsOf: LocalAttachmentStore.directory()
                .appendingPathComponent(try XCTUnwrap(photo).filePath)
        )
        XCTAssertEqual(restored, makeMergeSource().photos["E000001-1.jpg"])
    }

    /// 拍板①: the same file merged twice — the second pass skips the
    /// entry it already carried, counting it as a duplicate, and writes
    /// nothing (the fingerprint round mirrors the server merge).
    func testMergeSkipsDuplicatesOnSecondPass() async throws {
        let database = try makeDatabase()
        let importer = LocalTransferImport(database: database)
        let (ledgerId, _, _) = try await makeMergeTarget(database: database)
        let source = makeMergeSource()

        let first = try await importer.mergeIntoLocalLedger(
            source: source, ledgerId: ledgerId, ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )
        XCTAssertEqual(first.createdEntries, 1)
        XCTAssertEqual(first.duplicates, 0)

        let second = try await importer.mergeIntoLocalLedger(
            source: source, ledgerId: ledgerId, ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )
        XCTAssertEqual(second.duplicates, 1, "the already-present entry is caught by fingerprint")
        XCTAssertEqual(second.createdEntries, 0)
        XCTAssertEqual(second.skippedEntries, 2, "the bad rows still skip")
        XCTAssertEqual(second.createdAccounts, 0, "the resolved accounts all reuse now")

        let ledgerRow = try await database.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledgerId)
        }
        XCTAssertEqual(ledgerRow?.lastEntryNo, 2, "the counter never moved on the duplicate pass")
        let entryCount = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM qianlai_journal_entry WHERE ledger_id = ?",
                arguments: [ledgerId]
            )
        }
        XCTAssertEqual(entryCount, 2)
    }

    /// People resolve against the target roster by email then name — a
    /// returning member reuses their row (the UNIQUE ledger+user would
    /// refuse a second), a stranger becomes a viewer with a name row.
    func testMergeResolvesPeopleAgainstTargetRoster() async throws {
        let database = try makeDatabase()
        let (ledgerId, _, _) = try await makeMergeTarget(database: database)
        // Alice is already in the target's roster (an earlier merge put
        // her there).
        try await database.writer.write { db in
            try LocalLedgerMemberRow(
                id: UUID().uuidString, ledgerId: ledgerId,
                userId: "usr_alice", role: "viewer", createdAt: "2026-01-01T00:00:00.000Z"
            ).insert(db)
            try LocalMemberNameRow(userId: "usr_alice", name: "Alice", email: "alice@example.com")
                .insert(db)
        }

        let importer = LocalTransferImport(database: database)
        var source = makeMergeSource()
        source.document.members.append(
            TransferMember(
                key: "usr_bob", name: "Bob", email: "bob@example.com",
                role: "viewer", isVirtual: true, createdAt: "2026-01-01T00:00:00.000Z"
            )
        )
        let resolution = try await importer.mergeIntoLocalLedger(
            source: source, ledgerId: ledgerId, ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )
        XCTAssertEqual(resolution.createdPeople, 1, "only Bob is new — Alice matches the roster")

        // The seed entry's self-seed row (谁写账谁在册) carries the test
        // host's real identity, alongside the owner row the create flow
        // made — the merge adds exactly Bob to that set.
        let memberRows = try await database.writer.read { db in
            try LocalLedgerMemberRow.filter(Column("ledger_id") == ledgerId).fetchAll(db)
        }
        XCTAssertEqual(
            Set(memberRows.map(\.userId)),
            [ownerId, LocalIdentity.userId, "usr_alice", "usr_bob"],
            "no duplicate Alice row (UNIQUE ledger+user would refuse it anyway)"
        )
        let bobName = try await database.writer.read { db in
            try LocalMemberNameRow.fetchOne(db, key: "usr_bob")
        }
        XCTAssertEqual(bobName?.name, "Bob")
        XCTAssertEqual(bobName?.email, "bob@example.com")
    }

    /// The name side table is install-wide (UNIQUE user_id): a person an
    /// earlier import into ANOTHER ledger already recorded must not crash
    /// the merge (the user-reported SQLite error 19 on the commit path).
    /// The viewer row lands on the target; the existing name row stays
    /// (insert-if-absent — the first record wins).
    func testMergeKeepsExistingMemberNameRowForKnownPerson() async throws {
        let database = try makeDatabase()
        let (ledgerId, _, _) = try await makeMergeTarget(database: database)
        // Alice is known install-wide from an earlier import into a
        // different ledger, under the name THAT document carried — not
        // on the target roster, so the merge tries to create her.
        try await database.writer.write { db in
            try LocalMemberNameRow(
                userId: "usr_alice", name: "Alice（旧）", email: "alice@old.example.com"
            ).insert(db)
        }

        let importer = LocalTransferImport(database: database)
        let resolution = try await importer.mergeIntoLocalLedger(
            source: makeMergeSource(), ledgerId: ledgerId, ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )
        XCTAssertEqual(resolution.createdPeople, 1, "Alice is not on the target roster — a viewer row")

        // The self-seed row (谁写账谁在册) rides alongside the owner row;
        // the merge adds exactly Alice to that set.
        let memberRows = try await database.writer.read { db in
            try LocalLedgerMemberRow.filter(Column("ledger_id") == ledgerId).fetchAll(db)
        }
        XCTAssertEqual(
            Set(memberRows.map(\.userId)),
            [ownerId, LocalIdentity.userId, "usr_alice"]
        )
        let nameRow = try await database.writer.read { db in
            try LocalMemberNameRow.fetchOne(db, key: "usr_alice")
        }
        XCTAssertEqual(nameRow?.name, "Alice（旧）", "the first record survives the second encounter")
        XCTAssertEqual(nameRow?.email, "alice@old.example.com")
    }

    /// The same backup imported as a new ledger twice: the second pass
    /// meets the name rows the first wrote (the same install-wide UNIQUE
    /// user_id) — it must succeed, not crash the transaction.
    func testImportAsNewTwiceKeepsExistingMemberNameRows() async throws {
        let database = try makeDatabase()
        let importer = LocalTransferImport(database: database)
        let source = makeSource()

        let (firstLedgerId, firstResolution) = try await importer.importAsLocalLedger(
            source: source, nameOverride: "第一次", ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )
        XCTAssertEqual(firstResolution.createdPeople, 1, "Alice lands as a viewer")

        let (secondLedgerId, secondResolution) = try await importer.importAsLocalLedger(
            source: source, nameOverride: "第二次", ownerId: ownerId,
            importerEmail: importerEmail, importerName: importerName
        )
        XCTAssertEqual(secondResolution.createdPeople, 1)
        XCTAssertNotEqual(firstLedgerId, secondLedgerId)

        let nameRows = try await database.writer.read { db in
            try LocalMemberNameRow.fetchAll(db)
        }
        XCTAssertEqual(nameRows.map(\.userId), ["usr_alice"], "a single row survives both passes")
        XCTAssertEqual(nameRows.first?.name, "Alice")
        XCTAssertEqual(nameRows.first?.email, "alice@example.com")
    }

    /// AC7's transaction: a constraint failure mid-write rolls the whole
    /// merge back — the target is exactly what it was, no half-merged
    /// state. The injection: two document persons both resolving onto the
    /// install identity (importer email + the round-trip key) sharing one
    /// project, so the project member rows collide on the UNIQUE
    /// (project_id, user_id) index.
    func testMergeRollsBackOnConstraintFailure() async throws {
        let database = try makeDatabase()
        let (ledgerId, _, _) = try await makeMergeTarget(database: database)
        let accountsBefore = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM qianlai_book_account WHERE ledger_id = ?",
                arguments: [ledgerId]
            )
        }

        let importer = LocalTransferImport(database: database)
        var source = makeMergeSource()
        source.document.members.append(
            TransferMember(
                key: ownerId, name: "我", email: nil,
                role: "owner", isVirtual: false, createdAt: "2026-01-01T00:00:00.000Z"
            )
        )
        source.document.projects[0].memberKeys = ["usr_owner", ownerId]

        // The state the failed merge must come back to: the seed entry's
        // self-seed row (谁写账谁在册) rides alongside the owner row.
        let membersBefore = try await database.writer.read { db in
            try LocalLedgerMemberRow.filter(Column("ledger_id") == ledgerId).fetchAll(db)
                .map(\.userId)
        }

        do {
            _ = try await importer.mergeIntoLocalLedger(
                source: source, ledgerId: ledgerId, ownerId: ownerId,
                importerEmail: importerEmail, importerName: importerName
            )
            XCTFail("the colliding project member rows must fail the merge")
        } catch {
            // The failure itself is the subject; the assertions below
            // prove the rollback.
        }

        // Zero change: the hobby account the file would have created is
        // not there, no entries landed, the counter never moved, no
        // members or projects were added.
        let accountsAfter = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM qianlai_book_account WHERE ledger_id = ?",
                arguments: [ledgerId]
            )
        }
        XCTAssertEqual(accountsAfter, accountsBefore)
        let entryCount = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM qianlai_journal_entry WHERE ledger_id = ?",
                arguments: [ledgerId]
            )
        }
        XCTAssertEqual(entryCount, 1)
        let ledgerRow = try await database.writer.read { db in
            try LocalLedgerRow.fetchOne(db, key: ledgerId)
        }
        XCTAssertEqual(ledgerRow?.lastEntryNo, 1)
        let memberRows = try await database.writer.read { db in
            try LocalLedgerMemberRow.filter(Column("ledger_id") == ledgerId).fetchAll(db)
                .map(\.userId)
        }
        XCTAssertEqual(Set(memberRows), Set(membersBefore), "the roster is untouched")
        let projectCount = try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM qianlai_project WHERE ledger_id = ?",
                arguments: [ledgerId]
            )
        }
        XCTAssertEqual(projectCount, 0)
    }

    /// The file-level guards the server merge enforces: a too-big file
    /// and an account with neither name nor code refuse at preview and
    /// the commit throws on them (the sheet disables the button; this is
    /// the belt to those braces).
    func testMergePlanMarksBlockingAndCommitRefuses() async throws {
        let database = try makeDatabase()
        let importer = LocalTransferImport(database: database)
        let (ledgerId, _, _) = try await makeMergeTarget(database: database)

        // An account with neither name nor code.
        var source = makeMergeSource()
        source.document.accounts.append(
            TransferAccount(
                key: "m-bad", name: nil, code: nil,
                type: "expense", parentKey: nil, sortOrder: 999, icon: nil,
                status: "active", flags: [], meta: nil, realAccountKey: nil
            )
        )
        let plan = try await importer.planMerge(source: source, ledgerId: ledgerId, ownerId: ownerId)
        XCTAssertEqual(
            plan.blocking,
            ["账户表中存在既没有名称也没有内置编码的账户，无法导入"]
        )
        do {
            _ = try await importer.mergeIntoLocalLedger(
                source: source, ledgerId: ledgerId, ownerId: ownerId,
                importerEmail: importerEmail, importerName: importerName
            )
            XCTFail("the commit must refuse a blocked file")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("文件无法导入"),
                "the refusal names the blocking rule: \(error.localizedDescription)"
            )
        }

        // More entries than the server merge's cap (the guard is
        // strictly greater-than — 20,000 itself passes).
        var big = makeMergeSource()
        let template = big.document.entries[0]
        var bulk: [TransferEntry] = []
        for index in 0...LocalTransferImport.maxMergeEntries {
            bulk.append(TransferEntry(
                key: "bulk-\(index)", entryNo: index,
                date: template.date, memo: "bulk", merchant: nil,
                status: "posted", countsInLedger: true,
                excludedFromBudget: false, guestCreated: false,
                projectKey: nil, paidByKey: nil, createdByKey: nil,
                createdAt: template.createdAt, location: nil,
                participants: [], lines: template.lines, attachments: []
            ))
        }
        big.document.entries = bulk
        let bigPlan = try await importer.planMerge(source: big, ledgerId: ledgerId, ownerId: ownerId)
        XCTAssertEqual(
            bigPlan.blocking,
            ["流水条数 \(LocalTransferImport.maxMergeEntries + 1) 超过 \(LocalTransferImport.maxMergeEntries) 上限"]
        )
    }

    /// The resolveTargetLedger guard: a missing or archived target
    /// refuses both the preview and the commit.
    func testMergeRefusesMissingOrArchivedTarget() async throws {
        let database = try makeDatabase()
        let repository = LocalLedgerRepository(database: database)
        let ledger = try await repository.create(
            name: "归档账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: ownerId
        )
        try await database.writer.write { db in
            var row = try LocalLedgerRow.fetchOne(db, key: ledger.id)
            row?.status = "archived"
            try row?.update(db)
        }

        let importer = LocalTransferImport(database: database)
        do {
            _ = try await importer.planMerge(
                source: makeMergeSource(), ledgerId: ledger.id, ownerId: ownerId
            )
            XCTFail("an archived target must refuse the preview")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("目标账本"),
                "the refusal names the target rule: \(error.localizedDescription)"
            )
        }
        do {
            _ = try await importer.mergeIntoLocalLedger(
                source: makeMergeSource(), ledgerId: ledger.id, ownerId: ownerId,
                importerEmail: importerEmail, importerName: importerName
            )
            XCTFail("an archived target must refuse the commit")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("目标账本"),
                "the refusal names the target rule: \(error.localizedDescription)"
            )
        }
        do {
            _ = try await importer.planMerge(
                source: makeMergeSource(), ledgerId: "no-such-ledger", ownerId: ownerId
            )
            XCTFail("a missing target must refuse the preview")
        } catch {
            // Covered by the same guard.
        }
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
