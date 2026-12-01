//
//  LedgerStore.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import Combine
import Foundation
import Observation

/// Loads the caller's ledgers and resolves the active one: the persisted
/// choice when still valid, else the default, else the first active. An
/// empty list is a valid state (first-run or after leaving every ledger) —
/// surfaces show a create/empty state for it.
@MainActor
@Observable
final class LedgerStore {
    private static let activeLedgerKey = "qianlai.activeLedgerId"

    /// The snapshot-cache binding for the ledger list — one key per
    /// account, so no query signature to speak of.
    private static let cache = SnapshotCache.namespace("ledgers", schema: 1)
    private static let cacheKey = "all"

    let client = APIClient.shared

    private(set) var ledgers: [QianlaiLedger] = []
    private(set) var isLoading = false
    /// True once any `load` has settled (success or failure). The
    /// dashboard's launch-window title hint keys off this instead of the
    /// transient `isLoading`, which is still false on the frames between
    /// the dashboard mounting and the app-level task starting the first
    /// fetch — a race that would otherwise leak the generic title for a
    /// frame.
    private(set) var hasLoaded = false
    private(set) var loadError: String?

    private var activeLedgerId: String? {
        didSet {
            UserDefaults.standard.set(activeLedgerId, forKey: Self.activeLedgerKey)
        }
    }

    /// 无感拉取 (ISSUE-141): the sync engine's fetched-apply notification.
    private var localDataChangeCancellable: AnyCancellable?

    init() {
        activeLedgerId = UserDefaults.standard.string(forKey: Self.activeLedgerKey)
        observeLocalDataChanges()
    }

