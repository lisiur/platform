//
//  RealAccountStore.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import Combine
import Foundation
import Observation

/// Real-world asset masters (bank cards, wallets) with their cross-ledger
/// pockets. Owner-private: pockets reveal the caller's own links only.
@MainActor
@Observable
final class RealAccountStore {
    /// 无感拉取 (ISSUE-141): the sync engine's fetched-apply notification.
    private var localDataChangeCancellable: AnyCancellable?

    init() {
        observeLocalDataChanges()
    }
    let client = APIClient.shared

    private(set) var realAccounts: [RealAccount] = []
    private(set) var totals: RealAccountTotals?
    private(set) var isLoading = false
    private(set) var loadError: String?

    /// 无感拉取: any fetched batch → re-read real accounts (they resolve
    /// against the active local ledger's pockets).
    private func observeLocalDataChanges() {
        localDataChangeCancellable = LocalDataChangeCenter.publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    await self?.load()
                }
            }
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        // Local branch (C3): the real accounts resolve from the
        // on-device store against the active local ledger's pockets.
        // Owner-agnostic (ISSUE-254): rows another device stamped with
        // its own owner id are this person's accounts too — the read
        // side must not filter by the local installation identity.
        if let active = LocalStoreGateway.shared.ledgerIdForRealAccounts(),
           let reportRepository = LocalStoreGateway.shared.reportRepository {
            let result = try? await reportRepository.realAccounts(ledgerId: active)
            realAccounts = result?.accounts ?? []
            totals = result?.totals ?? RealAccountTotals(assets: 0, liabilities: 0, netWorth: 0)
            loadError = nil
            return
        }
        do {
            let response: RealAccountsResponse = try await client.request(
                "GET",
                "bookkeeping/real-accounts"
            )
            realAccounts = response.realAccounts
            totals = response.totals
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    func create(
        name: String,
        type: AccountType,
        icon: String?,
        meta: [String: JSONValue]?
    ) async throws {
        if let write = LocalStoreGateway.shared.realAccountWrite() {
            _ = try await write.createRealAccount(
                ownerId: LocalIdentity.userId, name: name, type: type, icon: icon, meta: meta
            )
            await load()
            return
        }
        _ = try await client.send(
            "POST",
            "bookkeeping/real-accounts",
            body: CreateRealAccountBody(name: name, type: type, icon: icon, meta: meta)
        )
        await load()
    }

    func update(
        _ real: RealAccount,
        name: String,
        icon: String?,
        meta: [String: JSONValue]?
    ) async throws {
        if let write = LocalStoreGateway.shared.realAccountWrite() {
            try await write.updateRealAccount(
                id: real.id, name: name, status: nil, icon: icon, meta: meta
            )
            await load()
            return
        }
        _ = try await client.send(
            "PATCH",
            "bookkeeping/real-accounts/\(real.id)",
            body: UpdateRealAccountBody(name: name, status: nil, icon: icon, meta: meta)
        )
        await load()
    }

    func archiveToggle(_ real: RealAccount) async throws {
        let status = real.isArchived ? "active" : "archived"
        if let write = LocalStoreGateway.shared.realAccountWrite() {
            try await write.updateRealAccount(id: real.id, name: nil, status: status, icon: nil, meta: nil)
            await load()
            return
        }
        _ = try await client.send(
            "PATCH",
            "bookkeeping/real-accounts/\(real.id)",
            body: UpdateRealAccountBody(name: nil, status: status, icon: nil, meta: nil)
        )
        await load()
    }

    func delete(_ real: RealAccount) async throws {
        if let write = LocalStoreGateway.shared.realAccountWrite() {
            try await write.deleteRealAccount(id: real.id)
            await load()
            return
        }
        _ = try await client.send(
            "DELETE",
            "bookkeeping/real-accounts/\(real.id)"
        )
        await load()
    }

    /// Mapping of ledger pocket id → owning real account id, for the
    /// account-form link picker.
    var pocketLinks: [String: String] {
        var links: [String: String] = [:]
        for real in realAccounts {
            for pocket in real.pockets {
                links[pocket.id] = real.id
            }
        }
        return links
    }
}
