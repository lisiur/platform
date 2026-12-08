//
//  DatabaseChangeProbe.swift
//  Qianlai
//
//  The macOS passive-sync fallback probe (ISSUE-224).
//
//  CKSyncEngine's fetch is gated by an internal latch that only two
//  events set — a CloudKit push arriving, or the app-activation /
//  foreground notification (macOS: willBecomeActiveNotification). A
//  Mac app sitting frontmost receives neither, so a fetch around
//  `fetchChanges()` is a silent no-op (will/did within the same
//  millisecond, "no zone IDs needing to be fetched") — the mechanism
//  behind "iPhone writes, Mac only refreshes after switching apps".
//  A timer around `fetchChanges()` cannot fix this: the latch makes
//  every pull a no-op while the push is missing.
//
//  The probe bypasses the engine's gating entirely. Every
//  `probeInterval` seconds it asks the server "anything changed?" with
//  its OWN server change token (`databaseChanges`), then fetches the
//  changed zones' content (`recordZoneChanges`) and lands it through
//  the SAME shared apply path the engine's fetched events use —
//  tombstones, parents-first ordering, sweep observe gate, change-tag
//  registry, the exactly-once batch notification. The fetch trigger
//  set becomes three-legged: push (engine, near-real-time when it
//  arrives), activation (engine, armed by the cold-start activate in
//  the app delegate), and this probe (the 15 s floor that ignores both
//  the push channel and the activation).
//
//  State discipline (R1): every token here is in-memory, re-seeded per
//  launch (and per `resetSyncState`, which stops the probe). Nothing
//  is persisted — the engine's own state serialization stays the only
//  sync state store. The probe's token space is independent of the
//  engine's; duplicate deliveries (probe + engine both fetching a
//  zone) are idempotent by the landing path's recordName upserts, and
//  attachment bytes already on disk are not rewritten.
//
//  Cold-start seam: the seeding pass records the zone inventory and
//  the current server token but pulls NO content — the cold-start data
//  is the engine activation fetch's job (W1). Changes landing between
//  that fetch and this probe's seed are re-delivered on the zone's
//  next change (or by the engine's own latched fetch); the probe's
//  incremental fetches start from the seed token.
//

import CloudKit
import Foundation

/// The macOS passive-change probe: one lightweight database diff every
/// `probeInterval` seconds, landed through the engine's shared apply
/// path (ISSUE-224). The seams (interval, gate matrix, work-order
/// derivation) are platform-neutral pure functions so the L1 suite
/// runs on both platforms; the runtime half — the loop, the CloudKit
/// round trips, the engine wiring — is macOS-only, and iOS never
/// constructs the probe (its push channel works; zero behavior change).
@MainActor
final class DatabaseChangeProbe {
    /// The tick cadence: ≤ 30 s so the manual-side AC ("iPhone writes
    /// → Mac shows it within 30 s") holds on the probe alone — one
    /// full interval is the worst-case passive latency.
    nonisolated static let probeInterval: TimeInterval = 15

    // MARK: - Seams (nonisolated pure functions — the L1 suite drives
    // these directly, no engine, no CloudKit, either platform)

    /// The tick gate (L1): probe only when the engine is up with its
    /// database, nothing of ours is in flight, no manual pass is
    /// running, the ghost sweep isn't armed (its re-fetch owns the
    /// store while armed), and iCloud isn't marked unavailable.
    nonisolated static func shouldProbeNow(
        engineActive: Bool,
        probeInFlight: Bool,
        manualPassRunning: Bool,
        sweepArmed: Bool,
        icloudUnavailable: Bool
    ) -> Bool {
        engineActive
            && !probeInFlight
            && !manualPassRunning
            && !sweepArmed
            && !icloudUnavailable
    }

    /// Renders a skipped tick's reasons in the gate-input order — the
    /// `probe: tick skipped (…)` log line's payload.
    nonisolated static func skipReason(
        engineActive: Bool,
        probeInFlight: Bool,
        manualPassRunning: Bool,
        sweepArmed: Bool,
        icloudUnavailable: Bool
    ) -> String {
        var reasons: [String] = []
        if !engineActive { reasons.append("engine inactive") }
        if probeInFlight { reasons.append("probe in flight") }
        if manualPassRunning { reasons.append("manual pass running") }
        if sweepArmed { reasons.append("sweep armed") }
        if icloudUnavailable { reasons.append("icloud unavailable") }
        return reasons.joined(separator: ", ")
    }

