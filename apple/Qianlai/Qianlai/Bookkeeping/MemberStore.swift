//
//  MemberStore.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import Foundation
import Observation

/// The roster behind the journal filters' and quick entry's participant
/// pickers: a local ledger's roster is the install identity alone, so the
/// store synthesizes the single owner member.
@MainActor
@Observable
final class MemberStore {

    private(set) var members: [LedgerMember] = []
    private(set) var isLoading = false
    private(set) var loadError: String?

    private(set) var ledgerId: String?
    /// Single-user semantics: the install identity owns every ledger.
    private(set) var isOwner = true

    func load(ledgerId: String, force: Bool = false) async {
        guard force || self.ledgerId != ledgerId || members.isEmpty else { return }
        self.ledgerId = ledgerId
        isLoading = true
        defer { isLoading = false }
        // The roster is the install identity alone — no network, no error
        // state.
        members = [LedgerMember(
            id: "local-member",
            ledgerId: ledgerId,
            userId: LocalIdentity.userId,
            role: .owner,
            createdAt: .distantPast,
            user: LocalIdentity.userRef()
        )]
        isOwner = true
        loadError = nil
    }
}
