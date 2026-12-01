//
//  LocalTransferImport.swift
//  Qianlai
//

import Foundation
import GRDB

/// Imports a transfer document into a NEW local ledger (T3.3, F6) — the
/// cloud→local half of the one transfer format (C5), mirroring the
/// server's new-mode import (`import.service.ts` + `normalize.ts`):
///
/// - ids never carry across: rows are recreated with fresh ids, entryNo
///   comes off the new ledger's counter in file order;
/// - accounts resolve by `code` then (type, name) — against a fresh
///   ledger that's every account, created parents before children,
///   orphaned parents land as roots with a note;
/// - people resolve by email, then name (the roster's redaction rule is
///   what an owner export gives the resolver to work with); the
///   importer's own identity wins both maps (C8: every local row is the
///   install identity's), the rest become member rows carrying the
///   document's ids so participant tags survive a round trip;
/// - entry-level checks mirror `reviewEntries`: lines ≥ 2, every line's
///   account known, debit == credit — a bad row is skipped with an issue,
///   never costing the rest;
/// - photos: at most 9 per entry (the server's staging cap), known photo
///   MIME types only, missing files reported;
/// - budgets and the ledger-scope `quickEntry` preference land as the
///   server's write phase writes them.
///
/// Deliberate deviations from the server, both documented upstream:
/// - no 20,000-entry cap (that limit guards the server's chunked
///   transaction/locking design; SQLite takes one atomic transaction —
///   a too-big-to-upgrade ledger is AC5.2's business at upgrade time);
/// - no virtual-member cap (the roster surface doesn't exist for local
///   ledgers; dropping people here would break AC6.1's content parity —
///   the cap applies server-side when this ledger upgrades).
///
/// One write transaction: a failed import leaves no half-made ledger
/// behind (the server's AC5.3 half-state can't happen here).
nonisolated final class LocalTransferImport {
    let database: LocalDatabase

    init(database: LocalDatabase) {
        self.database = database
    }

    // MARK: - Source reading

    /// A parsed transfer file: the document plus the archive's photo
    /// bytes (entry-name → bytes, prefix stripped).
    struct Source {
        var document: LedgerExportDocument
        var photos: [String: Data]
        var kind: String
    }

    enum ImportError: LocalizedError {
        case unrecognizedFormat
        case emptyArchive
        case versionTooNew(Int)
        case malformed(String)

        var errorDescription: String? {
            switch self {
            case .unrecognizedFormat:
                return "无法识别的文件格式，请选择导出的备份包（.zip）或 data.json"
            case .emptyArchive:
                return "压缩包里没有 data.json，请选择导出的备份包"
            case .versionTooNew(let version):
                return "文件版本 \(version) 高于当前应用支持的版本，请升级应用后再导入"
            case .malformed(let detail):
                return "data.json 结构不符合导出格式：\(detail)"
            }
        }
    }

    /// Classifies and parses a picked file: a zip with `data.json` inside
    /// (the archive), or a bare `data.json` (the document). The .xlsx
    /// workbook path stays server-only — a spreadsheet lands through the
    /// cloud import, not here.
    static func readSource(data: Data, fileName: String) throws -> Source {
        let isZip = data.count > 4 && data[data.startIndex] == 0x50 && data[data.startIndex + 1] == 0x4B
        if isZip {
            let entries = try LocalZipArchive.readEntries(from: data)
            var photos: [String: Data] = [:]
            var documentData: Data?
            for entry in entries {
                if entry.name == TransferFormat.documentEntry {
                    documentData = entry.data
                } else if entry.name.hasPrefix(TransferFormat.photoPrefix) {
                    photos[String(entry.name.dropFirst(TransferFormat.photoPrefix.count))] = entry.data
                }
                // `ledger.xlsx` and anything else: the local import reads
                // the lossless half only.
            }
            guard let documentData else {
                throw ImportError.emptyArchive
            }
            return Source(
                document: try parseDocument(documentData),
                photos: photos,
                kind: "archive"
            )
        }
        guard let text = String(data: data, encoding: .utf8), text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") else {
            throw ImportError.unrecognizedFormat
        }
        return Source(document: try parseDocument(data), photos: [:], kind: "document")
    }

    private static func parseDocument(_ data: Data) throws -> LedgerExportDocument {
        let document: LedgerExportDocument
        do {
            document = try TransferFormat.decodeDocument(from: data)
        } catch {
            throw ImportError.malformed(String(describing: error))
        }
        guard TransferFormat.isSupported(formatVersion: document.formatVersion) else {
            throw ImportError.versionTooNew(document.formatVersion)
        }
        return document
    }

    // MARK: - The import

    struct Resolution {
        var createdAccounts: Int
        var createdProjects: Int
        var createdPeople: Int
        var createdEntries: Int
        var createdPhotos: Int
        var skippedEntries: Int
        var issues: [String]
    }

    /// Runs the import into a new local ledger. `existingNames` guards
    /// the new ledger's name against collisions (the server dedupes
    /// against the user's whole ledger list; locally the caller supplies
    /// what it can see — local rows plus any fetched cloud list).
    /// `importerEmail`/`importerName` are the signed-in account's — the
    /// resolvePeople pre-seed (a document naming the importer resolves
    /// those people onto the install identity); both nil signed out.
    @discardableResult
    func importAsLocalLedger(
        source: Source,
        nameOverride: String?,
        ownerId: String,
        importerEmail: String? = nil,
        importerName: String? = nil,
        existingNames: Set<String> = [],
        now: Date = Date()
    ) async throws -> (ledgerId: String, resolution: Resolution) {
        let document = source.document
        var issues: [String] = []

        // People first: members, then every participant/payer the entries
        // name (fromDocument's collection rule — a payer who has since
        // left the roster still has to resolve to somebody).
        var people: [(key: String, name: String, email: String?)] = []
        var personByKey: [String: (name: String, email: String?)] = [:]
        for member in document.members {
            guard personByKey[member.key] == nil else { continue }
            personByKey[member.key] = (member.name, member.email)
            people.append((member.key, member.name, member.email))
        }
        for entry in document.entries {
            for participant in entry.participants where personByKey[participant.key] == nil {
                personByKey[participant.key] = (participant.name, participant.email)
                people.append((participant.key, participant.name, participant.email))
            }
            if let paidByKey = entry.paidByKey, personByKey[paidByKey] == nil {
                let name = document.members.first { $0.key == paidByKey }?.name ?? "未知成员"
                personByKey[paidByKey] = (name, nil)
                people.append((paidByKey, name, nil))
            }
        }

        let timestamp = LocalValues.timestamp(from: now)
        let ledgerId = UUID().uuidString

        let resolution: Resolution = try await database.writer.write { db in            // The ledger row: the document's own name (deduped), no seed —
            // the file brings the whole chart of accounts.
            let base = (nameOverride?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? document.ledger.name
                ?? "导入的账本"
            var taken = existingNames
            var name = base
            var suffix = 2
            while taken.contains(name) {
                name = "\(base) (\(suffix))"
                suffix += 1
            }

            var ledger = LocalLedgerRow(
                id: ledgerId,
                ownerId: ownerId,
                name: name,
                description: document.ledger.description,
                currency: document.ledger.currency.count == 3 ? document.ledger.currency : "CNY",
                status: "active",
                isDefault: false,
                lastEntryNo: 0,
                budgetExcludedAccountIds: LocalLedgerRow.build(),
                createdAt: timestamp,
                updatedAt: timestamp
            )
            try ledger.insert(db)

            // Owner member row (C8), then the document's people as
            // viewers — the server's writePeople shape.
            try LocalLedgerMemberRow(
                id: UUID().uuidString, ledgerId: ledgerId,
                userId: ownerId, role: "owner", createdAt: timestamp
            ).insert(db)
            var userIdByPersonKey: [String: String] = [:]
            var createdPeople = 0
            // The importer's own keys resolve onto the install identity —
            // the pre-seed the server's resolvePeople applies (email,
            // then name). Signed out, both are nil and nobody matches.
            if let importerEmail, !importerEmail.isEmpty {
                for person in people where person.email?.lowercased() == importerEmail.lowercased() {
                    userIdByPersonKey[person.key] = ownerId
                }
            }
            if let importerName, !importerName.isEmpty {
                for person in people where person.email == nil && person.name == importerName {
                    if userIdByPersonKey[person.key] == nil {
                        userIdByPersonKey[person.key] = ownerId
                    }
                }
            }
            for person in people {
                if userIdByPersonKey[person.key] == ownerId || person.key == ownerId {
                    // The document's owner person IS the install identity
                    // on a round trip (the export carried the local row's
                    // id) — resolve onto the identity, no second member
                    // row (UNIQUE ledger+user would refuse it anyway).
                    userIdByPersonKey[person.key] = ownerId
                    continue
                }
                let userId = person.key
                try LocalLedgerMemberRow(
                    id: UUID().uuidString, ledgerId: ledgerId,
                    userId: userId, role: "viewer", createdAt: timestamp
                ).insert(db)
                // The v5 side table keeps the name/email the document
                // carried (export + upgrade read it back).
                try LocalMemberNameRow(userId: userId, name: person.name, email: person.email)
                    .insert(db)
                userIdByPersonKey[person.key] = userId
                createdPeople += 1
            }

            // Real accounts: match by NAME against everything this
            // install owns (the server's writeRealAccounts — the master
            // list is the user's own private records).
            var realAccountIdByKey: [String: String] = [:]
            let ownedRealAccounts = try LocalRealAccountRow
                .filter(Column("owner_id") == ownerId)
                .fetchAll(db)
            let realByName = Dictionary(
                ownedRealAccounts.map { ($0.name, $0.id) },
                uniquingKeysWith: { first, _ in first }
            )
            for account in document.realAccounts {
                if let existing = realByName[account.name] {
                    realAccountIdByKey[account.key] = existing
                    continue
                }
                let id = UUID().uuidString
                try LocalRealAccountRow(
                    id: id, ownerId: ownerId, name: account.name,
                    type: account.type, status: account.status,
                    icon: account.icon,
                    meta: account.meta?.jsonText,
                    createdAt: timestamp, updatedAt: timestamp
                ).insert(db)
                realAccountIdByKey[account.key] = id
            }

            // Accounts: parents before children, iterating until nothing
            // more resolves; the unresolvable remainder lands as roots
            // with a note (writeAccounts' shape).
            var accountIdByKey: [String: String] = [:]
            var pending = document.accounts
            var createdBookAccounts = 0
            while !pending.isEmpty {
                let resolvable = pending.filter { account in
                    guard let parentKey = account.parentKey else { return true }
                    return accountIdByKey[parentKey] != nil
                }
                if resolvable.isEmpty {
                    for account in pending {
                        issues.append("accounts:\(account.key)：上级账户不存在，该账户按顶级导入")
                        try insertAccount(
                            account, ledgerId: ledgerId, parentId: nil,
                            realAccountIdByKey: realAccountIdByKey,
                            accountIdByKey: &accountIdByKey, timestamp: timestamp, db: db
                        )
                        createdBookAccounts += 1
                    }
                    break
                }
                for account in resolvable {
                    let parentId = account.parentKey.flatMap { accountIdByKey[$0] }
                    try insertAccount(
                        account, ledgerId: ledgerId, parentId: parentId,
                        realAccountIdByKey: realAccountIdByKey,
                        accountIdByKey: &accountIdByKey, timestamp: timestamp, db: db
                    )
                    createdBookAccounts += 1
                }
                let done = Set(resolvable.map(\.key))
                pending.removeAll { done.contains($0.key) }
            }

            // Projects + their member rows.
            var projectIdByKey: [String: String] = [:]
            var createdProjects = 0
            for project in document.projects {
                let id = UUID().uuidString
                try LocalProjectRow(
                    id: id, ledgerId: ledgerId, name: project.name,
                    description: project.description, status: project.status,
                    startDate: project.startDate, endDate: project.endDate,
                    createdAt: timestamp, updatedAt: timestamp
                ).insert(db)
                projectIdByKey[project.key] = id
                createdProjects += 1
                for memberKey in project.memberKeys {
                    if let userId = userIdByPersonKey[memberKey] {
                        try LocalProjectMemberRow(
                            id: UUID().uuidString, projectId: id,
                            userId: userId, createdAt: timestamp
                        ).insert(db)
                    }
                }
            }

            // Budgets: years, then month overrides (a well-formed file
            // just created the year above), then category budgets.
            for budget in document.budgets where budget.kind == "year" {
                try upsertBudgetYear(ledgerId: ledgerId, year: budget.year, cents: budget.cents, db: db)
            }
            for budget in document.budgets where budget.kind == "month" {
                guard let month = budget.month else { continue }
                let yearRow = try LocalBudgetYearRow.filter(
                    Column("ledger_id") == ledgerId && Column("year") == budget.year
                ).fetchOne(db)
                guard let yearRow else { continue }
                try upsertBudgetMonthOverride(yearRowId: yearRow.id, month: month, cents: budget.cents, db: db)
            }
            for budget in document.budgets where budget.kind == "category" {
                guard let accountKey = budget.accountKey,
                      let accountId = accountIdByKey[accountKey]
                else { continue }
                try upsertCategoryBudget(ledgerId: ledgerId, year: budget.year, accountId: accountId, cents: budget.cents, db: db)
            }

            // The excluded-category list maps through the new ids.
            let excludedIds = document.budgetExcludedAccountKeys.compactMap { accountIdByKey[$0] }
            if !excludedIds.isEmpty {
                ledger.budgetExcludedAccountIds = LocalLedgerRow.build(excludedAccountIds: excludedIds)
                try ledger.update(db)
            }

            // Preferences: the ledger-scope quickEntry chips only — the
            // one key writePreferences trusts (a chip list is a list of
            // strings; anything else is dropped rather than parsed).
            if let quickEntry = document.preferences.first(where: { $0.key == "quickEntry" }),
               case .object(let quickEntryObject) = quickEntry.value,
               let chipValue = quickEntryObject.pairs.first(where: { $0.0 == "chipFields" })?.1,
               case .array(let chips) = chipValue,
               chips.allSatisfy({ if case .string = $0 { true } else { false } })
            {
                let data = TransferJSONValue.object(TransferJSONObject(pairs: [("quickEntry", quickEntry.value)]))
                try LocalPreferenceRow(
                    id: UUID().uuidString, userId: ownerId,
                    scopeType: "ledger", scopeId: ledgerId,
                    data: data.jsonText ?? "{}",
                    createdAt: timestamp, updatedAt: timestamp
                ).insert(db)
            } else if document.preferences.contains(where: { $0.key == "quickEntry" }) {
                issues.append("preferences:quickEntry：快速录入偏好格式无法识别，已跳过")
            }

            // Entries: validate, then insert with fresh ids and the
            // counter's entryNo (file order — the restore contract).
            let attachmentsDirectory = try LocalAttachmentStore.directory()
            var createdEntries = 0
            var createdPhotos = 0
            var skippedEntries = 0
            var entryNo = ledger.lastEntryNo
            for entry in document.entries {
                let where_ = "entry:\(entry.key)"
                guard let date = TransferFormat.date(fromInstant: entry.date) else {
                    skippedEntries += 1
                    issues.append("\(where_)：日期无法识别，已跳过")
                    continue
                }
                guard entry.lines.count >= 2 else {
                    skippedEntries += 1
                    issues.append("\(where_)：一笔流水至少需要两行分录")
                    continue
                }
                var debit = 0
                var credit = 0
                var broken = false
                for line in entry.lines {
                    guard accountIdByKey[line.accountKey] != nil else {
                        skippedEntries += 1
                        broken = true
                        issues.append("line:\(entry.key)：账户键 \(line.accountKey) 在账户表里不存在")
                        break
                    }
                    debit += line.debitCents
                    credit += line.creditCents
                }
                if broken { continue }
                guard debit == credit else {
                    skippedEntries += 1
                    issues.append("\(where_)：借贷不平：借方 \(String(format: "%.2f", Double(debit) / 100))，贷方 \(String(format: "%.2f", Double(credit) / 100))")
                    continue
                }
                if let projectKey = entry.projectKey, projectIdByKey[projectKey] == nil {
                    issues.append("\(where_)：项目键 \(projectKey) 不在项目表里，这条流水的项目标记将丢失")
                }

                entryNo += 1
                let entryId = UUID().uuidString
                let location = entry.location
                try LocalJournalEntryRow(
                    id: entryId,
                    ledgerId: ledgerId,
                    entryNo: entryNo,
                    date: LocalValues.timestamp(from: date),
                    dateDayKey: LocalAggregation.localDayKey(date, tzOffsetMinutes: AppDates.localTzOffsetMinutes),
                    memo: entry.memo,
                    status: "posted",
                    countsInLedger: entry.countsInLedger,
                    guestCreated: entry.guestCreated,
                    excludedFromBudget: entry.excludedFromBudget,
                    // The creator is the importer (the server's rule:
                    // postEntryInTransaction always posts as the caller);
                    // C8 stamps the install identity.
                    createdById: ownerId,
                    paidById: entry.paidByKey.flatMap { userIdByPersonKey[$0] } ?? ownerId,
                    projectId: entry.projectKey.flatMap { projectIdByKey[$0] },
                    address: location?.address,
                    addressName: location?.addressName,
                    latitude: location?.latitude,
                    longitude: location?.longitude,
                    merchant: entry.merchant,
                    createdAt: TransferFormat.date(fromInstant: entry.createdAt).map { LocalValues.timestamp(from: $0) } ?? timestamp
                ).insert(db)
                for line in entry.lines {
                    try LocalJournalLineRow(
                        id: UUID().uuidString,
                        entryId: entryId,
                        accountId: accountIdByKey[line.accountKey]!,
                        debitCents: line.debitCents,
                        creditCents: line.creditCents,
                        memo: line.memo
                    ).insert(db)
                }
                let participantIds = entry.participants.compactMap { userIdByPersonKey[$0.key] }
                for userId in participantIds {
                    try LocalEntryParticipantRow(
                        id: UUID().uuidString, entryId: entryId,
                        userId: userId, createdAt: timestamp
                    ).insert(db)
                }
                // Photos: at most 9 per entry, known photo types only,
                // missing files reported (the writeChunk staging rules).
                for file in entry.attachments.prefix(TransferFormat.maxPhotosPerEntry) {
                    let bytes = source.photos[file.file]
                    guard let bytes else {
                        issues.append("\(where_)：照片 \(file.file) 在文件里缺失，这些照片不会导入")
                        continue
                    }
                    guard TransferFormat.photoMediaTypes.contains(file.mimeType) else { continue }
                    let attachmentId = UUID().uuidString
                    let fileName = "\(attachmentId).\(TransferFormat.fileExtension(forMimeType: file.mimeType))"
                    try bytes.write(to: attachmentsDirectory.appendingPathComponent(fileName), options: .atomic)
                    try LocalAttachmentRow(
                        id: attachmentId, entryId: entryId,
                        mimeType: file.mimeType, size: bytes.count,
                        hash: LocalAttachmentStore.sha256Hex(bytes),
                        filePath: fileName, createdAt: timestamp,
                        pendingSync: true
                    ).insert(db)
                    createdPhotos += 1
                }
                createdEntries += 1
            }
            ledger.lastEntryNo = entryNo
            ledger.updatedAt = LocalValues.timestamp(from: Date())
            try ledger.update(db)

            return Resolution(
                createdAccounts: createdBookAccounts,
                createdProjects: createdProjects,
                createdPeople: createdPeople,
                createdEntries: createdEntries,
                createdPhotos: createdPhotos,
                skippedEntries: skippedEntries,
                issues: issues
            )
        }
        return (ledgerId, resolution)
    }

    private func insertAccount(
        _ source: TransferAccount,
        ledgerId: String,
        parentId: String?,
        realAccountIdByKey: [String: String],
        accountIdByKey: inout [String: String],
        timestamp: String,
        db: Database
    ) throws {
        let id = UUID().uuidString
        try LocalBookAccountRow(
            id: id,
            ledgerId: ledgerId,
            // Kept EXACTLY as the document carried it (nil stays nil): the
            // client renders seeded accounts' localized labels from `code`
            // only while the name is unset — writing the code into the
            // name (the server import's `?? code` rule) would freeze the
            // raw English string into the row and break AC6.1's content
            // parity. The server-side placeholder exists for its xlsx
            // rendering; the local row has no such consumer.
            name: source.name,
            code: source.code,
            type: source.type,
            sortOrder: source.sortOrder,
            parentId: parentId,
            status: source.status,
            icon: source.icon,
            flags: LocalBookAccountRow.build(flags: source.flags),
            meta: source.meta?.jsonText,
            realAccountId: source.realAccountKey.flatMap { realAccountIdByKey[$0] },
            createdAt: timestamp,
            updatedAt: timestamp
        ).insert(db)
        accountIdByKey[source.key] = id
    }

    private func upsertBudgetYear(ledgerId: String, year: Int, cents: Int, db: Database) throws {
        let existing = try LocalBudgetYearRow.filter(
            Column("ledger_id") == ledgerId && Column("year") == year
        ).fetchOne(db)
        if var row = existing {
            row.cents = cents
            try row.update(db)
        } else {
            try LocalBudgetYearRow(
                id: UUID().uuidString, ledgerId: ledgerId, year: year, cents: cents
            ).insert(db)
        }
    }

    private func upsertBudgetMonthOverride(yearRowId: String, month: Int, cents: Int, db: Database) throws {
        let existing = try LocalBudgetMonthOverrideRow.filter(
            Column("budget_year_id") == yearRowId && Column("month") == month
        ).fetchOne(db)
        if var row = existing {
            row.cents = cents
            try row.update(db)
        } else {
            try LocalBudgetMonthOverrideRow(
                id: UUID().uuidString, budgetYearId: yearRowId, month: month, cents: cents
            ).insert(db)
        }
    }

    private func upsertCategoryBudget(ledgerId: String, year: Int, accountId: String, cents: Int, db: Database) throws {
        let existing = try LocalCategoryBudgetRow.filter(
            Column("ledger_id") == ledgerId
                && Column("year") == year
                && Column("account_id") == accountId
        ).fetchOne(db)
        if var row = existing {
            row.cents = cents
            try row.update(db)
        } else {
            try LocalCategoryBudgetRow(
                id: UUID().uuidString, ledgerId: ledgerId,
                accountId: accountId, year: year, cents: cents
            ).insert(db)
        }
    }
}
