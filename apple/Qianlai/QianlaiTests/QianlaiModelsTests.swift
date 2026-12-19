//
//  QianlaiModelsTests.swift
//  QianlaiTests
//
//  Created by Lisiur Day on 2026/8/26.
//

import XCTest
@testable import Qianlai

@MainActor
final class QianlaiModelsTests: XCTestCase {
    // MARK: - Category budget models

    func testCategoryBudgetSettingsDecodes() throws {
        let json = """
        {
          "year": 2026,
          "categories": [{"accountId": "acc-food", "cents": 120000}],
          "carryOver": [{"accountId": "acc-food", "cents": 100000}]
        }
        """
        let decoded = try JSONDecoder().decode(CategoryBudgetSettings.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.year, 2026)
        XCTAssertEqual(decoded.budget(accountId: "acc-food")?.cents, 120_000)
        XCTAssertEqual(decoded.budget(accountId: "acc-taxi"), nil)
        XCTAssertEqual(decoded.carryOverCents(accountId: "acc-food"), 100_000)
        XCTAssertEqual(decoded.carryOverCents(accountId: "acc-taxi"), nil)
    }

    func testCategoryBudgetReportDecodes() throws {
        let json = """
        {
          "year": 2026,
          "currency": "CNY",
          "categories": [
            {
              "accountId": "acc-food",
              "name": null,
              "code": "food",
              "icon": "🍜",
              "budgetCents": 120000,
              "spentCents": 98000
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(CategoryBudgetReport.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.categories.count, 1)
        let row = decoded.categories[0]
        // Seeded categories render their localized label from the code.
        XCTAssertEqual(row.displayName, L10n.string("account.name.food", defaultValue: "food"))
        XCTAssertEqual(row.displayIcon, "🍜")
        XCTAssertEqual(row.budgetCents, 120_000)
        XCTAssertEqual(row.spentCents, 98_000)
    }

    override func setUp() {
        super.setUp()
        PinnedLanguage.pin()
    }

    override func tearDown() {
        PinnedLanguage.restore()
        super.tearDown()
    }

    // MARK: - Ledger (single-user semantics)

    func testLedgerPostingFollowsActiveStatus() {
        var ledger = makeLedger(status: "active")
        XCTAssertTrue(ledger.canPost)
        ledger.status = "archived"
        XCTAssertFalse(ledger.canPost)
    }

    func testLedgerDecodeIgnoresUnknownCloudKeys() throws {
        // A payload written before the local-only trim (owner/role/member
        // facts, the storage tag) decodes with those keys ignored — the
        // field-deletion contract (no misjudged-drop path for old caches).
        let json = """
        {"id":"l1","name":"Family","description":null,"currency":"CNY","status":"active",
         "isDefault":true,"createdAt":0,"updatedAt":0,
         "ownerId":"u1","myRole":"viewer","membersCount":4,"shared":true,"storage":"cloud"}
        """
        let decoded = try JSONDecoder().decode(QianlaiLedger.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.id, "l1")
        XCTAssertEqual(decoded.name, "Family")
        XCTAssertEqual(decoded.status, "active")
        XCTAssertTrue(decoded.canPost)
    }

    // MARK: - Account tree & flags

    func testDefaultPocketDetection() {
        let plain = makeAccount(id: "1", flags: [])
        let debit = makeAccount(id: "2", flags: ["defaultDebit"])
        let credit = makeAccount(id: "3", flags: ["defaultCredit"])
        XCTAssertFalse(plain.isDefaultPocket)
        XCTAssertTrue(debit.isDefaultPocket)
        XCTAssertTrue(credit.isDefaultPocket)
        XCTAssertTrue(makeAccount(id: "4", flags: ["builtin"]).isBuiltin)
    }

    func testTreeBuildsParentFirstWithDepth() {
        let root = makeAccount(id: "root", sortOrder: 0)
        let child = makeAccount(id: "child", sortOrder: 1, parentId: "root")
        let grandChild = makeAccount(id: "grand", sortOrder: 2, parentId: "child")
        let otherRoot = makeAccount(id: "other", sortOrder: 3)
        let orphan = makeAccount(id: "orphan", sortOrder: 4, parentId: "missing")

        let entries = AccountTreeEntry.build([root, child, grandChild, otherRoot, orphan])
        XCTAssertEqual(entries.map(\.account.id), ["root", "child", "grand", "other", "orphan"])
        XCTAssertEqual(entries[0].depth, 0)
        XCTAssertEqual(entries[1].depth, 1)
        XCTAssertEqual(entries[2].depth, 2)
        XCTAssertEqual(entries[3].depth, 0)
        XCTAssertEqual(entries[4].depth, 0)
    }

    func testTreeHidesArchivedByDefault() {
        let a = makeAccount(id: "a", sortOrder: 0)
        let b = makeAccount(id: "b", sortOrder: 1, status: "archived")
        XCTAssertEqual(AccountTreeEntry.build([a, b]).map(\.account.id), ["a"])
        XCTAssertEqual(
            AccountTreeEntry.build([a, b], includeArchived: true).map(\.account.id),
            ["a", "b"]
        )
    }

    func testAccountDisplayNamePrefersOverrideThenCode() {
        XCTAssertEqual(makeAccount(id: "1", name: "Custom").displayName, "Custom")
        // Seeded codes resolve through the string catalog (L10n-aware).
        XCTAssertEqual(makeAccount(id: "1", code: "cash").displayName, "Cash")
        XCTAssertEqual(makeAccount(id: "1", code: "notARealCode").displayName, "notARealCode")
        XCTAssertEqual(makeAccount(id: "1").displayName, "—")
    }

    // MARK: - Quick entry expansion

    func testQuickEntryRequiresKindSpecificSides() {
        var draft = QuickEntryDraft()
        draft.kind = .expense
        draft.amount = 10
        draft.debitAccountId = "expense-cat"
        XCTAssertTrue(draft.isValid)

        // expense without category (debit) is invalid
        draft.debitAccountId = nil
        draft.creditAccountId = "wallet"
        XCTAssertFalse(draft.isValid)

        draft.kind = .income
        draft.creditAccountId = "salary"
        XCTAssertTrue(draft.isValid)

        draft.kind = .transfer
        draft.debitAccountId = "a"
        draft.creditAccountId = "a"
        XCTAssertFalse(draft.isValid)
        XCTAssertTrue(draft.isSameAccount)

        draft.creditAccountId = "b"
        XCTAssertTrue(draft.isValid)
    }

    func testViewerShareChargesUntaggedEntriesToThePayer() {
        // The recorder bears nothing when someone else fronted the money;
        // the payer bears the untagged entry in full — mirroring the
        // server's viewerShareCents fallback.
        let johnPaid = makeEntry(paidById: "user-john", participants: [])
        XCTAssertEqual(johnPaid.viewerShareCents(viewerUserId: "user-john"), 1000)
        XCTAssertEqual(johnPaid.viewerShareCents(viewerUserId: "user-me"), 0)

        // No explicit payer (legacy/deleted payer): falls back to the
        // recorder exactly as before the field existed.
        let recorderPaid = makeEntry(paidById: nil, participants: [])
        XCTAssertEqual(recorderPaid.viewerShareCents(viewerUserId: "user-me"), 1000)
    }

    func testMemberSharesCentsRoundTripsThroughTheJournalListPayload() throws {
        // The journal list endpoint attaches the ledger members' combined
        // share under this exact key; nil where the server omits it (the
        // field is optional so dashboard recent entries and single-entry
        // responses decode unchanged).
        var entry = makeEntry(paidById: "user-me", participants: [])
        XCTAssertNil(entry.memberSharesCents)

        entry.memberSharesCents = 1500
        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(JournalEntry.self, from: data)
        XCTAssertEqual(decoded.memberSharesCents, 1500)
    }

    func testExcludedFromBudgetRoundTripsThroughTheEntry() throws {
        // The entry model decodes the flag off the wire; the draft's
        // default resolution lands as the resolved final result.
        var entry = makeEntry(paidById: nil, participants: [])
        XCTAssertFalse(entry.excludedFromBudget)

        entry.excludedFromBudget = true
        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(JournalEntry.self, from: data)
        XCTAssertTrue(decoded.excludedFromBudget)
    }

    /// A ¥10 expense with the category and default-pocket lines, recorded
    /// by user-me.
    private func makeEntry(paidById: String?, participants: [EntryParticipant]) -> JournalEntry {
        let food = JournalLineAccountRef(
            id: "acc-food", name: "Food", code: nil, type: .expense,
            sortOrder: 10, icon: nil, flags: nil
        )
        let pocket = JournalLineAccountRef(
            id: "acc-pocket", name: nil, code: "defaultAccount", type: .asset,
            sortOrder: 5, icon: nil, flags: nil
        )
        return JournalEntry(
            id: "e-1",
            ledgerId: "led-1",
            entryNo: 1,
            date: Date(timeIntervalSince1970: 0),
            memo: nil,
            status: "posted",
            countsInLedger: true,
            guestCreated: false,
            createdById: "user-me",
            createdBy: EntryUserRef(id: "user-me", name: "Me", email: nil, avatar: nil),
            paidById: paidById,
            paidBy: paidById.map {
                EntryUserRef(id: $0, name: $0 == "user-me" ? "Me" : "John", email: nil, avatar: nil)
            },
            createdAt: Date(timeIntervalSince1970: 0),
            projectId: nil,
            project: nil,
            location: nil,
            lines: [
                JournalLine(id: "l-1", accountId: "acc-food", account: food, debit: 10, credit: 0, memo: nil),
                JournalLine(id: "l-2", accountId: "acc-pocket", account: pocket, debit: 0, credit: 10, memo: nil),
            ],
            participants: participants
        )
    }

    func testEntryLocationRefDisplayNameFallbacks() {
        let named = EntryLocationRef(
            address: "1 Zhongguancun St, Beijing",
            addressName: "Starbucks",
            latitude: 39.983425,
            longitude: 116.322083
        )
        XCTAssertEqual(named.displayName, "Starbucks")

        let addressed = EntryLocationRef(
            address: "1 Zhongguancun St, Beijing",
            addressName: nil,
            latitude: nil,
            longitude: nil
        )
        XCTAssertEqual(addressed.displayName, "1 Zhongguancun St, Beijing")

        XCTAssertNil(EntryLocationRef(
            address: nil, addressName: nil, latitude: nil, longitude: nil
        ).displayName)
    }

    // MARK: - JSONValue

    func testJsonValueRoundTrip() throws {
        let original: [String: JSONValue] = [
            "cardNo": .string("6222 *** 1234"),
            "count": .number(3),
            "flag": .bool(true),
            "nested": .object(["a": .array([.string("x"), .number(1)])]),
        ]
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testJsonValueEditableString() {
        XCTAssertEqual(JSONValue.string("abc").editableString, "abc")
        XCTAssertEqual(JSONValue.number(3).editableString, "3")
        XCTAssertEqual(JSONValue.number(3.5).editableString, "3.5")
        XCTAssertEqual(JSONValue.bool(true).editableString, "true")
        XCTAssertEqual(JSONValue.null.editableString, "")
    }

    // MARK: - Manual encodable bodies

    /// The reorder item requires the `parentId` key on every item
    /// (root accounts send explicit null); a synthesized encodeIfPresent
    /// omission would break the contract.
    func testReorderAccountItemEncodesRootParentAsNull() throws {
        let body = ReorderAccountsBody(items: [
            ReorderAccountItem(id: "root", parentId: nil, sortOrder: 0),
            ReorderAccountItem(id: "leaf", parentId: "root", sortOrder: 1),
        ])
        let object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(body)
        ) as! [String: Any]
        let items = object["items"] as! [[String: Any]]
        XCTAssertTrue(items[0]["parentId"] is NSNull)
        XCTAssertEqual(items[1]["parentId"] as? String, "root")
        XCTAssertEqual(items[0]["sortOrder"] as? Int, 0)
    }

    // MARK: - Formatting & dates

    func testMoneyFormatting() {
        XCTAssertEqual(Money.format(0), "0.00")
        XCTAssertEqual(Money.format(1234.5), "1,234.50")
        XCTAssertEqual(Money.format(-42), "-42.00")
    }

    func testMoneyCurrencyFormatting() {
        XCTAssertEqual(Money.format(1234.5, currency: "CNY"), "¥1,234.50")
        XCTAssertEqual(Money.format(9, currency: "cny"), "¥9.00")
        XCTAssertEqual(Money.format(5, currency: "HKD"), "HK$5.00")
        // The sign leads the symbol, never trails it.
        XCTAssertEqual(Money.format(-42, currency: "CNY"), "-¥42.00")
        // Unknown codes fall back to the code itself.
        XCTAssertEqual(Money.format(1, currency: "XXX"), "XXX1.00")
        // No currency renders the bare amount.
        XCTAssertEqual(Money.format(2.5, currency: nil), "2.50")
        XCTAssertEqual(Money.format(2.5, currency: ""), "2.50")
        XCTAssertEqual(Money.symbol(for: "usd"), "$")
    }

    func testLocalDayBounds() {
        let date = Date(timeIntervalSince1970: 1_000_000)
        let start = Calendar.current.startOfDay(for: date)
        let end = AppDates.localEndOfDay(date)
        XCTAssertEqual(end.timeIntervalSince(start), 86399.999, accuracy: 0.001)
        XCTAssertTrue(Calendar.current.isDate(start, inSameDayAs: date))
        XCTAssertTrue(Calendar.current.isDate(end, inSameDayAs: date))
    }

    func testApiQueryEncoding() {
        let query = ApiQuery.build([
            ("limit", "20"),
            ("offset", "0"),
            ("q", "groceries & snacks"),
            ("from", nil),
        ])
        XCTAssertEqual(query, "?limit=20&offset=0&q=groceries%20%26%20snacks")
        XCTAssertEqual(ApiQuery.build([("a", nil)]), "")
    }

    // MARK: - Reorder sibling logic

    func testReorderPreservesOtherTypesAndDefaultPocket() {
        // Root group: default pocket (asset), asset A, expense E1, E2.
        let store = AccountStore()
        store.seedForDemo([
            makeAccount(id: "dp", type: .asset, sortOrder: 0, flags: ["defaultDebit"]),
            makeAccount(id: "a", type: .asset, sortOrder: 1),
            makeAccount(id: "e1", type: .expense, sortOrder: 2),
            makeAccount(id: "e2", type: .expense, sortOrder: 3),
        ])

        // Dragging e1 below e2 (the type's flat list is [e1, e2]; a drop
        // past the end): the expense slots swap while the asset block and
        // the default pocket keep their positions, the request re-sends the
        // whole root group with fresh indices, and the new order lands on
        // `items` optimistically for the in-flight List render.
        let body = store.prepareMove("e1", flatTargetIndex: 2)
        XCTAssertEqual(body?.items.map(\.id), ["dp", "a", "e2", "e1"])
        XCTAssertEqual(body?.items.map(\.sortOrder), [0, 1, 2, 3])
        XCTAssertEqual(store.items.map(\.id), ["dp", "a", "e2", "e1"])

        // Dropping e1 back where it started is a no-op — no request.
        XCTAssertNil(store.prepareMove("e1", flatTargetIndex: 0))
    }

    // MARK: - Helpers

    private func makeLedger(status: String) -> QianlaiLedger {
        QianlaiLedger(
            id: "l1",
            name: "Family",
            description: nil,
            currency: "CNY",
            status: status,
            isDefault: true,
            createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private func makeAccount(
        id: String,
        name: String? = nil,
        code: String? = nil,
        type: AccountType = .expense,
        sortOrder: Int = 0,
        parentId: String? = nil,
        status: String = "active",
        flags: [String] = []
    ) -> BookAccount {
        BookAccount(
            id: id,
            ledgerId: "l1",
            name: name,
            code: code,
            type: type,
            sortOrder: sortOrder,
            parentId: parentId,
            status: status,
            icon: nil,
            flags: flags,
            meta: nil,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }
}
