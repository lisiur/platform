//
//  SweepAuthority.swift
//  Qianlai
//

import Foundation
import GRDB

/// The edit-anchored sweep authority (`qianlai_sweep_authority`, v7 — the
/// edit-sync orphan fix): one row per entry whose LATEST edit this device
/// authored. The ghost sweep (CloudSyncEngine's edit-triggered re-fetch
/// pass) judges exactly these entries — the local rows of the last writer
/// are the truth set the cloud's children are diffed against, so orphan
/// identification never has to guess between devices (the pre-fix edits
/// left cloud children behind that no local signal can distinguish from
/// legitimate data; only the mechanical "who edited last" register can).
///
/// Local-only, like `SyncTombstone`: the rows never ride a CKRecord, are
/// absent from `CloudSyncMapping`, and the cloud schema is untouched.
/// Idempotency gates on `swept_at`: NULL = still owed, a timestamp =
/// swept; every re-edit upserts the row back to NULL so the entry sweeps
/// again (and the sweep itself is差集-driven — a converged entry yields
/// an empty candidate set).
nonisolated enum SweepAuthority {
    /// `updateEntry`'s registration: upsert `(entryId, NULL)` — whoever
    /// edited last becomes the entry's baseline. Runs inside the edit's
    /// write transaction, so a failed edit registers nothing.
    static func register(entryId: String, db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO qianlai_sweep_authority (entry_id, swept_at)
                VALUES (?, NULL)
                ON CONFLICT(entry_id) DO UPDATE SET swept_at = NULL
                """,
            arguments: [entryId]
        )
    }

    /// The entries still owed a sweep (`swept_at IS NULL`).
    static func pendingEntryIds(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(
            db, sql: "SELECT entry_id FROM qianlai_sweep_authority WHERE swept_at IS NULL"
        ))
    }

    /// Settles a sweep batch (the engine's finalize): the judged entries'
    /// `swept_at` timestamps close them out — a re-edit re-opens them.
    /// Also the dead-letter path for entries whose local row is gone
    /// (unjudgeable by design — the sweep never touches their children).
    static func markSwept(entryIds: Set<String>, db: Database, now: Date = Date()) throws {
        guard !entryIds.isEmpty else { return }
        let timestamp = LocalValues.timestamp(from: now)
        for entryId in entryIds {
            try db.execute(
                sql: "UPDATE qianlai_sweep_authority SET swept_at = ? WHERE entry_id = ?",
                arguments: [timestamp, entryId]
            )
        }
    }
}