    /// 无感拉取: fetched changes (or zone deletions) → re-read the merged
    /// local+cloud list so new/deleted ledgers show live.
    private func observeLocalDataChanges() {
        localDataChangeCancellable = LocalDataChangeCenter.publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    await self?.load()
                }
            }
    }

    /// The persisted choice when still valid, else the default active ledger,
    /// else the first active one. Archived ledgers are skipped as an
    /// auto-selection fallback (they are read-only).
    var activeLedger: QianlaiLedger? {
        WidgetDataStore.resolveActiveLedger(from: ledgers, storedId: activeLedgerId)
    }

    var activeLedgers: [QianlaiLedger] {
        ledgers.filter { $0.isActive }
    }

    var archivedLedgers: [QianlaiLedger] {
        ledgers.filter { $0.isArchived }
    }

    /// Editors+ may post entries and manage accounts on the active ledger.
    var canPost: Bool {
        activeLedger?.canPost ?? false
    }

    func load() async {
        isLoading = true
        defer {
            isLoading = false
            hasLoaded = true
        }
        // Local ledgers load first, login-independent (F9): the merged
        // list is the local rows plus whatever the cloud API returns.
        // With the local stack active the registry refreshes here so the
        // stores' routing predicate never trails a lifecycle mutation.
        let gateway = LocalStoreGateway.shared
        gateway.activate()
        var merged: [QianlaiLedger] = []
        if let localRepository = gateway.ledgerRepository {
            merged += (try? await localRepository.list()) ?? []
            await gateway.refreshRegistry()
        }
        // A cold app paints its cached ledger list first: activeLedger
        // resolves from the persisted id and the dashboard renders
        // last-known content while the fetch below silently corrects it.
        // `hasLoaded` stays false — it means "the first NETWORK load
        // settled" (the deep-link quick-add retry gate and the launch
        // title's restored-scope window both read it), and a cached render
        // is not that.
        if merged.isEmpty,
           let cached: [QianlaiLedger] = Self.cache.read(key: Self.cacheKey, as: [QianlaiLedger].self) {
            // Old caches decode with storage defaulting to .cloud (C1) —
            // correct, they only ever held cloud ledgers.
            merged = cached
        }
        // The cloud fetch needs a session; a signed-out run (F9) simply has
        // no cloud ledgers to add — no request, no error state.
        guard APIClient.shared.sessionToken != nil else {
            if ledgers != merged { ledgers = merged }
            loadError = nil
            if !merged.isEmpty {
                mirrorWidgetState()
                WidgetSync.reloadTimelines()
            }
            return
        }
        do {
            let response: LedgersResponse = try await client.request("GET", "bookkeeping/ledgers")
            merged += response.ledgers
            // Defensive dedup by id, local-first: a fetched/synced row must
            // never render twice even if some upstream ever echoes the same
            // ledger through both sources (the observed 重复账本 guard).
            var seen = Set<String>()
            merged = merged.filter { seen.insert($0.id).inserted }
            if ledgers != merged { ledgers = merged }
            loadError = nil
            Self.cache.write(key: Self.cacheKey, payload: ledgers)
            // The resolved active ledger may differ from the persisted id
            // (deleted ledger, first launch) — the widget mirror has to
            // follow, and a stale widget timeline should refresh now.
            mirrorWidgetState()
            WidgetSync.reloadTimelines()
        } catch {
            // Keep whatever the merged list already holds (local rows and
            // any cache) — offline, the local ledgers must still list.
            if ledgers != merged { ledgers = merged }
            loadError = error.localizedDescription
            if !merged.isEmpty {
                mirrorWidgetState()
                WidgetSync.reloadTimelines()
            }
        }
    }

    func setActive(_ id: String?) {
        activeLedgerId = id
        mirrorWidgetState()
        WidgetSync.reloadTimelines()
    }

    /// Mirrors the widget-facing state into the shared App Group suite.
    /// `widget.activeLedger` holds the GUEST-FREE resolution — a guest of
    /// someone else's ledger must never see its name or stats in a widget —
    /// while the raw app context (id + guest flag) accompanies it so
    /// `ProjectStore` can mirror the quick-entry scope, which for guests is
    /// legitimately their invited project. The scoped-project mirror is
    /// cleared here: it belonged to the previous ledger context, and the
    /// project store re-mirrors the new scope when its load settles.
    private func mirrorWidgetState() {
        let widgetLedger = WidgetDataStore.resolveWidgetLedger(from: ledgers, storedId: activeLedgerId)
        WidgetDataStore.saveActiveLedgerId(widgetLedger?.id)
        WidgetDataStore.saveActiveLedger(widgetLedger)
        // Clear the scoped project only when the ledger context really
        // changed — loads re-run constantly, and a concurrent ProjectStore
        // load may have just re-mirrored the still-valid scope.
        if activeLedgerId != WidgetDataStore.loadAppActiveLedgerId() {
            WidgetDataStore.saveScopedProject(nil)
        }
        WidgetAppGroup.defaults?.set(activeLedgerId, forKey: WidgetDataStore.appActiveLedgerIdKey)
        WidgetAppGroup.defaults?.set(
            activeLedger?.isGuest ?? false,
            forKey: WidgetDataStore.appActiveLedgerIsGuestKey
        )
        WidgetSync.reloadTimelines()
    }

    // MARK: - CRUD

    /// Creates a ledger of the requested storage class (F1's type picker;
    /// default cloud keeps every existing call site intact). Local
    /// creation is fully offline (AC1.2): the repository transaction
    /// plants the ledger, its owner member row, and the seeded starter
    /// chart — nothing touches the network.
    func create(
        name: String,
        description: String?,
        currency: String?,
        storage: LedgerStorage = .cloud
    ) async throws {
        if storage == .local {
            guard let localRepository = LocalStoreGateway.shared.ledgerRepository else {
                throw LocalStoreError.storageUnavailable
            }
            let created = try await localRepository.create(
                name: name,
                description: description,
                currency: currency,
                seedStarterAccounts: true,
                ownerId: LocalIdentity.userId
            )
            // The new zone's rows ride the engine (idempotent full enqueue
            // of the ledger row, the member row, and the seeded chart).
            await CloudSyncEngine.shared.enqueueLedgerZone(ledgerId: created.id)
            await load()
            // A first local ledger becomes active automatically — the
            // cloud path's default-ledger resolution never sees it, so
            // pick it when nothing valid is active yet.
            if activeLedger == nil, let first = ledgers.first(where: { $0.isLocal && $0.isActive }) {
                setActive(first.id)
            }
            return
        }
        let trimmedCurrency = currency?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        _ = try await client.send(
            "POST",
            "bookkeeping/ledgers",
            body: CreateLedgerBody(
                name: name,
                description: description,
                currency: (trimmedCurrency?.count == 3) ? trimmedCurrency : nil,
                seedStarterAccounts: true
            )
        )
        await load()
    }

    func update(
        _ ledger: QianlaiLedger,
        name: String,
        description: String?,
        currency: String
    ) async throws {
        if ledger.isLocal {
            guard let localRepository = LocalStoreGateway.shared.ledgerRepository else {
                throw LocalStoreError.storageUnavailable
            }
            try await localRepository.update(
                ledger, name: name, description: description, currency: currency
            )
            await load()
            return
        }
        let trimmedCurrency = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        _ = try await client.send(
            "PATCH",
            "bookkeeping/ledgers/\(ledger.id)",
            body: UpdateLedgerBody(
                name: name,
                description: description,
                clearDescription: description == nil,
                currency: trimmedCurrency.count == 3 ? trimmedCurrency : nil,
                status: nil
            )
        )
        await load()
    }

    func archiveToggle(_ ledger: QianlaiLedger) async throws {
        let status = ledger.isActive ? "archived" : "active"
        if ledger.isLocal {
            guard let localRepository = LocalStoreGateway.shared.ledgerRepository else {
                throw LocalStoreError.storageUnavailable
            }
            try await localRepository.setStatus(ledger.id, status: status)
            await load()
            return
        }
        _ = try await client.send(
            "PATCH",
            "bookkeeping/ledgers/\(ledger.id)",
            body: UpdateLedgerBody(name: nil, description: nil, clearDescription: false, currency: nil, status: status)
        )
        await load()
    }

    func delete(_ ledger: QianlaiLedger) async throws {
        if ledger.isLocal {
            guard let localRepository = LocalStoreGateway.shared.ledgerRepository else {
                throw LocalStoreError.storageUnavailable
            }
            // Storage-level deletion: the FK cascade wipes members,
            // accounts, entries, and budgets in one transaction. The
            // CloudKit zone deletion rides the sync engine in phase 2
            // (T3.5); this path stays complete for the on-device store.
            try await localRepository.delete(ledger.id)
            await LocalStoreGateway.shared.refreshRegistry()
            if activeLedgerId == ledger.id {
                setActive(nil)
            }
            await load()
            return
        }
        _ = try await client.send("DELETE", "bookkeeping/ledgers/\(ledger.id)")
        if activeLedgerId == ledger.id {
            setActive(nil)
        }
        await load()
    }

    func leave(_ ledger: QianlaiLedger) async throws {
        _ = try await client.send("POST", "bookkeeping/ledgers/\(ledger.id)/leave")
        if activeLedgerId == ledger.id {
            setActive(nil)
        }
        await load()
    }

    /// Joins a ledger with a share code; returns the full redeem response —
    /// `projectId` is set when the code was a project invite (guest scoped
    /// to exactly that project). Codes are signed JWTs, so the text is
    /// trimmed but never case-folded.
    func join(code: String) async throws -> RedeemShareCodeResponse {
        let response: RedeemShareCodeResponse = try await client.request(
            "POST",
            "bookkeeping/share-codes/redeem",
            body: RedeemCodeBody(code: code.trimmingCharacters(in: .whitespacesAndNewlines))
        )
        await load()
        return response
    }
}
