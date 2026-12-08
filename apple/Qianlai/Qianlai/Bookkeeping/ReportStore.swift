//
//  ReportStore.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import Combine
import Foundation
import Observation

/// Ledger reports: the budget card, trial balance, income statement, and
/// member turnover, all scoped to the active ledger and an optional date
/// window (from/to). The stats component's payloads (overview totals,
/// daily summary, category summary) moved to `StatsStore` — one windowed
/// instance per mounted stats surface.
@MainActor
@Observable
final class ReportStore {
    let client = APIClient.shared

    /// The snapshot-cache binding — every report payload persists under
    /// its own query signature (see the key builders below), so a window
    /// or month change can never read another window's record.
    private static let cache = SnapshotCache.namespace("reports", schema: 1)

    /// The budget record's key: ledger + summarized month. Pure and
    /// nonisolated for tests.
    nonisolated static func budgetKey(ledgerId: String, month: YearMonth) -> String {
        SnapshotCache.makeKey(["budget", ledgerId, String(month.year), String(month.month)])
    }

    /// The category budget record's key: ledger + summarized year. Pure
    /// and nonisolated for tests.
    nonisolated static func categoryBudgetKey(ledgerId: String, year: Int) -> String {
        SnapshotCache.makeKey(["categoryBudget", ledgerId, String(year)])
    }

    /// A windowed report's key: ledger + the exact window the request
    /// carries (nil bounds = the all-time request). Pure and nonisolated
    /// for tests.
    nonisolated static func windowKey(
        _ name: String, ledgerId: String, from: Date?, to: Date?
    ) -> String {
        SnapshotCache.makeKey(
            [name] + SnapshotCache.ledgerWindowTokens(ledgerId: ledgerId, from: from, to: to)
        )
    }

    /// The key under which the last successful report fetch's ledger
    /// rides — the pointer the app-root store's seeding initializer
    /// needs, since a `@State` store is created before the session knows
    /// which ledger is active. Refreshed by every successful `loadCached`
    /// write, the same rule StatsStore's merges follow.
    private static let lastKey = "last"

    /// The "last" record's payload.
    private struct LastReportMeta: Codable {
        var ledgerId: String
    }

    /// The app-root store's cold-start seed — mirrors StatsStore's
    /// `init(seedLastLedger:)`: rehydrates the two budget cards at STORE
    /// CREATION, before any view renders, so the launch dashboard paints
    /// last-known figures instead of flashing the cards away for the
    /// frames before the task-driven fetch catches up. The ledger comes
    /// from the "last" meta record; the month and year keys are the ones
    /// the dashboard's first fetch aims at (a fresh store's `budgetMonth`
    /// is nil = the current month, the category budget is annual), so the
    /// seed never reads another window's record. Opt-in, and only the
    /// app-root store passes true.
    ///
    /// The seed is ungated with the same two caveats as StatsStore's.
    /// Guests never fetch, and their dashboard task returns before the
    /// ledger-switch clear in `load` could run — so the two budget cards
    /// carry their own `!ledger.isGuest` mount gate instead, and a
    /// guest's seeded payloads stay unpainted. And when the active
    /// ledger differs from the meta one the first frames carry that
    /// ledger's figures until the fetch corrects — the same
    /// fetch-always-follows rule as every cache seed.
    init(seedLastLedger: Bool = false) {
        observeLocalDataChanges()
        guard seedLastLedger,
              let meta: LastReportMeta = Self.cache.read(key: Self.lastKey, as: LastReportMeta.self)
        else { return }
        budget = Self.cache.read(
            key: Self.budgetKey(ledgerId: meta.ledgerId, month: effectiveBudgetMonth),
            as: BudgetReport.self
        )
        categoryBudget = Self.cache.read(
            key: Self.categoryBudgetKey(ledgerId: meta.ledgerId, year: AppDates.currentYear),
            as: CategoryBudgetReport.self
        )
        ledgerId = meta.ledgerId
    }

