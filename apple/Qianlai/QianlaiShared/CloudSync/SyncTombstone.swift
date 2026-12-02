//
//  SyncTombstone.swift
//  Qianlai
//

import CloudKit
import Foundation
import GRDB

/// One deleted ledger's tombstone (`qianlai_sync_tombstone`, v3). The
/// row is permanent: ledger ids are UUIDs, so a tombstoned id can never
/// legitimately come back — only the delete/fetch race could resurrect
/// it, and that is exactly what the tombstone exists to block.
nonisolated struct LocalSyncTombstoneRow: Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "qianlai_sync_tombstone"
    static var databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static var databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    var id: String
    var deletedAt: String
}

/// The tombstone read/write helpers the delete path and the sync engine's
/// fetched-apply share.
nonisolated enum SyncTombstone {
    static func record(ledgerId: String, now: Date = Date()) -> LocalSyncTombstoneRow {
        LocalSyncTombstoneRow(id: ledgerId, deletedAt: LocalValues.timestamp(from: now))
    }

    /// The tombstoned ledger ids — loaded once per fetched-changes batch.
    static func allIds(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT id FROM qianlai_sync_tombstone"))
    }

    static func contains(_ db: Database, ledgerId: String) -> Bool {
        (try? Bool.fetchOne(
            db, sql: "SELECT 1 FROM qianlai_sync_tombstone WHERE id = ? LIMIT 1",
            arguments: [ledgerId]
        )) ?? false
    }
}

/// The row + helpers for the synced-record registry (`qianlai_synced_record`,
/// v4 + v6): one entry per record the local store knows the server has —
/// fetch-landed rows AND rows this device sent successfully. Since v6 the
/// entry carries the record's last known server **change tag** and a
/// `dirty` flag: the tag is what makes the provider send an update-shaped
/// record (a tagless send of an existing recordName is rejected
/// `serverRecordChanged` forever — the silent-edit-loss bug), and `dirty`
/// marks a synced row whose local values changed and still need a send
/// (the crash-before-persist heal channel re-sends them from the startup
/// full enqueue).
nonisolated struct LocalSyncedRecordRow: Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "qianlai_synced_record"
    static var databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static var databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    var recordName: String
    var syncedAt: String
    /// v6: the record's CloudKit type (diagnostics + future zone routing).
    var recordType: String?
    /// v6: the server change tag this row was last known to carry. Nil on
    /// legacy rows (pre-v6) and on "already on server" confirmations where
    /// the rejection carried no mergeable copy — the next fetch fills it.
    var changeTag: String?
    /// v6: local values changed and still owe a send.
    var dirty: Bool
    /// v6: the server-originated CKRecord (secure-archived) whose change
    /// tag is current. Update-shaped sends merge the local fields onto
    /// THIS object — `CKRecord.recordChangeTag` is read-only, so a tag
    /// can only enter a send via a server-born record. Archival makes
    /// that survive relaunch (the in-memory cache alone dies with the
    /// process, which is exactly how the silent edit loss happened).
    var serverRecord: Data?

    /// The unarchived server copy, if the blob decodes (defensive nil on
    /// corruption — the send falls back to insert shape and the usual
    /// rejection handling).
    func unarchivedServerRecord() -> CKRecord? {
        guard let serverRecord else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: CKRecord.self, from: serverRecord
        ) as? CKRecord
    }

    static func archive(_ record: CKRecord) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: record, requiringSecureCoding: true)
    }
}

