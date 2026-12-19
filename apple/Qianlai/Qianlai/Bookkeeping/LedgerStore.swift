//
//  LedgerStore.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import Combine
import Foundation
import Observation

/// Loads the ledgers and resolves the active one: the persisted choice
/// when still valid, else the default, else the first active. An empty
/// list is a valid state (first run or after deleting every ledger) —
/// surfaces show a create/empty state for it.
@MainActor
@Observable
final class LedgerStore {
    private static let activeLedgerKey = "qianlai.activeLedgerId"

    private(set) var ledgers: [QianlaiLedger] = []
    private(set) var isLoading = false
    /// True once any `load` has settled (success or failure). The
    /// dashboard's launch-window title hint keys off this instead of the
    /// transient `isLoading`, which is still false on the frames between
    /// the dashboard mounting and the app-level task starting the first
    /// load — a race that would otherwise leak the generic title for a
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

    /// 无感拉取: fetched changes (or zone deletions) → re-read the local
    /// list so new/deleted ledgers show live.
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

    /// Editors may post entries and manage accounts on the active ledger.
    var canPost: Bool {
        activeLedger?.canPost ?? false
    }

    func load() async {
        isLoading = true
        defer {
            isLoading = false
            hasLoaded = true
        }
        // The local store is the only source: the registry refresh keeps
        // the stores' routing predicate from ever trailing a lifecycle
        // mutation.
        let gateway = LocalStoreGateway.shared
        gateway.activate()
        var merged: [QianlaiLedger] = []
        if let localRepository = gateway.ledgerRepository {
            merged += (try? await localRepository.list()) ?? []
            await gateway.refreshRegistry()
        }
        if ledgers != merged { ledgers = merged }
        loadError = nil
        // The resolved active ledger may differ from the persisted id
        // (deleted ledger, first launch) — the widget mirror has to
        // follow, and a stale widget timeline should refresh now.
        mirrorWidgetState()
        WidgetSync.reloadTimelines()
    }

    func setActive(_ id: String?) {
        activeLedgerId = id
        mirrorWidgetState()
        WidgetSync.reloadTimelines()
    }

    /// Mirrors the widget-facing state into the shared App Group suite.
    /// `widget.activeLedger` holds the resolution the widgets render,
    /// while the raw app context id accompanies it so `ProjectStore` can
    /// mirror the quick-entry scope. The scoped-project mirror is cleared
    /// here: it belonged to the previous ledger context, and the project
    /// store re-mirrors the new scope when its load settles.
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
        WidgetSync.reloadTimelines()
    }

    // MARK: - CRUD

    /// Creates a ledger — a fully offline local operation: the repository
    /// transaction plants the ledger, its owner member row, and the seeded
    /// starter chart — nothing touches any server.
    func create(
        name: String,
        description: String?,
        currency: String?
    ) async throws {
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
        // A first ledger becomes active automatically — pick it when
        // nothing valid is active yet.
        if activeLedger == nil, let first = ledgers.first(where: { $0.isActive }) {
            setActive(first.id)
        }
    }

    func update(
        _ ledger: QianlaiLedger,
        name: String,
        description: String?,
        currency: String
    ) async throws {
        guard let localRepository = LocalStoreGateway.shared.ledgerRepository else {
            throw LocalStoreError.storageUnavailable
        }
        try await localRepository.update(
            ledger, name: name, description: description, currency: currency
        )
        await load()
    }

    func archiveToggle(_ ledger: QianlaiLedger) async throws {
        let status = ledger.isActive ? "archived" : "active"
        guard let localRepository = LocalStoreGateway.shared.ledgerRepository else {
            throw LocalStoreError.storageUnavailable
        }
        try await localRepository.setStatus(ledger.id, status: status)
        await load()
    }

    func delete(_ ledger: QianlaiLedger) async throws {
        guard let localRepository = LocalStoreGateway.shared.ledgerRepository else {
            throw LocalStoreError.storageUnavailable
        }
        // Storage-level deletion: the FK cascade wipes members,
        // accounts, entries, and budgets in one transaction. The
        // CloudKit zone deletion rides the sync engine's tombstone +
        // zone-deletion machinery, so the ledger disappears on every
        // signed-in device.
        try await localRepository.delete(ledger.id)
        await LocalStoreGateway.shared.refreshRegistry()
        if activeLedgerId == ledger.id {
            setActive(nil)
        }
        await load()
    }
}
