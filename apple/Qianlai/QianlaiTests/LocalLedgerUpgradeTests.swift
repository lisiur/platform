//
//  LocalLedgerUpgradeTests.swift
//  QianlaiTests
//
//  T3.2's automation face, transfers against a TEST SERVER (a
//  URLProtocol stub standing in for the platform service — the same
//  preview/commit contract, same multipart shape, zero network):
//
// - AC5.2: the 20k precheck refuses before any request;
// - AC9.3: signed out, the flow parks on the login step and never
//   touches the wire; after sign-in it continues unchanged;
// - AC5.1: preview → commit → the local copy (and, in production, its
//   iCloud zone) is deleted — 升级即迁移;
// - AC9.4: the uploaded document carries the SIGNED-IN account as
//   creator/payer/participant — no virtual-member misattribution;
// - AC5.3: a failed commit keeps the byte-identical zip pending and
//   surfaces the same-named half ledger for the delete-then-retry path.
//

import XCTest
@testable import Qianlai

/// The test server: canned preview/commit responses, request capture.
private final class TransferStubServer: URLProtocol {
    struct CapturedRequest {
        var path: String
        var fields: [String: String]
        var fileBytes: Data
        var fileName: String
    }

    enum CommitOutcome {
        case success(ledgerId: String)
        case failure(status: Int, message: String)
    }

    // Test-lifecycle state (set per test, read on the protocol's queue).
    nonisolated(unsafe) static var captured: [CapturedRequest] = []
    nonisolated(unsafe) static var commitOutcome: CommitOutcome = .success(ledgerId: "cloud-new")
    nonisolated(unsafe) static var previewToken = "tok-123"

    nonisolated(unsafe) static var lastPreviewResponse = """
        {
          "source": "archive",
          "formatVersion": 1,
          "ledger": { "name": "本地账本", "currency": "CNY", "entries": 1,
                      "accounts": 2, "projects": 0, "people": 1,
                      "from": "2026-01-15", "to": "2026-01-15" },
          "target": { "mode": "new", "ledgerId": null },
          "accounts": [],
          "projects": [],
          "people": [],
          "entries": { "total": 1, "importable": 1, "duplicates": 0, "invalid": 0 },
          "photos": { "count": 0, "bytes": 0, "missing": [] },
          "issues": [],
          "blocking": [],
          "previewToken": "tok-123"
        }
        """