    /// One pass's work order (L1). Derivation rules:
    /// - not seeded this launch → `.seed` (inventory + token, no
    ///   content — the cold-start data rides the engine's W1 fetch);
    /// - zone deletions gate BEFORE any apply (the tombstone-first
    ///   ordering keeps a replayed record of a deleted ledger from
    ///   resurrecting), so a mixed diff derives `.applyZoneDeletions`
    ///   first and the executor's next derivation picks up the
    ///   modified zones;
    /// - modified zones (new zones included — their first probe fetch
    ///   is a full zone pull) → `.fetchZones`;
    /// - nothing pending → `.idle`.
    nonisolated enum Plan: Equatable {
        /// Not seeded this launch: one lightweight `databaseChanges(nil)`
        /// pass into memory only.
        case seed
        /// Apply the deleted zones' cascade (tombstone + ledger wipe)
        /// through the engine's shared zone-deletion path.
        case applyZoneDeletions([CKRecordZone.ID])
        /// Fetch these zones' content through the shared record-batch
        /// apply path.
        case fetchZones([CKRecordZone.ID])
        /// Nothing to do.
        case idle
    }

    /// The work-order derivation (L1): pure, total, no I/O.
    nonisolated static func probePlan(
        seeded: Bool,
        modifiedZoneIDs: [CKRecordZone.ID],
        deletedZoneIDs: [CKRecordZone.ID]
    ) -> Plan {
        guard seeded else { return .seed }
        if !deletedZoneIDs.isEmpty {
            return .applyZoneDeletions(deletedZoneIDs)
        }
        if !modifiedZoneIDs.isEmpty {
            return .fetchZones(modifiedZoneIDs)
        }
        return .idle
    }

    /// Ordered, de-duplicated queue merge: a zone pending from a
    /// failed fetch stays pending; the same zone reported again is not
    /// queued twice.
    nonisolated static func mergedQueue(
        _ existing: [CKRecordZone.ID], _ incoming: [CKRecordZone.ID]
    ) -> [CKRecordZone.ID] {
        var seen = Set(existing)
        var merged = existing
        for id in incoming where !seen.contains(id) {
            seen.insert(id)
            merged.append(id)
        }
        return merged
    }

    /// One page of the probe's server diff, normalized to an owned
    /// value type. The SDK's `DatabaseChange.Modification` / `.Deletion`
    /// have no public initializers and `CKServerChangeToken` is opaque
    /// and unconstructible, so the seam carries each page as plain
    /// values with the token generic — tests script pages with a
    /// `String` token; production threads `CKServerChangeToken` through.
    nonisolated struct DiffPage<Token: Sendable>: Sendable {
        let modifiedZoneIDs: [CKRecordZone.ID]
        let deletedZoneIDs: [CKRecordZone.ID]
        let changeToken: Token
        let moreComing: Bool
    }

    /// The pagination fold (L1, ISSUE-236): drives `fetchPage` page by
    /// page — the seed token first, then each page's change token while
    /// `moreComing` — folding every page's zones into the pending
    /// queues, all in local values. The returned tuple is the ONLY
    /// thing the caller commits: any page failure throws past this
    /// function with no return value, so a partially-applied diff is
    /// structurally inexpressible — the change token cannot advance
    /// past pages whose diff was dropped. Success matches the old
    /// single-shot merge exactly: pages fold in order (existing… →
    /// page-1-new… → page-2-new…) with duplicates de-duped by
    /// `mergedQueue`, the raw per-round lists concatenate (the log
    /// counts via `Set`; the deleted-zone token cleanup tolerates
    /// repeats), and the returned token is the LAST page's.
    nonisolated static func foldDiffPages<Token: Sendable>(
        since seedToken: Token?,
        pendingModified: [CKRecordZone.ID],
        pendingDeleted: [CKRecordZone.ID],
        fetchPage: (Token?) async throws -> DiffPage<Token>
    ) async throws -> (
        changeToken: Token,
        modifiedZoneIDs: [CKRecordZone.ID],
        deletedZoneIDs: [CKRecordZone.ID],
        pendingModified: [CKRecordZone.ID],
        pendingDeleted: [CKRecordZone.ID]
    ) {
        var rawModified: [CKRecordZone.ID] = []
        var rawDeleted: [CKRecordZone.ID] = []
        var mergedModified = pendingModified
        var mergedDeleted = pendingDeleted

        func consume(_ page: DiffPage<Token>) {
            rawModified += page.modifiedZoneIDs
            rawDeleted += page.deletedZoneIDs
            mergedModified = mergedQueue(mergedModified, page.modifiedZoneIDs)
            mergedDeleted = mergedQueue(mergedDeleted, page.deletedZoneIDs)
        }

        var page = try await fetchPage(seedToken)
        consume(page)
        while page.moreComing {
            page = try await fetchPage(page.changeToken)
            consume(page)
        }

        return (
            changeToken: page.changeToken,
            modifiedZoneIDs: rawModified,
            deletedZoneIDs: rawDeleted,
            pendingModified: mergedModified,
            pendingDeleted: mergedDeleted
        )
    }

#if os(macOS)
    // MARK: - Runtime half (macOS only; assembled by the engine)

