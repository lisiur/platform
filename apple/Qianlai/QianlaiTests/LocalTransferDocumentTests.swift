//
//  LocalTransferDocumentTests.swift
//  QianlaiTests
//
//  T3.1's golden comparison (contract C5): a fixture dataset exported
//  from the local store must decode back — field by field, null for
//  null — into the golden document transcribed from the server's
//  `ledgerExportDocumentSchema` v1 (transfer/format.ts). The golden
//  struct literal IS the alignment pin: a renamed field, a dropped
//  null, a type drift on either side fails this test. The same fixture,
//  mirrored as a TypeScript literal, is schema-asserted server-side
//  (packages/service `ios-transfer-document.golden.test.ts`) — the two
//  files cross-reference and must move together.
//

import CryptoKit
import XCTest
@testable import Qianlai

final class LocalTransferDocumentTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_770_000_000)
    /// The fixture owner IS the install identity — the production shape
    /// (every local row is stamped with it), and the name/email branches
    /// in the export read it as such.
    private var ownerId: String { LocalIdentity.userId }

    /// The fixture dataset: accounts (one seeded-code parent + one named
    /// child + one real-account-linked asset), two entries (one with a
    /// photo receipt and a participant), a project with a member, all
    /// three budget kinds, an excluded category, and the quickEntry
    /// preference — every top-level document array exercised.
    private struct Fixture {
        var database: LocalDatabase
        var ledgerId: String
        var assetAccountId: String
        var foodAccountId: String
        var snackAccountId: String
        var realAccountId: String
        var projectId: String
        var entry1Id: String
        var entry2Id: String
        var photoBytes: Data
        var photoAttachmentId: String
        var memberUserId: String
    }

    private func makeFixture() async throws -> Fixture {
        let database = try LocalDatabase(inMemory: true)
        let ledgerRepository = LocalLedgerRepository(database: database)
        let created = try await ledgerRepository.create(
            name: "golden 账本",
            description: "fixture ledger",
            currency: "CNY",
            seedStarterAccounts: false,
            ownerId: ownerId,
            now: fixedNow
        )
        let ledgerId = created.id
        let timestamp = LocalValues.timestamp(from: fixedNow)

        // Real account + the accounts (inserted directly for code control).
        let realAccountId = "real-1"
        try await database.writer.write { db in
            try LocalRealAccountRow(
                id: realAccountId, ownerId: self.ownerId, name: "招商卡",
                type: "asset", status: "active", icon: "💳", meta: nil,
                createdAt: timestamp, updatedAt: timestamp
            ).insert(db)
        }
        let settings = LocalSettingsWriteRepository(database: database)
        // Accounts inserted directly: the fixture controls `code`, `name`
        // (a seeded account carries none) and parentage exactly.
        let assetAccountId = "acc-asset"
        let foodAccountId = "acc-food"
        let snackAccountId = "acc-snack"
        try await database.writer.write { db in
            try LocalBookAccountRow(
                id: assetAccountId, ledgerId: ledgerId, name: nil,
                code: "defaultAccount", type: "asset", sortOrder: 5,
                parentId: nil, status: "active", icon: "👛",
                flags: LocalBookAccountRow.build(flags: [
                    LocalSeed.builtinFlag, LocalSeed.defaultDebitFlag, LocalSeed.defaultCreditFlag,
                ]),
                meta: nil, realAccountId: realAccountId,
                createdAt: timestamp, updatedAt: timestamp
            ).insert(db)
            try LocalBookAccountRow(
                id: foodAccountId, ledgerId: ledgerId, name: "餐饮",
                code: "food", type: "expense", sortOrder: 200,
                parentId: nil, status: "active", icon: "🍜",
                flags: LocalBookAccountRow.build(flags: []),
                meta: nil, realAccountId: nil,
                createdAt: timestamp, updatedAt: timestamp
            ).insert(db)
            try LocalBookAccountRow(
                id: snackAccountId, ledgerId: ledgerId, name: "零食",
                code: nil, type: "expense", sortOrder: 0,
                parentId: foodAccountId, status: "active", icon: "🍿",
                flags: LocalBookAccountRow.build(flags: []),
                meta: "{\"custom\":true}", realAccountId: nil,
                createdAt: timestamp, updatedAt: timestamp
            ).insert(db)
        }

        // Budgets: year + month override + category budget.
        try await settings.setYearBudget(ledgerId: ledgerId, year: 2026, cents: 5_000_00)
        try await settings.setMonthBudget(ledgerId: ledgerId, year: 2026, month: 3, cents: 6_000_00)
        try await settings.upsertCategoryBudget(ledgerId: ledgerId, year: 2026, accountId: foodAccountId, cents: 1_200_00)
        try await settings.setExcludedCategories(ledgerId: ledgerId, accountIds: [foodAccountId])

        // Project + one member (a person who is NOT the install identity).
        let projectId = try await settings.createProject(
            ledgerId: ledgerId, creatorId: ownerId, name: "京都之行",
            description: nil,
            startDate: Date(timeIntervalSince1970: 1_760_000_000),
            endDate: nil, now: fixedNow
        )
        let memberUserId = "usr_alice"
        try await database.writer.write { db in
            try LocalProjectMemberRow(
                id: "pm-1", projectId: projectId, userId: memberUserId, createdAt: timestamp
            ).insert(db)
            try LocalLedgerMemberRow(
                id: "lm-alice", ledgerId: ledgerId, userId: memberUserId,
                role: "viewer", createdAt: timestamp
            ).insert(db)
            try LocalMemberNameRow(userId: memberUserId, name: "Alice", email: "alice@example.com").insert(db)
        }

        // Entry 1: meal with a photo, paid by Alice, tagged participant.
        let photoBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        let attachmentStore = LocalAttachmentStore(database: database)
        let staged = try await attachmentStore.stage(
            data: photoBytes, mimeType: "image/png", now: fixedNow
        )
        let journal = LocalJournalWriteRepository(database: database)
        let entry1 = try await journal.createEntry(
            ledgerId: ledgerId,
            creatorId: ownerId,
            draft: .init(
                date: Date(timeIntervalSince1970: 1_768_500_000),
                memo: "午餐拉面",
                lines: [
                    (accountId: foodAccountId, debit: 32.5, credit: 0.0, memo: nil),
                    (accountId: assetAccountId, debit: 0.0, credit: 32.5, memo: "master card"),
                ],
                participantUserIds: [memberUserId],
                paidByUserId: memberUserId,
                projectId: projectId,
                countsInLedger: true,
                excludedFromBudget: false,
                location: .replace(.init(address: "京都府", addressName: "一兰", latitude: 35.003, longitude: 135.778)),
                merchant: "一兰拉面",
                attachmentIds: [staged.id]
            ),
            now: fixedNow
        )

        // Entry 2: income, budget-excluded, not counted in ledger.
        let entry2 = try await journal.createEntry(
            ledgerId: ledgerId,
            creatorId: ownerId,
            draft: .init(
                date: Date(timeIntervalSince1970: 1_768_600_000),
                memo: "兼职工资",
                lines: [
                    (accountId: assetAccountId, debit: 300.0, credit: 0.0, memo: nil),
                    (accountId: foodAccountId, debit: 0.0, credit: 300.0, memo: nil),
                ],
                participantUserIds: nil,
                paidByUserId: nil,
                projectId: nil,
                countsInLedger: false,
                excludedFromBudget: true,
                location: nil,
                merchant: nil
            ),
            now: fixedNow
        )

        // The quickEntry preference rides its local row.
        try await database.writer.write { db in
            try LocalPreferenceRow(
                id: "pref-1", userId: self.ownerId, scopeType: "ledger",
                scopeId: ledgerId,
                data: "{\"quickEntry\":{\"chipFields\":[\"amount\",\"category\"]}}",
                createdAt: timestamp, updatedAt: timestamp
            ).insert(db)
        }

        return Fixture(
            database: database,
            ledgerId: ledgerId,
            assetAccountId: assetAccountId,
            foodAccountId: foodAccountId,
            snackAccountId: snackAccountId,
            realAccountId: realAccountId,
            projectId: projectId,
            entry1Id: entry1.id,
            entry2Id: entry2.id,
            photoBytes: photoBytes,
            photoAttachmentId: staged.id,
            memberUserId: memberUserId
        )
    }

    // MARK: - The golden comparison (C5)

    /// Fixture export ↔ golden document, field by field. The golden is
    /// the server schema transcribed: `packages/service/src/modules/
    /// bookkeeping/transfer/format.ts` `ledgerExportDocumentSchema` v1.
    /// The TypeScript mirror of this exact fixture lives in
    /// `packages/service/src/modules/bookkeeping/transfer/__tests__/
    /// ios-transfer-document.golden.test.ts` — keep the two in lockstep.
    func testExportMatchesServerSchemaGoldenFieldByField() async throws {
        let fixture = try await makeFixture()
        let export = LocalTransferExport(database: fixture.database)
        let document = try await export.document(
            ledgerId: fixture.ledgerId,
            timezoneOffsetMinutes: 480,
            now: fixedNow
        )

        let createdAt = LocalValues.timestamp(from: fixedNow)
        let entry1Date = LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_768_500_000))
        let entry2Date = LocalValues.timestamp(from: Date(timeIntervalSince1970: 1_768_600_000))
        let startDate = TransferFormat.instantString(from: Date(timeIntervalSince1970: 1_760_000_000))
        let photoName = "E000001-1.png"

        let golden = LedgerExportDocument(
            formatVersion: 1,
            exportedAt: TransferFormat.instantString(from: fixedNow),
            timezoneOffsetMinutes: 480,
            ledger: TransferLedger(
                key: fixture.ledgerId,
                name: "golden 账本",
                description: "fixture ledger",
                currency: "CNY",
                status: "active",
                isDefault: false,
                createdAt: createdAt
            ),
            budgetExcludedAccountKeys: [fixture.foodAccountId],
            // Export order = sort_order, name, id (the fixed cumulative
            // ordering): snack(0) before asset(5) before food(200).
            accounts: [
                TransferAccount(
                    key: fixture.snackAccountId, name: "零食", code: nil,
                    type: "expense", parentKey: fixture.foodAccountId,
                    sortOrder: 0, icon: "🍿", status: "active", flags: [],
                    meta: .object(TransferJSONObject(pairs: [("custom", .bool(true))])),
                    realAccountKey: nil
                ),
                TransferAccount(
                    key: fixture.assetAccountId, name: nil, code: "defaultAccount",
                    type: "asset", parentKey: nil, sortOrder: 5, icon: "👛",
                    status: "active",
                    flags: ["builtin", "defaultDebit", "defaultCredit"],
                    meta: nil, realAccountKey: fixture.realAccountId
                ),
                TransferAccount(
                    key: fixture.foodAccountId, name: "餐饮", code: "food",
                    type: "expense", parentKey: nil, sortOrder: 200, icon: "🍜",
                    status: "active", flags: [], meta: nil, realAccountKey: nil
                ),
            ],
            entries: [
                TransferEntry(
                    key: fixture.entry1Id,
                    entryNo: 1,
                    date: entry1Date,
                    memo: "午餐拉面",
                    merchant: "一兰拉面",
                    status: "posted",
                    countsInLedger: true,
                    excludedFromBudget: false,
                    guestCreated: false,
                    projectKey: fixture.projectId,
                    paidByKey: fixture.memberUserId,
                    createdByKey: ownerId,
                    createdAt: createdAt,
                    location: TransferEntryLocation(
                        address: "京都府", addressName: "一兰",
                        latitude: 35.003, longitude: 135.778
                    ),
                    participants: [
                        TransferEntryParticipant(
                            key: fixture.memberUserId, name: "Alice",
                            email: "alice@example.com"
                        )
                    ],
                    lines: [
                        TransferEntryLine(
                            accountKey: fixture.foodAccountId,
                            debitCents: 3250, creditCents: 0, memo: nil
                        ),
                        TransferEntryLine(
                            accountKey: fixture.assetAccountId,
                            debitCents: 0, creditCents: 3250, memo: "master card"
                        ),
                    ],
                    attachments: [
                        TransferEntryAttachment(
                            file: photoName, mimeType: "image/png",
                            size: fixture.photoBytes.count,
                            hash: LocalAttachmentStore.sha256Hex(fixture.photoBytes)
                        )
                    ]
                ),
                TransferEntry(
                    key: fixture.entry2Id,
                    entryNo: 2,
                    date: entry2Date,
                    memo: "兼职工资",
                    merchant: nil,
                    status: "posted",
                    countsInLedger: false,
                    excludedFromBudget: true,
                    guestCreated: false,
                    projectKey: nil,
                    // The postEntry default: payer falls back to the
                    // creator, so the exported row carries it.
                    paidByKey: ownerId,
                    createdByKey: ownerId,
                    createdAt: createdAt,
                    location: nil,
                    participants: [],
                    lines: [
                        TransferEntryLine(
                            accountKey: fixture.assetAccountId,
                            debitCents: 30000, creditCents: 0, memo: nil
                        ),
                        TransferEntryLine(
                            accountKey: fixture.foodAccountId,
                            debitCents: 0, creditCents: 30000, memo: nil
                        ),
                    ],
                    attachments: []
                ),
            ],
            projects: [
                TransferProject(
                    key: fixture.projectId, name: "京都之行", description: nil,
                    status: "active", startDate: startDate, endDate: nil,
                    // createProject seeds the creator's membership first,
                    // the fixture's member second (the server's project
                    // creation rule mirrored).
                    memberKeys: [ownerId, fixture.memberUserId]
                )
            ],
            members: [
                TransferMember(
                    key: ownerId, name: LocalIdentity.displayName,
                    email: nil, role: "owner", isVirtual: false, createdAt: createdAt
                ),
                TransferMember(
                    key: fixture.memberUserId, name: "Alice",
                    email: "alice@example.com", role: "viewer",
                    isVirtual: true, createdAt: createdAt
                ),
            ],
            budgets: [
                TransferBudget(kind: "year", year: 2026, month: nil, accountKey: nil, cents: 5_000_00),
                TransferBudget(kind: "month", year: 2026, month: 3, accountKey: nil, cents: 6_000_00),
                TransferBudget(kind: "category", year: 2026, month: nil, accountKey: fixture.foodAccountId, cents: 1_200_00),
            ],
            realAccounts: [
                TransferRealAccount(
                    key: fixture.realAccountId, name: "招商卡", type: "asset",
                    status: "active", icon: "💳", meta: nil
                )
            ],
            preferences: [
                TransferPreference(
                    scope: "ledger", scopeKey: fixture.ledgerId,
                    key: "quickEntry",
                    value: .object(TransferJSONObject(pairs: [
                        ("chipFields", .array([.string("amount"), .string("category")]))
                    ]))
                )
            ]
        )
        XCTAssertEqual(document, golden)
    }

    /// The zod schema's `nullable()` fields must be PRESENT as JSON nulls
    /// (a synthesized Codable would drop them and the server would 400).
    /// Pinned on the raw bytes for a document full of nils.
    func testNullFieldsAreEmittedAsExplicitNulls() async throws {
        let fixture = try await makeFixture()
        let export = LocalTransferExport(database: fixture.database)
        let document = try await export.document(
            ledgerId: fixture.ledgerId, timezoneOffsetMinutes: 0, now: fixedNow
        )
        let data = try TransferFormat.documentJSON(document)
        let text = String(data: data, encoding: .utf8)!
        XCTAssertTrue(text.contains("\"description\":null"), "ledger.description must exist even when nil")
        XCTAssertTrue(text.contains("\"code\":null"), "account.code must exist even when nil")
        XCTAssertTrue(text.contains("\"email\":null"), "member.email must exist even when nil")
        XCTAssertTrue(text.contains("\"month\":null"), "budget.month must exist on year rows")
        XCTAssertTrue(text.contains("\"location\":null"), "entry.location must exist even when nil")
        XCTAssertTrue(text.contains("\"meta\":null"), "account.meta must exist even when nil")
    }

    // MARK: - The backup archive (T3.4)

    func testBackupZipCarriesDocumentAndPhotoBytes() async throws {
        let fixture = try await makeFixture()
        let export = LocalTransferExport(database: fixture.database)
        let zip = try await export.backupZip(
            ledgerId: fixture.ledgerId,
            includePhotos: true,
            timezoneOffsetMinutes: 480,
            now: fixedNow
        )

        let entries = try LocalZipArchive.readEntries(from: zip)
        let names = entries.map(\.name)
        XCTAssertEqual(names, [TransferFormat.documentEntry, "photos/E000001-1.png"])

        let documentData = try XCTUnwrap(entries.first { $0.name == TransferFormat.documentEntry }?.data)
        let document = try TransferFormat.decodeDocument(from: documentData)
        XCTAssertEqual(document.ledger.name, "golden 账本")
        XCTAssertEqual(document.entries.count, 2)
        XCTAssertEqual(document.entries[0].attachments.first?.file, "E000001-1.png")

        let photoData = try XCTUnwrap(entries.first { $0.name == "photos/E000001-1.png" }?.data)
        XCTAssertEqual(photoData, fixture.photoBytes, "photo bytes ride the archive untouched")
    }

    func testBackupZipWithoutPhotosOmitsTheFolder() async throws {
        let fixture = try await makeFixture()
        let export = LocalTransferExport(database: fixture.database)
        let zip = try await export.backupZip(
            ledgerId: fixture.ledgerId, includePhotos: false,
            timezoneOffsetMinutes: 480, now: fixedNow
        )
        let entries = try LocalZipArchive.readEntries(from: zip)
        XCTAssertEqual(entries.map(\.name), [TransferFormat.documentEntry])
    }

    // MARK: - The roster fields (ISSUE-639)

    /// A ledger whose roster carries an archived virtual member with an
    /// avatar: the backup export names the archive stamp and the avatar
    /// file, the zip carries the bytes under `members/`, the no-photos
    /// export drops the bytes (the declared degradation), and the upgrade
    /// remap omits the roster fields wholesale.
    func testRosterArchiveAndAvatarRideBackupAndZipButNotUpgrade() async throws {
        let database = try LocalDatabase(inMemory: true)
        let ledgerRepository = LocalLedgerRepository(database: database)
        let created = try await ledgerRepository.create(
            name: "名册账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: ownerId, now: fixedNow
        )
        let avatarBytes = Data("avatar-jpeg-bytes".utf8)
        let members = LocalMemberRepository(database: database)
        let member = try await members.add(
            ledgerId: created.id, name: "档案成员", avatarData: avatarBytes,
            now: fixedNow
        )
        try await members.archive(memberRowId: member.id, now: fixedNow.addingTimeInterval(60))
        let export = LocalTransferExport(database: database)

        let document = try await export.document(
            ledgerId: created.id, timezoneOffsetMinutes: 480, now: fixedNow
        )
        let exported = try XCTUnwrap(document.members.first { $0.key == member.userId })
        XCTAssertEqual(exported.role, "viewer")
        XCTAssertNotNil(exported.archivedAt, "the archive stamp travels")
        XCTAssertEqual(exported.avatarFile, LocalAvatarStore.fileName(memberRowId: member.id))

        let zip = try await export.backupZip(
            ledgerId: created.id, includePhotos: true, timezoneOffsetMinutes: 480, now: fixedNow
        )
        let entries = try LocalZipArchive.readEntries(from: zip)
        let avatarEntry = entries.first {
            $0.name == TransferFormat.memberAvatarPrefix + LocalAvatarStore.fileName(memberRowId: member.id)
        }
        XCTAssertEqual(avatarEntry?.data, avatarBytes, "the avatar bytes ride under members/")

        // The no-photos export: the roster stays, the avatar files don't —
        // the import falls back to the initial circle (the declared
        // degradation).
        let bareZip = try await export.backupZip(
            ledgerId: created.id, includePhotos: false, timezoneOffsetMinutes: 480, now: fixedNow
        )
        let bareEntries = try LocalZipArchive.readEntries(from: bareZip)
        XCTAssertFalse(bareEntries.contains { $0.name.hasPrefix(TransferFormat.memberAvatarPrefix) })

        // The upgrade remap omits the roster fields (the cloud member face
        // is untouched).
        let upgraded = try await export.document(
            ledgerId: created.id,
            timezoneOffsetMinutes: 480,
            remap: .init(fromUserId: ownerId, toKey: "user-1", toName: "签署人", toEmail: "user-1@example.com"),
            now: fixedNow
        )
        let upgradedMember = try XCTUnwrap(upgraded.members.first { $0.key == member.userId })
        XCTAssertNil(upgradedMember.archivedAt, "the upgrade export omits the archive stamp")
        XCTAssertNil(upgradedMember.avatarFile, "the upgrade export omits the avatar reference")
    }

    // MARK: - Format helpers

    func testPhotoFileNameMatchesServerRule() {
        // format.ts photoFileName: E + entryNo padStart(6) + '-' + index.
        XCTAssertEqual(
            TransferFormat.photoFileName(entryNo: 1, index: 1, fileExtension: "jpg"),
            "E000001-1.jpg"
        )
        XCTAssertEqual(
            TransferFormat.photoFileName(entryNo: 12_345, index: 9, fileExtension: "png"),
            "E012345-9.png"
        )
    }

    func testInstantRenderingMatchesToISOString() {
        // toISOString(): always milliseconds, always Z.
        XCTAssertEqual(
            TransferFormat.instantString(from: Date(timeIntervalSince1970: 1_770_000_000)),
            "2026-02-02T02:40:00.000Z"
        )
        // Round trip, fractional input included.
        let date = Date(timeIntervalSince1970: 1_768_500_000.125)
        let round = TransferFormat.date(fromInstant: TransferFormat.instantString(from: date))
        XCTAssertEqual(round?.timeIntervalSince1970 ?? 0, 1_768_500_000.125, accuracy: 0.001)
    }

    // MARK: - The same-user two-row collapse (the 分摊 0.00 fix's R3)

    /// The remap collapse's lock: one ledger can carry TWO member rows
    /// whose keys collide under the upgrade remap — the owner row (the
    /// install identity, remapped onto the signed-in key) + a member row
    /// whose userId already IS the signed-in id. The export must collapse
    /// them onto ONE member and the owner row is the one that survives
    /// (earliest created_at). Backup exports (no remap) keep both rows:
    /// the collapse is the upgrade path's job alone.
    func testUpgradeExportCollapsesSameUserMemberRowsOntoTheOwnerKey() async throws {
        let database = try LocalDatabase(inMemory: true)
        let ledgerRepository = LocalLedgerRepository(database: database)
        let created = try await ledgerRepository.create(
            name: "同人两行账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: ownerId, now: fixedNow
        )
        // The colliding row: the signed-in account's id as the userId (a
        // row that arrived under the real key), later timestamp — the
        // remap sends both rows to "user-1".
        try await database.writer.write { db in
            try LocalLedgerMemberRow(
                id: "colliding-member", ledgerId: created.id, userId: "user-1",
                role: "member",
                createdAt: LocalValues.timestamp(from: fixedNow.addingTimeInterval(60))
            ).insert(db)
        }

        let export = LocalTransferExport(database: database)
        let document = try await export.document(
            ledgerId: created.id,
            timezoneOffsetMinutes: 480,
            remap: .init(fromUserId: ownerId, toKey: "user-1", toName: "签署人", toEmail: "user-1@example.com"),
            now: fixedNow
        )
        let ownerKeyMembers = document.members.filter { $0.key == "user-1" }
        XCTAssertEqual(ownerKeyMembers.count, 1, "the remap collapses both rows onto one member")
        XCTAssertEqual(ownerKeyMembers.first?.role, "owner", "the owner row survives the collapse")
        XCTAssertEqual(ownerKeyMembers.first?.isVirtual, false, "the surviving row stays a real person")

        // Without the remap (backup export), both rows ride as they are.
        let backup = try await export.document(
            ledgerId: created.id,
            timezoneOffsetMinutes: 480,
            now: fixedNow
        )
        XCTAssertEqual(backup.members.count, 2, "backup exports keep the rows verbatim")
    }
}
