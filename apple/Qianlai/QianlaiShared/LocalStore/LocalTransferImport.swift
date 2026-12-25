//
//  LocalTransferImport.swift
//  Qianlai
//

import Foundation
import GRDB

/// Imports a transfer document into a local ledger — the cloud→local half
/// of the one transfer format (C5), mirroring the server's import
/// (`import.service.ts` + `normalize.ts`) in both modes:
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
/// `importAsLocalLedger` is the new-ledger mode (T3.3, F6 — the restore);
/// `mergeIntoLocalLedger` is the merge mode (ISSUE-477 — the「导入到当前
/// 账本」landing for a local ledger), resolving accounts / projects /
/// people against the target and skipping entries already there. Both
/// share one per-entry write method so the mirrored semantics only exist
/// once.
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

    /// A parsed transfer file: the document plus the archive's photo and
    /// member-avatar bytes (entry-name → bytes, prefix stripped).
    struct Source {
        var document: LedgerExportDocument
        var photos: [String: Data]
        /// The `members/` entries' avatar bytes (ISSUE-639), keyed by the
        /// `TransferMember.avatarFile` references. Empty for a bare
        /// document or a no-avatars archive.
        var avatars: [String: Data]
        var kind: String

        init(
            document: LedgerExportDocument,
            photos: [String: Data],
            avatars: [String: Data] = [:],
            kind: String
        ) {
            self.document = document
            self.photos = photos
            self.avatars = avatars
            self.kind = kind
        }
    }

    enum ImportError: LocalizedError {
        case unrecognizedFormat
        case emptyArchive
        case versionTooNew(Int)
        case malformed(String)
        case targetUnavailable
        case mergeBlocked([String])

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
            case .targetUnavailable:
                return "目标账本不存在或已归档，无法导入"
            case .mergeBlocked(let problems):
                return "文件无法导入：\(problems.joined(separator: "；"))"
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
            var avatars: [String: Data] = [:]
            var documentData: Data?
            for entry in entries {
                if entry.name == TransferFormat.documentEntry {
                    documentData = entry.data
                } else if entry.name.hasPrefix(TransferFormat.photoPrefix) {
                    photos[String(entry.name.dropFirst(TransferFormat.photoPrefix.count))] = entry.data
                } else if entry.name.hasPrefix(TransferFormat.memberAvatarPrefix) {
                    avatars[String(entry.name.dropFirst(TransferFormat.memberAvatarPrefix.count))] = entry.data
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
                avatars: avatars,
                kind: "archive"
            )
        }
        guard let text = String(data: data, encoding: .utf8), text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") else {
            throw ImportError.unrecognizedFormat
        }
        return Source(document: try parseDocument(data), photos: [:], avatars: [:], kind: "document")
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
        /// Merge-only: entries skipped because the target already carries
        /// them (fingerprint match, 拍板① — the server merge's `skipped`).
        /// A new-ledger import has nothing to dedupe against: always 0.
        var duplicates: Int = 0
        var issues: [String]
    }

    /// People first: members, then every participant/payer the entries
    /// name (fromDocument's collection rule — a payer who has since
    /// left the roster still has to resolve to somebody).
    private static func collectPeople(
        from document: LedgerExportDocument
    ) -> [(key: String, name: String, email: String?)] {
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
        return people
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

        let people = Self.collectPeople(from: document)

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
                let rowId = UUID().uuidString
                let roster = try importedMemberExtras(
                    document: document, personKey: person.key,
                    rowId: rowId, avatars: source.avatars
                )
                try LocalLedgerMemberRow(
                    id: rowId, ledgerId: ledgerId,
                    userId: userId, role: "viewer", createdAt: timestamp,
                    archivedAt: roster.archivedAt, avatar: roster.avatarFile
                ).insert(db)
                // The v5 side table keeps the name/email the document
                // carried (export + upgrade read it back) — insert-if-
                // absent: an earlier import/merge of the same document
                // already wrote the row (UNIQUE user_id).
                try ensureMemberNameRow(person, db: db)
                userIdByPersonKey[person.key] = userId
                createdPeople += 1
            }

            // Real accounts: match by NAME against everything this
            // install owns (the server's writeRealAccounts — the master
            // list is the user's own private records). Shared with merge.
            let realAccountIdByKey = try writeRealAccounts(
                document, ownerId: ownerId, timestamp: timestamp, db: db
            )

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
            // Upserted: merge lands in a ledger that may already carry
            // chips, and the UNIQUE user+scope row would refuse an insert.
            if let quickEntry = document.preferences.first(where: { $0.key == "quickEntry" }),
               case .object(let quickEntryObject) = quickEntry.value,
               let chipValue = quickEntryObject.pairs.first(where: { $0.0 == "chipFields" })?.1,
               case .array(let chips) = chipValue,
               chips.allSatisfy({ if case .string = $0 { true } else { false } })
            {
                try upsertQuickEntryPreference(
                    userId: ownerId, ledgerId: ledgerId,
                    value: quickEntry.value, timestamp: timestamp, db: db
                )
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
                guard TransferFormat.date(fromInstant: entry.date) != nil else {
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

                createdPhotos += try writeEntry(
                    entry,
                    ledgerId: ledgerId, ownerId: ownerId,
                    entryNo: &entryNo,
                    accountIdByKey: accountIdByKey,
                    projectIdByKey: projectIdByKey,
                    userIdByPersonKey: userIdByPersonKey,
                    photos: source.photos,
                    attachmentsDirectory: attachmentsDirectory,
                    timestamp: timestamp,
                    issues: &issues,
                    db: db
                )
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

    // MARK: - Shared write paths (import-as-new + merge)

    /// Real accounts: match by NAME against everything this install owns
    /// (the server's writeRealAccounts — the master list is the user's own
    /// private records), creating the rest. Shared by both modes.
    private func writeRealAccounts(
        _ document: LedgerExportDocument,
        ownerId: String,
        timestamp: String,
        db: Database
    ) throws -> [String: String] {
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
        return realAccountIdByKey
    }

    /// One entry's landing — the piece both modes share (the server's
    /// postEntryInTransaction + writeChunk photo staging, mirrored once so
    /// the two call sites can't drift). Validation already let this entry
    /// through: a readable date, lines ≥ 2, every account key resolved,
    /// debit == credit. `entryNo` advances here (file order, off the
    /// ledger's counter); returns the photos written. Photos report their
    /// own misses unless `reportsMissingPhotos` is off — merge checks
    /// them at review time instead (the server preview's job).
    private func writeEntry(
        _ entry: TransferEntry,
        ledgerId: String,
        ownerId: String,
        entryNo: inout Int,
        accountIdByKey: [String: String],
        projectIdByKey: [String: String],
        userIdByPersonKey: [String: String],
        photos: [String: Data],
        attachmentsDirectory: URL,
        timestamp: String,
        reportsMissingPhotos: Bool = true,
        issues: inout [String],
        db: Database
    ) throws -> Int {
        let where_ = "entry:\(entry.key)"
        // Both call sites validate the date before handing the entry over,
        // but this method owns its invariant instead of trusting them —
        // an unreachable failure fails the transaction loudly (rollback),
        // never crashes mid-write.
        guard let date = TransferFormat.date(fromInstant: entry.date) else {
            throw ImportError.malformed("流水 \(entry.key)：日期无法识别")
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
        var createdPhotos = 0
        for file in entry.attachments.prefix(TransferFormat.maxPhotosPerEntry) {
            let bytes = photos[file.file]
            guard let bytes else {
                if reportsMissingPhotos {
                    issues.append("\(where_)：照片 \(file.file) 在文件里缺失，这些照片不会导入")
                }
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
        return createdPhotos
    }

    /// The v5 member-name side table is install-wide — `user_id` is its
    /// PRIMARY KEY (one row per person id ever seen in a local ledger;
    /// the export reads it back). The same document's people therefore
    /// meet rows an earlier import into ANY ledger already wrote: a
    /// plain INSERT crashes the whole transaction on that second
    /// encounter (UNIQUE user_id — re-importing a backup or merging it
    /// into another ledger). Insert-if-absent: the first name/email an
    /// id arrived with stays the record (the sync registry's rule).
    private func ensureMemberNameRow(
        _ person: (key: String, name: String, email: String?),
        db: Database
    ) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO \(LocalMemberNameRow.databaseTableName)
                    (user_id, name, email) VALUES (?, ?, ?)
                """,
            arguments: [person.key, person.name, person.email]
        )
    }

    /// The roster fields an imported member row carries from the document
    /// (ISSUE-639): the archive stamp, and the avatar — when the zip
    /// brought the bytes — written under the NEW row's canonical file
    /// name. Both degrade silently: a pre-roster document (or a
    /// no-photos export) imports a plain active, faceless member.
    private func importedMemberExtras(
        document: LedgerExportDocument,
        personKey: String,
        rowId: String,
        avatars: [String: Data]
    ) throws -> (archivedAt: String?, avatarFile: String?) {
        guard let member = document.members.first(where: { $0.key == personKey }) else {
            return (nil, nil)
        }
        var avatarFile: String?
        if let reference = member.avatarFile, let bytes = avatars[reference] {
            avatarFile = try LocalAvatarStore().write(memberRowId: rowId, data: bytes)
        }
        return (member.archivedAt, avatarFile)
    }

    /// The ledger-scope quickEntry preference, upserted — merge lands in a
    /// ledger that may already carry chips and the UNIQUE user+scope row
    /// would refuse an insert; a fresh import has nothing to collide with,
    /// so both modes share the upsert.
    private func upsertQuickEntryPreference(
        userId: String,
        ledgerId: String,
        value: TransferJSONValue,
        timestamp: String,
        db: Database
    ) throws {
        let data = TransferJSONValue.object(TransferJSONObject(pairs: [("quickEntry", value)]))
        let text = data.jsonText ?? "{}"
        let existing = try LocalPreferenceRow.filter(
            Column("user_id") == userId
                && Column("scope_type") == "ledger"
                && Column("scope_id") == ledgerId
        ).fetchOne(db)
        if var row = existing {
            row.data = text
            row.updatedAt = timestamp
            try row.update(db)
        } else {
            try LocalPreferenceRow(
                id: UUID().uuidString, userId: userId,
                scopeType: "ledger", scopeId: ledgerId,
                data: text,
                createdAt: timestamp, updatedAt: timestamp
            ).insert(db)
        }
    }

    // MARK: - Merge into an existing local ledger (ISSUE-477)

    /// The merge's entry cap — the server merge's own guard
    /// (`MAX_IMPORT_ENTRIES`, 20,000): a merge appends into a ledger the
    /// user is actively using, so a too-big file refuses at preview
    /// instead of silently landing. Import-as-new keeps no cap (SQLite
    /// takes one atomic transaction; a too-big-to-upgrade ledger is
    /// AC5.2's business at upgrade time).
    static let maxMergeEntries = 20_000

    /// What a merge will do — the preview's numbers. The write phase
    /// re-derives the same review inside its transaction, so the commit
    /// lands exactly what the preview counted (the server's
    /// entriesToPost discipline: same bytes, same derivation).
    struct MergePlan {
        var targetName: String
        var targetCurrency: String
        var entriesTotal: Int
        var importable: Int
        var duplicates: Int
        var accountsInFile: Int
        var projectsInFile: Int
        var peopleInFile: Int
        var photosInFile: Int
        var blocking: [String]
        var issues: [String]
    }

    /// The merge dedupe key — the server's `entryFingerprint` field
    /// contract (拍板①): local day + memo + merchant + project NAME + the
    /// lines against each account's stable identity, sorted. Structured
    /// equality — the fields are the contract, the server's sha256 is its
    /// rendering. The target side reads the stored `date_day_key` column;
    /// the incoming side computes it with the same local-offset rule the
    /// write path stamps, so both sides derive from one rule.
    private struct MergeFingerprint: Hashable {
        var dayKey: String
        var memo: String
        var merchant: String
        var projectName: String
        var lines: [String]

        init(
            dayKey: String,
            memo: String?,
            merchant: String?,
            projectName: String?,
            lines: [(identity: String, debitCents: Int, creditCents: Int)]
        ) {
            self.dayKey = dayKey
            self.memo = memo ?? ""
            self.merchant = merchant ?? ""
            self.projectName = projectName ?? ""
            self.lines = lines
                .map { "\($0.identity):\($0.debitCents):\($0.creditCents)" }
                .sorted()
        }
    }

    /// A row's stable identity — the server's `accountIdentityOf`: the
    /// seeded set's permanent `code`, else the user's own (type, name).
    private static func accountIdentity(code: String?, type: String, name: String?) -> String {
        if let code { return "code:\(code)" }
        return "name:\(type):\(name ?? "")"
    }

    private static func accountIdentity(of account: TransferAccount) -> String {
        accountIdentity(code: account.code, type: account.type, name: account.name)
    }

    /// The merge target's resolve/review inputs — the reads both the
    /// preview and the write transaction run. Refuses a missing or
    /// archived target (the server's resolveTargetLedger guard).
    private struct MergeTargetContext {
        var ledger: LocalLedgerRow
        var accounts: [LocalBookAccountRow]
        var roster: [(userId: String, name: String?, email: String?)]
        var projects: [LocalProjectRow]
        var fingerprints: Set<MergeFingerprint>
    }

    private func readMergeContext(
        ledgerId: String,
        db: Database
    ) throws -> MergeTargetContext {
        guard let ledger = try LocalLedgerRow.fetchOne(db, key: ledgerId),
              ledger.status == "active"
        else { throw ImportError.targetUnavailable }
        let accounts = try LocalBookAccountRow
            .filter(Column("ledger_id") == ledgerId)
            .fetchAll(db)
        let members = try LocalLedgerMemberRow
            .filter(Column("ledger_id") == ledgerId)
            .fetchAll(db)
        // The roster's names/emails live on the v5 side table (member
        // rows carry the id only) — the maps resolvePeople matches against.
        var nameByUserId: [String: (name: String, email: String?)] = [:]
        let memberIds = members.map(\.userId)
        if !memberIds.isEmpty {
            let placeholders = memberIds.map { _ in "?" }.joined(separator: ",")
            let nameRows = try LocalMemberNameRow.fetchAll(
                db,
                sql: "SELECT * FROM \(LocalMemberNameRow.databaseTableName) WHERE user_id IN (\(placeholders))",
                arguments: StatementArguments(memberIds)
            )
            for row in nameRows {
                nameByUserId[row.userId] = (row.name, row.email)
            }
        }
        let roster = members.map { member in
            (userId: member.userId,
             name: nameByUserId[member.userId]?.name,
             email: nameByUserId[member.userId]?.email)
        }
        let projects = try LocalProjectRow
            .filter(Column("ledger_id") == ledgerId)
            .fetchAll(db)
        let fingerprints = try Self.targetFingerprints(
            ledgerId: ledgerId, accounts: accounts, projects: projects, db: db
        )
        return MergeTargetContext(
            ledger: ledger, accounts: accounts, roster: roster,
            projects: projects, fingerprints: fingerprints
        )
    }

    /// The target's entry fingerprints — the rows' stored day key, each
    /// line's account identity, the project's name (the server's
    /// existingEntryFingerprints, read off the local rows).
    private static func targetFingerprints(
        ledgerId: String,
        accounts: [LocalBookAccountRow],
        projects: [LocalProjectRow],
        db: Database
    ) throws -> Set<MergeFingerprint> {
        let identityByAccountId = Dictionary(
            accounts.map {
                ($0.id, accountIdentity(code: $0.code, type: $0.type, name: $0.name))
            },
            uniquingKeysWith: { first, _ in first }
        )
        let projectNameById = Dictionary(
            projects.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let entryRows = try LocalJournalEntryRow
            .filter(Column("ledger_id") == ledgerId)
            .fetchAll(db)
        guard !entryRows.isEmpty else { return [] }
        let entryIds = entryRows.map(\.id)
        let placeholders = entryIds.map { _ in "?" }.joined(separator: ",")
        let lineRows = try LocalJournalLineRow.fetchAll(
            db,
            sql: "SELECT * FROM \(LocalJournalLineRow.databaseTableName) WHERE entry_id IN (\(placeholders))",
            arguments: StatementArguments(entryIds)
        )
        var linesByEntry: [String: [(identity: String, debitCents: Int, creditCents: Int)]] = [:]
        for line in lineRows {
            linesByEntry[line.entryId, default: []].append((
                identity: identityByAccountId[line.accountId] ?? line.accountId,
                debitCents: line.debitCents,
                creditCents: line.creditCents
            ))
        }
        var fingerprints = Set<MergeFingerprint>()
        for row in entryRows {
            fingerprints.insert(MergeFingerprint(
                dayKey: row.dateDayKey,
                memo: row.memo,
                merchant: row.merchant,
                projectName: row.projectId.flatMap { projectNameById[$0] },
                lines: linesByEntry[row.id] ?? []
            ))
        }
        return fingerprints
    }

    /// The resolve/review output: what the preview reports (the plan) plus
    /// what the write phase executes (reuses, creations, survivors).
    private struct MergeReview {
        var plan: MergePlan
        var accountIdReuseByKey: [String: String]
        var accountsToCreate: [TransferAccount]
        var projectIdReuseByKey: [String: String]
        var projectsToCreate: [TransferProject]
        var userIdByPersonKey: [String: String]
        var peopleToCreate: [(key: String, name: String, email: String?)]
        var entriesToWrite: [TransferEntry]
        var skippedEntries: Int
        var duplicates: Int
        var issues: [String]
    }

    /// Resolve + review for a merge, over the target context — the pure
    /// derivation both the preview and the write transaction run, so the
    /// two can't drift (the server's prepareImport resolve*/reviewEntries,
    /// mirrored once). Bad rows skip with an issue and never cost the
    /// rest; entries the target already carries count as duplicates
    /// (拍板①) and drop from the write. File-level blockers refuse the
    /// commit at preview without touching the target.
    private func resolveAndReviewMerge(
        document: LedgerExportDocument,
        photos: [String: Data],
        target: MergeTargetContext,
        ownerId: String,
        importerEmail: String?,
        importerName: String?
    ) -> MergeReview {
        var issues: [String] = []
        var blocking: [String] = []

        // File-level guards, the server merge's own.
        if document.entries.count > Self.maxMergeEntries {
            blocking.append("流水条数 \(document.entries.count) 超过 \(Self.maxMergeEntries) 上限")
        }
        for account in document.accounts {
            if account.name == nil && account.code == nil {
                blocking.append("账户表中存在既没有名称也没有内置编码的账户，无法导入")
                break
            }
        }

        // Accounts resolve by `code` first (the seeded set's permanent
        // identity, the same key client renames rely on), then by
        // (type, name) for the user's own categories; only what's left is
        // created (resolveAccounts).
        var byCode: [String: String] = [:]
        var byTypeName: [String: String] = [:]
        for account in target.accounts {
            if let code = account.code { byCode[code] = account.id }
            byTypeName["\(account.type):\(account.name ?? account.code ?? "")"] = account.id
        }
        var accountIdReuseByKey: [String: String] = [:]
        var accountsToCreate: [TransferAccount] = []
        for account in document.accounts {
            let existing = account.code.flatMap { byCode[$0] }
                ?? byTypeName["\(account.type):\(account.name ?? "")"]
            if let existing {
                accountIdReuseByKey[account.key] = existing
                // A later same-identity sibling reuses the same target
                // account (resolveAccounts' map seeding).
                if let code = account.code { byCode[code] = existing }
                byTypeName["\(account.type):\(account.name ?? "")"] = existing
            } else {
                accountsToCreate.append(account)
            }
        }

        // Projects resolve by name, first match consumed — a second
        // same-named project creates (resolveProjects' map delete).
        var projectIdReuseByKey: [String: String] = [:]
        var projectsToCreate: [TransferProject] = []
        var projectsByName: [String: String] = [:]
        for project in target.projects {
            projectsByName[project.name] = project.id
        }
        for project in document.projects {
            if let existing = projectsByName.removeValue(forKey: project.name) {
                projectIdReuseByKey[project.key] = existing
            } else {
                projectsToCreate.append(project)
            }
        }

        // People: the importer's own keys resolve onto the install
        // identity (C8 — import-as-new's pre-seed, email then email-less
        // name), the rest match the target roster by email then by name
        // (resolvePeople — never against any wider user table), and the
        // leftovers become viewer rows. No virtual-member cap: the roster
        // surface doesn't exist for local ledgers (import-as-new's same
        // documented deviation).
        let people = Self.collectPeople(from: document)
        var userIdByPersonKey: [String: String] = [:]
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
        var rosterByEmail: [String: String] = [:]
        var rosterByName: [String: String] = [:]
        for member in target.roster {
            if let email = member.email { rosterByEmail[email.lowercased()] = member.userId }
            if let name = member.name { rosterByName[name] = member.userId }
        }
        var peopleToCreate: [(key: String, name: String, email: String?)] = []
        for person in people {
            if userIdByPersonKey[person.key] == ownerId || person.key == ownerId {
                // The document's owner person IS the install identity on a
                // round trip (import-as-new's rule — no second member row).
                userIdByPersonKey[person.key] = ownerId
                continue
            }
            if let email = person.email, let existing = rosterByEmail[email.lowercased()] {
                userIdByPersonKey[person.key] = existing
                continue
            }
            if let existing = rosterByName[person.name] {
                userIdByPersonKey[person.key] = existing
                continue
            }
            peopleToCreate.append(person)
        }

        // Entry review (reviewEntries' checks, plus the local date rule
        // import-as-new applies first — a readable date is what the
        // fingerprint and the write both need). Project markers and
        // missing photos warn without skipping; a fingerprint hit skips
        // the entry as a duplicate.
        let usableAccountKeys = Set(accountIdReuseByKey.keys).union(accountsToCreate.map(\.key))
        let projectKeys = Set(projectIdReuseByKey.keys).union(projectsToCreate.map(\.key))
        let projectNameByKey = Dictionary(
            document.projects.map { ($0.key, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let identityByKey = Dictionary(
            document.accounts.map { ($0.key, Self.accountIdentity(of: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        var importable = 0
        var duplicates = 0
        var skippedEntries = 0
        var entriesToWrite: [TransferEntry] = []
        for entry in document.entries {
            let where_ = "entry:\(entry.key)"
            guard let date = TransferFormat.date(fromInstant: entry.date) else {
                skippedEntries += 1
                issues.append("\(where_)：日期无法识别，已跳过")
                continue
            }
            if entry.lines.count < 2 {
                skippedEntries += 1
                issues.append("\(where_)：一笔流水至少需要两行分录")
                continue
            }
            var debit = 0
            var credit = 0
            var broken = false
            for line in entry.lines {
                guard usableAccountKeys.contains(line.accountKey) else {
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
            if let projectKey = entry.projectKey, !projectKeys.contains(projectKey) {
                issues.append("\(where_)：项目键 \(projectKey) 不在项目表里，这条流水的项目标记将丢失")
            }
            let missingHere = entry.attachments.filter { photos[$0.file] == nil }
            if !missingHere.isEmpty {
                issues.append("\(where_)：\(missingHere.count) 张照片在文件里缺失，这些照片不会导入")
            }
            let fingerprint = MergeFingerprint(
                dayKey: LocalAggregation.localDayKey(date, tzOffsetMinutes: AppDates.localTzOffsetMinutes),
                memo: entry.memo,
                merchant: entry.merchant,
                projectName: entry.projectKey.flatMap { projectNameByKey[$0] },
                lines: entry.lines.map { line in
                    (identity: identityByKey[line.accountKey] ?? line.accountKey,
                     debitCents: line.debitCents,
                     creditCents: line.creditCents)
                }
            )
            if target.fingerprints.contains(fingerprint) {
                duplicates += 1
                continue
            }
            importable += 1
            entriesToWrite.append(entry)
        }

        return MergeReview(
            plan: MergePlan(
                targetName: target.ledger.name,
                targetCurrency: target.ledger.currency,
                entriesTotal: document.entries.count,
                importable: importable,
                duplicates: duplicates,
                accountsInFile: document.accounts.count,
                projectsInFile: document.projects.count,
                peopleInFile: document.members.count,
                photosInFile: document.entries.reduce(0) { $0 + $1.attachments.count },
                blocking: blocking,
                issues: issues
            ),
            accountIdReuseByKey: accountIdReuseByKey,
            accountsToCreate: accountsToCreate,
            projectIdReuseByKey: projectIdReuseByKey,
            projectsToCreate: projectsToCreate,
            userIdByPersonKey: userIdByPersonKey,
            peopleToCreate: peopleToCreate,
            entriesToWrite: entriesToWrite,
            skippedEntries: skippedEntries,
            duplicates: duplicates,
            issues: issues
        )
    }

    /// The merge preview: resolve + review against the target, read-only —
    /// nothing is written. The store surfaces the plan's numbers; the
    /// commit re-derives the same review inside its transaction.
    func planMerge(
        source: Source,
        ledgerId: String,
        ownerId: String
    ) async throws -> MergePlan {
        let document = source.document
        return try await database.writer.read { db in
            let target = try readMergeContext(ledgerId: ledgerId, db: db)
            return resolveAndReviewMerge(
                document: document,
                photos: source.photos,
                target: target,
                ownerId: ownerId,
                importerEmail: nil,
                importerName: nil
            ).plan
        }
    }

    /// Merges the source into the EXISTING local ledger (F2): resolve
    /// against the target's accounts / projects / roster, skip entries
    /// already there (fingerprint, 拍板①), write the survivors with fresh
    /// ids off the target's counter — all in ONE write transaction, so a
    /// failure leaves the target untouched (AC7: no half-merged state).
    /// The ledger's own name / description / currency / status are never
    /// touched (the server merge's target rules).
    @discardableResult
    func mergeIntoLocalLedger(
        source: Source,
        ledgerId: String,
        ownerId: String,
        importerEmail: String? = nil,
        importerName: String? = nil,
        now: Date = Date()
    ) async throws -> Resolution {
        let document = source.document
        let timestamp = LocalValues.timestamp(from: now)
        return try await database.writer.write { db in
            let target = try readMergeContext(ledgerId: ledgerId, db: db)
            var review = resolveAndReviewMerge(
                document: document,
                photos: source.photos,
                target: target,
                ownerId: ownerId,
                importerEmail: importerEmail,
                importerName: importerName
            )
            // The commit refuses what the preview marked blocking — the
            // server's commitImport guard, mirrored (the sheet also
            // disables the button; this is the belt to those braces).
            if !review.plan.blocking.isEmpty {
                throw ImportError.mergeBlocked(review.plan.blocking)
            }
            var issues = review.issues

            // Real accounts: the install's own master list (shared path).
            let realAccountIdByKey = try writeRealAccounts(
                document, ownerId: ownerId, timestamp: timestamp, db: db
            )

            // Accounts: the reuses seed the key map FIRST — without this,
            // a merged entry's lines would resolve to nothing and the
            // entry would be dropped without a word (writeAccounts). The
            // creations land parents-first, orphans as roots with a note.
            var accountIdByKey: [String: String] = review.accountIdReuseByKey
            var createdBookAccounts = 0
            var pending = review.accountsToCreate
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

            // People: the review's leftovers become viewer rows carrying
            // the document's ids so participant tags survive (writePeople).
            // The name row is insert-if-absent — a person an earlier
            // import into another ledger recorded already has one
            // (the table's UNIQUE user_id), and that record stays.
            // ISSUE-639: the document's archive stamp and avatar ride
            // along (the shared `importedMemberExtras`).
            var createdPeople = 0
            for person in review.peopleToCreate {
                let rowId = UUID().uuidString
                let roster = try importedMemberExtras(
                    document: document, personKey: person.key,
                    rowId: rowId, avatars: source.avatars
                )
                try LocalLedgerMemberRow(
                    id: rowId, ledgerId: ledgerId,
                    userId: person.key, role: "viewer", createdAt: timestamp,
                    archivedAt: roster.archivedAt, avatar: roster.avatarFile
                ).insert(db)
                try ensureMemberNameRow(person, db: db)
                review.userIdByPersonKey[person.key] = person.key
                createdPeople += 1
            }

            // Projects: reuses ride their target ids; the rest are created
            // with their member rows (writeProjects).
            var projectIdByKey: [String: String] = review.projectIdReuseByKey
            var createdProjects = 0
            for project in review.projectsToCreate {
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
                    if let userId = review.userIdByPersonKey[memberKey] {
                        try LocalProjectMemberRow(
                            id: UUID().uuidString, projectId: id,
                            userId: userId, createdAt: timestamp
                        ).insert(db)
                    }
                }
            }

            // Budgets: the upsert helpers take existing rows as updates —
            // the server's writeBudgets over a ledger that has its own.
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

            // The excluded-category list maps through the resolved ids and
            // overwrites only when the file carries one (the server's
            // setExcludedAccountIds guard) — a file without the key keeps
            // the ledger's own list.
            var ledger = target.ledger
            let excludedIds = document.budgetExcludedAccountKeys.compactMap { accountIdByKey[$0] }
            if !excludedIds.isEmpty {
                ledger.budgetExcludedAccountIds = LocalLedgerRow.build(excludedAccountIds: excludedIds)
                try ledger.update(db)
            }

            // Preferences: quickEntry upsert (merge may hit the existing
            // chips row — the UNIQUE user+scope key).
            if let quickEntry = document.preferences.first(where: { $0.key == "quickEntry" }),
               case .object(let quickEntryObject) = quickEntry.value,
               let chipValue = quickEntryObject.pairs.first(where: { $0.0 == "chipFields" })?.1,
               case .array(let chips) = chipValue,
               chips.allSatisfy({ if case .string = $0 { true } else { false } })
            {
                try upsertQuickEntryPreference(
                    userId: ownerId, ledgerId: ledgerId,
                    value: quickEntry.value, timestamp: timestamp, db: db
                )
            } else if document.preferences.contains(where: { $0.key == "quickEntry" }) {
                issues.append("preferences:quickEntry：快速录入偏好格式无法识别，已跳过")
            }

            // Entries: the review's survivors, fresh ids off the target's
            // counter in file order. Photos already reported their misses
            // at review time, so the write stays silent on them.
            let attachmentsDirectory = try LocalAttachmentStore.directory()
            var entryNo = ledger.lastEntryNo
            var createdPhotos = 0
            for entry in review.entriesToWrite {
                createdPhotos += try writeEntry(
                    entry,
                    ledgerId: ledgerId, ownerId: ownerId,
                    entryNo: &entryNo,
                    accountIdByKey: accountIdByKey,
                    projectIdByKey: projectIdByKey,
                    userIdByPersonKey: review.userIdByPersonKey,
                    photos: source.photos,
                    attachmentsDirectory: attachmentsDirectory,
                    timestamp: timestamp,
                    reportsMissingPhotos: false,
                    issues: &issues,
                    db: db
                )
            }

            ledger.lastEntryNo = entryNo
            ledger.updatedAt = LocalValues.timestamp(from: Date())
            try ledger.update(db)

            return Resolution(
                createdAccounts: createdBookAccounts,
                createdProjects: createdProjects,
                createdPeople: createdPeople,
                createdEntries: review.entriesToWrite.count,
                createdPhotos: createdPhotos,
                skippedEntries: review.skippedEntries,
                duplicates: review.duplicates,
                issues: issues
            )
        }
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