    private weak var engine: CloudSyncEngine?
    /// The loop task `start()` spawned; nil when not running.
    private var loopTask: Task<Void, Never>?
    /// Re-entrancy guard: one pass at a time (a timer tick firing
    /// while a pass is suspended on CloudKit awaits skips).
    private var inFlight = false
    /// Seeded this launch (or this engine activation)? The seed is
    /// the probe's only "where do my tokens start" event; resetSyncState
    /// stops the probe, and the next activation re-seeds.
    private var seeded = false
    /// The probe's own server change token (memory-only, R1).
    private var serverChangeToken: CKServerChangeToken?
    /// Per-zone change tokens from the probe's own fetches (memory-
    /// only): a zone's first probe fetch is a full pull (nil token),
    /// later fetches are incremental.
    private var zoneTokens: [CKRecordZone.ID: CKServerChangeToken] = [:]
    /// Zones with reported-but-unapplied content changes (the diff's
    /// residue after a failed fetch — retried next tick).
    private var pendingModified: [CKRecordZone.ID] = []
    /// Zones reported deleted (applied before any fetch, the plan's
    /// precedence rule).
    private var pendingDeleted: [CKRecordZone.ID] = []

    init(engine: CloudSyncEngine) {
        self.engine = engine
    }

    /// Starts the tick loop: the first pass runs immediately (the
    /// seed lands within seconds of activation), then one pass per
    /// interval (+5 s tolerance so the system can coalesce wakeups).
    func start() {
        guard loopTask == nil else { return }
        Self.logLine("probe: started (every \(Int(Self.probeInterval))s)")
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                do {
                    try await Task.sleep(
                        for: .seconds(Self.probeInterval),
                        tolerance: .seconds(5)
                    )
                } catch {
                    break // cancelled — engine reset or teardown
                }
            }
        }
    }

    /// Stops the loop (engine reset). All state dies with the probe
    /// instance; the next activation constructs a fresh one and re-seeds.
    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    /// One timer tick: gate, seed-or-diff, work the plan.
    func tick() async {
        guard let engine else { return }
        let inputs = engine.probeGateInputs
        let allowed = Self.shouldProbeNow(
            engineActive: inputs.engineActive,
            probeInFlight: inFlight,
            manualPassRunning: inputs.manualPassRunning,
            sweepArmed: inputs.sweepArmed,
            icloudUnavailable: inputs.icloudUnavailable
        )
        guard allowed else {
            let reason = Self.skipReason(
                engineActive: inputs.engineActive,
                probeInFlight: inFlight,
                manualPassRunning: inputs.manualPassRunning,
                sweepArmed: inputs.sweepArmed,
                icloudUnavailable: inputs.icloudUnavailable
            )
            Self.logLine("probe: tick skipped (\(reason))")
            return
        }
        await runPass(engine: engine)
    }

    /// One manual pass (the diagnostics surface's syncNow): bypasses
    /// the tick gate but keeps the in-flight and sweep guards — a
    /// manual pass must not interleave with a timer pass or with the
    /// sweep's re-fetch.
    func manualPass() async {
        guard let engine, !inFlight, !engine.probeGateInputs.sweepArmed else { return }
        await runPass(engine: engine)
    }

    /// The pass body behind both entries: seed on the first run, then
    /// diff the server with the probe's own token, then work the plan
    /// (bounded — a pass applies deletions and fetches at most a
    /// couple of derivations; leftovers wait for the next tick).
    private func runPass(engine: CloudSyncEngine) async {
        guard let database = engine.syncDatabase else { return }
        inFlight = true
        defer { inFlight = false }
        if !seeded {
            await seed(database)
            return
        }
        do {
            try await diffIntoPending(database)
        } catch {
            Self.logLine("probe: failed: \(error.localizedDescription)")
            // The probe's server token was NOT advanced — including on a
            // multi-page diff (the fold commits only after every page
            // succeeded) — so the next tick re-pulls the same diff from
            // the old token.
            return
        }
        for _ in 0..<3 {
            let plan = Self.probePlan(
                seeded: seeded,
                modifiedZoneIDs: pendingModified,
                deletedZoneIDs: pendingDeleted
            )
            switch plan {
            case .seed:
                return // unreachable post-seed; kept for exhaustiveness
            case .applyZoneDeletions(let zoneIDs):
                pendingDeleted = []
                await engine.applyZoneDeletions(zoneIDs)
            case .fetchZones(let zoneIDs):
                pendingModified = []
                await fetchZones(zoneIDs, database: database, engine: engine)
            case .idle:
                return
            }
        }
    }

    /// The seeding pass (per launch / per activation): one
    /// `databaseChanges(nil)` — the response's zone inventory and
    /// current token go to memory; its diff lists are dropped on
    /// purpose (no content pull — cold-start data rides the engine's
    /// W1 activation fetch, see the file header's seam note).
    private func seed(_ database: CKDatabase) async {
        do {
            let output = try await database.databaseChanges(since: nil)
            serverChangeToken = output.changeToken
            let zoneCount = Set(output.modifications.map(\.zoneID))
                .union(output.deletions.map(\.zoneID)).count
            seeded = true
            Self.logLine("probe: seeded (\(zoneCount) zones)")
        } catch {
            Self.logLine("probe: failed: \(error.localizedDescription)")
            // Stay unseeded; the next tick retries the seed.
        }
    }

    /// The diff pass: `databaseChanges` with the probe's own token —
    /// the fetch trigger that never consults the engine's latch.
    /// Changed zones (including brand-new ones) queue for content
    /// fetches; deleted zones queue for the cascade. The token
    /// advances only after the WHOLE diff — every page — is consumed
    /// successfully (CloudKit won't re-deliver it); any page failure
    /// throws before the commit block, so the token stays on the seed
    /// and the next tick re-pulls the same diff from the old token
    /// (ISSUE-236: a mid-pagination failure loses no diff). Content
    /// fetch failures (later, per zone) re-queue their zones instead.
    private func diffIntoPending(_ database: CKDatabase) async throws {
        guard let token = serverChangeToken else { return }
        let result = try await Self.foldDiffPages(
            since: token,
            pendingModified: pendingModified,
            pendingDeleted: pendingDeleted,
            fetchPage: { since in
                let output = try await database.databaseChanges(since: since)
                return DiffPage(
                    modifiedZoneIDs: output.modifications.map(\.zoneID),
                    deletedZoneIDs: output.deletions.map(\.zoneID),
                    changeToken: output.changeToken,
                    moreComing: output.moreComing
                )
            }
        )
        // The commit block — reached only after the fold returned, so a
        // mid-pagination failure above cannot leave any state partially
        // applied: token, queues, and the deleted-zone token cleanup
        // land together or not at all.
        serverChangeToken = result.changeToken
        pendingModified = result.pendingModified
        pendingDeleted = result.pendingDeleted
        for zoneID in result.deletedZoneIDs {
            zoneTokens.removeValue(forKey: zoneID)
        }
        if !result.modifiedZoneIDs.isEmpty || !result.deletedZoneIDs.isEmpty {
            Self.logLine(
                "probe: database changes detected (\(Set(result.modifiedZoneIDs).count) zones)"
            )
        }
    }

    /// Fetches the queued zones' content, one zone at a time, landing
    /// each zone through the shared record-batch apply. A failed zone
    /// keeps its OLD probe token (the fetch's local accumulations are
    /// discarded) and re-queues for the next tick — a re-pull from the
    /// old token re-delivers the same records, which the landing path
    /// applies idempotently.
    private func fetchZones(
        _ zoneIDs: [CKRecordZone.ID], database: CKDatabase, engine: CloudSyncEngine
    ) async {
        for zoneID in zoneIDs {
            await fetchZone(zoneID, database: database, engine: engine)
        }
    }

    private func fetchZone(
        _ zoneID: CKRecordZone.ID, database: CKDatabase, engine: CloudSyncEngine
    ) async {
        do {
            var modifications: [CKRecord] = []
            var deletions: [CKRecord.ID] = []
            var token = zoneTokens[zoneID]
            var moreComing = true
            while moreComing {
                let output = try await database.recordZoneChanges(
                    inZoneWith: zoneID, since: token
                )
                for (_, result) in output.modificationResultsByID {
                    if case .success(let modification) = result {
                        modifications.append(modification.record)
                    }
                }
                deletions += output.deletions.map(\.recordID)
                token = output.changeToken
                moreComing = output.moreComing
            }
            zoneTokens[zoneID] = token
            Self.logLine(
                "probe: fetched zone \(zoneID.zoneName) (\(modifications.count) records)"
            )
            await engine.applyFetchedRecordBatch(
                modifications: modifications, deletions: deletions
            )
        } catch {
            Self.logLine("probe: failed: \(error.localizedDescription)")
            pendingModified = Self.mergedQueue(pendingModified, [zoneID])
        }
    }

    /// The `[cloudsync]` channel (the engine's logger, shared for the
    /// probe's lines so one Console filter shows the whole sync story).
    nonisolated static func logLine(_ message: String) {
        CloudSyncEngine.logLine(message)
    }
#endif
}
