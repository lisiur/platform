//
//  StatsStoreTests.swift
//  QianlaiTests
//
//  Exercises the stats component's pure query shaping — the wire pairs
//  every stats request carries (window, filters, numerator) and the
//  snapshot-cache key's filter segment. The fetch paths themselves stay
//  sidecars the store merges are not asserted on the store itself).
//

import XCTest
@testable import Qianlai

final class StatsStoreTests: XCTestCase {
    /// A fixed June 2027 month so the key/pair assertions never drift
    /// with the clock.
    private let window = MonthWindow(
        from: Date(timeIntervalSince1970: 1_814_313_600),
        to: Date(timeIntervalSince1970: 1_816_902_399)
    )

    // MARK: keySegment & snapshotKey

    func testUnfilteredKeyIgnoresEmptyFilters() {
        let plain = StatsStore.snapshotKey(ledgerId: "led", window: window, filters: nil)
        let empty = StatsStore.snapshotKey(
            ledgerId: "led",
            window: window,
            filters: StatsFilters(participantUserId: nil, projectId: nil)
        )
        XCTAssertEqual(plain, empty, "an empty capture must not fork the ledger's record")
    }

    func testFilteredKeysSeparateFromTheLedgerRecord() {
        let plain = StatsStore.snapshotKey(ledgerId: "led", window: window, filters: nil)
        let participant = StatsStore.snapshotKey(
            ledgerId: "led",
            window: window,
            filters: StatsFilters(participantUserId: "user-b", projectId: nil)
        )
        let project = StatsStore.snapshotKey(
            ledgerId: "led",
            window: window,
            filters: StatsFilters(participantUserId: nil, projectId: "prj-a")
        )
        let budget = StatsStore.snapshotKey(
            ledgerId: "led",
            window: window,
            filters: StatsFilters(participantUserId: nil, projectId: nil, budgetExcluded: true)
        )
        XCTAssertNotEqual(plain, participant)
        XCTAssertNotEqual(plain, project)
        XCTAssertNotEqual(plain, budget, "a budget-narrowed record must never read as the ledger's")
        XCTAssertNotEqual(participant, project)
        XCTAssertNotEqual(participant, budget)
        XCTAssertNotEqual(project, budget)

        // Same filters, same key — hydration is stable across remounts.
        let again = StatsStore.snapshotKey(
            ledgerId: "led",
            window: window,
            filters: StatsFilters(participantUserId: "user-b", projectId: nil)
        )
        XCTAssertEqual(participant, again)
    }

    // MARK: capture

    @MainActor
    func testCaptureCarriesDrillAccountAxesAndStaysNilWithoutThem() {
        // The one live capture every host reads. The drill axes ride it —
        // only a drill-down's private store ever sets them, so a chart
        // page pushed from a drill inherits the category — while a store
        // without them (journal/dashboard: no UI touches account axes)
        // still collapses to nil, keeping every existing capture and
        // cache key byte-identical.
        let store = JournalStore()
        XCTAssertNil(store.statsFilters, "a bare store captures nil")
        store.accountId = "acc-leaf"
        store.parentAccountId = "acc-parent"
        let captured = store.statsFilters
        XCTAssertEqual(captured?.accountId, "acc-leaf")
        XCTAssertEqual(captured?.parentAccountId, "acc-parent")
    }
}
