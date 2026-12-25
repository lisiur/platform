//
//  MemberStoreTests.swift
//  QianlaiTests
//
//  The picker-store's roster supply (ISSUE-639): the active partition is
//  the new-entry candidate set (archived excluded), the archived
//  partition feeds the filter panel, and a roster with no added members
//  reads the owner row alone — the pre-ISSUE-639 shape, regression-free
//  by construction. Member-table assertions follow 知识库
//  《LocalIdentity测试缝》: the ledger is created with the REAL host
//  identity as its owner (no identity reset), so the write path's self
//  seed (谁写账谁在册) is a no-op here and the member set is exactly the
//  fixture's.
//

import XCTest
@testable import Qianlai

@MainActor
final class MemberStoreTests: XCTestCase {
    private nonisolated func makeDatabase() throws -> LocalDatabase {
        try LocalDatabase(inMemory: true)
    }

    private func makeStore(database: LocalDatabase) -> MemberStore {
        let store = MemberStore()
        store.repositoryProvider = { LocalMemberRepository(database: database) }
        return store
    }

    func testEmptyRosterLoadsOwnerRowOnly() async throws {
        let database = try makeDatabase()
        let repository = LocalLedgerRepository(database: database)
        let ledger = try await repository.create(
            name: "独居账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: LocalIdentity.userId
        )
        let store = makeStore(database: database)
        await store.load(ledgerId: ledger.id)

        XCTAssertEqual(store.members.count, 1, "no added members = the owner row alone (现状 shape)")
        XCTAssertEqual(store.members.first?.userId, LocalIdentity.userId)
        XCTAssertEqual(store.members.first?.displayName, LocalIdentity.displayName)
        XCTAssertEqual(store.members.first?.role, .owner)
        XCTAssertTrue(store.isOwner)
        XCTAssertTrue(store.archivedMembers.isEmpty)
    }

    func testActiveAndArchivedPartitions() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "全家账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: LocalIdentity.userId
        )
        let members = LocalMemberRepository(database: database)
        let mom = try await members.add(ledgerId: ledger.id, name: "妈妈")
        let dad = try await members.add(ledgerId: ledger.id, name: "爸爸")
        try await members.archive(memberRowId: dad.id)

        let store = makeStore(database: database)
        await store.load(ledgerId: ledger.id)

        // The candidate set: owner + active virtual members, archived out.
        let candidateIds = store.members.map(\.userId)
        XCTAssertEqual(candidateIds.count, 2)
        XCTAssertTrue(candidateIds.contains(LocalIdentity.userId))
        XCTAssertTrue(candidateIds.contains(mom.userId))
        XCTAssertFalse(candidateIds.contains(dad.userId), "archived members are not new-entry candidates")

        // The filter panel's archived partition.
        XCTAssertEqual(store.archivedMembers.map(\.userId), [dad.userId])
    }

    func testReloadPicksUpMutations() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "刷新账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: LocalIdentity.userId
        )
        let members = LocalMemberRepository(database: database)
        let store = makeStore(database: database)
        await store.load(ledgerId: ledger.id)
        XCTAssertEqual(store.members.count, 1)

        let added = try await members.add(ledgerId: ledger.id, name: "妹妹")
        await store.reload()
        XCTAssertEqual(store.members.count, 2)
        XCTAssertTrue(store.members.contains { $0.userId == added.userId })
        XCTAssertEqual(store.members.first { $0.userId == added.userId }?.displayName, "妹妹")

        try await members.archive(memberRowId: added.id)
        await store.reload()
        XCTAssertFalse(store.members.contains { $0.userId == added.userId })
        XCTAssertEqual(store.archivedMembers.count, 1)
    }

    func testResolvedNamesCarryThroughEntryPerson() async throws {
        let database = try makeDatabase()
        let ledgerRepository = LocalLedgerRepository(database: database)
        let ledger = try await ledgerRepository.create(
            name: "显示账本", description: nil, currency: "CNY",
            seedStarterAccounts: false, ownerId: LocalIdentity.userId
        )
        let members = LocalMemberRepository(database: database)
        _ = try await members.add(ledgerId: ledger.id, name: "爷爷")

        let store = makeStore(database: database)
        await store.load(ledgerId: ledger.id)
        let people = store.members.map(\.entryPerson)
        XCTAssertEqual(people.first { $0.userId == LocalIdentity.userId }?.displayName, LocalIdentity.displayName)
        XCTAssertEqual(people.first { $0.displayName == "爷爷" }?.avatarInitial, "爷")
    }
}
