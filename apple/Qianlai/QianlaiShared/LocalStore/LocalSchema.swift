//
//  LocalSchema.swift
//  Qianlai
//

import Foundation
import GRDB

/// The local ledger database's schema, one linear GRDB migration per
/// version (C2). The v1 tables mirror the server's `qianlai_*` Prisma
/// models 1:1 with the column mappings pinned in the dev plan §2:
///
/// - ids stay TEXT and stable (they double as CloudKit recordName and
///   transfer-document key);
/// - `Decimal(12,2)` money lands as INTEGER cents (aligned with the
///   client's `entryValueCents` rounding, `Math.round(Number(x) * 100)`);
/// - Postgres arrays (`budgetExcludedAccountIds`, `flags`) and `meta` Json
///   land as TEXT holding a JSON array/object, stored and read whole;
/// - timestamps land as TEXT in UTC ISO8601 (fractional seconds), parsed
///   back by `LocalTimestamp`;
/// - the day-bucketing key every summary needs is a DERIVED column
///   (`journal_entry.date_day_key`), written with the row under the
///   posting request's tz offset — the same `localDayKey` rule the server
///   aggregates with ((instant + offset) floored to a UTC day), so local
///   windows never re-derive the bucket from an unparsed instant;
/// - search rides `journal_entry_fts` (FTS5, unicode61) with triggers
///   keeping it aligned; Chinese recall is validated in phase 2 and the
///   LIKE fallback stays the escape hatch.
nonisolated enum LocalSchema {
    /// Registers every schema migration, oldest first, onto the caller's
    /// migrator. Called from `LocalDatabase.init` — opening the database
    /// migrates it; idempotent because GRDB records applied versions in
    /// `grdb_migrations`.
    static func register(migrator: inout DatabaseMigrator) {
        registerV1(&migrator)
        registerV2(&migrator)
        registerV3(&migrator)
        registerV4(&migrator)
        registerV5(&migrator)
        registerV6(&migrator)
        registerV7(&migrator)
        registerV8(&migrator)
    }

    private static func registerV1(_ migrator: inout DatabaseMigrator) {        migrator.registerMigration("v1") { db in
            // Ledger -----------------------------------------------------------------
            try db.execute(sql: """
                CREATE TABLE qianlai_ledger (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    description TEXT,
                    currency TEXT NOT NULL DEFAULT 'CNY',
                    status TEXT NOT NULL DEFAULT 'active',
                    is_default BOOLEAN NOT NULL DEFAULT 0,
                    -- Monotonic per-ledger counter backing entryNo; bumped in the
                    -- entry-insert write transaction, never reused on delete.
                    last_entry_no INTEGER NOT NULL DEFAULT 0,
                    -- Postgres String[] → JSON array text, stored and read whole.
                    budget_excluded_account_ids TEXT NOT NULL DEFAULT '[]',
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """)

            try db.execute(sql: """
                CREATE TABLE qianlai_ledger_member (
                    id TEXT PRIMARY KEY NOT NULL,
                    ledger_id TEXT NOT NULL REFERENCES qianlai_ledger(id) ON DELETE CASCADE,
                    user_id TEXT NOT NULL,
                    role TEXT NOT NULL DEFAULT 'owner',
                    created_at TEXT NOT NULL,
                    UNIQUE (ledger_id, user_id)
                )
                """)

            // Accounts ---------------------------------------------------------------
            try db.execute(sql: """
                CREATE TABLE qianlai_book_account (
                    id TEXT PRIMARY KEY NOT NULL,
                    ledger_id TEXT NOT NULL REFERENCES qianlai_ledger(id) ON DELETE CASCADE,
                    name TEXT,
                    code TEXT,
                    type TEXT NOT NULL,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    parent_id TEXT REFERENCES qianlai_book_account(id) ON DELETE CASCADE,
                    status TEXT NOT NULL DEFAULT 'active',
                    icon TEXT,
                    flags TEXT NOT NULL DEFAULT '[]',
                    meta TEXT,
                    real_account_id TEXT REFERENCES qianlai_real_account(id) ON DELETE SET NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """)
            // @@unique([ledgerId, code]) parity; SQLite treats NULLs as distinct,
            // so user-created accounts (code NULL) never collide.
            try db.execute(sql: """
                CREATE UNIQUE INDEX qianlai_book_account_ledger_code
                    ON qianlai_book_account (ledger_id, code)
                """)
            try db.execute(sql: """
                CREATE INDEX qianlai_book_account_ledger_sort
                    ON qianlai_book_account (ledger_id, sort_order)
                """)

            // Real accounts ----------------------------------------------------------
            try db.execute(sql: """
                CREATE TABLE qianlai_real_account (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    type TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'active',
                    icon TEXT,
                    meta TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX qianlai_real_account_owner
                    ON qianlai_real_account (owner_id)
                """)

            // Journal ----------------------------------------------------------------
            try db.execute(sql: """
                CREATE TABLE qianlai_journal_entry (
                    id TEXT PRIMARY KEY NOT NULL,
                    ledger_id TEXT NOT NULL REFERENCES qianlai_ledger(id) ON DELETE CASCADE,
                    entry_no INTEGER NOT NULL,
                    date TEXT NOT NULL,
                    -- Derived bucket: localDayKey(date, tzOffsetMinutes) captured at
                    -- write time. Never re-derived on read.
                    date_day_key TEXT NOT NULL,
                    memo TEXT,
                    status TEXT NOT NULL DEFAULT 'posted',
                    counts_in_ledger BOOLEAN NOT NULL DEFAULT 1,
                    guest_created BOOLEAN NOT NULL DEFAULT 0,
                    excluded_from_budget BOOLEAN NOT NULL DEFAULT 0,
                    created_by_id TEXT,
                    paid_by_id TEXT,
                    project_id TEXT REFERENCES qianlai_project(id) ON DELETE SET NULL,
                    address TEXT,
                    address_name TEXT,
                    latitude REAL,
                    longitude REAL,
                    merchant TEXT,
                    created_at TEXT NOT NULL,
                    UNIQUE (ledger_id, entry_no)
                )
                """)
            try db.execute(sql: """
                CREATE INDEX qianlai_journal_entry_ledger_date
                    ON qianlai_journal_entry (ledger_id, date)
                """)

            try db.execute(sql: """
                CREATE TABLE qianlai_journal_line (
                    id TEXT PRIMARY KEY NOT NULL,
                    entry_id TEXT NOT NULL REFERENCES qianlai_journal_entry(id) ON DELETE CASCADE,
                    account_id TEXT NOT NULL REFERENCES qianlai_book_account(id) ON DELETE RESTRICT,
                    debit_cents INTEGER NOT NULL DEFAULT 0,
                    credit_cents INTEGER NOT NULL DEFAULT 0,
                    memo TEXT
                )
                """)
            try db.execute(sql: """
                CREATE INDEX qianlai_journal_line_account
                    ON qianlai_journal_line (account_id)
                """)

            try db.execute(sql: """
                CREATE TABLE qianlai_journal_entry_participant (
                    id TEXT PRIMARY KEY NOT NULL,
                    entry_id TEXT NOT NULL REFERENCES qianlai_journal_entry(id) ON DELETE CASCADE,
                    user_id TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    UNIQUE (entry_id, user_id)
                )
                """)
            try db.execute(sql: """
                CREATE INDEX qianlai_journal_entry_participant_user
                    ON qianlai_journal_entry_participant (user_id)
                """)

            // Projects ---------------------------------------------------------------
            try db.execute(sql: """
                CREATE TABLE qianlai_project (
                    id TEXT PRIMARY KEY NOT NULL,
                    ledger_id TEXT NOT NULL REFERENCES qianlai_ledger(id) ON DELETE CASCADE,
                    name TEXT NOT NULL,
                    description TEXT,
                    status TEXT NOT NULL DEFAULT 'active',
                    start_date TEXT,
                    end_date TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE qianlai_project_member (
                    id TEXT PRIMARY KEY NOT NULL,
                    project_id TEXT NOT NULL REFERENCES qianlai_project(id) ON DELETE CASCADE,
                    user_id TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    UNIQUE (project_id, user_id)
                )
                """)

            // Budgets ----------------------------------------------------------------
            try db.execute(sql: """
                CREATE TABLE qianlai_ledger_budget_year (
                    id TEXT PRIMARY KEY NOT NULL,
                    ledger_id TEXT NOT NULL REFERENCES qianlai_ledger(id) ON DELETE CASCADE,
                    year INTEGER NOT NULL,
                    cents INTEGER NOT NULL,
                    UNIQUE (ledger_id, year)
                )
                """)
            try db.execute(sql: """
                CREATE TABLE qianlai_ledger_budget_month_override (
                    id TEXT PRIMARY KEY NOT NULL,
                    budget_year_id TEXT NOT NULL REFERENCES qianlai_ledger_budget_year(id) ON DELETE CASCADE,
                    month INTEGER NOT NULL,
                    cents INTEGER NOT NULL,
                    UNIQUE (budget_year_id, month)
                )
                """)
            try db.execute(sql: """
                CREATE TABLE qianlai_ledger_category_budget_year (
                    id TEXT PRIMARY KEY NOT NULL,
                    ledger_id TEXT NOT NULL REFERENCES qianlai_ledger(id) ON DELETE CASCADE,
                    account_id TEXT NOT NULL REFERENCES qianlai_book_account(id) ON DELETE CASCADE,
                    year INTEGER NOT NULL,
                    cents INTEGER NOT NULL,
                    UNIQUE (ledger_id, year, account_id)
                )
                """)

            // Preferences ------------------------------------------------------------
            try db.execute(sql: """
                CREATE TABLE qianlai_user_preference (
                    id TEXT PRIMARY KEY NOT NULL,
                    user_id TEXT NOT NULL,
                    scope_type TEXT NOT NULL,
                    scope_id TEXT NOT NULL DEFAULT '',
                    -- Json → JSON text, stored and read whole.
                    data TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE (user_id, scope_type, scope_id)
                )
                """)

            // Search: EXTERNAL-CONTENT FTS5 over the entry's free-text
            // columns, keyed on the table's rowid — the documented shape
            // whose special delete/update commands work on every SQLite
            // with FTS5 (the contentless variant's delete command needs a
            // newer SQLite build). unicode61 splits CJK per codepoint —
            // phase 2 validates Chinese recall; the LIKE fallback remains
            // the degradation path either way.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE journal_entry_fts USING fts5(
                    memo,
                    merchant,
                    address_name,
                    content = 'qianlai_journal_entry',
                    content_rowid = 'rowid',
                    tokenize = 'unicode61'
                )
                """)
            try db.execute(sql: """
                CREATE TRIGGER journal_entry_ai AFTER INSERT ON qianlai_journal_entry BEGIN
                    INSERT INTO journal_entry_fts (rowid, memo, merchant, address_name)
                    VALUES (new.rowid, COALESCE(new.memo, ''), COALESCE(new.merchant, ''), COALESCE(new.address_name, ''));
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER journal_entry_ad AFTER DELETE ON qianlai_journal_entry BEGIN
                    INSERT INTO journal_entry_fts (journal_entry_fts, rowid, memo, merchant, address_name)
                    VALUES ('delete', old.rowid, COALESCE(old.memo, ''), COALESCE(old.merchant, ''), COALESCE(old.address_name, ''));
                END
                """)
            try db.execute(sql: """
                CREATE TRIGGER journal_entry_au AFTER UPDATE ON qianlai_journal_entry BEGIN
                    INSERT INTO journal_entry_fts (journal_entry_fts, rowid, memo, merchant, address_name)
                    VALUES ('delete', old.rowid, COALESCE(old.memo, ''), COALESCE(old.merchant, ''), COALESCE(old.address_name, ''));
                    INSERT INTO journal_entry_fts (rowid, memo, merchant, address_name)
                    VALUES (new.rowid, COALESCE(new.memo, ''), COALESCE(new.merchant, ''), COALESCE(new.address_name, ''));
                END
                """)
        }
    }

    /// v2 — entry photo receipts (T2.4). The server stores attachment rows
    /// claimed onto entries; locally the BYTES live in the attachments
    /// directory (`LocalAttachmentStore`) and the row carries the relative
    /// path, so the CKAsset record (phase 2's sync mapping) has one row
    /// per receipt to mirror. `entry_id` is NULL while the receipt sits in
    /// the staging area (uploaded before the entry exists — the same
    /// claim-on-save flow the cloud path runs); `pending_sync` is the sync
    /// state the engine drives: 0 = clean, 1 = pending upload.
    private static func registerV2(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
                CREATE TABLE qianlai_entry_attachment (
                    id TEXT PRIMARY KEY NOT NULL,
                    entry_id TEXT REFERENCES qianlai_journal_entry(id) ON DELETE CASCADE,
                    mime_type TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    -- sha256 of the bytes — the transfer format's dedupe +
                    -- integrity check (transfer/format.ts attachment hash).
                    hash TEXT NOT NULL,
                    -- Path relative to the attachments directory.
                    file_path TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    pending_sync BOOLEAN NOT NULL DEFAULT 0
                )
                """)
            try db.execute(sql: """
                CREATE INDEX qianlai_entry_attachment_entry
                    ON qianlai_entry_attachment (entry_id)
                """)
        }
    }

    /// v3 — deletion tombstones (the 重复账本 fix): when a local ledger is
    /// deleted, its CloudKit zone deletion races the engine's fetch — a
    /// fetched `ledger` record replayed before the deleteZone lands would
    /// re-insert the deleted ledger (observed as 删了又回来/每次重启多一个).
    /// The tombstone (one row per deleted ledger id, permanent — ids are
    /// UUIDs and never legitimately resurrect) makes fetched applies skip
    /// the deleted ledger and its direct children.
    private static func registerV3(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                CREATE TABLE qianlai_sync_tombstone (
                    -- The deleted ledger's id.
                    id TEXT PRIMARY KEY NOT NULL,
                    deleted_at TEXT NOT NULL
                )
                """)
        }
    }

    /// v4 — synced-record registry (the convergence guard for the
    /// startup full re-enqueue): records the recordName of every row the
    /// FETCH path landed, so the next full enqueue skips them. Without
    /// it, the enqueue re-sends rows the server already has, each failing
    /// insert-shaped with "record to insert already exists" forever.
    private static func registerV4(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v4") { db in
            try db.execute(sql: """
                CREATE TABLE qianlai_synced_record (
                    record_name TEXT PRIMARY KEY NOT NULL,
                    synced_at TEXT NOT NULL
                )
                """)
        }
    }

    /// v6 — the registry becomes the change-tag registry (DM review
    /// BLOCK on ISSUE-141): sends of an already-synced record were
    /// insert-shaped forever (no change tag anywhere), so CloudKit
    /// rejected them with `serverRecordChanged` and the edit was
    /// silently dropped — the real mechanism behind「分类名修改没有
    /// 互相同步」. The registry now carries each record's last known
    /// server change tag (freshened on every fetch-apply and every
    /// successful send) plus a `dirty` flag the write path sets when
    /// an already-synced row is modified — the startup full
    /// re-enqueue re-sends dirty rows update-shaped, so the
    /// crash-before-persist heal channel covers edits too.
    private static func registerV6(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v6-synced-record-change-tags") { db in
            try db.execute(sql: """
                ALTER TABLE qianlai_synced_record ADD COLUMN record_type TEXT
                """)
            try db.execute(sql: """
                ALTER TABLE qianlai_synced_record ADD COLUMN change_tag TEXT
                """)
            try db.execute(sql: """
                ALTER TABLE qianlai_synced_record ADD COLUMN dirty INTEGER NOT NULL DEFAULT 0
                """)
            try db.execute(sql: """
                ALTER TABLE qianlai_synced_record ADD COLUMN server_record BLOB
                """)
        }
    }

    /// v5 — member display names (T3): the local DB mirrors Prisma 1:1 and
    /// `qianlai_ledger_member` carries only the user id, but the transfer
    /// document's member/participant rows need `name` (and `email`) — the
    /// upgrade path resolves people by email then name server-side, and a
    /// backup→restore round trip must not turn "Alice" into a raw user id.
    /// The import writes this table; the export reads it back (unknown ids
    /// degrade to the id text itself, the owner to the local identity's
    /// display name). One row per user id ever seen in a local ledger.
    private static func registerV5(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v5") { db in
            try db.execute(sql: """
                CREATE TABLE qianlai_local_member_name (
                    user_id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    email TEXT
                )
                """)
        }
    }

    /// v7 — the edit-anchored sweep authority (the edit-sync orphan fix):
    /// one row per entry whose LATEST edit this device authored — the
    /// mechanical "who is this entry's baseline" register the ghost sweep
    /// judges against. Local-only (same shape as `qianlai_sync_tombstone`):
    /// never synced, absent from `CloudSyncMapping`, the cloud schema is
    /// untouched. `swept_at` NULL = the sweep is still owed; a timestamp
    /// once this device's sweep ran for that entry (the idempotency gate —
    /// a re-edit resets it to NULL and the entry sweeps again).
    private static func registerV7(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v7-sweep-authority") { db in
            try db.execute(sql: """
                CREATE TABLE qianlai_sweep_authority (
                    entry_id TEXT PRIMARY KEY NOT NULL,
                    swept_at TEXT
                )
                """)
        }
    }

    /// v8 — the ledger-level virtual roster (ISSUE-639): the member row
    /// grows two optional columns the single-user era never needed.
    /// `archived_at` NULL = active; set = archived (the roster row and its
    /// history stay, only NEW assignments exclude the member). `avatar` is
    /// the thumbnail's file name inside `LocalAvatarStore.directory()`
    /// (`M<rowId>.jpg`) — the bytes live on disk, the row carries the
    /// reference (the attachment rows' shape). No new table, no constraint
    /// change: UNIQUE(ledger_id, user_id) stands.
    private static func registerV8(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v8-member-roster") { db in
            try db.execute(sql: """
                ALTER TABLE qianlai_ledger_member ADD COLUMN archived_at TEXT
                """)
            try db.execute(sql: """
                ALTER TABLE qianlai_ledger_member ADD COLUMN avatar TEXT
                """)
        }
    }
}