nonisolated enum SyncedRecord {
    /// The fetch path's registry write: the fetched record's server copy
    /// is archived (its change tag rides inside) and whatever local edit
    /// was pending is now converged.
    static func mark(
        recordName: String,
        recordType: String?,
        serverRecord: Data?,
        db: Database,
        now: Date = Date()
    ) throws {
        let tag = serverRecord.flatMap {
            (try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKRecord.self, from: $0)) as? CKRecord
        }?.recordChangeTag
        let timestamp = LocalValues.timestamp(from: now)
        try db.execute(
            sql: """
                INSERT INTO qianlai_synced_record
                    (record_name, synced_at, record_type, change_tag, dirty, server_record)
                VALUES (?, ?, ?, ?, 0, ?)
                ON CONFLICT(record_name) DO UPDATE SET
                    synced_at = excluded.synced_at,
                    record_type = excluded.record_type,
                    change_tag = excluded.change_tag,
                    dirty = 0,
                    server_record = excluded.server_record
                """,
            arguments: [recordName, timestamp, recordType, tag, serverRecord]
        )
    }

    /// The successful-send path's registry write: the saved record comes
    /// back carrying its NEW server tag — archive it so the row's next
    /// edit goes out update-shaped (even after a relaunch). Send success
    /// is also the dirty flag's convergence point (CKSyncEngine.State
    /// keeps no sent-set — the engine cannot filter its own echo, so a
    /// flag left set would only make the next relaunch's full re-enqueue
    /// re-send the row once more): the send consumed the pending edit,
    /// so the flag clears here.
    static func markSent(
        recordName: String,
        recordType: String?,
        serverRecord: Data?,
        db: Database,
        now: Date = Date()
    ) throws {
        let tag = serverRecord.flatMap {
            (try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKRecord.self, from: $0)) as? CKRecord
        }?.recordChangeTag
        let timestamp = LocalValues.timestamp(from: now)
        try db.execute(
            sql: """
                INSERT INTO qianlai_synced_record
                    (record_name, synced_at, record_type, change_tag, dirty, server_record)
                VALUES (?, ?, ?, ?, 0, ?)
                ON CONFLICT(record_name) DO UPDATE SET
                    synced_at = excluded.synced_at,
                    record_type = excluded.record_type,
                    change_tag = excluded.change_tag,
                    dirty = 0,
                    server_record = excluded.server_record
                """,
            arguments: [recordName, timestamp, recordType, tag, serverRecord]
        )
    }

    /// The write path's registry write: a locally authored change to a row
    /// that may already be synced. The row becomes dirty, so even if this
    /// process dies before the engine drains the outbox, the startup full
    /// re-enqueue re-sends it (update-shaped via the stored tag). Safe for
    /// never-synced rows too: a dirty row without a tag is simply
    /// re-sent insert-shaped, exactly as an unregistered row would be.
    static func markDirty(recordName: String, db: Database, now: Date = Date()) throws {
        try db.execute(
            sql: """
                INSERT INTO qianlai_synced_record
                    (record_name, synced_at, record_type, change_tag, dirty)
                VALUES (?, ?, NULL, NULL, 1)
                ON CONFLICT(record_name) DO UPDATE SET dirty = 1
                """,
            arguments: [recordName, LocalValues.timestamp(from: now)]
        )
    }

    /// The "already on server" backstop's write: the server holds the
    /// record but the rejection carried no mergeable copy, so no tag is
    /// known here. Preserves any existing tag/dirty state (INSERT OR
    /// IGNORE) — the fetch nudge that follows delivers the record with
    /// its tag and `mark` takes over.
    static func ensure(recordName: String, db: Database, now: Date = Date()) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO qianlai_synced_record
                    (record_name, synced_at, record_type, change_tag, dirty)
                VALUES (?, ?, NULL, NULL, 0)
                """,
            arguments: [recordName, LocalValues.timestamp(from: now)]
        )
    }

    /// The registry entry for one record (the provider reads the tag).
    static func entry(_ db: Database, recordName: String) throws -> LocalSyncedRecordRow? {
        try LocalSyncedRecordRow.fetchOne(db, key: recordName)
    }

    /// The record names whose registry state says "converged with the
    /// server" — the startup full re-enqueue skips exactly these. Dirty
    /// rows (local edits owed a send) are NOT skipped: re-sending them is
    /// the crash-before-persist heal, and the provider makes those sends
    /// update-shaped from the stored tag.
    static func cleanNames(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(
            db, sql: "SELECT record_name FROM qianlai_synced_record WHERE dirty = 0"
        ))
    }

    static func remove(recordName: String, db: Database) throws {
        try db.execute(
            sql: "DELETE FROM qianlai_synced_record WHERE record_name = ?",
            arguments: [recordName]
        )
    }
}