    /// The one cached-report load: hydrate the surface from `key` when
    /// empty, fetch, publish, persist on success, clear on failure — the
    /// five report loads share this shape, and `assign`/`clear` touch the
    /// caller's own property. Failure clears, the reports' established
    /// semantics; a cold surface paints its cached report first and the
    /// fetch silently corrects it. Every success also refreshes the
    /// "last" ledger pointer the seeding initializer reads — ReportStore
    /// is always scoped to the active ledger, so any record's write is a
    /// fresh statement of which ledger the cache describes.
    private func loadCached<P: Codable>(
        path: String,
        ledgerId: String,
        key: String,
        as type: P.Type,
        isEmpty: () -> Bool,
        assign: (P) -> Void,
        clear: () -> Void
    ) async {
        if isEmpty(), let cached: P = Self.cache.read(key: key, as: type) {
            assign(cached)
        }
        do {
            let loaded: P = try await client.request("GET", path)
            assign(loaded)
            Self.cache.write(key: key, payload: loaded)
            Self.cache.write(key: Self.lastKey, payload: LastReportMeta(ledgerId: ledgerId))
        } catch {
            clear()
        }
    }

    /// The budget card's payload for `budgetMonth` — nil until the first
    /// successful fetch, and stale-safe on failure (the last report stays
    /// published, matching the dashboard's keep-previous behavior). Also
    /// feeds the quick entry's toggle default (`excludedAccountIds`).
    private(set) var budget: BudgetReport?

    /// The category budget card's payload — nil until the first successful
    /// fetch, cleared on failure (guests 403; callers gate the card the
    /// same way as the budget card). Annual, so it re-aims on neither the
    /// month stepper nor the windowed reloads — only on ledger change,
    /// pull-to-refresh, posting, the settings page's writes, and
    /// passive-sync landings (the sink's refresh, ISSUE-175).
    private(set) var categoryBudget: CategoryBudgetReport?

    /// Month the budget card summarizes; nil follows the current month
    /// (server default). Writing it schedules a coalesced budget reload,
    /// so `refreshAfterPosting` and the month stepper re-summarize the
    /// budget on screen. (The stats cards re-aim through their own
    /// `StatsStore` windows.)
    var budgetMonth: YearMonth? {
        didSet {
            // Observable writes notify even when the value is unchanged;
            // without the guard every re-assignment would schedule another
            // budget request.
            guard budgetMonth != oldValue else { return }
            scheduleBudgetReload()
        }
    }
    private var budgetReloadTask: Task<Void, Never>?

    /// The month every budget fetch in this store summarizes — nil
    /// `budgetMonth` follows the current month. One fallback expression
    /// so the fetch sites can't drift.
    private var effectiveBudgetMonth: YearMonth {
        budgetMonth ?? AppDates.currentYearMonth
    }

    /// Writes the month without arming the didSet reload — the dashboard
    /// task fetches immediately after, so the debounced reload would only
    /// duplicate the request. Any pending debounced reload is cancelled for
    /// the same reason.
    func setBudgetMonthSilently(_ month: YearMonth?) {
        budgetReloadTask?.cancel()
        budgetReloadTask = nil
        budgetMonth = month
    }

    /// Bumped by `refreshAfterPosting` after every post/update/delete so
    /// surfaces holding their own store (the stats cards' `StatsStore`,
    /// the journal's stat card) can refetch without sharing state here.
    private(set) var journalEpoch = 0
    /// 无感拉取 (ISSUE-141): the sync engine's fetched-apply notification.
    private var localDataChangeCancellable: AnyCancellable?

    private(set) var trialBalance: TrialBalance?
    private(set) var isLoadingTrialBalance = false

    private(set) var incomeStatement: IncomeStatement?
    private(set) var isLoadingStatement = false

    private(set) var memberTurnover: MemberTurnover?
    private(set) var isLoadingTurnover = false

    /// The ledger this store is scoped to. Internal only so the tests can
    /// aim a passive-sync notification at the store (ISSUE-173's seam) —
    /// production writers stay inside the store.
    var ledgerId: String?

