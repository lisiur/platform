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

    // MARK: - Local snapshot domain (T4.1 / AC4.3)

    /// The active ledger's snapshot reads the `local.` key domain only —
    /// a snapshot for another ledger id must never resurface under the
    /// active ledger's name after a switch (the stale-snap-back guard the
    /// read side pins).
    func testLoadSnapshotReadsLocalDomainWithIdGuard() {
        let local = ledger(id: "local-1", isDefault: true)
        WidgetDataStore.saveActiveLedger(local, defaults: defaults)
        WidgetDataStore.saveActiveLedgerId(local.id, defaults: defaults)

        // A snapshot for a different ledger must not render.
        WidgetDataStore.saveLocalSnapshot(sampleSnapshot(ledgerId: "old-ledger"), defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults))

        // The snapshot for THIS ledger is the one that reads.
        let localSnapshot = sampleSnapshot(ledgerId: local.id)
        WidgetDataStore.saveLocalSnapshot(localSnapshot, defaults: defaults)
        XCTAssertEqual(WidgetDataStore.loadSnapshot(defaults: defaults), localSnapshot)

        // Switch the active ledger: the leftover snapshot cannot render
        // under the new ledger's name — the id guard keeps the widget
        // honest until the next publish.
        WidgetDataStore.saveActiveLedger(ledger(id: "local-2", isDefault: true), defaults: defaults)
        WidgetDataStore.saveActiveLedgerId("local-2", defaults: defaults)
        XCTAssertNil(WidgetDataStore.loadSnapshot(defaults: defaults), "stale local snapshot for another ledger id")
    }

    func testActiveLedgerRoundtripAndClear() {
        let ledger = QianlaiLedger(
            id: "l1", name: "现金账本", description: nil,
            currency: "CNY", status: "active", isDefault: true,
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0)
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
        // The full sweep covers the scope mirror too.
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

    private func ledger(
        id: String,
        isDefault: Bool = false
    ) -> QianlaiLedger {
        QianlaiLedger(
            id: id, name: id, description: nil,
            currency: "CNY", status: "active", isDefault: isDefault,
            createdAt: Date(), updatedAt: Date()
        )
    }

    func testResolvePrefersStoredThenDefaultThenFirstActive() {
        let archived = QianlaiLedger(
            id: "archived", name: "Archived", description: nil,
            currency: "CNY", status: "archived", isDefault: false,
            createdAt: Date(), updatedAt: Date()
        )
        let plain = QianlaiLedger(
            id: "plain", name: "Plain", description: nil,
            currency: "CNY", status: "active", isDefault: false,
            createdAt: Date(), updatedAt: Date()
        )
        let def = QianlaiLedger(
            id: "default", name: "Default", description: nil,
            currency: "CNY", status: "active", isDefault: true,
            createdAt: Date(), updatedAt: Date()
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
        // persisted id; the chain falls to the default active one. The
        // widget-facing resolver shares the chain.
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