    static func reset() {
        captured = []
        commitOutcome = .success(ledgerId: "cloud-new")
        previewToken = "tok-123"
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path
        let contentType = request.value(forHTTPHeaderField: "Content-Type")
        let body = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
            stream.open()
            defer { stream.close() }
            var data = Data()
            let bufferSize = 64 * 1024
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: bufferSize)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        } ?? Data()
        let capturedRequest = Self.parseMultipart(body, contentType: contentType, path: path)
        Self.captured.append(capturedRequest)

        let response: HTTPURLResponse
        let payload: Data
        if path.hasSuffix("/transfers/preview") {
            response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            payload = Data(Self.lastPreviewResponse.utf8)
        } else if path.hasSuffix("/transfers/commit") {
            switch Self.commitOutcome {
            case .success(let ledgerId):
                response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                payload = Data("""
                    {
                      "ledgerId": "\(ledgerId)",
                      "mode": "new",
                      "created": { "accounts": 2, "projects": 0, "people": 1,
                                   "entries": 1, "photos": 0 },
                      "skipped": { "entries": 0 },
                      "warnings": []
                    }
                    """.utf8)
            case .failure(let status, let message):
                response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                payload = Data(#"{"message":"\#(message)"}"#.utf8)
            }
        } else {
            response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            payload = Data()
        }
        let client = self.client
        DispatchQueue.global().async {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    /// Minimal multipart parse: fields by name, the file part's bytes —
    /// byte-level splitting so binary payloads survive intact.
    private static func parseMultipart(_ body: Data, contentType: String?, path: String) -> CapturedRequest {
        let boundary = contentType.flatMap { text -> String? in
            guard let range = text.range(of: "boundary=") else { return nil }
            return String(text[range.upperBound...])
        } ?? ""
        var fields: [String: String] = [:]
        var fileBytes = Data()
        var fileName = ""
        let delimiter = Array(("--" + boundary).utf8)
        for part in Self.splitBytes(body, on: delimiter) {
            guard let headerEnd = Self.firstRange(of: Array("\r\n\r\n".utf8), in: part) else { continue }
            let headerText = String(data: Data(part[0..<headerEnd]), encoding: .utf8) ?? ""
            guard headerText.contains("Content-Disposition") else { continue }
            var content = Array(part[headerEnd...])
            if content.count >= 2, content.suffix(2) == [13, 10] {
                content = Array(content.dropLast(2))
            }
            if let fileRange = headerText.range(of: "filename=\"") {
                fileName = String(headerText[fileRange.upperBound...].prefix { $0 != "\"" })
                fileBytes = Data(content)
            } else if let nameRange = headerText.range(of: "name=\"") {
                let name = String(headerText[nameRange.upperBound...].prefix { $0 != "\"" })
                fields[name] = String(data: Data(content), encoding: .utf8) ?? ""
            }
        }
        return CapturedRequest(path: path, fields: fields, fileBytes: fileBytes, fileName: fileName)
    }

    /// Splits bytes on a delimiter (dropping the delimiters).
    private static func splitBytes(_ data: Data, on delimiter: [UInt8]) -> [[UInt8]] {
        let bytes = [UInt8](data)
        var parts: [[UInt8]] = []
        var current: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if index + delimiter.count <= bytes.count,
               Array(bytes[index..<index + delimiter.count]) == delimiter {
                parts.append(current)
                current = []
                index += delimiter.count
            } else {
                current.append(bytes[index])
                index += 1
            }
        }
        parts.append(current)
        return parts
    }

    /// The end offset of the first occurrence of `needle` in `haystack`.
    private static func firstRange(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        for start in 0...(haystack.count - needle.count) {
            if Array(haystack[start..<start + needle.count]) == needle {
                return start + needle.count
            }
        }
        return nil
    }
}

@MainActor
final class LocalLedgerUpgradeTests: XCTestCase {
    /// The install identity — the upgrade remap's source key (C8).
    private var ownerId: String { LocalIdentity.userId }
    private var database: LocalDatabase!
    private var store: LocalTransferStore!
    private var ledgerStore: LedgerStore!
    private let actor = User(id: "usr_me", name: "我本人", email: "me@example.com", emailVerified: true, avatar: nil, flags: nil)

    override func setUp() async throws {
        try await super.setUp()
        TransferStubServer.reset()
        database = try LocalDatabase(inMemory: true)
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [TransferStubServer.self]
        let client = APIClient(
            config: APIConfig(appCode: "qianlai", baseURL: URL(string: "https://stub.test")!),
            keychainService: "qianlai-upgrade-tests",
            session: URLSession(configuration: session)
        )
        store = LocalTransferStore(client: client, database: database)
        ledgerStore = LedgerStore()
    }

    override func tearDown() async throws {
        TransferStubServer.reset()
        try await super.tearDown()
    }

    /// A local ledger with one seeded entry.
    private func makeLedger(name: String) async throws -> QianlaiLedger {
        let repository = LocalLedgerRepository(database: database)
        let created = try await repository.create(
            name: name, description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: ownerId
        )
        let settings = LocalSettingsWriteRepository(database: database)
        let asset = try await settings.createAccount(
            ledgerId: created.id, name: "钱包", type: .asset, parentId: nil,
            icon: nil, meta: nil, realAccountId: nil
        )
        let journal = LocalJournalWriteRepository(database: database)
        _ = try await journal.createEntry(
            ledgerId: created.id, creatorId: ownerId,
            draft: .init(
                date: Date(timeIntervalSince1970: 1_768_000_000),
                memo: "升级前的一笔", lines: [
                    (accountId: asset.id, debit: 9.9, credit: 0.0, memo: nil),
                    (accountId: asset.id, debit: 0.0, credit: 9.9, memo: nil),
                ],
                participantUserIds: nil, paidByUserId: nil,
                projectId: nil, countsInLedger: true,
                excludedFromBudget: false, location: nil, merchant: nil
            )
        )
        return created
    }

