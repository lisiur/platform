//
//  MemberStore.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import Combine
import Foundation
import Observation

/// The roster behind quick entry's payer/participant pickers and the
/// journal filters' member surface (ISSUE-639): a local ledger's roster
/// is the REAL ledger-level member table now — the owner (the install
/// identity, always「我」) plus the added virtual members. Two calibers
/// off one load: `members` is the ACTIVE partition (the new-entry
/// candidates; archived members are excluded from new assignments), and
/// `archivedMembers` feeds the filter panel's「已归档」分区 (their
/// historical flows stay filterable). A ledger with no added members
/// loads the owner row alone — exactly the pre-ISSUE-639 shape, so the
/// zero-member case is regression-free by construction.
///
/// Refresh: the load runs on ledger aim and on the local-data-change
/// notification (a synced roster edit from the other device) — the
///「被动通知 → 本面重拉」rule; the manage sheet calls `reload` directly
/// after its mutations, so open pickers follow at once.
@MainActor
@Observable
final class MemberStore {

    /// The active (in-roster, not archived) members — the entry
    /// candidates. Owner first, creation order after.
    private(set) var members: [LedgerMember] = []
    /// The archived partition — filter-panel only (F3).
    private(set) var archivedMembers: [LedgerMember] = []
    private(set) var isLoading = false
    private(set) var loadError: String?

    private(set) var ledgerId: String?
    /// Local ledgers have exactly one owner: the install identity.
    private(set) var isOwner = true

    /// The sync-driven reload notification, observed while aimed at a
    /// ledger (the stores' shared Combine shape).
    private var localDataChangeCancellable: AnyCancellable?

    /// The roster source — the gateway's repository in the app; tests
    /// inject an in-memory one (the store never touches GRDB directly).
    var repositoryProvider: () -> LocalMemberRepository? = {
        LocalStoreGateway.shared.memberRepository
    }

    func load(ledgerId: String, force: Bool = false) async {
        guard force || self.ledgerId != ledgerId || (members.isEmpty && archivedMembers.isEmpty) else { return }
        aim(at: ledgerId)
        isLoading = true
        defer { isLoading = false }
        await reload()
    }

    /// Re-reads the roster from the local store (the manage sheet calls
    /// this after every mutation so open pickers follow at once).
    func reload() async {
        guard let ledgerId else { return }
        do {
            guard let repository = repositoryProvider() else { return }
            let snapshot = try await repository.rosterSnapshot(ledgerId: ledgerId)
            let serialized = snapshot.rows.map { row -> (member: LedgerMember, archived: Bool) in
                (
                    LedgerMember(
                        id: row.id,
                        ledgerId: row.ledgerId,
                        userId: row.userId,
                        role: LedgerRole(rawValue: row.role) ?? .viewer,
                        createdAt: LocalValues.date(fromTimestamp: row.createdAt) ?? .distantPast,
                        user: snapshot.resolver.userRef(for: row.userId)
                    ),
                    row.isArchived
                )
            }
            members = serialized.filter { !$0.archived }.map(\.member)
            archivedMembers = serialized.filter(\.archived).map(\.member)
            loadError = nil
        } catch {
            // A failed read keeps the previous roster on screen (the
            // candidates must not blank out mid-edit); the next trigger
            // retries.
            loadError = error.localizedDescription
        }
    }

    /// Aims the store at a ledger and (re)subscribes the change
    /// notification, filtered to the aimed ledger.
    private func aim(at ledgerId: String) {
        if self.ledgerId != ledgerId {
            self.ledgerId = ledgerId
            members = []
            archivedMembers = []
        }
        guard localDataChangeCancellable == nil else { return }
        localDataChangeCancellable = LocalDataChangeCenter.publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                let changeLedgerId = notification.userInfo?[LocalDataChangeCenter.ledgerIdKey] as? String
                Task { @MainActor in
                    guard self.ledgerId == changeLedgerId else { return }
                    await self.reload()
                }
            }
    }
}
