//
//  WidgetDataStoreTests.swift
//  QianlaiTests
//
//  Created by Lisiur Day on 2026/9/5.
//

import XCTest
@testable import Qianlai

final class WidgetDataStoreTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "WidgetDataStoreTests")
        defaults.removePersistentDomain(forName: "WidgetDataStoreTests")
    }

    private func sampleSnapshot(ledgerId: String = "l1") -> WidgetSnapshot {
        WidgetSnapshot(
            ledgerId: ledgerId,
            monthYear: 2026,
            monthMonth: 9,
            totalIncome: 500,
            totalExpense: 120.5,
            net: 379.5,
            recentEntries: [],
            generatedAt: Date(timeIntervalSince1970: 1_787_000_000)
        )
    }

    func testSnapshotRoundtrip() {
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults))
        let snapshot = sampleSnapshot()
        WidgetDataStore.saveSnapshot(snapshot, defaults: defaults)
        XCTAssertEqual(WidgetDataStore.loadSnapshot(defaults: defaults), snapshot)
    }

    // MARK: - Local key domain (T4.1 / AC4.3)

    private func ledger(
        id: String,
        storage: LedgerStorage,
        isDefault: Bool = false
    ) -> QianlaiLedger {
        QianlaiLedger(
            id: id, ownerId: "u1", name: id, description: nil,
            currency: "CNY", status: "active", isDefault: isDefault,
            createdAt: Date(), updatedAt: Date(), myRole: .owner,
            membersCount: 1, shared: false, storage: storage
        )
    }

    /// A LOCAL active ledger reads the `local.` key domain only: a stale
    /// cloud-domain snapshot for a different ledger must never resurface
    /// after a switch (the stale-snap-back guard the read side pins).
    func testLoadSnapshotLocalActiveReadsLocalDomainOnly() {
        let local = ledger(id: "local-1", storage: .local, isDefault: true)
        WidgetDataStore.saveActiveLedger(local, defaults: defaults)
        WidgetDataStore.saveActiveLedgerId(local.id, defaults: defaults)

        // Only the cloud key holds data: the local ledger must not wear it.
        WidgetDataStore.saveSnapshot(sampleSnapshot(ledgerId: "old-cloud"), defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults))

        // The local-domain snapshot for THIS ledger is the one that reads.
        let localSnapshot = sampleSnapshot(ledgerId: local.id)
        WidgetDataStore.saveLocalSnapshot(localSnapshot, defaults: defaults)
        XCTAssertEqual(WidgetDataStore.loadSnapshot(defaults: defaults), localSnapshot)
    }

    /// A cloud active ledger ignores the local domain symmetrically —
    /// and a local-domain snapshot whose id doesn't match the active
    /// ledger (upgraded or deleted away) never renders.
    func testLoadSnapshotCloudActiveIgnoresLocalDomainAndStaleIds() {
        let cloud = ledger(id: "cloud-1", storage: .cloud, isDefault: true)
        WidgetDataStore.saveActiveLedger(cloud, defaults: defaults)
        WidgetDataStore.saveActiveLedgerId(cloud.id, defaults: defaults)

        let localSnapshot = sampleSnapshot(ledgerId: "local-1")
        WidgetDataStore.saveLocalSnapshot(localSnapshot, defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults), "cloud active must not read the local domain")

        WidgetDataStore.saveSnapshot(sampleSnapshot(ledgerId: cloud.id), defaults: defaults)
        XCTAssertEqual(WidgetDataStore.loadSnapshot(defaults: defaults)?.ledgerId, cloud.id)

        // The local domain keeps its row, but a mismatched id never renders.
        WidgetDataStore.saveActiveLedger(ledger(id: "local-2", storage: .local, isDefault: true), defaults: defaults)
        WidgetDataStore.saveActiveLedgerId("local-2", defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults), "stale local snapshot for another ledger id")
    }

    /// After the upgrade path flips the active ledger to the new cloud
    /// ledger, the leftover local-domain snapshot cannot render under the
    /// new ledger's name — the id guard is what keeps the widget honest
    /// until the next cloud publish overwrites the cloud key.
    func testUpgradedLedgerSnapshotCannotResurface() {
        let upgraded = ledger(id: "upgraded", storage: .cloud, isDefault: true)
        WidgetDataStore.saveActiveLedger(upgraded, defaults: defaults)
        WidgetDataStore.saveActiveLedgerId(upgraded.id, defaults: defaults)
        WidgetDataStore.saveLocalSnapshot(sampleSnapshot(ledgerId: "upgraded"), defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults))
    }

    func testActiveLedgerRoundtripAndClear() {
        let ledger = QianlaiLedger(
            id: "l1", ownerId: "u1", name: "现金账本", description: nil,
            currency: "CNY", status: "active", isDefault: true,
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
            myRole: .owner, membersCount: 2, shared: true
        )
        WidgetDataStore.saveActiveLedgerId("l1", defaults: defaults)
        WidgetDataStore.saveActiveLedger(ledger, defaults: defaults)
        XCTAssertEqual(WidgetDataStore.loadActiveLedgerId(defaults: defaults), "l1")
        XCTAssertEqual(WidgetDataStore.loadActiveLedger(defaults: defaults), ledger)

        WidgetDataStore.clearAll(defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadActiveLedgerId(defaults: defaults))
        XCTAssertNil(WidgetDataStore.loadActiveLedger(defaults: defaults))
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults))
    }

    func testScopedProjectRoundtripAndClear() {
        XCTAssertNil(WidgetDataStore.loadScopedProject(defaults: defaults))
        let project = WidgetScopedProject(id: "p1", ledgerId: "l1", name: "装修")
        WidgetDataStore.saveScopedProject(project, defaults: defaults)
        XCTAssertEqual(WidgetDataStore.loadScopedProject(defaults: defaults), project)
        WidgetDataStore.saveScopedProject(nil, defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadScopedProject(defaults: defaults))
        // Sign-out cleanup covers the scope mirror too.
        WidgetDataStore.saveScopedProject(project, defaults: defaults)
        WidgetDataStore.clearAll(defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadScopedProject(defaults: defaults))
    }

    func testProjectSnapshotRoundtrip() {
        XCTAssertNil(WidgetDataStore.loadProjectSnapshot(defaults: defaults))
        let report = ProjectReport(
            project: ProjectReportInfo(
                id: "p1", ledgerId: "l1", name: "装修", status: "active",
                startDate: nil, endDate: nil
            ),
            statement: IncomeStatement(
                income: [], expense: [],
                totalIncome: 800, totalExpense: 300.5, net: 499.5
            ),
            settlement: [],
            totals: ProjectReportTotals(entries: 12)
        )
        let snapshot = WidgetProjectSnapshot(
            project: WidgetScopedProject(id: "p1", ledgerId: "l1", name: "装修"),
            report: report
        )
        WidgetDataStore.saveProjectSnapshot(snapshot, defaults: defaults)
        XCTAssertEqual(WidgetDataStore.loadProjectSnapshot(defaults: defaults), snapshot)
    }

    private func makeLedger(
        id: String,
        isDefault: Bool,
        status: String = "active",
        role: LedgerRole
    ) -> QianlaiLedger {
        QianlaiLedger(
            id: id, ownerId: "owner-\(id)", name: id, description: nil,
            currency: "CNY", status: status, isDefault: isDefault,
            createdAt: Date(), updatedAt: Date(), myRole: role,
            membersCount: 1, shared: true
        )
    }

    /// A guest of someone else's ledger must never resolve into a widget
    /// target — its name and stats are invisible to the invited member.
    func testWidgetResolutionSkipsGuestLedgers() {
        let ownerLedger = makeLedger(id: "family", isDefault: true, role: .guest)
        let own = makeLedger(id: "own", isDefault: false, role: .owner)

        // The default flag of the guest ledger must not win the fallback.
        XCTAssertEqual(
            WidgetDataStore.resolveWidgetLedger(from: [ownerLedger, own], storedId: nil)?.id,
            "own"
        )
        // A stored id pointing at a guest ledger is treated as invalid.
        XCTAssertEqual(
            WidgetDataStore.resolveWidgetLedger(from: [ownerLedger, own], storedId: "family")?.id,
            "own"
        )
        // A pure-guest user gets nothing — the widget shows its placeholder.
        XCTAssertNil(WidgetDataStore.resolveWidgetLedger(from: [ownerLedger], storedId: nil))
    }

    func testResolvePrefersStoredThenDefaultThenFirstActive() {
        let archived = QianlaiLedger(
            id: "archived", ownerId: "u1", name: "Archived", description: nil,
            currency: "CNY", status: "archived", isDefault: false,
            createdAt: Date(), updatedAt: Date(), myRole: .owner,
            membersCount: 1, shared: false
        )
        let plain = QianlaiLedger(
            id: "plain", ownerId: "u1", name: "Plain", description: nil,
            currency: "CNY", status: "active", isDefault: false,
            createdAt: Date(), updatedAt: Date(), myRole: .owner,
            membersCount: 1, shared: false
        )
        let def = QianlaiLedger(
            id: "default", ownerId: "u1", name: "Default", description: nil,
            currency: "CNY", status: "active", isDefault: true,
            createdAt: Date(), updatedAt: Date(), myRole: .owner,
            membersCount: 1, shared: false
        )
        let ledgers = [archived, plain, def]

        // Stored id wins even when it is not the default.
        XCTAssertEqual(
            WidgetDataStore.resolveActiveLedger(from: ledgers, storedId: "plain")?.id,
            "plain"
        )
        // Without a stored id: default active, else first active, else any.
        XCTAssertEqual(
            WidgetDataStore.resolveActiveLedger(from: ledgers, storedId: nil)?.id,
            "default"
        )
        XCTAssertEqual(
            WidgetDataStore.resolveActiveLedger(from: [archived], storedId: nil)?.id,
            "archived"
        )
        // A stored id pointing at a deleted ledger falls through the chain.
        XCTAssertEqual(
            WidgetDataStore.resolveActiveLedger(from: ledgers, storedId: "gone")?.id,
            "default"
        )
        // A stored id whose ledger archived elsewhere is treated as
        // invalid — a read-only ledger must not re-activate from the
        // persisted id; the chain falls to the default active one.
        XCTAssertEqual(
            WidgetDataStore.resolveActiveLedger(from: ledgers, storedId: "archived")?.id,
            "default"
        )
        XCTAssertEqual(
            WidgetDataStore.resolveWidgetLedger(from: ledgers, storedId: "archived")?.id,
            "default"
        )
        // The archived last resort survives when nothing active exists.
        XCTAssertEqual(
            WidgetDataStore.resolveActiveLedger(from: [archived], storedId: "archived")?.id,
            "archived"
        )
    }
}
