//
//  DatabaseChangeProbeTests.swift
//  QianlaiTests
//
//  The macOS passive-sync probe's L1 seams (ISSUE-224): the tick-gate
//  matrix, the pass work-order derivation, the skip-reason rendering,
//  and the ≤ 30 s cadence bound the manual-side SLA derives. These are
//  研发侧 AC2's "兜底触发点有 seam 断言" — the probe's fetch trigger is
//  provably independent of the push channel and of app activation.
//  ISSUE-236 adds the pagination fold's commit discipline: a
//  mid-pagination failure throws with no result to commit, so no diff
//  is lost and the token never skips an unprocessed page. The runtime
//  half (CloudKit round trips + the shared landing path) is exercised
//  end-to-end by the manual-side double-device acceptance (parent AC);
//  the landing path's own contracts are the existing `CloudSyncTests`
//  seams, which must stay green through the extraction that made the
//  probe share them.
//

import CloudKit
import XCTest
@testable import Qianlai

final class DatabaseChangeProbeTests: XCTestCase {
    private let zoneA = CKRecordZone.ID(zoneName: "qianlai-ledger-a", ownerName: CKCurrentUserDefaultName)
    private let zoneB = CKRecordZone.ID(zoneName: "qianlai-ledger-b", ownerName: CKCurrentUserDefaultName)
    private let profileZone = CKRecordZone.ID(
        zoneName: "qianlai-local-profile", ownerName: CKCurrentUserDefaultName
    )

    // MARK: - Cadence (the 30 s SLA's derivation)

    /// One full interval is the worst-case passive latency on the
    /// probe alone — it must fit the manual-side AC's 30 seconds.
    func testProbeIntervalFitsThe30SecondSLA() {
        XCTAssertLessThanOrEqual(
            DatabaseChangeProbe.probeInterval, 30,
            "the probe cadence must keep worst-case passive latency inside the 30 s AC"
        )
        XCTAssertGreaterThan(DatabaseChangeProbe.probeInterval, 0)
    }

    // MARK: - Tick gate matrix (shouldProbeNow)

    private let clearInputs = (
        engineActive: true,
        probeInFlight: false,
        manualPassRunning: false,
        sweepArmed: false,
        icloudUnavailable: false
    )

    /// All-clear → probe. Each single gate violation alone → skip:
    /// the trigger must never run while the sweep owns the store, a
    /// pass is in flight, a manual pass runs, the engine is down, or
    /// iCloud is marked unavailable.
    func testProbeGatePassesOnlyWhenEverythingIsClear() {
        XCTAssertTrue(
            DatabaseChangeProbe.shouldProbeNow(
                engineActive: clearInputs.engineActive,
                probeInFlight: clearInputs.probeInFlight,
                manualPassRunning: clearInputs.manualPassRunning,
                sweepArmed: clearInputs.sweepArmed,
                icloudUnavailable: clearInputs.icloudUnavailable
            ),
            "the all-clear state must probe"
        )

        let violations: [(label: String, inputs: (engineActive: Bool, probeInFlight: Bool, manualPassRunning: Bool, sweepArmed: Bool, icloudUnavailable: Bool))] = [
            (
                "engine inactive",
                (engineActive: false, probeInFlight: false, manualPassRunning: false, sweepArmed: false, icloudUnavailable: false)
            ),
            (
                "probe in flight",
                (engineActive: true, probeInFlight: true, manualPassRunning: false, sweepArmed: false, icloudUnavailable: false)
            ),
            (
                "manual pass running",
                (engineActive: true, probeInFlight: false, manualPassRunning: true, sweepArmed: false, icloudUnavailable: false)
            ),
            (
                "sweep armed",
                (engineActive: true, probeInFlight: false, manualPassRunning: false, sweepArmed: true, icloudUnavailable: false)
            ),
            (
                "icloud unavailable",
                (engineActive: true, probeInFlight: false, manualPassRunning: false, sweepArmed: false, icloudUnavailable: true)
            ),
        ]
        for violation in violations {
            XCTAssertFalse(
                DatabaseChangeProbe.shouldProbeNow(
                    engineActive: violation.inputs.engineActive,
                    probeInFlight: violation.inputs.probeInFlight,
                    manualPassRunning: violation.inputs.manualPassRunning,
                    sweepArmed: violation.inputs.sweepArmed,
                    icloudUnavailable: violation.inputs.icloudUnavailable
                ),
                "a \(violation.label) gate must skip the tick"
            )
        }
    }