    // MARK: - AC5.2: the 20k precheck

    func testPrecheckRefusesOverCapBeforeAnyRequest() async throws {
        let ledger = try await makeLedger(name: "大账本")
        // 20,000 more entries on top of the seeded one — over the cap,
        // entry_no continuing past the existing row (UNIQUE per ledger).
        try await database.writer.write { db in
            let timestamp = LocalValues.timestamp(from: Date())
            for no in 2...(LocalTransferStore.maxUpgradableEntries + 1) {
                try db.execute(
                    sql: """
                        INSERT INTO qianlai_journal_entry
                        (id, ledger_id, entry_no, date, date_day_key, memo, status,
                         counts_in_ledger, guest_created, excluded_from_budget, created_at)
                        VALUES (?, ?, ?, ?, ?, NULL, 'posted', 1, 0, 0, ?)
                        """,
                    arguments: ["bulk-\(no)", ledger.id, no,
                                "2026-01-01T00:00:00.000Z", "2026-01-01", timestamp]
                )
            }
        }
        await store.prepareUpgrade(ledger: ledger, actor: actor)

        guard case .precheckFailed(let count) = store.upgradePhase else {
            return XCTFail("expected precheckFailed, got \(store.upgradePhase)")
        }
        XCTAssertEqual(count, LocalTransferStore.maxUpgradableEntries + 1)
        XCTAssertEqual(TransferStubServer.captured.count, 0, "the precheck refuses before the wire")
    }

    // MARK: - AC9.3: login-first

    func testSignedOutFlowParksOnLoginAndNeverTouchesTheWire() async throws {
        let ledger = try await makeLedger(name: "未登录账本")
        await store.prepareUpgrade(ledger: ledger, actor: nil)
        XCTAssertEqual(store.upgradePhase, .needsLogin)
        XCTAssertEqual(TransferStubServer.captured.count, 0, "no request until signed in")

        // Signing in resumes the flow — the upgrade result is unchanged
        // by when the login happened.
        await store.prepareUpgrade(ledger: ledger, actor: actor)
        guard case .ready(let preview) = store.upgradePhase else {
            return XCTFail("expected ready after sign-in, got \(store.upgradePhase)")
        }
        XCTAssertTrue(preview.canCommit)
    }

    // MARK: - AC5.1 + AC9.4: the happy path

