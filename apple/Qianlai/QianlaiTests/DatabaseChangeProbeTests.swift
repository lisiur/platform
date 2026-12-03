//
//  DatabaseChangeProbeTests.swift
//  QianlaiTests
//
//  The macOS passive-sync probe's L1 seams (ISSUE-224): the tick-gate
//  matrix, the pass work-order derivation, the skip-reason rendering,
//  and the ≤ 30 s cadence bound the manual-side SLA derives. These are
//  研发侧 AC2's "兜底触发点有 seam 断言" — the probe's fetch trigger is
//  provably independent of the push channel and of app activation.
//  The runtime half (CloudKit round trips + the shared landing path)
//  is exercised end-to-end by the manual-side double-device
//  acceptance (parent AC); the landing path's own contracts are the
//  existing `CloudSyncTests` seams, which must stay green through the
//  extraction that made the probe share them.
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
}
