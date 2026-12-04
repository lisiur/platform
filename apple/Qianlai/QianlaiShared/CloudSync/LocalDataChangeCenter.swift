//
//  LocalDataChangeCenter.swift
//  Qianlai
//

import Foundation

/// The local store's change broadcast (ISSUE-141 无感拉取的 UI 侧): the
/// sync engine posts one notification per applied fetched batch (and per
/// zone deletion), and every mounted store for that ledger re-reads its
/// data — the mac's screens update live when iOS writes, without a
/// ledger switch.
///
/// Posting rules: ONE post per fetched batch (never per record), posted
/// after the write transaction commits; local writes don't post (their
/// stores already reload directly). The payload is the batch zone's
/// ledger id under `ledgerIdKey`; the profile zone (real accounts,
/// preferences — ISSUE-254) posts the profile zone constant instead, so
/// its consumers reload without an id filter. Ledger-scoped stores
/// filter by ledger id and ignore notifications for ledgers they aren't
/// showing.
nonisolated enum LocalDataChangeCenter {
    nonisolated static let name = Notification.Name("qianlai.localDataDidChange")

    /// The notification's ledgerId key.
    nonisolated static let ledgerIdKey = "ledgerId"

    nonisolated static func post(ledgerId: String) {
        NotificationCenter.default.post(
            name: name,
            object: nil,
            userInfo: [ledgerIdKey: ledgerId]
        )
    }

    /// The change publisher — payloads arrive as
    /// `userInfo?[LocalDataChangeCenter.ledgerIdKey] as? String`.
    nonisolated static var publisher: NotificationCenter.Publisher {
        NotificationCenter.default.publisher(for: name)
    }
}
