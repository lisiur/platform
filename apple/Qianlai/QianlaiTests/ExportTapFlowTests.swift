//
//  ExportTapFlowTests.swift
//  QianlaiTests
//
//  Created by Lisiur Day on 2026/12/19.
//

import XCTest
@testable import Qianlai

final class ExportTapFlowTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/ledger-export.zip")

    /// The happy path: begin + finish on the matching pending action,
    /// an unchanged signature and a finished file return the
    /// presentation request, enter the cache, and clear the pending tap.
    func testSuccessfulCompletionReturnsRequestAndCaches() {
        var flow = ExportTapFlow()
        flow.begin(.share)

        let request = flow.finish(
            action: .share,
            capturedSignature: "backup-true",
            currentSignature: "backup-true",
            result: url
        )

        XCTAssertEqual(request?.action, .share)
        XCTAssertEqual(request?.url, url)
        XCTAssertEqual(flow.cachedExport(for: "backup-true"), url)
        XCTAssertNil(flow.pendingAction)
    }

    /// A newer begin owns the flow: the stale completion is dropped and
    /// nothing enters the cache.
    func testMismatchedPendingActionDropsCompletion() {
        var flow = ExportTapFlow()
        flow.begin(.share)
        flow.begin(.save)

        let request = flow.finish(
            action: .share,
            capturedSignature: "backup-true",
            currentSignature: "backup-true",
            result: url
        )

        XCTAssertNil(request)
        XCTAssertNil(flow.cachedExport(for: "backup-true"))
        XCTAssertEqual(flow.pendingAction, .save)
    }

    /// A failed export (nil result) drops the completion and clears the
    /// pending tap, so the next one starts clean.
    func testFailedExportDropsCompletionAndClearsPending() {
        var flow = ExportTapFlow()
        flow.begin(.save)

        let request = flow.finish(
            action: .save,
            capturedSignature: "backup-true",
            currentSignature: "backup-true",
            result: nil
        )

        XCTAssertNil(request)
        XCTAssertNil(flow.pendingAction)
        XCTAssertNil(flow.cachedExport(for: "backup-true"))
    }

    /// A file built from options that changed mid-export is dropped:
    /// nothing is presented and nothing enters the cache — what's on
    /// screen has to match what gets shared or saved.
    func testChangedSignatureDropsCompletion() {
        var flow = ExportTapFlow()
        flow.begin(.share)

        let request = flow.finish(
            action: .share,
            capturedSignature: "backup-true",
            currentSignature: "backup-false",
            result: url
        )

        XCTAssertNil(request)
        XCTAssertNil(flow.cachedExport(for: "backup-true"))
        XCTAssertNil(flow.cachedExport(for: "backup-false"))
    }

    /// The cache is keyed by the option signature: an unchanged set
    /// re-presents, a changed one misses.
    func testCacheLookupMissesOnChangedSignature() {
        var flow = ExportTapFlow()
        flow.begin(.share)
        _ = flow.finish(
            action: .share,
            capturedSignature: "backup-true",
            currentSignature: "backup-true",
            result: url
        )

        XCTAssertEqual(flow.cachedExport(for: "backup-true"), url)
        XCTAssertNil(flow.cachedExport(for: "backup-false"))
    }
}
