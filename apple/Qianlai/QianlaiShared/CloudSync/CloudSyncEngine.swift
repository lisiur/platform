//
//  CloudSyncEngine.swift
//  Qianlai
//

import CloudKit
import Foundation
import GRDB
import os

/// The one `CKSyncEngine` per process (T2.3): every local ledger's rows
/// sync through it to the user's iCloud PRIVATE database.
///
/// Zone strategy (the dev plan §3): one custom zone per ledger
/// (`qianlai-ledger-<ledgerId>` — deleting a ledger deletes its zone, an
/// atomic state-clean removal) plus one per-install `qianlai-local-profile`
/// zone for the real accounts and the local-scoped preferences (deleting a
/// ledger never touches it).
///
/// State discipline (R1, the plan's hard rule): CKSyncEngine's own state
/// serialization IS the only sync state store — persisted to Application
/// Support through the engine's `stateUpdate` events (the official
/// interface, event-driven, atomic write). No invented state, no manual
/// serialization formats, no outbox file. The in-memory `CloudSyncOutbox`
/// bridges write-repository commits into `pendingRecordZoneChanges`
/// (which the engine persists); an app death between commit and enqueue
/// is healed by the startup full enqueue (sends are idempotent
/// overwrites keyed by the stable recordName).
///
/// accountChange (the plan's §3): sign-out → stop, keep every local row
/// (登出 iCloud → 停同步保留本地数据); sign-in → full re-enqueue (重登录
/// → 自动续传). Local reads/writes never consult the engine — they are
/// storage operations and run regardless (Q2③).
///
/// Record schema: `CloudSyncMapping`'s frozen v1 (C4). Photos ride
/// `attachment` records' CKAsset; entry records never carry bytes; a
/// quota failure on a photo leaves its `pendingSync` flag set (Q2② — the
/// 空间不足 surface reads the count), text data keeps flowing.
@MainActor
final class CloudSyncEngine: NSObject {
    static let shared = CloudSyncEngine()

    /// Nonisolated entry for the write repositories' outbox hooks (they
    /// run on GRDB lanes): hops to the main actor to drain the outbox
    /// into the engine's pending changes. No-op before activation.
    nonisolated static func requestTick() {
        Task { @MainActor in
            shared.tick()
        }
    }

    /// Nonisolated entry for the write path's sweep hook (ISSUE-167):
    /// `updateEntry`'s authority registration asks for one ghost sweep.
    /// Hops to the main actor; the sweep itself only arms when pending
    /// registrations exist, the engine is up, and no sweep is running.
    nonisolated static func requestSweep() {
        Task { @MainActor in
            shared.runSweepIfNeeded()
        }
    }

    /// The container from the entitlements (the app's own identifier).
    private static let containerID = "iCloud.top.hapaul.qianlai"

    /// Diagnostics: every sync-relevant step lands here. Two sinks on
    /// purpose — os_log at NOTICE (persists; Console.app can filter
    /// subsystem `top.hapaul.qianlai.local` category `cloudsync` even after the
    /// fact) AND, in DEBUG builds, a plain `print` (stdout), because
    /// os_log's INFO and even NOTICE lines do not appear in Xcode's debug
    /// console — which is exactly where a user triaging cross-device sync
    /// is looking. The cross-device sync's first-line debugging tool
    /// (AC3.1 triage).
    /// Internal (not private) so the app delegate's push-registration
    /// logging rides the same `[cloudsync]` channel (AC3.1 triage).
    nonisolated static func logLine(_ message: String) {
        Logger(subsystem: "top.hapaul.qianlai.local", category: "cloudsync")
            .notice("\(message, privacy: .public)")
        #if DEBUG
        print("[cloudsync] \(message)")
        #endif
    }

    /// The engine state's persistence file (Application Support — the
    /// plan's pinned home; the attachments directory's sibling).
    private static var stateFileURL: URL? {
        guard
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first
        else { return nil }
        let directory = support.appendingPathComponent("Qianlai", isDirectory: true)
        return directory.appendingPathComponent("cloud-sync-state.data")
    }

    /// Send batch cap: CKSyncEngine splits per batch; a modest cap keeps
    /// operations under CloudKit's limits with photos in the mix.
    private static let batchSize = 200

    let status = CloudSyncStatus()
    private var syncEngine: CKSyncEngine?
    private var database: LocalDatabase?
    /// Zones this process has already pushed a `.saveZone` for — the
    /// ensure pass runs once per zone per launch (re-saves are idempotent,
    /// the set only saves the round trips).
    private var zonesEnsuredThisRun: Set<String> = []
    /// Foreground polling (ISSUE-141 无感拉取): CKSyncEngine's push-driven
    /// Server copies of records that failed an insert-shaped save with
    /// `serverRecordChanged` ("record to insert already exists") — the
    /// startup full re-enqueue hits this for every record the server
    /// already has. The cached server record carries the server's change
    /// tag, so re-sending the local fields **on top of it** goes out as
    /// an UPDATE instead of another rejected insert (the Apple
    /// sample-app pattern; conflict policy: local wins, personal-ledger
    /// scale). Thread-safe: the send batches load records off-main.
    private let serverRecords = LockedServerRecordCache()
    /// recordName → (zoneName, recordType) for the record provider — the
    /// enqueue side's type map. The outbox carries the type; pending
    /// changes (persisted engine state) only carry record IDs, so the
    /// provider rebuilds rows from this map. Entries added before a crash
    /// that never got sent fall back to the startup full enqueue.
    private let recordTypeByRecordName = LockedDictionary<String, (zoneName: String, recordType: String)>()

    /// Idempotent activation: opens the engine when the container is
    /// reachable; otherwise parks in `.icloudUnavailable` (Q2① — 未登录
    /// iCloud 可建可用，登录后自动开始同步). Call again on sign-in.
    func activate(database: LocalDatabase) {
        self.database = database
        guard syncEngine == nil else {
            tick()
            return
        }
        let container = CKContainer(identifier: Self.containerID)
        Self.logLine("activate: engine starting (container \(Self.containerID))")
        // The engine only fires accountChange on ACCOUNT CHANGES — a cold
        // start with no account produces no event, and the status would
        // sit at idle claiming 已同步 while nothing can sync. Probe the
        // account up front and set the truth.
        Task { [weak self] in
            guard let self else { return }
            do {
                let accountStatus = try await container.accountStatus()
                Self.logLine("activate: accountStatus=\(String(describing: accountStatus))")
                if accountStatus != .available {
                    status.update(.icloudUnavailable)
                }
            } catch {
                Self.logLine("activate: accountStatus probe failed: \(error.localizedDescription)")
                status.update(.icloudUnavailable, message: error.localizedDescription)
            }
        }
        let saved: CKSyncEngine.State.Serialization? = Self.readStateSerialization()
        Self.logLine("activate: persisted state \(saved != nil ? "found" : "absent (first run)")")
        let configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: saved,
            delegate: self
        )
        syncEngine = CKSyncEngine(configuration)
        Self.logLine("activate: CKSyncEngine created")
        status.update(.idle)
        Task { await fullEnqueueAtLaunch() }
        tick()
        #if os(macOS)
        startChangeProbe()
        #endif
    }

    /// The engine's CloudKit database (nil before activation) — the
    /// macOS probe's own-token database diff rides it.
    var syncDatabase: CKDatabase? {
        syncEngine?.database
    }

    /// Whether the engine is up (nil before activation) — read-only view
    /// over the activation state, no new state (R1). The test suites'
    /// isolation tripwire consumes it (@testable, ISSUE-235): the test
    /// host must never activate, or the engine's main-actor tick drains
    /// the shared outbox under the suites' outbox assertions.
    var engineActive: Bool {
        syncEngine != nil
    }

    /// The probe tick's gate inputs (`DatabaseChangeProbe.shouldProbeNow`
    /// consumes them): engine + local database up, the live flags for
    /// the manual pass, the ghost sweep, and the iCloud availability.
    var probeGateInputs: (
        engineActive: Bool,
        manualPassRunning: Bool,
        sweepArmed: Bool,
        icloudUnavailable: Bool
    ) {
        (
            engineActive: syncEngine != nil && database != nil,
            manualPassRunning: isRunningManualPass,
            sweepArmed: sweep.isArmed,
            icloudUnavailable: status.state == .icloudUnavailable
        )
    }

