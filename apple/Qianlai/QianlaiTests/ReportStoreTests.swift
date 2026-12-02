//
//  ReportStoreTests.swift
//  QianlaiTests
//
//  The passive-sync statistics signal (ISSUE-173): a fetched-apply
//  notification for the loaded ledger bumps `journalEpoch` — coalesced
//  through the shared debounce, so a notification storm still bumps once
//  — and a notification for another ledger bumps nothing. The fetch the
//  sink also triggers is not asserted (APIClient.shared is not
//  injectable); only the epoch is the contract here.
//

import XCTest
@testable import Qianlai

@MainActor
final class ReportStoreTests: XCTestCase {
    /// The debounce window plus enough slack for the notification's
    /// main-queue hop to land.
    private var debounceSettled: Duration {
        ReloadDebounce.interval + .milliseconds(150)
    }

    /// A notification for the loaded ledger bumps the epoch exactly once,
    /// after the debounce settles — the passive counterpart of the
    /// synchronous bump `refreshAfterPosting` raises.
    func testMatchingNotificationBumpsJournalEpochAfterDebounce() async throws {
        let store = ReportStore()
        let before = store.journalEpoch
        store.ledgerId = "led-173"

        LocalDataChangeCenter.post(ledgerId: "led-173")
        try await Task.sleep(for: debounceSettled)

        XCTAssertEqual(store.journalEpoch, before + 1)
    }

    /// A burst of notifications inside the debounce window coalesces into
    /// one bump — a batch-sync landing must not fire one full stats
    /// recalc per record.
    func testNotificationStormCoalescesToOneBump() async throws {
        let store = ReportStore()
        let before = store.journalEpoch
        store.ledgerId = "led-173"

        for _ in 0..<5 {
            LocalDataChangeCenter.post(ledgerId: "led-173")
        }
        try await Task.sleep(for: debounceSettled)

        XCTAssertEqual(store.journalEpoch, before + 1, "five notifications, one bump")
    }

    /// A notification for another ledger drives nothing — stores stay
    /// scoped to the ledger they are showing.
    func testForeignLedgerNotificationDoesNotBump() async throws {
        let store = ReportStore()
        let before = store.journalEpoch
        store.ledgerId = "led-173"

        LocalDataChangeCenter.post(ledgerId: "led-other")
        try await Task.sleep(for: debounceSettled)

        XCTAssertEqual(store.journalEpoch, before)
    }
}