    /// The passive bump's coalescing task (ISSUE-173) — see
    /// `scheduleEpochBump`.
    private var epochBumpTask: Task<Void, Never>?

    /// The ledger whose windowed reports (trial balance, statement,
    /// turnover) this session has already fetched. The seed makes
    /// `ledgerId` non-nil before the first `load`, so the ledger identity
    /// alone no longer means "the windowed preload ran" — `load` keys
    /// that branch off this marker instead.
    private var windowedLedgerId: String?

    var fromDate: Date? { didSet { scheduleWindowedReload() } }
    var toDate: Date? { didSet { scheduleWindowedReload() } }

    /// Coalesces preset commits (both bounds write back-to-back) into one
    /// windowed refresh instead of two overlapping ones.
    private var reloadTask: Task<Void, Never>?

    private func scheduleWindowedReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: ReloadDebounce.interval)
            guard !Task.isCancelled else { return }
            await reloadWindowed()
        }
    }

    /// Coalesces budget month writes into one budget fetch.
    private func scheduleBudgetReload() {
        budgetReloadTask?.cancel()
        budgetReloadTask = Task {
            try? await Task.sleep(for: ReloadDebounce.interval)
            guard !Task.isCancelled, let ledgerId else { return }
            await loadBudgetReport(ledgerId: ledgerId, month: effectiveBudgetMonth)
        }
    }

    /// The passive-sync statistics signal (ISSUE-173): coalesces a burst
    /// of fetched-apply notifications into one `journalEpoch` bump — the
    /// same signal `refreshAfterPosting` raises synchronously — so every
    /// `.onChange(of: journalEpoch)` surface recalculates after remote
    /// changes land. Same cancel-previous shape as the windowed reload.
    private func scheduleEpochBump() {
        epochBumpTask?.cancel()
        epochBumpTask = Task { [weak self] in
            try? await Task.sleep(for: ReloadDebounce.interval)
            guard !Task.isCancelled else { return }
            self?.journalEpoch += 1
        }
    }

    /// 无感拉取: fetched changes for the loaded ledger → bump the journal
    /// epoch (coalesced, ISSUE-173) so the epoch-driven surfaces recalc,
    /// then re-read every report this store serves: `load` covers the
    /// budget card, and the calls after it cover the faces `load` misses —
    /// the category budget card, the windowed reports, and the widget's
    /// month snapshot (that one skipped when a live stats surface is
    /// already republishing it via the epoch bump). All local reads for a
    /// local ledger, no network beyond what the fetches already did.
    private func observeLocalDataChanges() {
        localDataChangeCancellable = LocalDataChangeCenter.publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                let changeLedgerId = notification.userInfo?[LocalDataChangeCenter.ledgerIdKey] as? String
                Task { @MainActor in
                    guard let current = self.ledgerId, current == changeLedgerId else { return }
                    self.scheduleEpochBump()
                    await self.load(ledgerId: current)
                    await self.refreshCategoryBudget()
                    await self.reloadWindowed()
                    await self.refreshWidgetSnapshot(ledgerId: current)
                }
            }
    }

    func load(ledgerId: String) async {
        let ledgerChanged = self.ledgerId != ledgerId
        self.ledgerId = ledgerId
        // The windowed preload fires once per ledger per session — on a
        // fresh store that's the first load, seeded or not (the marker is
        // nil), and afterwards only a ledger change refires it. The
        // seed's same-ledger first load lands in the else branch, where
        // the seeded budget cards stay published and only the fetch
        // corrects them.
        let windowedPreload = windowedLedgerId != ledgerId
        windowedLedgerId = ledgerId
        if ledgerChanged {
            // Never let another ledger's budget card survive a switch whose
            // fresh fetch fails — hiding beats cross-ledger numbers. (The
            // dashboard keeps its keep-previous semantics; the budget card
            // has no back-compat to honor.) The category budget card is
            // cleared here too; its fetch rides the dashboard task that
            // re-fires on the same ledger change, so fetching here would
            // only duplicate the request.
            budget = nil
            categoryBudget = nil
        }
        if windowedPreload {
            async let windowed: () = loadWindowedReports()
            async let budget: () = loadBudgetReport(
                ledgerId: ledgerId, month: effectiveBudgetMonth
            )
            _ = await (windowed, budget)
        } else {
            await loadBudgetReport(
                ledgerId: ledgerId, month: effectiveBudgetMonth
            )
        }
    }

    /// The three windowed reports in one concurrent sweep — `load`'s
    /// preload branch and `reloadWindowed` share it so the set can't
    /// drift apart.
    private func loadWindowedReports() async {
        async let trial: () = loadTrialBalance()
        async let statement: () = loadIncomeStatement()
        async let turnover: () = loadMemberTurnover()
        _ = await (trial, statement, turnover)
    }

    func reloadWindowed() async {
        guard let ledgerId else { return }
        windowedLedgerId = ledgerId
        await loadWindowedReports()
    }

    /// Refreshes every surface a posting can change: the budget card (the
    /// dashboard's month-to-date spend), the category budget card (the
    /// year's spent grows with every post), the windowed reports, and the
    /// widget's month snapshot. The stats cards ride the `journalEpoch`
    /// bump — they hold their own `StatsStore` and refetch on its change.
    func refreshAfterPosting() async {
        journalEpoch += 1
        guard let ledgerId else {
            await reloadWindowed()
            return
        }
        async let budget: () = loadBudgetReport(
            ledgerId: ledgerId, month: effectiveBudgetMonth
        )
        async let categoryBudget: () = loadCategoryBudget(
            ledgerId: ledgerId, year: AppDates.currentYear
        )
        async let windowed: () = reloadWindowed()
        async let snapshot: () = refreshWidgetSnapshot(ledgerId: ledgerId)
        _ = await (budget, categoryBudget, windowed, snapshot)
    }

    /// The widget snapshot's post-path refresh. The stats cards only
    /// republish when mounted, but a post from the journal before the
    /// dashboard's first visit this session must still hand the widget
    /// fresh month-to-date totals — the old `loadDashboard` did this on
    /// every post. One dashboard fetch over the CURRENT month's window;
    /// the publisher no-ops for any other window (which this can't be).
    /// Skipped when a live stats surface is aimed at exactly this window:
    /// it refetches on the epoch bump this post raised and republishes
    /// the snapshot itself, so a second fetch would only duplicate the
    /// request (see `StatsSurfaceWatch`).
    private func refreshWidgetSnapshot(ledgerId: String) async {
        let window = AppDates.monthWindow(containing: Date())
        guard !StatsSurfaceWatch.isLive(ledgerId: ledgerId, window: window) else { return }
        let dashboard: Dashboard?
        if LocalStoreGateway.shared.isLocal(ledgerId),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            dashboard = try? await reportRepository.dashboard(
                ledgerId: ledgerId,
                from: window.from,
                to: window.to,
                filter: .unfiltered,
                shareMode: .members,
                viewerUserId: LocalIdentity.userId
            )
        } else {
            dashboard = try? await client.request(
                "GET",
                ReportPaths.dashboard(ledgerId: ledgerId, window: window)
            )
        }
        if let dashboard {
            WidgetSnapshotSync.publishIfCurrentMonth(dashboard, ledgerId: ledgerId, window: window)
        }
    }

    /// One budget report fetch; a failure clears the card (guests 403 —
    /// callers gate the card the same way as the dashboard). Local branch:
    /// the aggregation twin (no network, always available).
    private func loadBudgetReport(ledgerId: String, month: YearMonth) async {
        if LocalStoreGateway.shared.isLocal(ledgerId),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            let report = try? await reportRepository.budgetReport(
                ledgerId: ledgerId,
                year: month.year,
                month: month.month,
                tzOffsetMinutes: AppDates.localTzOffsetMinutes
            )
            budget = report
            Self.cache.write(
                key: Self.budgetKey(ledgerId: ledgerId, month: month),
                payload: report
            )
            Self.cache.write(key: Self.lastKey, payload: LastReportMeta(ledgerId: ledgerId))
            return
        }
        await loadCached(
            path: "bookkeeping/ledgers/\(ledgerId)/reports/budget" + ApiQuery.build([
                ("year", String(month.year)),
                ("month", String(month.month)),
                ("tzOffsetMinutes", String(AppDates.localTzOffsetMinutes)),
            ]),
            ledgerId: ledgerId,
            key: Self.budgetKey(ledgerId: ledgerId, month: month),
            as: BudgetReport.self,
            isEmpty: { budget == nil },
            assign: { budget = $0 },
            clear: { budget = nil }
        )
    }

    /// Refetches just the budget report — after a budget settings write —
    /// so the dashboard card re-renders without reloading the dashboard.
    func refreshBudget() async {
        guard let ledgerId else { return }
        await loadBudgetReport(
            ledgerId: ledgerId,
            month: effectiveBudgetMonth
        )
    }

    /// One category-budget report fetch; a failure clears the card (guests
    /// 403 — callers gate the card the same way as the dashboard).
    func loadCategoryBudget(ledgerId: String, year: Int) async {
        if LocalStoreGateway.shared.isLocal(ledgerId),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            let report = try? await reportRepository.categoryBudgetReport(ledgerId: ledgerId, year: year)
            categoryBudget = report
            Self.cache.write(
                key: Self.categoryBudgetKey(ledgerId: ledgerId, year: year),
                payload: report
            )
            Self.cache.write(key: Self.lastKey, payload: LastReportMeta(ledgerId: ledgerId))
            return
        }
        await loadCached(
            path: "bookkeeping/ledgers/\(ledgerId)/reports/category-budgets" + ApiQuery.build([
                ("year", String(year)),
                ("tzOffsetMinutes", String(AppDates.localTzOffsetMinutes)),
            ]),
            ledgerId: ledgerId,
            key: Self.categoryBudgetKey(ledgerId: ledgerId, year: year),
            as: CategoryBudgetReport.self,
            isEmpty: { categoryBudget == nil },
            assign: { categoryBudget = $0 },
            clear: { categoryBudget = nil }
        )
    }

    /// Refetches just the category budget report — after a category budget
    /// settings write — so the dashboard card re-renders without reloading
    /// the dashboard (the mirror of `refreshBudget`).
    func refreshCategoryBudget() async {
        guard let ledgerId else { return }
        await loadCategoryBudget(ledgerId: ledgerId, year: AppDates.currentYear)
    }

    /// One-shot share-based summary for an explicit window (the journal's
    /// stat card), optionally scoped to the journal's structural filters —
    /// a filtered window's totals then describe exactly the list's rows.
    /// The dashboard endpoint takes from/to like the windowed reports, but
    /// nothing here touches the published state. nil on failure — guests
    /// 403 (callers gate the card), and a failed fetch just keeps the
    /// previous totals.
    func windowSummary(
        from: Date,
        to: Date,
        filters: StatsFilters? = nil
    ) async -> Dashboard? {
        guard let ledgerId else { return nil }
        if LocalStoreGateway.shared.isLocal(ledgerId),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            var local = LocalJournalFilter()
            local.from = from
            local.to = AppDates.localEndOfDay(to)
            if let filters {
                local.participantUserId = filters.participantUserId
                local.projectId = filters.projectId
                local.accountId = filters.accountId
                local.parentAccountId = filters.parentAccountId
                local.kind = filters.kind
                local.budgetExcluded = filters.budgetExcluded
                local.countsInLedger = filters.notCountedOnly == true ? false : nil
            }
            return try? await reportRepository.windowSummary(
                ledgerId: ledgerId,
                from: from,
                to: to,
                filter: local,
                viewerUserId: LocalIdentity.userId
            )
        }
        var pairs: [(String, String?)] = [
            ("from", ApiQuery.iso(from)),
            ("to", ApiQuery.iso(AppDates.localEndOfDay(to))),
        ]
        if let filters, !filters.isEmpty {
            pairs += filters.queryPairs
            pairs.append(("shareMode", filters.shareMode.rawValue))
        }
        let query = ApiQuery.build(pairs)
        return try? await client.request(
            "GET",
            "bookkeeping/ledgers/\(ledgerId)/reports/dashboard\(query)"
        )
    }

    func loadTrialBalance() async {
        guard let ledgerId else { return }
        isLoadingTrialBalance = true
        defer { isLoadingTrialBalance = false }
        if LocalStoreGateway.shared.isLocal(ledgerId),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            let report = try? await reportRepository.trialBalance(
                ledgerId: ledgerId, from: fromDate, to: toDate
            )
            trialBalance = report
            Self.cache.write(
                key: Self.windowKey("trial", ledgerId: ledgerId, from: nil, to: toDate),
                payload: report
            )
            Self.cache.write(key: Self.lastKey, payload: LastReportMeta(ledgerId: ledgerId))
            return
        }
        await loadCached(
            path: "bookkeeping/ledgers/\(ledgerId)/reports/trial-balance" + ApiQuery.build([
                ("to", toDate.map { ApiQuery.iso(AppDates.localEndOfDay($0)) }),
            ]),
            ledgerId: ledgerId,
            key: Self.windowKey("trial", ledgerId: ledgerId, from: nil, to: toDate),
            as: TrialBalance.self,
            isEmpty: { trialBalance == nil },
            assign: { trialBalance = $0 },
            clear: { trialBalance = nil }
        )
    }

    func loadIncomeStatement() async {
        guard let ledgerId else { return }
        isLoadingStatement = true
        defer { isLoadingStatement = false }
        if LocalStoreGateway.shared.isLocal(ledgerId),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            let report = try? await reportRepository.incomeStatement(
                ledgerId: ledgerId,
                from: fromDate,
                to: toDate,
                viewerUserId: LocalIdentity.userId
            )
            incomeStatement = report
            Self.cache.write(
                key: Self.windowKey("statement", ledgerId: ledgerId, from: fromDate, to: toDate),
                payload: report
            )
            Self.cache.write(key: Self.lastKey, payload: LastReportMeta(ledgerId: ledgerId))
            return
        }
        await loadCached(
            path: "bookkeeping/ledgers/\(ledgerId)/reports/income-statement" + ApiQuery.build([
                ("from", fromDate.map { ApiQuery.iso($0) }),
                ("to", toDate.map { ApiQuery.iso(AppDates.localEndOfDay($0)) }),
            ]),
            ledgerId: ledgerId,
            key: Self.windowKey("statement", ledgerId: ledgerId, from: fromDate, to: toDate),
            as: IncomeStatement.self,
            isEmpty: { incomeStatement == nil },
            assign: { incomeStatement = $0 },
            clear: { incomeStatement = nil }
        )
    }

    func loadMemberTurnover() async {
        guard let ledgerId else { return }
        isLoadingTurnover = true
        defer { isLoadingTurnover = false }
        if LocalStoreGateway.shared.isLocal(ledgerId),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            let report = try? await reportRepository.memberTurnover(
                ledgerId: ledgerId, from: fromDate, to: toDate
            )
            memberTurnover = report
            Self.cache.write(
                key: Self.windowKey("turnover", ledgerId: ledgerId, from: fromDate, to: toDate),
                payload: report
            )
            Self.cache.write(key: Self.lastKey, payload: LastReportMeta(ledgerId: ledgerId))
            return
        }
        await loadCached(
            path: "bookkeeping/ledgers/\(ledgerId)/reports/member-turnover" + ApiQuery.build([
                ("from", fromDate.map { ApiQuery.iso($0) }),
                ("to", toDate.map { ApiQuery.iso(AppDates.localEndOfDay($0)) }),
            ]),
            ledgerId: ledgerId,
            key: Self.windowKey("turnover", ledgerId: ledgerId, from: fromDate, to: toDate),
            as: MemberTurnover.self,
            isEmpty: { memberTurnover == nil },
            assign: { memberTurnover = $0 },
            clear: { memberTurnover = nil }
        )
    }
}
