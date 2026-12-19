//
//  PreferenceStoreTests.swift
//  QianlaiTests
//
//  Created by Lisiur Day on 2026/9/8.
//

import XCTest
@testable import Qianlai

@MainActor
final class PreferenceStoreTests: XCTestCase {
    private var store: PreferenceStore!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        // A throwaway suite per test: the store seeds from persisted tabs,
        // so tests must not see each other's (or the host's) cache.
        let suite = "PreferenceStoreTests"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
        store = PreferenceStore(defaults: defaults)
    }

    // MARK: - Tabs

    func testDefaultTabsWithoutConfig() {
        XCTAssertEqual(
            store.visibleTabs(isProjectScoped: false),
            [.dashboard, .journal, .profile]
        )
    }

    func testConfiguredOrderAndSelectionAreRespected() {
        store.configuredTabs = [.reports, .journal]
        XCTAssertEqual(
            store.visibleTabs(isProjectScoped: false),
            [.dashboard, .reports, .journal, .profile]
        )
    }

    func testStatsTabRoundTripsFromConfig() {
        store.configuredTabs = [.journal, .stats]
        XCTAssertEqual(
            store.visibleTabs(isProjectScoped: false),
            [.dashboard, .journal, .stats, .profile]
        )
    }

    func testProjectScopedBarIsFixedRegardlessOfConfig() {
        store.configuredTabs = [.reports, .assets]
        XCTAssertEqual(
            store.visibleTabs(isProjectScoped: true),
            PreferenceStore.fixedTabs
        )
    }

    func testEmptyConfigFallsBackToDefaults() {
        store.configuredTabs = []
        XCTAssertEqual(
            store.visibleTabs(isProjectScoped: false),
            [.dashboard, .journal, .profile]
        )
    }

    func testOversizedConfigIsClampedToTwo() {
        store.configuredTabs = [.journal, .assets, .projects, .reports]
        XCTAssertEqual(
            store.visibleTabs(isProjectScoped: false),
            [.dashboard, .journal, .assets, .profile]
        )
    }

    func testConfigurableTabsExcludePinnedSlots() {
        XCTAssertEqual(
            Set(AppTab.configurableCases),
            [.journal, .stats, .assets, .projects, .reports]
        )
        XCTAssertFalse(AppTab.dashboard.isConfigurable)
        XCTAssertFalse(AppTab.profile.isConfigurable)
        XCTAssertFalse(AppTab.quickAdd.isConfigurable)
    }

    // MARK: - Quick-entry layout

    func testLayoutFallsBackToStandard() {
        XCTAssertEqual(store.quickEntryLayout(ledgerId: "l1", projectId: "p1"), .standard)
        XCTAssertEqual(store.quickEntryLayout(ledgerId: "l1", projectId: nil), .standard)
    }

    func testProjectConfigWinsOverLedger() {
        store.ledgerChipFields["l1"] = [.memo]
        store.projectChipFields["p1"] = [.time]
        XCTAssertEqual(
            store.quickEntryLayout(ledgerId: "l1", projectId: "p1"),
            QuickEntryLayout(chipFields: [.time])
        )
        XCTAssertEqual(
            store.quickEntryLayout(ledgerId: "l1", projectId: nil),
            QuickEntryLayout(chipFields: [.memo])
        )
    }

    func testEmptyChipConfigIsMeaningful() {
        store.projectChipFields["p1"] = []
        XCTAssertEqual(
            store.quickEntryLayout(ledgerId: "l1", projectId: "p1"),
            QuickEntryLayout(chipFields: [])
        )
    }

    // MARK: - Local writes

    func testSetTabsWritesLocalMirror() {
        // The local-only write assigns through the same didSet the seed
        // reads, so the cache is the store.
        store.setTabs([.projects, .journal])
        XCTAssertEqual(store.configuredTabs, [.projects, .journal])
        XCTAssertEqual(
            defaults.stringArray(forKey: "qianlai.preferences.user.tabs"),
            ["projects", "journal"]
        )
    }

    func testRestoreTabsClearsConfigAndMirror() {
        store.setTabs([.projects, .journal])
        store.restoreTabs()
        XCTAssertNil(store.configuredTabs)
        XCTAssertNil(defaults.stringArray(forKey: "qianlai.preferences.user.tabs"))
        XCTAssertEqual(
            store.visibleTabs(isProjectScoped: false),
            [.dashboard, .journal, .profile]
        )
    }

    func testSetChipFieldsWritesMirror() {
        store.setChipFields(ledgerId: "l1", projectId: nil, [.account, .budget])
        store.setChipFields(ledgerId: "l1", projectId: "p1", [.time])
        XCTAssertEqual(
            defaults.dictionary(forKey: "qianlai.preferences.ledger.quickEntry.chipFields")
                as? [String: [String]],
            ["l1": ["account", "budget"]]
        )
        XCTAssertEqual(
            defaults.dictionary(forKey: "qianlai.preferences.project.quickEntry.chipFields")
                as? [String: [String]],
            ["p1": ["time"]]
        )
        XCTAssertEqual(
            store.quickEntryLayout(ledgerId: "l1", projectId: "p1"),
            QuickEntryLayout(chipFields: [.time])
        )
    }

    func testRestoreChipFieldsDropsScopeFromMirror() {
        store.setChipFields(ledgerId: "l1", projectId: nil, [.memo])
        store.restoreChipFields(ledgerId: "l1", projectId: nil)
        XCTAssertNil(store.ledgerChipFields["l1"])
        XCTAssertNil(
            defaults.dictionary(forKey: "qianlai.preferences.ledger.quickEntry.chipFields")
        )
        XCTAssertEqual(
            PreferenceStore(defaults: defaults).quickEntryLayout(ledgerId: "l1", projectId: nil),
            .standard
        )
    }

    // MARK: - Tab cache (launch without flicker)

    func testSeedsArrangementFromCache() {
        defaults.set(["reports", "journal"], forKey: "qianlai.preferences.user.tabs")
        let launched = PreferenceStore(defaults: defaults)
        XCTAssertEqual(launched.configuredTabs, [.reports, .journal])
        XCTAssertEqual(
            launched.visibleTabs(isProjectScoped: false),
            [.dashboard, .reports, .journal, .profile]
        )
    }

    func testCachedArrangementRunsThroughTheSameValidation() {
        // Unknown values dropped, and a survivor count outside the 1–2 rule
        // is discarded wholesale — the same resolution a fresh write gets,
        // so a cache written by another build can never surface an
        // arrangement the current rules reject.
        defaults.set(
            ["kindle", "reports", "journal", "assets"],
            forKey: "qianlai.preferences.user.tabs"
        )
        XCTAssertNil(PreferenceStore(defaults: defaults).configuredTabs)

        // A single surviving tab still fits the 1–2 rule and is honored.
        defaults.set(["journal"], forKey: "qianlai.preferences.user.tabs")
        XCTAssertEqual(
            PreferenceStore(defaults: defaults).configuredTabs,
            [.journal]
        )
    }

    // MARK: - Chip cache (launch without flicker)

    func testSeedsChipFieldsFromCache() {
        defaults.set(
            ["l1": ["memo", "time"]],
            forKey: "qianlai.preferences.ledger.quickEntry.chipFields"
        )
        defaults.set(
            ["p1": ["project"]],
            forKey: "qianlai.preferences.project.quickEntry.chipFields"
        )
        let launched = PreferenceStore(defaults: defaults)
        XCTAssertEqual(launched.ledgerChipFields["l1"], [.memo, .time])
        XCTAssertEqual(launched.projectChipFields["p1"], [.project])
        XCTAssertEqual(
            launched.quickEntryLayout(ledgerId: "l1", projectId: nil),
            QuickEntryLayout(chipFields: [.memo, .time])
        )
        XCTAssertEqual(
            launched.quickEntryLayout(ledgerId: "l1", projectId: "p1"),
            QuickEntryLayout(chipFields: [.project])
        )
    }

    func testCachedChipFieldsDropUnknownValues() {
        // A stale build's field raw value is dropped on read — the same
        // rule a fresh write's payload gets — and the rest of the list
        // survives.
        defaults.set(
            ["l1": ["memo", "dragon"]],
            forKey: "qianlai.preferences.ledger.quickEntry.chipFields"
        )
        XCTAssertEqual(PreferenceStore(defaults: defaults).ledgerChipFields["l1"], [.memo])
    }

    func testEmptyChipListSurvivesTheCache() {
        // An empty list IS the config (every field lives in the more sheet)
        // — the mirror must not collapse it into "absent".
        defaults.set(["l1": []], forKey: "qianlai.preferences.ledger.quickEntry.chipFields")
        let launched = PreferenceStore(defaults: defaults)
        XCTAssertEqual(
            launched.quickEntryLayout(ledgerId: "l1", projectId: nil),
            QuickEntryLayout(chipFields: [])
        )
    }

    func testChipMutationsMirrorIntoCache() {
        store.ledgerChipFields["l1"] = [.account, .budget]
        store.projectChipFields["p1"] = []
        XCTAssertEqual(
            defaults.dictionary(forKey: "qianlai.preferences.ledger.quickEntry.chipFields")
                as? [String: [String]],
            ["l1": ["account", "budget"]]
        )
        XCTAssertEqual(
            defaults.dictionary(forKey: "qianlai.preferences.project.quickEntry.chipFields")
                as? [String: [String]],
            ["p1": []]
        )
        // Dropping a scope's config (the restore path assigns nil) empties
        // the mirror — the next launch reads "absent" and falls back to
        // `.standard`.
        store.ledgerChipFields["l1"] = nil
        XCTAssertNil(
            defaults.dictionary(forKey: "qianlai.preferences.ledger.quickEntry.chipFields")
        )
    }
}