#if os(macOS)
    /// The passive-change probe (ISSUE-224) — nil on iOS (the whole
    /// probe is macOS-only) and before the first activation.
    private var probe: DatabaseChangeProbe?

    /// Assembles and starts the probe (macOS only): the engine's own
    /// fetch latches on push arrival and app activation, and neither is
    /// guaranteed while the Mac app sits frontmost — the probe's
    /// 15-second own-token database diff is the fetch trigger that
    /// ignores both. One probe per activation; `resetSyncState` stops
    /// it and this path re-arms (all probe state is memory-only,
    /// re-seeded per activation — R1 untouched).
    private func startChangeProbe() {
        guard probe == nil else { return }
        let started = DatabaseChangeProbe(engine: self)
        probe = started
        started.start()
    }
#endif

    /// The diagnostics surface's manual pass (user-initiated, NOT an
    /// automatic fallback): drain the write-path outbox, send pending
    /// changes, then fetch the other devices' changes THROUGH THE PROBE
    /// (ISSUE-224) — the engine's `fetchChanges()` silently no-ops
    /// unless its internal latch is set, so a manual pass's fetch half
    /// was often a no-op; the probe's own-token database diff reaches
    /// the server regardless, which restores the triage inference
    /// "manual pass landed it ⇒ delivery works". Triage value: if a
    /// manual pass lands the other device's entry, delivery works and
    /// only the push channel is broken; if it doesn't, the CloudKit
    /// layer itself needs the full `[cloudsync]` log.
    private var isRunningManualPass = false

    func syncNow() {
        guard let syncEngine, !isRunningManualPass else { return }
        isRunningManualPass = true
        Self.logLine("sync now: manual pass requested")
        status.update(.syncing)
        tick()
        Task { [weak self] in
            defer { Task { @MainActor in self?.isRunningManualPass = false } }
            guard let self else { return }
            do {
                #if os(macOS)
                // Sends first, then the probe's database-diff pass
                // (the fetch half) — see the doc comment above.
                try await self.syncEngine?.sendChanges()
                await self.probe?.manualPass()
                #else
                // iOS keeps the original pass shape — zero behavior
                // change on the platform whose push channel works.
                try await self.syncEngine?.fetchChanges()
                try await self.syncEngine?.sendChanges()
                #endif
                await MainActor.run { self.status.update(.idle) }
                Self.logLine("sync now: pass finished")
            } catch {
                await MainActor.run {
                    self.status.update(.error, message: error.localizedDescription)
                }
                Self.logLine("sync now failed: \(error.localizedDescription)")
            }
        }
    }

    /// The diagnostics surface's repair path: stop the engine, wipe the
    /// persisted state, re-activate. The fresh engine re-enqueues every
    /// zone (idempotent overwrites by recordName) and re-fetches from
    /// zero tokens (idempotent upserts; entry_no collisions remap). This
    /// is how records stranded by an old build's failed apply recover —
    /// their change token already advanced, so plain fetches never
    /// re-deliver them.
    func resetSyncState() {
        Self.logLine("reset: wiping engine state (full re-fetch + re-send)")
        syncEngine = nil
        #if os(macOS)
        // The probe rides the engine's lifetime: stop it; the
        // re-activation below assembles a fresh one (its tokens were
        // memory-only, so a fresh seed is automatic).
        probe?.stop()
        probe = nil
        #endif
        if let url = Self.stateFileURL {
            do {
                try FileManager.default.removeItem(at: url)
                Self.logLine("reset: state file removed")
            } catch {
                Self.logLine("reset: state file removal skipped (\(error.localizedDescription))")
            }
        }
        zonesEnsuredThisRun.removeAll()
        if let database {
            activate(database: database)
        }
    }

    // MARK: - Edit-anchored ghost sweep (ISSUE-167 存量清理)

    /// The sweep arm's state, mutated from the fetched-apply's database
    /// lane (collection) and the main actor (arm/finalize) — locked like
    /// the server-record cache.
    private let sweep = GhostSweepState()

    /// The 存量 cleanup (ISSUE-167): one ghost sweep per edit batch.
    /// Whichever device edits an entry last is mechanically its baseline
    /// (`SweepAuthority`); the sweep re-fetches the zone from zero tokens
    /// (the `resetSyncState` mechanism, production-proven as the
    /// diagnostics repair path) and diffs the cloud's children of the
    /// registered entries against the arm-time local snapshot — the
    /// difference is exactly the orphans pre-fix edits left behind. They
    /// delete through the ordinary deletion channel, so EVERY device
    /// (old builds included) converges via `applyDeletion`. Never runs at
    /// launch or sign-in: without a registration there is no baseline,
    /// and a full-store sweep on any non-baseline device would misjudge
    /// legitimate data as ghosts.
    private func runSweepIfNeeded() {
        guard let database, syncEngine != nil, !sweep.isArmed else { return }
        Task { [weak self] in
            guard let self, let database = self.database else { return }
            do {
                // One read transaction: the pending registrations plus
                // each entry's local child ids — entries whose local row
                // is gone are settled here (unjudgeable by design, the
                // judgment matrix's「条目本地已消失→不删」) so they never
                // re-trigger a sweep.
                let (pendingIds, snapshot) = try await database.writer.read { db -> (Set<String>, [String: Set<String>]) in
                    let pending = try SweepAuthority.pendingEntryIds(db)
                    var snapshot: [String: Set<String>] = [:]
                    for entryId in pending {
                        guard try LocalJournalEntryRow.exists(db, key: entryId) else { continue }
                        let lines = try String.fetchAll(
                            db, sql: "SELECT id FROM qianlai_journal_line WHERE entry_id = ?",
                            arguments: [entryId]
                        )
                        let participants = try String.fetchAll(
                            db, sql: "SELECT id FROM qianlai_journal_entry_participant WHERE entry_id = ?",
                            arguments: [entryId]
                        )
                        let receipts = try String.fetchAll(
                            db, sql: "SELECT id FROM qianlai_entry_attachment WHERE entry_id = ?",
                            arguments: [entryId]
                        )
                        snapshot[entryId] = Set(lines).union(participants).union(receipts)
                    }
                    return (pending, snapshot)
                }
                let gone = pendingIds.subtracting(snapshot.keys)
                guard !snapshot.isEmpty else {
                    if !gone.isEmpty {
                        try await database.writer.write { db in
                            try SweepAuthority.markSwept(entryIds: gone, db: db)
                        }
                    }
                    return
                }
                // Arm BEFORE the reset: from here on the fetched-apply
                // observes (never applies) the judged entries' children,
                // so the re-fetch cannot resurrect the very orphans this
                // sweep is about to delete — the sender gets no echo of
                // its own deletions, and an applied orphan would sit in
                // the local store forever.
                self.sweep.arm(entries: Set(snapshot.keys), snapshot: snapshot)
                Self.logLine(
                    "sweep: armed for \(snapshot.count) entries (\(snapshot.values.reduce(0) { $0 + $1.count }) local children); re-fetching zones from zero tokens"
                )
                if !gone.isEmpty {
                    try await database.writer.write { db in
                        try SweepAuthority.markSwept(entryIds: gone, db: db)
                    }
                }
                self.resetSyncState()
            } catch {
                Self.logLine("sweep: arm failed (\(error.localizedDescription)) — registrations stay pending")
            }
        }
    }

    /// The sweep's finalize (the re-fetch pass's `didFetchChanges`): diff
    /// the collected cloud children against the arm-time snapshot, queue
    /// the ghosts for deletion, settle the judged registrations.
    private func finishSweep() async {
        let (entries, snapshot, inventory) = sweep.disarm()
        guard let database else { return }
        let candidates = Self.ghostDeletionCandidates(
            authority: entries, snapshot: snapshot, inventory: inventory
        )
        do {
            try await database.writer.write { db in
                try SweepAuthority.markSwept(entryIds: entries, db: db)
            }
            let outbox = CloudSyncOutbox.shared
            for candidate in candidates {
                outbox.enqueueDeletion(
                    zoneName: candidate.zoneName,
                    recordType: candidate.recordType,
                    recordName: candidate.recordName
                )
            }
            Self.logLine(
                "sweep finished: \(candidates.count) ghost children queued for deletion across \(entries.count) entries"
            )
        } catch {
            // The registrations stay pending (swept_at NULL) — the next
            // edit's requestSweep re-runs the whole diff.
            Self.logLine("sweep: finalize failed (\(error.localizedDescription)) — registrations stay pending")
        }
    }

    /// The ghost judgment (pure, nonisolated — the L1 matrix runs it
    /// directly): for every judged entry THAT STILL EXISTS LOCALLY (it's
    /// in the snapshot), the collected cloud children not among the
    /// entry's local child rows are orphan deletion candidates. Entries
    /// outside the authority register and entries whose local row is gone
    /// are never judged — the sweep cannot mistake another device's
    /// legitimate data for a ghost.
    nonisolated static func ghostDeletionCandidates(
        authority: Set<String>,
        snapshot: [String: Set<String>],
        inventory: Set<SweepObservedChild>
    ) -> Set<SweepObservedChild> {
        var candidates = Set<SweepObservedChild>()
        for entryId in authority {
            guard let local = snapshot[entryId] else { continue }
            for child in inventory where child.entryId == entryId && !local.contains(child.recordName) {
                candidates.insert(child)
            }
        }
        return candidates
    }

    /// One child record the sweep's re-fetch delivered for a ledger zone,
    /// reduced to what the ghost judgment and the deletion queue need.
    nonisolated struct SweepObservedChild: Hashable, Sendable {
        var zoneName: String
        var recordType: String
        var recordName: String
        var entryId: String
    }

    /// Reduces one fetched record to the sweep inventory's shape — the
    /// three child types only, inside a ledger zone, entry resolvable
    /// (staged attachments carry no entryId and are excluded). Nil = not
    /// a sweep-collectable record. Internal for the locked sweep state's
    /// observe gate (same file).
    nonisolated static func sweepObservedChild(from record: CKRecord) -> SweepObservedChild? {
        let type = record.recordType
        guard type == CloudSyncMapping.RecordType.journalLine
            || type == CloudSyncMapping.RecordType.entryParticipant
            || type == CloudSyncMapping.RecordType.attachment
        else { return nil }
        let zoneName = record.recordID.zoneID.zoneName
        guard ledgerId(fromZoneName: zoneName) != nil else { return nil }
        let entryId: String?
        switch type {
        case CloudSyncMapping.RecordType.journalLine:
            entryId = CloudSyncMapping.decodeJournalLine(record)?.entryId
        case CloudSyncMapping.RecordType.entryParticipant:
            entryId = CloudSyncMapping.decodeEntryParticipant(record)?.entryId
        default:
            entryId = CloudSyncMapping.decodeAttachment(record)?.entryId
        }
        guard let entryId else { return nil }
        return SweepObservedChild(
            zoneName: zoneName,
            recordType: type,
            recordName: record.recordID.recordName,
            entryId: entryId
        )
    }

    /// Drains the write path's outbox into the engine's pending changes.
    /// Called after every local write (the repositories' hooks) and on
    /// activation. Zones referenced by the drained changes are ensured
    /// (a pending `.saveZone` once per zone per process — idempotent on
    /// the server).
    func tick() {
        guard let syncEngine else { return }
        let (zoneDeletions, recordDeletions, changes) = CloudSyncOutbox.shared.drain()
        if !zoneDeletions.isEmpty {
            syncEngine.state.add(pendingDatabaseChanges: zoneDeletions.map {
                .deleteZone(CKRecordZone.ID(zoneName: $0, ownerName: CKCurrentUserDefaultName))
            })
        }
        if !recordDeletions.isEmpty {
            var deletionPending: [CKSyncEngine.PendingRecordZoneChange] = []
            for deletion in recordDeletions {
                let zoneID = CKRecordZone.ID(zoneName: deletion.zoneName, ownerName: CKCurrentUserDefaultName)
                deletionPending.append(
                    .deleteRecord(CloudSyncMapping.recordID(deletion.recordName, zoneID: zoneID))
                )
                recordTypeByRecordName.set(deletion.recordName, (deletion.zoneName, deletion.recordType))
            }
            syncEngine.state.add(pendingRecordZoneChanges: deletionPending)
        }
        guard !changes.isEmpty else { return }
        var pending: [CKSyncEngine.PendingRecordZoneChange] = []
        var zoneSaves: [CKRecordZone] = []
        for change in changes {
            if !zonesEnsuredThisRun.contains(change.zoneName) {
                zonesEnsuredThisRun.insert(change.zoneName)
                zoneSaves.append(CKRecordZone(zoneName: change.zoneName))
            }
            let zoneID = CKRecordZone.ID(zoneName: change.zoneName, ownerName: CKCurrentUserDefaultName)
            let recordID = CloudSyncMapping.recordID(change.recordName, zoneID: zoneID)
            pending.append(.saveRecord(recordID))
            recordTypeByRecordName.set(change.recordName, (change.zoneName, change.recordType))
        }
        if !zoneSaves.isEmpty {
            syncEngine.state.add(pendingDatabaseChanges: zoneSaves.map { .saveZone($0) })
        }
        syncEngine.state.add(pendingRecordZoneChanges: pending)
    }

    /// Adds every row of one ledger's zone (the zone's whole content) —
    /// the create flow's bootstrap and the startup healing pass.
    func enqueueLedgerZone(ledgerId: String) async {
        guard let database else { return }
        let zoneName = CloudSyncOutbox.ledgerZone(ledgerId)
        let outbox = CloudSyncOutbox.shared
        do {
            try await database.writer.read { db in
                // Rows the registry marks CLEAN are converged with the
                // server — re-sending them insert-shaped fails forever.
                // Dirty rows (locally edited after their last send) are
                // NOT skipped: re-sending them update-shaped from the
                // stored tag is the crash-before-persist heal (v6).
                let synced = try SyncedRecord.cleanNames(db)
                guard let ledger = try LocalLedgerRow.fetchOne(db, key: ledgerId) else { return }
                if !synced.contains(ledger.id) {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.ledger, recordName: ledger.id)
                }
                let members = try LocalLedgerMemberRow
                    .filter(Column("ledger_id") == ledgerId)
                    .fetchAll(db)
                for row in members where !synced.contains(row.id) {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.ledgerMember, recordName: row.id)
                }
                let accounts = try LocalBookAccountRow
                    .filter(Column("ledger_id") == ledgerId)
                    .fetchAll(db)
                for row in accounts where !synced.contains(row.id) {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.bookAccount, recordName: row.id)
                }
                let entries = try LocalJournalEntryRow
                    .filter(Column("ledger_id") == ledgerId)
                    .fetchAll(db)
                for row in entries where !synced.contains(row.id) {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalEntry, recordName: row.id)
                }
                let entryIds = entries.map(\.id)
                if !entryIds.isEmpty {
                    let placeholders = entryIds.map { _ in "?" }.joined(separator: ",")
                    let lines = try LocalJournalLineRow.fetchAll(
                        db, sql: "SELECT * FROM qianlai_journal_line WHERE entry_id IN (\(placeholders))",
                        arguments: StatementArguments(entryIds)
                    )
                    for row in lines where !synced.contains(row.id) {
                        outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.journalLine, recordName: row.id)
                    }
                    let participants = try LocalEntryParticipantRow.fetchAll(
                        db, sql: "SELECT * FROM qianlai_journal_entry_participant WHERE entry_id IN (\(placeholders))",
                        arguments: StatementArguments(entryIds)
                    )
                    for row in participants where !synced.contains(row.id) {
                        outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.entryParticipant, recordName: row.id)
                    }
                }
                let projects = try LocalProjectRow
                    .filter(Column("ledger_id") == ledgerId)
                    .fetchAll(db)
                for row in projects {
                    if !synced.contains(row.id) {
                        outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.project, recordName: row.id)
                    }
                    let members = try LocalProjectMemberRow
                        .filter(Column("project_id") == row.id)
                        .fetchAll(db)
                    for member in members where !synced.contains(member.id) {
                        outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.projectMember, recordName: member.id)
                    }
                }
                let years = try LocalBudgetYearRow
                    .filter(Column("ledger_id") == ledgerId)
                    .fetchAll(db)
                for row in years {
                    if !synced.contains(row.id) {
                        outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.budgetYear, recordName: row.id)
                    }
                    let overrides = try LocalBudgetMonthOverrideRow
                        .filter(Column("budget_year_id") == row.id)
                        .fetchAll(db)
                    for override in overrides where !synced.contains(override.id) {
                        outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.budgetMonthOverride, recordName: override.id)
                    }
                }
                let categoryBudgets = try LocalCategoryBudgetRow
                    .filter(Column("ledger_id") == ledgerId)
                    .fetchAll(db)
                for row in categoryBudgets where !synced.contains(row.id) {
                    outbox.enqueue(zoneName: zoneName, recordType: CloudSyncMapping.RecordType.categoryBudgetYear, recordName: row.id)
                }
            }
        } catch {
            status.update(.error, message: error.localizedDescription)
        }
        tick()
    }

    /// The startup healing pass: on the engine's FIRST run (no persisted
    /// state) enqueue every zone's rows — sends are idempotent overwrites.
    /// On later runs the engine's persisted pending changes already carry
    /// the work; a clean resync rides the accountChange sign-in path.
    /// The startup healing pass: ALWAYS re-enqueues every zone's rows
    /// (sends are idempotent overwrites keyed by the stable recordName —
    /// the engine dedupes what's already pending). The first version of
    /// this only ran when no persisted state existed, and the field
    /// report proved that gap real: a state file from an earlier broken
    /// build (Server-Rejected era) carried no pending changes, so the
    /// skipped enqueue left the rows un-sent forever — "zone saved but
    /// no records ever arrived". A startup full pass costs one batched
    /// upload of the local content per launch (personal-ledger scale:
    /// negligible) and guarantees the cloud converges to local.
    private func fullEnqueueAtLaunch() async {
        guard let database else {
            Self.logLine("full enqueue skipped (no database)")
            return
        }
        Self.logLine("full enqueue: startup pass — enqueuing every zone's rows (idempotent)")
        // Profile zone first (real accounts + local preferences).
        let outbox = CloudSyncOutbox.shared
        do {
            try await database.writer.read { db in
                let realAccounts = try LocalRealAccountRow.fetchAll(db)
                for row in realAccounts {
                    outbox.enqueue(
                        zoneName: CloudSyncOutbox.profileZone,
                        recordType: CloudSyncMapping.RecordType.realAccount,
                        recordName: row.id
                    )
                }
                let preferences = try LocalPreferenceRow
                    .filter(Column("scope_type") == "ledger")
                    .fetchAll(db)
                for row in preferences {
                    outbox.enqueue(
                        zoneName: CloudSyncOutbox.profileZone,
                        recordType: CloudSyncMapping.RecordType.userPreference,
                        recordName: row.id
                    )
                }
            }
        } catch {
            status.update(.error, message: error.localizedDescription)
        }
        let ledgerIds = (try? await LocalLedgerRepository(database: database).ledgerIds()) ?? []
        for ledgerId in ledgerIds {
            await enqueueLedgerZone(ledgerId: ledgerId)
        }
        tick()
    }

    // MARK: - State persistence (the official interface)

    private func persistState(_ serialization: CKSyncEngine.State.Serialization) {
        guard let url = Self.stateFileURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(serialization)
            // Atomic replace: a torn state file must never exist (R1).
            try data.write(to: url, options: .atomic)
        } catch {
            status.update(.error, message: error.localizedDescription)
        }
    }

    private static func readStateSerialization() -> CKSyncEngine.State.Serialization? {
        guard let url = stateFileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    // MARK: - Record provider (nextRecordZoneChangeBatch's row loader)

    /// Loads the CKRecord for one pending save. When a cached server copy
    /// exists for the record (the change-tag registry's archived copy, or
    /// a conflict's rejected-save cache), the local fields are written
    /// ONTO that copy — it carries the server's current change tag, so
    /// the send goes out as an UPDATE instead of another rejected insert.
    /// Unknown record names (a pending change whose row has since been
    /// deleted locally) convert to deletes — the cloud copy must go with
    /// it.
    private func record(for recordID: CKRecord.ID) async -> CKRecord? {
        guard let database else { return nil }
        let recordName = recordID.recordName
        guard let (zoneName, recordType) = recordTypeByRecordName.get(recordName) else {
            return nil
        }
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        do {
            return try await database.writer.read { db -> CKRecord? in
                guard var record = Self.loadRecord(
                    recordName: recordName, recordType: recordType, zoneID: zoneID, db: db
                ) else {
                    // The row is gone locally — the cloud copy should go
                    // too. Returning nil tells the engine to drop this
                    // pending save; the delete rides the deletion path.
                    Self.logLine("record provider: local row gone, dropping pending save \(recordName)")
                    return nil
                }
                // The change-tag registry (v6): an update-shaped send needs
                // a server-born CKRecord (`recordChangeTag` is read-only) —
                // the session cache first, then the registry's archived
                // copy, which survives relaunch (the in-memory cache alone
                // dying was exactly how edits were silently lost).
                let serverCopy: CKRecord? = serverRecords.get(recordName)
                    ?? (try? SyncedRecord.entry(db, recordName: recordName))?
                        .unarchivedServerRecord()
                if let server = serverCopy {
                    record = Self.mergingLocalFields(fresh: record, onto: server)
                }
                return record
            }
        } catch {
            return nil
        }
    }

    /// The update-shape merge: the server-born copy (its change tag is the
    /// authority) with the fresh local values written over it. A server
    /// key the local record no longer carries gets nil'd — a cleared
    /// field must stay cleared. Static + nonisolated for the wire-layer
    /// tests (the offline stand-in for "what goes out on the wire").
    nonisolated static func mergingLocalFields(
        fresh: CKRecord, onto server: CKRecord
    ) -> CKRecord {
        let merged: CKRecord
        if let copied = server.copy() as? CKRecord {
            merged = copied
        } else {
            // CKRecord is NSCopying; this branch is defensive.
            merged = server
        }
        for key in fresh.allKeys() {
            merged[key] = fresh[key]
        }
        for key in merged.allKeys() where !fresh.allKeys().contains(key) {
            merged[key] = nil
        }
        return merged
    }

    nonisolated private static func loadRecord(
        recordName: String, recordType: String, zoneID: CKRecordZone.ID, db: Database
    ) -> CKRecord? {
        let record: CKRecord?
        switch recordType {
        case CloudSyncMapping.RecordType.ledger:
            record = try? LocalLedgerRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.ledgerMember:
            guard let row = try? LocalLedgerMemberRow.fetchOne(db, key: recordName) else {
                record = nil
                break
            }
            // The avatar bytes ride inline (ISSUE-639): load the file the
            // row references; nil (no avatar / missing file) clears the
            // field per the mirror rule.
            let avatarData = row.avatar.flatMap { LocalAvatarStore().data(fileName: $0) }
            record = CloudSyncMapping.encode(row, zoneID: zoneID, avatarData: avatarData)
        case CloudSyncMapping.RecordType.bookAccount:
            record = try? LocalBookAccountRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.journalEntry:
            record = try? LocalJournalEntryRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.journalLine:
            record = try? LocalJournalLineRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.entryParticipant:
            record = try? LocalEntryParticipantRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.project:
            record = try? LocalProjectRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.projectMember:
            record = try? LocalProjectMemberRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.budgetYear:
            record = try? LocalBudgetYearRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.budgetMonthOverride:
            record = try? LocalBudgetMonthOverrideRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.categoryBudgetYear:
            record = try? LocalCategoryBudgetRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.userPreference:
            record = try? LocalPreferenceRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.realAccount:
            record = try? LocalRealAccountRow.fetchOne(db, key: recordName).map { CloudSyncMapping.encode($0, zoneID: zoneID) }
        case CloudSyncMapping.RecordType.attachment:
            guard let row = try? LocalAttachmentRow.fetchOne(db, key: recordName) else {
                record = nil
                break
            }
            var asset: CKAsset?
            if let directory = try? LocalAttachmentStore.directory(),
               FileManager.default.fileExists(atPath: directory.appendingPathComponent(row.filePath).path) {
                asset = CKAsset(fileURL: directory.appendingPathComponent(row.filePath))
            }
            record = CloudSyncMapping.encode(row, zoneID: zoneID, asset: asset)
        default:
            record = nil
        }
        if record == nil {
            // Visibility for the send path: a nil record here silently
            // drops the pending save from the batch (the engine skips it) —
            // the exact shape a lost type-map entry or a missing local row
            // produces.
            CloudSyncEngine.logLine(
                "record provider: NO local row for \(recordType)/\(recordName) — pending save will be skipped"
            )
        }
        return record
    }

    // MARK: - Fetched-change application

    /// The fetch-apply order: parents before children, so a batch's
    /// records mostly land on the first pass (CloudKit does NOT order
    /// modifications parent-first). The multi-round retry in the event
    /// handler covers anything that still arrives early.
    nonisolated private static let applyOrder: [String] = [
        CloudSyncMapping.RecordType.ledger,
        CloudSyncMapping.RecordType.ledgerMember,
        CloudSyncMapping.RecordType.realAccount,
        CloudSyncMapping.RecordType.bookAccount,
        CloudSyncMapping.RecordType.project,
        CloudSyncMapping.RecordType.projectMember,
        CloudSyncMapping.RecordType.journalEntry,
        CloudSyncMapping.RecordType.journalLine,
        CloudSyncMapping.RecordType.entryParticipant,
        CloudSyncMapping.RecordType.budgetYear,
        CloudSyncMapping.RecordType.budgetMonthOverride,
        CloudSyncMapping.RecordType.categoryBudgetYear,
        CloudSyncMapping.RecordType.userPreference,
        CloudSyncMapping.RecordType.attachment,
    ]

    /// Applies one fetched record (upsert by stable id). THROWS on
    /// storage failure — most importantly the FK violation when a child
    /// lands before its parent — so the event handler's multi-round loop
    /// can retry it after the parent has landed. A record of a
    /// TOMBSTONED ledger — the delete/fetch race's replay — is dropped
    /// instead: the ledger itself, and every direct child whose
    /// `ledgerId` names a tombstoned ledger. Attachment records lack a
    /// ledgerId (their chain runs through the entry); a race-window
    /// replay lands as a harmless orphan row the ledger's absence keeps
    /// invisible, and the zone deletion removes it server-side moments
    /// later. Fetched applies never re-enqueue sends — the write repos
    /// are the only outbox feed.
    nonisolated static func applyRecord(
        _ record: CKRecord, db: Database, tombstones: Set<String>
    ) throws {
        if tombstones.contains(record.recordID.recordName) {
            return
        }
        // Direct children: their decoded row carries the ledger id — drop
        // rows of tombstoned ledgers before the type dispatch.
        if let ledgerId = record["ledgerId"] as? String, tombstones.contains(ledgerId) {
            return
        }
        try applyByType(record, db: db)
    }

    /// Inverts the zone naming convention (`CloudSyncOutbox.ledgerZone`):
    /// `qianlai-ledger-<id>` → `<id>`. The profile zone and any unknown
    /// zone return nil.
    nonisolated static func ledgerId(fromZoneName zoneName: String) -> String? {
        let prefix = "qianlai-ledger-"
        guard zoneName.hasPrefix(prefix) else { return nil }
        let id = String(zoneName.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    /// The fetched batch's UI notification (ISSUE-173): exactly one post
    /// per `fetchedRecordZoneChanges` batch, keyed by the batch's ledger
    /// id — delete-only batches included. Ledger zones post their ledger
    /// id; the profile zone posts the profile zone constant (real
    /// accounts and preferences land there — their stores reload without
    /// an id filter, ISSUE-254); any unknown zone posts nothing. Static
    /// so the extraction seam is assertable without a live engine.
    nonisolated static func postLocalDataChange(zoneID: CKRecordZone.ID) {
        if let ledgerId = ledgerId(fromZoneName: zoneID.zoneName) {
            LocalDataChangeCenter.post(ledgerId: ledgerId)
            return
        }
        guard zoneID.zoneName == CloudSyncOutbox.profileZone else { return }
        LocalDataChangeCenter.post(ledgerId: CloudSyncOutbox.profileZone)
    }

    /// The type dispatch behind the tombstone gate.
    nonisolated private static func applyByType(_ record: CKRecord, db: Database) throws {
        switch record.recordType {
        case CloudSyncMapping.RecordType.ledger:
            if let row = CloudSyncMapping.decodeLedger(record) {
                try row.save(db)
                CloudSyncEngine.logLine("applied ledger record: \(row.id) name=\(row.name)")
            }
        case CloudSyncMapping.RecordType.ledgerMember:
            if let (row, avatarData) = CloudSyncMapping.decodeLedgerMember(record) {
                // The avatar bytes land BEFORE the row (the attachment
                // rule): bytes go under the referenced name best-effort —
                // a failed write keeps the row landing (the reference is
                // inert without its file: the display falls back to the
                // initial circle, and the bytes ride the next delivery of
                // this record). A cleared reference (nil avatar on the
                // record) removes the local file with it.
                if let avatarData, let fileName = row.avatar {
                    try? LocalAvatarStore().write(fileName: fileName, data: avatarData)
                } else if row.avatar == nil {
                    LocalAvatarStore().remove(fileName: LocalAvatarStore.fileName(memberRowId: row.id))
                }
                try row.save(db)
            }
        case CloudSyncMapping.RecordType.bookAccount:
            if let row = CloudSyncMapping.decodeBookAccount(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.journalEntry:
            if var row = CloudSyncMapping.decodeJournalEntry(record) {
                let wanted = row.entryNo
                do {
                    try row.save(db)
                } catch {
                    // The two devices count entryNos independently, so
                    // concurrent posts collide on UNIQUE(ledger_id, entry_no)
                    // with DIFFERENT recordNames (the by-id upsert is still
                    // an insert here). entry_no is display ordering only —
                    // remap the fetched entry past the ledger's real max
                    // and keep both entries.
                    let localMax = (try? Int.fetchOne(
                        db,
                        sql: "SELECT COALESCE(MAX(entry_no), 0) FROM qianlai_journal_entry WHERE ledger_id = ?",
                        arguments: [row.ledgerId]
                    )) ?? 0
                    row.entryNo = (localMax ?? 0) + 1
                    Self.logLine(
                        "entry_no collision on apply: \(row.id) wanted \(wanted) → remapped \(row.entryNo)"
                    )
                    try row.save(db)
                }
                // Advance the ledger's monotonic counter: fetched entries
                // carry entryNos the local counter has never issued, and
                // the NEXT local post computes entryNo = lastEntryNo + 1 —
                // without this it collides on UNIQUE(ledger_id, entry_no)
                // (the observed mac 记一笔 crash after syncing).
                try db.execute(
                    sql: "UPDATE qianlai_ledger SET last_entry_no = MAX(last_entry_no, ?) WHERE id = ?",
                    arguments: [row.entryNo, row.ledgerId]
                )
                CloudSyncEngine.logLine(
                    "applied journal entry: \(row.id) entryNo=\(row.entryNo)"
                )
            }
        case CloudSyncMapping.RecordType.journalLine:
            if let row = CloudSyncMapping.decodeJournalLine(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.entryParticipant:
            if let row = CloudSyncMapping.decodeEntryParticipant(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.project:
            if let row = CloudSyncMapping.decodeProject(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.projectMember:
            if let row = CloudSyncMapping.decodeProjectMember(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.budgetYear:
            if let row = CloudSyncMapping.decodeBudgetYear(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.budgetMonthOverride:
            if let row = CloudSyncMapping.decodeBudgetMonthOverride(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.categoryBudgetYear:
            if let row = CloudSyncMapping.decodeCategoryBudget(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.userPreference:
            if let row = CloudSyncMapping.decodeUserPreference(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.realAccount:
            if let row = CloudSyncMapping.decodeRealAccount(record) { try row.save(db) }
        case CloudSyncMapping.RecordType.attachment:
            guard let row = CloudSyncMapping.decodeAttachment(record) else { return }
            // The bytes: write the fetched asset into the attachments
            // directory before the row lands. The row ALWAYS lands (a
            // missing or failing asset write is NOT a storage failure —
            // the bytes come with the next delivery of this record) —
            // but the landed flag is decided HERE, by the local bytes
            // state, not by the wire's pendingSync (the SENDER's upload
            // state): bytes persisted ⇒ clean; any failure to persist
            // them (no asset on this delivery, read/directory/write
            // error) ⇒ the row keeps `pending_sync = 1` so the
            // diagnostics surfaces see a pending photo instead of the
            // failure being swallowed (D-141-2).
            var landed = row
            let directory = try? LocalAttachmentStore.directory()
            let target = directory.map { $0.appendingPathComponent(row.filePath) }
            if let target, FileManager.default.fileExists(atPath: target.path) {
                // Bytes already local (the echo / redelivery shape) —
                // the row lands clean without another write.
                landed.pendingSync = false
            } else if let asset = record["file"] as? CKAsset,
                      let source = asset.fileURL, let target {
                do {
                    let data = try Data(contentsOf: source)
                    try data.write(to: target, options: .atomic)
                    landed.pendingSync = false
                } catch {
                    landed.pendingSync = true
                    Self.logLine(
                        "attachment bytes write FAILED: \(row.id) → \(row.filePath): \(error) — row kept pending_sync"
                    )
                }
            } else {
                // No asset (or no attachments directory) on this delivery.
                landed.pendingSync = true
                Self.logLine(
                    "attachment record without bytes (asset/directory missing): \(row.id) → \(row.filePath) — row kept pending_sync"
                )
            }
            try landed.save(db)
        default:
            break
        }
    }

    /// Deletes rows by record name (fetched deletions, including a
    /// cascade's remote echo). Internal so the tests drive the same
    /// deletion propagation the fetched-changes handler runs.
    nonisolated static func applyDeletion(recordID: CKRecord.ID, db: Database) {
        let recordName = recordID.recordName
        _ = try? LocalLedgerRow.deleteOne(db, key: recordName)
        _ = try? LocalLedgerMemberRow.deleteOne(db, key: recordName)
        _ = try? LocalBookAccountRow.deleteOne(db, key: recordName)
        _ = try? LocalJournalEntryRow.deleteOne(db, key: recordName)
        _ = try? LocalJournalLineRow.deleteOne(db, key: recordName)
        _ = try? LocalEntryParticipantRow.deleteOne(db, key: recordName)
        _ = try? LocalProjectRow.deleteOne(db, key: recordName)
        _ = try? LocalProjectMemberRow.deleteOne(db, key: recordName)
        _ = try? LocalBudgetYearRow.deleteOne(db, key: recordName)
        _ = try? LocalBudgetMonthOverrideRow.deleteOne(db, key: recordName)
        _ = try? LocalCategoryBudgetRow.deleteOne(db, key: recordName)
        _ = try? LocalPreferenceRow.deleteOne(db, key: recordName)
        _ = try? LocalRealAccountRow.deleteOne(db, key: recordName)
        _ = try? LocalAttachmentRow.deleteOne(db, key: recordName)
    }

    // MARK: - Shared landing path (the engine's fetched events AND the
    // macOS DatabaseChangeProbe's own-token fetches — ISSUE-224)

    /// Applies one fetched record-zone batch and posts its UI
    /// notification — the ONE landing path for every fetch delivery,
    /// engine event or probe. Extraction of the former
    /// `fetchedRecordZoneChanges` handler body (behavior-preserving —
    /// the existing `CloudSyncTests` are the regression gate):
    /// tombstone gate, parents-before-children multi-round retry, the
    /// sweep observe gate, the change-tag registry archive, the
    /// delete propagation, the exactly-once per-batch notification
    /// (《本地账本同步一致性》's passive-batch invariant, delete-only
    /// batches included), and the registry/widget refresh.
    func applyFetchedRecordBatch(
        modifications: [CKRecord],
        deletions: [CKRecord.ID]
    ) async {
        guard let database else { return }
        do {
            try await database.writer.write { db in
                // The tombstone set rides the batch: a replayed
                // record of a deleted ledger (and its direct
                // children) must not resurrect — the zone deletion
                // may still be in flight while the fetch runs.
                let tombstones = try SyncTombstone.allIds(db)
                if !tombstones.isEmpty {
                    Self.logLine("tombstones active: \(tombstones.count)")
                }
                // Parents-before-children ordering + multi-round
                // retry: CloudKit does NOT order modifications
                // parent-first, and the local store's FK
                // constraints reject a child whose parent row
                // hasn't landed yet (the observed 账本同步了但条目
                // 没有的 cause — a swallowed FK error lost the
                // record for good, since the engine considers the
                // batch delivered). Each round applies what it
                // can; parents landing let their children through
                // on the next round.
                let ordered = modifications
                    .sorted { a, b in
                        let aIndex = Self.applyOrder.firstIndex(of: a.recordType) ?? Self.applyOrder.count
                        let bIndex = Self.applyOrder.firstIndex(of: b.recordType) ?? Self.applyOrder.count
                        if aIndex != bIndex { return aIndex < bIndex }
                        return a.recordID.recordName < b.recordID.recordName
                    }
                var remaining = ordered
                var rounds = 0
                var lastErrors: [String: Error] = [:]
                while !remaining.isEmpty, rounds < 5 {
                    rounds += 1
                    var failed: [CKRecord] = []
                    for record in remaining {
                        do {
                            // The ghost sweep's collection arm
                            // (ISSUE-167): while armed, a child
                            // record of a judged entry is OBSERVED
                            // into the inventory and skipped — the
                            // re-fetch must not resurrect the very
                            // orphans the sweep is about to delete
                            // (the sender never receives an echo of
                            // its own deletions, so an applied
                            // orphan would sit in the local store
                            // forever). Everything else applies
                            // normally.
                            if sweep.observeAndSkipIfJudged(record) {
                                Self.logLine(
                                    "sweep: observed (apply skipped) \(record.recordType)/\(record.recordID.recordName)"
                                )
                                continue
                            }
                            try Self.applyRecord(record, db: db, tombstones: tombstones)
                            // Registry (v6): archive the server's
                            // copy — its change tag is what makes
                            // the provider send future edits of
                            // this record update-shaped (a tagless
                            // send of an existing recordName is
                            // rejected `serverRecordChanged` with
                            // no mergeable copy, and the edit
                            // silently died — the 分类名不同步
                            // root cause). The in-memory cache
                            // rides along for this session.
                            if let archive = LocalSyncedRecordRow.archive(record) {
                                serverRecords.set(record)
                                try SyncedRecord.mark(
                                    recordName: record.recordID.recordName,
                                    recordType: record.recordType,
                                    serverRecord: archive,
                                    db: db
                                )
                            }
                        } catch {
                            failed.append(record)
                            lastErrors[record.recordID.recordName] = error
                        }
                    }
                    let progressed = failed.count < remaining.count
                    remaining = failed
                    if rounds > 1, !progressed { break }
                }
                if !remaining.isEmpty {
                    Self.logLine(
                        "fetch apply: \(remaining.count) records still failing after \(rounds) rounds [types: \(remaining.map(\.recordType).joined(separator: ","))]"
                    )
                    for record in remaining {
                        let error = lastErrors[record.recordID.recordName]
                            .map { String(describing: $0) } ?? "unknown"
                        Self.logLine(
                            "fetch apply failure: \(record.recordType)/\(record.recordID.recordName): \(error)"
                        )
                    }
                }
                for deletion in deletions {
                    Self.applyDeletion(recordID: deletion, db: db)
                }
            }
            let ledgerCount = (try? await LocalStoreGateway.shared.ledgerRepository?.ledgerIds()) ?? nil
            Self.logLine("applied fetched batch: ledgers now \(ledgerCount?.count ?? -1)")
            // 无感拉取的 UI 侧：one post per batch — mounted stores
            // for this ledger re-read and update live, and the profile
            // zone's consumers (real accounts, preferences) reload on
            // the profile constant (ISSUE-254). The batch's
            // zone is read off the batch's own records (CKSyncEngine
            // delivers this event per zone, and the probe fetches one
            // zone at a time, so modifications and deletions always
            // share it) — a delete-only batch notifies too (ISSUE-173).
            if let batchZoneID = modifications.first?.recordID.zoneID
                ?? deletions.first?.zoneID {
                Self.postLocalDataChange(zoneID: batchZoneID)
            }
            // Another device may have created a ledger (its ledger
            // record just landed) — refresh the routing registry
            // and the widget mirror so the switcher sees it.
            await LocalStoreGateway.shared.refreshRegistry()
            WidgetSyncReloadHook.reload()
        } catch {
            status.update(.error, message: error.localizedDescription)
        }
    }

    /// Applies zone-level deletions (tombstone + FK-cascading ledger
    /// wipe, registry/widget refresh, one notification) — the ONE
    /// path for every zone-deletion delivery, engine event or probe
    /// (ISSUE-224). Extraction of the former `fetchedDatabaseChanges`
    /// deletion block (behavior-preserving).
    func applyZoneDeletions(_ zoneIDs: [CKRecordZone.ID]) async {
        guard let database, !zoneIDs.isEmpty else { return }
        do {
            try await database.writer.write { db in
                for zoneID in zoneIDs {
                    guard let ledgerId = Self.ledgerId(fromZoneName: zoneID.zoneName) else {
                        continue
                    }
                    // Tombstone first — a replayed ledger record
                    // from this zone must not resurrect.
                    try SyncTombstone.record(ledgerId: ledgerId).insert(db)
                    // The ledger row's FK cascade wipes members,
                    // accounts, entries, lines, participants,
                    // projects, and budgets with it.
                    _ = try LocalLedgerRow.deleteOne(db, key: ledgerId)
                }
            }
            Self.logLine("applied zone deletions: \(zoneIDs.count)")
            await LocalStoreGateway.shared.refreshRegistry()
            WidgetSyncReloadHook.reload()
            LocalDataChangeCenter.post(ledgerId: Self.ledgerId(fromZoneName: zoneIDs[0].zoneName) ?? "")
        } catch {
            status.update(.error, message: error.localizedDescription)
        }
    }
}

/// A tiny Sendable locked dictionary for the provider's type map.
nonisolated final class LockedDictionary<Key: Hashable, Value>: Sendable {
    private let lock = NSLock()
    private var storage: [Key: Value] = [:]

    func set(_ key: Key, _ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
    }

    func get(_ key: Key) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }
}

/// The ghost sweep's armed state (`CloudSyncEngine.sweep`): written by
/// the main actor (arm/disarm) and read+mutated from the fetched-apply's
/// database lane (the per-record observe gate) — locked like the
/// server-record cache.
nonisolated final class GhostSweepState: Sendable {
    private let lock = NSLock()
    private var armed = false
    private var entries: Set<String> = []
    private var snapshot: [String: Set<String>] = [:]
    private var inventory: Set<CloudSyncEngine.SweepObservedChild> = []

    var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return armed
    }

    /// Arms the sweep: from here on the fetched-apply observes (never
    /// applies) the judged entries' child records.
    func arm(entries: Set<String>, snapshot: [String: Set<String>]) {
        lock.lock()
        defer { lock.unlock() }
        self.armed = true
        self.entries = entries
        self.snapshot = snapshot
        self.inventory = []
    }

    /// Disarms and hands back the whole batch for the finalize.
    func disarm() -> (
        entries: Set<String>,
        snapshot: [String: Set<String>],
        inventory: Set<CloudSyncEngine.SweepObservedChild>
    ) {
        lock.lock()
        defer { lock.unlock() }
        armed = false
        let result = (entries, snapshot, inventory)
        entries = []
        snapshot = [:]
        inventory = []
        return result
    }

    /// The fetched-apply's per-record gate: when armed and the record is
    /// a child of a judged entry, collect it and tell the caller to SKIP
    /// the apply — the re-fetch must not resurrect the orphans this sweep
    /// is judging (the sender gets no echo of its own deletions, so an
    /// applied orphan would sit in the local store forever). Returns
    /// false = apply normally.
    func observeAndSkipIfJudged(_ record: CKRecord) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard armed else { return false }
        guard let child = CloudSyncEngine.sweepObservedChild(from: record) else { return false }
        guard entries.contains(child.entryId) else { return false }
        inventory.insert(child)
        return true
    }
}

/// Thread-safe cache of the server's copies of records that failed an
/// insert-shaped save (see `CloudSyncEngine.serverRecords`).
nonisolated final class LockedServerRecordCache: Sendable {
    private let lock = NSLock()
    private var storage: [String: CKRecord] = [:]

    func set(_ record: CKRecord) {
        lock.lock()
        defer { lock.unlock() }
        storage[record.recordID.recordName] = record
    }

    func get(_ recordName: String) -> CKRecord? {
        lock.lock()
        defer { lock.unlock() }
        return storage[recordName]
    }

    func remove(_ recordName: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: recordName)
    }
}

// MARK: - CKSyncEngineDelegate

extension CloudSyncEngine: CKSyncEngineDelegate {
    /// The engine's event pump: state persists, status surfaces, fetched
    /// changes apply, sent changes clean up. Every branch ends with a
    /// `tick()` — write hooks land while sends run.
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        Self.logLine("event: \(String(describing: type(of: event)))")
        switch event {
        case .stateUpdate(let event):
            // R1's whole point: the engine hands us its serialized state —
            // persist it atomically, touch nothing else about it.
            persistState(event.stateSerialization)

        case .accountChange(let event):
            Self.logLine("accountChange: \(String(describing: event.changeType))")
            switch event.changeType {
            case .signIn, .switchAccounts:
                // 重登录 → 自动续传: a fresh account gets the full enqueue
                // (the engine's state was persisted under the previous
                // account — the resend is idempotent overwrites).
                await fullEnqueueAtLaunch()
                status.update(.idle)
            case .signOut:
                // 登出 iCloud → 停同步保留本地数据.
                status.update(.icloudUnavailable)
            }

        case .willFetchChanges, .willSendChanges, .willFetchRecordZoneChanges:
            status.update(.syncing)

        case .didFetchChanges:
            status.update(.idle)
            // The ghost sweep's finalize rides the pass boundary: the
            // initial zero-token fetch of the fresh engine has now
            // delivered every zone's content.
            if sweep.isArmed {
                await finishSweep()
            }

        case .didSendChanges, .didFetchRecordZoneChanges:
            status.update(.idle)

        case .fetchedRecordZoneChanges(let event):
            Self.logLine(
                "fetched: \(event.modifications.count) modifications, \(event.deletions.count) deletions [types: \(event.modifications.map(\.record.recordType).joined(separator: ","))]"
            )
            await applyFetchedRecordBatch(
                modifications: event.modifications.map(\.record),
                deletions: event.deletions.map(\.recordID)
            )

        case .sentRecordZoneChanges(let event):
            // Receipts that made it to the server clear their pending flag
            // (Q2② — the 空间不足 surface counts the rest) AND freshen the
            // change-tag registry: each saved record comes back carrying
            // its NEW server tag, and the row's next edit must go out
            // update-shaped against that tag (v6).
            let savedIds = Set(event.savedRecords.map(\.recordID.recordName))
            if let database, !event.savedRecords.isEmpty {
                try? await database.writer.write { db in
                    for record in event.savedRecords {
                        // Freshen the registry with the post-save server
                        // copy (new change tag inside) so the row's next
                        // edit goes out update-shaped — even after a
                        // relaunch (v6).
                        if let archive = LocalSyncedRecordRow.archive(record) {
                            serverRecords.set(record)
                            try SyncedRecord.markSent(
                                recordName: record.recordID.recordName,
                                recordType: record.recordType,
                                serverRecord: archive,
                                db: db
                            )
                        }
                    }
                }
            }
            let quota = event.failedRecordSaves.contains {
                ($0.error as? CKError)?.code == .quotaExceeded
            }
            if !event.failedRecordSaves.isEmpty {
                for failure in event.failedRecordSaves {
                    Self.logLine(
                        "send failed: \(failure.record.recordType)/\(failure.record.recordID.recordName): \(String(describing: failure.error))"
                    )
                }
            }
            // serverRecordChanged classification (v6): a tag-bearing send
            // rejected with a mergeable server copy is a TRUE concurrent
            // conflict — cache the server copy (the provider overwrites
            // its fields with the local ones and the copy's tag sends the
            // retry as a proper update; the Apple sample's pattern). A
            // rejection with NO copy is the tagless/insert-shaped shape —
            // the record exists but this device never learned its tag:
            // mark known, drop the pending save, and let the fetch
            // deliver the server version + tag (local and cloud converge
            // through fetch).
            var alreadyOnServer: [String] = []
            var conflictRetries: [String] = []
            var zoneSaveRetry: [(zone: CKRecordZone.ID, record: CKRecord.ID)] = []
            for failure in event.failedRecordSaves {
                switch failure.error.code {
                case .serverRecordChanged:
                    let serverRecord = failure.error.userInfo[
                        CKRecordChangedErrorServerRecordKey
                    ] as? CKRecord
                    if let server = serverRecord {
                        serverRecords.set(server)
                        syncEngine.state.add(pendingRecordZoneChanges: [
                            .saveRecord(failure.record.recordID)
                        ])
                        conflictRetries.append(failure.record.recordID.recordName)
                    } else {
                        alreadyOnServer.append(failure.record.recordID.recordName)
                    }
                case .zoneNotFound:
                    zoneSaveRetry.append(
                        (failure.record.recordID.zoneID, failure.record.recordID)
                    )
                case .unknownItem:
                    // The cached server copy is stale; the local row is
                    // the survivor — drop the cache and retry as a fresh
                    // insert.
                    serverRecords.remove(failure.record.recordID.recordName)
                    syncEngine.state.add(pendingRecordZoneChanges: [
                        .saveRecord(failure.record.recordID)
                    ])
                default:
                    Self.logLine(
                        "send failed unhandled: \(failure.record.recordType)/\(failure.record.recordID.recordName): \(String(describing: failure.error))"
                    )
                }
            }
            if !zoneSaveRetry.isEmpty {
                syncEngine.state.add(pendingDatabaseChanges: zoneSaveRetry.map {
                    .saveZone(CKRecordZone(zoneID: $0.zone))
                })
                syncEngine.state.add(pendingRecordZoneChanges: zoneSaveRetry.map {
                    .saveRecord($0.record)
                })
                Self.logLine("zone-retry: \(zoneSaveRetry.count) records re-scheduled after zone save")
            }
            if !conflictRetries.isEmpty {
                Self.logLine(
                    "conflict: \(conflictRetries.count) records rejected with a server copy — local fields re-sent as updates over the server's tag"
                )
            }
            if !alreadyOnServer.isEmpty {
                Self.logLine(
                    "\(alreadyOnServer.count) records already on server (no mergeable copy) — marked known, deferring to fetch for the tag + server version"
                )
                if let database {
                    try? await database.writer.write { db in
                        for name in alreadyOnServer {
                            try SyncedRecord.ensure(recordName: name, db: db)
                        }
                    }
                }
                // Pending-save removals need the record's zone; the in-memory
                // type map normally has it (any enqueue in this session
                // backfills). A miss must NOT fabricate an "unknown" zone —
                // removing a pending save keyed to the wrong zone silently
                // no-ops and the record re-sends forever. Skip the removal
                // instead; the fetch nudge below still converges the row.
                var removals: [CKSyncEngine.PendingRecordZoneChange] = []
                for name in alreadyOnServer {
                    guard let zoneName = recordTypeByRecordName.get(name)?.zoneName else {
                        Self.logLine(
                            "already-on-server: no zone known for \(name) — pending save left in place for the fetch to reconcile"
                        )
                        continue
                    }
                    removals.append(.saveRecord(
                        CloudSyncMapping.recordID(
                            name, zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
                        )
                    ))
                }
                syncEngine.state.remove(pendingRecordZoneChanges: removals)
                // Nudge a fetch now: the server versions of these records
                // (plus anything else new) should land in the local store
                // promptly instead of waiting for the next scheduled pass.
                // DETACHED on purpose — CKSyncEngine forbids awaiting calls
                // into it from within a delegate callback (fatal
                // "BUG IN CLIENT OF CLOUDKIT" otherwise); a detached task
                // is exactly what its error message prescribes.
                Task.detached { [weak syncEngine] in
                    try? await syncEngine?.fetchChanges()
                }
            }
            if quota {
                status.update(.quotaExceeded)
            }
            if !savedIds.isEmpty, let database {
                let marks = savedIds
                try? await database.writer.write { db in
                    for id in marks {
                        try? db.execute(
                            sql: "UPDATE qianlai_entry_attachment SET pending_sync = 0 WHERE id = ?",
                            arguments: [id]
                        )
                    }
                }
            }

        case .fetchedDatabaseChanges(let event):
            // Zone discovery (another device's new ledger zone) rides the
            // engine's automatic fetch — its records arrive through the
            // fetchedRecordZoneChanges event. Zone-level DELETIONS (AC7.1
            // 全端删除: another device removed the ledger and its zone)
            // must propagate to THIS device's local store — otherwise the
            // deleted ledger lingers here forever (the observed iOS删除
            // 账本macOS没同步).
            Self.logLine(
                "database changes: \(event.modifications.count) zone modifications [\(event.modifications.map(\.zoneID.zoneName).joined(separator: ","))], \(event.deletions.count) zone deletions [\(event.deletions.map(\.zoneID.zoneName).joined(separator: ","))]"
            )
            await applyZoneDeletions(event.deletions.map(\.zoneID))

        case .sentDatabaseChanges(let event):
            Self.logLine(
                "sent database changes: \(event.savedZones.count) saved, \(event.deletedZoneIDs.count) deleted"
            )
        }
        tick()
    }

    /// The engine's send-batch builder: resolve pending saves into records
    /// (a vanished row converts to a cloud delete), cap the batch.
    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = Array(syncEngine.state.pendingRecordZoneChanges.prefix(Self.batchSize))
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { recordID in
            await self.record(for: recordID)
        }
    }
}

/// WidgetKit reload without importing WidgetKit into the shared sources —
/// the same seam `WidgetSync` serves on the app side; the engine lives in
/// QianlaiShared, so the reload rides a closure the app installs.
@MainActor
enum WidgetSyncReloadHook {
    nonisolated(unsafe) static var reload: () -> Void = {}
}