    /// Every gate failure names itself in the skip log line — the
    /// diagnostics triage reads it as "why didn't the probe run".
    func testSkipReasonNamesEveryViolatedGate() {
        XCTAssertEqual(
            DatabaseChangeProbe.skipReason(
                engineActive: clearInputs.engineActive,
                probeInFlight: clearInputs.probeInFlight,
                manualPassRunning: clearInputs.manualPassRunning,
                sweepArmed: clearInputs.sweepArmed,
                icloudUnavailable: clearInputs.icloudUnavailable
            ),
            "",
            "no violation, no reason"
        )
        XCTAssertEqual(
            DatabaseChangeProbe.skipReason(
                engineActive: false,
                probeInFlight: false,
                manualPassRunning: false,
                sweepArmed: false,
                icloudUnavailable: false
            ),
            "engine inactive"
        )
        let combined = DatabaseChangeProbe.skipReason(
            engineActive: false,
            probeInFlight: true,
            manualPassRunning: false,
            sweepArmed: true,
            icloudUnavailable: false
        )
        XCTAssertEqual(
            combined, "engine inactive, probe in flight, sweep armed",
            "multiple violations all list, in gate order"
        )
    }

    // MARK: - Work-order derivation (probePlan)

    /// Unseeded → `.seed` regardless of what a previous tick left
    /// pending: the token inventory is the probe's very first event.
    func testPlanDerivesSeedBeforeAnythingElse() {
        for (modified, deleted) in [([], []), ([zoneA], []), ([], [zoneA]), ([zoneA], [zoneB])] {
            XCTAssertEqual(
                DatabaseChangeProbe.probePlan(
                    seeded: false, modifiedZoneIDs: modified, deletedZoneIDs: deleted
                ),
                .seed,
                "unseeded always seeds first (modified: \(modified.count), deleted: \(deleted.count))"
            )
        }
    }

    /// Seeded + modified zones (brand-new zones included) → fetch their
    /// content through the shared apply.
    func testPlanDerivesFetchZonesForModifiedZones() {
        XCTAssertEqual(
            DatabaseChangeProbe.probePlan(
                seeded: true, modifiedZoneIDs: [zoneA, profileZone], deletedZoneIDs: []
            ),
            .fetchZones([zoneA, profileZone]),
            "modified zones fetch content; non-ledger zones ride along (their notification stays silent)"
        )
    }

    /// Seeded + zone deletions → the cascade first: zone deletions gate
    /// before any apply, so a replayed record of a deleted ledger cannot
    /// resurrect through a concurrent fetch.
    func testPlanDerivesZoneDeletionsFirst() {
        XCTAssertEqual(
            DatabaseChangeProbe.probePlan(
                seeded: true, modifiedZoneIDs: [], deletedZoneIDs: [zoneB]
            ),
            .applyZoneDeletions([zoneB])
        )
        XCTAssertEqual(
            DatabaseChangeProbe.probePlan(
                seeded: true, modifiedZoneIDs: [zoneA], deletedZoneIDs: [zoneB]
            ),
            .applyZoneDeletions([zoneB]),
            "a mixed diff applies deletions FIRST; the executor's next derivation picks up the fetches"
        )
    }

    /// Seeded + nothing pending → idle (the tick costs one diff round
    /// trip and no content).
    func testPlanDerivesIdleForASilentServer() {
        XCTAssertEqual(
            DatabaseChangeProbe.probePlan(
                seeded: true, modifiedZoneIDs: [], deletedZoneIDs: []
            ),
            .idle
        )
    }

    // MARK: - Pagination fold (foldDiffPages, ISSUE-236)

    /// The scripted `fetchPage` source: pages (and throws) in script
    /// order, and every call records the token it was asked with — so
    /// assertions can read back the fold's token discipline (seed
    /// first, then each page's own changeToken, never past an
    /// unprocessed page). `String` tokens because the real
    /// `CKServerChangeToken` is opaque and unconstructible.
    private final class ScriptedDiffSource {
        private let script: [Result<DatabaseChangeProbe.DiffPage<String>, Error>]
        private(set) var requestedTokens: [String?] = []
        private var next = 0

        init(_ script: [Result<DatabaseChangeProbe.DiffPage<String>, Error>]) {
            self.script = script
        }

        func fetchPage(_ token: String?) async throws
            -> DatabaseChangeProbe.DiffPage<String>
        {
            requestedTokens.append(token)
            defer { next += 1 }
            switch script[next] {
            case .success(let page): return page
            case .failure(let error): throw error
            }
        }
    }

    private struct StubError: Error {}

    private func page(
        _ modified: [CKRecordZone.ID],
        _ deleted: [CKRecordZone.ID],
        token: String,
        moreComing: Bool
    ) -> DatabaseChangeProbe.DiffPage<String> {
        DatabaseChangeProbe.DiffPage(
            modifiedZoneIDs: modified,
            deletedZoneIDs: deleted,
            changeToken: token,
            moreComing: moreComing
        )
    }