    func testUpgradePreviewCommitAndLocalCleanup() async throws {
        let ledger = try await makeLedger(name: "迁移账本")
        await store.prepareUpgrade(ledger: ledger, actor: actor)
        guard case .ready(let preview) = store.upgradePhase else {
            return XCTFail("expected ready, got \(store.upgradePhase)")
        }
        XCTAssertEqual(preview.previewToken, "tok-123")

        // The preview request: new mode + the ledger's name, a real zip.
        XCTAssertEqual(TransferStubServer.captured.count, 1)
        let previewRequest = TransferStubServer.captured[0]
        XCTAssertEqual(previewRequest.fields["target"], "new")
        XCTAssertEqual(previewRequest.fields["ledgerName"], "迁移账本")
        XCTAssertEqual(previewRequest.fileName, "迁移账本.zip")
        let document = try TransferFormat.decodeDocument(
            from: LocalZipArchive.readEntries(from: previewRequest.fileBytes)
                .first { $0.name == TransferFormat.documentEntry }!.data
        )

        // AC9.4: the signed-in account owns every attribution — creator,
        // payer, participant, member — no virtual-member misattribution.
        XCTAssertEqual(document.members.first { $0.role == "owner" }?.key, actor.id)
        XCTAssertEqual(document.entries[0].createdByKey, actor.id)
        XCTAssertEqual(document.entries[0].paidByKey, actor.id)
        XCTAssertFalse(document.entries[0].participants.contains { $0.key == ownerId },
                       "the install identity must not survive into the upgrade document")

        let committed = await store.commitUpgrade(ledgerStore: ledgerStore)
        XCTAssertTrue(committed)
        XCTAssertEqual(TransferStubServer.captured.count, 2)
        let commitRequest = TransferStubServer.captured[1]
        XCTAssertEqual(commitRequest.fields["target"], "new")
        XCTAssertEqual(commitRequest.fields["ledgerName"], "迁移账本")
        XCTAssertEqual(commitRequest.fields["previewToken"], "tok-123")
        XCTAssertEqual(commitRequest.fileBytes, previewRequest.fileBytes, "the commit re-sends the byte-identical zip")

        guard case .done(let newLedgerId, let deletedId) = store.upgradePhase else {
            return XCTFail("expected done, got \(store.upgradePhase)")
        }
        XCTAssertEqual(newLedgerId, "cloud-new")
        XCTAssertEqual(deletedId, ledger.id)

        // Q3/AC5.1: the local copy is gone (its iCloud zone deletion is
        // queued by the same delete path in production).
        let repository = LocalLedgerRepository(database: database)
        let remaining = try await repository.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    // MARK: - AC5.3: failure + half-ledger guidance

    func testFailedCommitKeepsPendingAndNamesTheHalfLedger() async throws {
        let ledger = try await makeLedger(name: "冲突账本")
        TransferStubServer.commitOutcome = .failure(status: 500, message: "写入失败")
        await store.prepareUpgrade(ledger: ledger, actor: actor)
        let committed = await store.commitUpgrade(ledgerStore: ledgerStore)
        XCTAssertFalse(committed)
        guard case .failed(let message, let halfLedgerName, let pendingName) = store.upgradePhase else {
            return XCTFail("expected failed, got \(store.upgradePhase)")
        }
        XCTAssertEqual(message, "写入失败")
        XCTAssertNil(halfLedgerName, "the empty ledger store knows no half ledger")
        XCTAssertEqual(pendingName, "冲突账本")
        // The local copy survives a failed upgrade.
        let repository = LocalLedgerRepository(database: database)
        let survivingLedgers = (try? await repository.list()) ?? []
        XCTAssertEqual(survivingLedgers.count, 1)

        // The retry: same bytes (the server only takes the previewed zip).
        TransferStubServer.commitOutcome = .success(ledgerId: "cloud-retry")
        let retried = await store.commitUpgrade(ledgerStore: ledgerStore)
        XCTAssertTrue(retried, "the pending zip retries without a re-preview")
    }

    func testHalfLedgerCandidateIsSameNamedActiveCloudLedger() {
        let local = QianlaiLedger(
            id: "l1", ownerId: "o", name: "同名", description: nil, currency: "CNY",
            status: "active", isDefault: false, createdAt: Date(), updatedAt: Date(),
            myRole: .owner, membersCount: 1, shared: false, storage: .local
        )
        let cloud = QianlaiLedger(
            id: "l2", ownerId: "o", name: "同名", description: nil, currency: "CNY",
            status: "active", isDefault: false, createdAt: Date(), updatedAt: Date(),
            myRole: .owner, membersCount: 1, shared: false, storage: .cloud
        )
        let archived = QianlaiLedger(
            id: "l3", ownerId: "o", name: "同名", description: nil, currency: "CNY",
            status: "archived", isDefault: false, createdAt: Date(), updatedAt: Date(),
            myRole: .owner, membersCount: 1, shared: false, storage: .cloud
        )
        XCTAssertEqual(LocalTransferStore.halfLedgerCandidate(named: "同名", in: [local, cloud, archived])?.id, "l2")
        XCTAssertNil(LocalTransferStore.halfLedgerCandidate(named: "不存在", in: [cloud]))
        XCTAssertNil(LocalTransferStore.halfLedgerCandidate(named: "同名", in: [local, archived]))
        // Trailing whitespace folds (the server names ledgers as typed).
        let padded = QianlaiLedger(
            id: "l4", ownerId: "o", name: " 同名 ", description: nil, currency: "CNY",
            status: "active", isDefault: false, createdAt: Date(), updatedAt: Date(),
            myRole: .owner, membersCount: 1, shared: false, storage: .cloud
        )
        XCTAssertEqual(LocalTransferStore.halfLedgerCandidate(named: "同名", in: [padded])?.id, "l4")
    }
}

// MARK: - T3.5: archive read-only (AC7.2)

final class LocalLedgerArchiveReadOnlyTests: XCTestCase {
    private let ownerId = "install-identity"