    /// Three pages with modifications and deletions distributed across
    /// pages and zones repeating across pages → the returned token is
    /// the LAST page's, the queues are the page-ordered de-duped merge
    /// (existing pending first, later pages appended, repeats skipped),
    /// and the raw per-round lists are the pages' concatenation (the
    /// log counts via `Set`, so repeats ride along exactly as the old
    /// one-shot merge did). The fold asked for the seed first, then
    /// each page's own changeToken, and stopped after the last page.
    func testFoldMergesMultiPageDiffsInPageOrderAndReturnsTheLastPagesToken() async throws {
        let pendingM = CKRecordZone.ID(zoneName: "qianlai-ledger-c", ownerName: CKCurrentUserDefaultName)
        let pendingD = CKRecordZone.ID(zoneName: "qianlai-ledger-d", ownerName: CKCurrentUserDefaultName)
        let source = ScriptedDiffSource([
            .success(page([zoneA], [zoneB], token: "t1", moreComing: true)),
            .success(page([zoneA, pendingM], [], token: "t2", moreComing: true)),
            .success(page([], [zoneB, pendingD], token: "t3", moreComing: false)),
        ])

        let result = try await DatabaseChangeProbe.foldDiffPages(
            since: "t0",
            pendingModified: [pendingM],
            pendingDeleted: [pendingD],
            fetchPage: source.fetchPage
        )

        XCTAssertEqual(result.changeToken, "t3", "the token is the LAST page's")
        XCTAssertEqual(result.modifiedZoneIDs, [zoneA, zoneA, pendingM], "raw lists concatenate in page order")
        XCTAssertEqual(result.deletedZoneIDs, [zoneB, zoneB, pendingD])
        XCTAssertEqual(
            result.pendingModified, [pendingM, zoneA],
            "queues merge in page order off the existing pending; repeats are not queued twice"
        )
        XCTAssertEqual(result.pendingDeleted, [pendingD, zoneB])
        XCTAssertEqual(
            source.requestedTokens, ["t0", "t1", "t2"],
            "seed first, then each page's own changeToken; no request past the last page"
        )
    }

    /// The core ISSUE-236 criterion: page 1 succeeds with moreComing,
    /// page 2 throws → the fold throws with NO result to commit (the
    /// caller cannot partially apply the diff, so its token cannot
    /// advance past the unprocessed page). Re-running the fold with the
    /// SAME seed token and the SAME queue initial values — the next
    /// tick's re-pull from the old token — succeeds and lands every
    /// page's zones: a mid-pagination failure loses no diff.
    func testMidPaginationFailureThrowsAndARepullFromTheOldTokenRecoversEveryZone() async throws {
        let interrupted = ScriptedDiffSource([
            .success(page([zoneA], [], token: "t1", moreComing: true)),
            .failure(StubError()),
        ])

        do {
            _ = try await DatabaseChangeProbe.foldDiffPages(
                since: "t0",
                pendingModified: [],
                pendingDeleted: [],
                fetchPage: interrupted.fetchPage
            )
            XCTFail("the interrupted fold must throw — a throw carries no result, so nothing is committable")
        } catch {
            XCTAssertTrue(error is StubError, "the page's own error propagates")
        }
        XCTAssertEqual(
            interrupted.requestedTokens, ["t0", "t1"],
            "page 2 was attempted with page 1's token — inside the fold nothing advanced"
        )

        // The next tick's re-pull: same old seed token, same empty
        // queue initial values — the server re-delivers the whole diff.
        let repull = ScriptedDiffSource([
            .success(page([zoneA], [], token: "t1", moreComing: true)),
            .success(page([zoneB], [], token: "t2", moreComing: false)),
        ])

        let result = try await DatabaseChangeProbe.foldDiffPages(
            since: "t0",
            pendingModified: [],
            pendingDeleted: [],
            fetchPage: repull.fetchPage
        )

        XCTAssertEqual(result.changeToken, "t2")
        XCTAssertEqual(
            result.pendingModified, [zoneA, zoneB],
            "the re-pull lands every page's zones — the interrupted diff is not lost"
        )
        XCTAssertEqual(result.pendingDeleted, [])
        XCTAssertEqual(result.modifiedZoneIDs, [zoneA, zoneB])
    }

    /// A silent server: one page, zero changes, moreComing=false → the
    /// token advances, the queues pass through untouched, the raw
    /// lists are empty, and it costs exactly one round trip (the
    /// existing lightweight-tick semantics, un-regressed).
    func testFoldOnASilentServerAdvancesTheTokenAndLeavesQueuesUntouched() async throws {
        let source = ScriptedDiffSource([
            .success(page([], [], token: "t1", moreComing: false)),
        ])

        let result = try await DatabaseChangeProbe.foldDiffPages(
            since: "t0",
            pendingModified: [zoneA],
            pendingDeleted: [zoneB],
            fetchPage: source.fetchPage
        )

        XCTAssertEqual(result.changeToken, "t1", "the token advances on a clean empty diff")
        XCTAssertEqual(result.pendingModified, [zoneA], "the pending queues pass through untouched")
        XCTAssertEqual(result.pendingDeleted, [zoneB])
        XCTAssertEqual(result.modifiedZoneIDs, [])
        XCTAssertEqual(result.deletedZoneIDs, [])
        XCTAssertEqual(source.requestedTokens, ["t0"], "exactly one lightweight round trip")
    }
}