    private func makeArchivedLedger() async throws -> (LocalDatabase, String, String) {
        let database = try LocalDatabase(inMemory: true)
        let ledgerRepository = LocalLedgerRepository(database: database)
        let created = try await ledgerRepository.create(
            name: "归档账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: ownerId
        )
        let settings = LocalSettingsWriteRepository(database: database)
        let account = try await settings.createAccount(
            ledgerId: created.id, name: "现金", type: .asset, parentId: nil,
            icon: nil, meta: nil, realAccountId: nil
        )
        let journal = LocalJournalWriteRepository(database: database)
        let entry = try await journal.createEntry(
            ledgerId: created.id, creatorId: ownerId,
            draft: .init(
                date: Date(timeIntervalSince1970: 1_768_000_000),
                memo: "归档前的最后一笔", lines: [
                    (accountId: account.id, debit: 5.0, credit: 0.0, memo: nil),
                    (accountId: account.id, debit: 0.0, credit: 5.0, memo: nil),
                ],
                participantUserIds: nil, paidByUserId: nil,
                projectId: nil, countsInLedger: true,
                excludedFromBudget: false, location: nil, merchant: nil
            )
        )
        try await ledgerRepository.setStatus(created.id, status: "archived")
        return (database, created.id, entry.id)
    }

    /// AC7.2: an archived local ledger refuses every write — post, update,
    /// delete, settings — mirroring the server's assertLedgerWritable.
    func testArchivedLedgerRefusesWrites() async throws {
        let (database, ledgerId, entryId) = try await makeArchivedLedger()
        let journal = LocalJournalWriteRepository(database: database)
        let settings = LocalSettingsWriteRepository(database: database)

        await XCTAssertThrowsErrorAsync({
            try await journal.createEntry(
                ledgerId: ledgerId, creatorId: ownerId,
                draft: .init(
                    date: Date(), memo: nil, lines: [
                        (accountId: "any", debit: 1.0, credit: 0.0, memo: nil),
                        (accountId: "any", debit: 0.0, credit: 1.0, memo: nil),
                    ],
                    participantUserIds: nil, paidByUserId: nil,
                    projectId: nil, countsInLedger: true,
                    excludedFromBudget: false, location: nil, merchant: nil
                )
            )
        }) { error in
            XCTAssertTrue("\(error)".contains("archived"))
        }
        await XCTAssertThrowsErrorAsync {
            try await journal.updateEntry(
                ledgerId: ledgerId, entryId: entryId, editorId: ownerId,
                draft: .init(
                    date: Date(), memo: "改归档账本", lines: [
                        (accountId: "any", debit: 1.0, credit: 0.0, memo: nil),
                        (accountId: "any", debit: 0.0, credit: 1.0, memo: nil),
                    ],
                    participantUserIds: nil, paidByUserId: nil,
                    projectId: nil, countsInLedger: true,
                    excludedFromBudget: false, location: nil, merchant: nil
                )
            )
        }
        await XCTAssertThrowsErrorAsync {
            try await journal.deleteEntry(ledgerId: ledgerId, entryId: entryId)
        }
        await XCTAssertThrowsErrorAsync {
            try await settings.setYearBudget(ledgerId: ledgerId, year: 2027, cents: 1)
        }

        // The entry survives the refused writes.
        let journalRead = LocalJournalRepository(database: database)
        let (entries, _) = try await journalRead.entries(
            ledgerId: ledgerId, filter: .unfiltered,
            sort: .dateNewestFirst, limit: 10, offset: 0
        )
        XCTAssertEqual(entries.count, 1)
    }
}

/// XCTest lacks an async throws-error assertion — a tiny shim.
@MainActor
func XCTAssertThrowsErrorAsync<T>(
    _ expression: () async throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("expected an error\(message.isEmpty ? "" : ": \(message)")", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
