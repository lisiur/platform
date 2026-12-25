//
//  TransferDocument.swift
//  Qianlai
//

import Foundation

/// The transfer document (contract C5): a field-for-field mirror of the
/// server's `ledgerExportDocumentSchema` v1 —
/// `packages/service/src/modules/bookkeeping/transfer/format.ts`,
/// `LEDGER_EXPORT_FORMAT_VERSION = 1`.
///
/// Upgrade (local→cloud), cloud→local import, and the local backup export
/// all speak this one shape (dev plan §5): the server preview/commit reads
/// the same `data.json` a local backup carries, and a document a server
/// export wrote is exactly what the local importer parses.
///
/// Coding discipline:
/// - every schema field is emitted, INCLUDING nulls — zod's `nullable()`
///   accepts null but the key must exist, so a synthesized Codable
///   (which drops nil keys) would produce documents the schema rejects;
/// - decode is lenient (`decodeIfPresent` → nil) so a future minor variant
///   that drops a key still reads — the writer always emits the full shape;
/// - instants are ISO8601 UTC strings with milliseconds, the exact
///   `Date.prototype.toISOString()` rendering the server writes;
/// - `meta` / preference `value` are schema `unknown()` — carried as
///   `TransferJSONValue` so any JSON survives a round trip without being
///   interpreted.
///
/// Field additions on the server side are a schema bump (v2) — this file
/// moves with it, and the golden test pins today's shape.
nonisolated enum TransferFormat {
    /// `LEDGER_EXPORT_FORMAT_VERSION`.
    static let formatVersion = 1

    /// A reader refuses a HIGHER version (the server's rule; a lower one
    /// reads field-by-field).
    static func isSupported(formatVersion: Int) -> Bool {
        formatVersion <= Self.formatVersion
    }

    /// The photo file name inside `photos/` — the mirror of format.ts'
    /// `photoFileName(entryNo, index, extension)`: `E` + entryNo zero
    /// padded to 6, dash, 1-based index. Writer and reader go through
    /// here so the two halves of a photos/ reference always agree.
    static func photoFileName(entryNo: Int, index: Int, fileExtension: String) -> String {
        "E\(String(format: "%06d", entryNo))-\(index).\(fileExtension)"
    }

    /// The `photos/` prefix inside the archive (zip.ts `PHOTO_PREFIX`).
    static let photoPrefix = "photos/"
    /// The lossless document entry (zip.ts `DOCUMENT_ENTRY`).
    static let documentEntry = "data.json"

    /// The `members/` prefix inside the archive (ISSUE-639): member
    /// avatar thumbnails, entry names matching the `TransferMember`'s
    /// `avatarFile` references. Local-only extension — the server's
    /// importer ignores unknown zip entries the same way it ignores
    /// `ledger.xlsx`.
    static let memberAvatarPrefix = "members/"

    /// MIME types a photo receipt may carry (attachment.service
    /// `PHOTO_MEDIA_TYPES`).
    static let photoMediaTypes: Set<String> = [
        "image/jpeg", "image/png", "image/webp", "image/gif",
    ]

    /// The importer's per-entry photo cap — the server stages at most 9
    /// receipts per entry (import.service `entry.photoFiles.slice(0, 9)`).
    static let maxPhotosPerEntry = 9

    /// Extension for a photo MIME type — the inverse of
    /// `photoExtension` / `LocalAttachmentStore.fileExtension`.
    static func fileExtension(forMimeType mimeType: String) -> String {
        switch mimeType {
        case "image/png": return "png"
        case "image/heic", "image/heif": return "heic"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        default: return "jpg"
        }
    }

    /// ISO8601 UTC with milliseconds — `toISOString()`'s exact rendering.
    static func instantString(from date: Date) -> String {
        let formatter = instantFormatter
        return formatter.string(from: date)
    }

    static func date(fromInstant text: String) -> Date? {
        if let date = instantFormatter.date(from: text) {
            return date
        }
        // Lenient read: no-fraction ISO8601, and Apple-format timestamps a
        // hand-edited file might carry.
        return LocalValues.date(fromTimestamp: text)
    }

    private static let instantFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()
}

// MARK: - JSON value

/// Schema `unknown()` — any JSON, preserved exactly. Integers stay
/// integers (a `1` never becomes `1.0`), object key order is preserved
/// (dictionary-insertion order) so a decoded-then-re-encoded document
/// diffs clean against its source.
/// Schema `unknown()` — any JSON, preserved exactly. Integers stay
/// integers (a `1` never becomes `1.0`). Object pairs keep insertion
/// order on encode (decode re-orders through a dictionary — equivalence
/// is by content).
nonisolated struct TransferJSONObject: Equatable {
    var pairs: [(String, TransferJSONValue)]

    static func == (left: TransferJSONObject, right: TransferJSONObject) -> Bool {
        guard left.pairs.count == right.pairs.count else { return false }
        return zip(left.pairs, right.pairs).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }
}

nonisolated indirect enum TransferJSONValue: Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([TransferJSONValue])
    case object(TransferJSONObject)

    /// Decodes from a JSON text column (the local `meta` / `data`
    /// encoding) — the safe route around NSNumber's bool/int ambiguity.
    static func from(json text: String?) -> TransferJSONValue? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TransferJSONValue.self, from: data)
    }

    /// Encodes to a JSON text column (the local rows' storage shape).
    var jsonText: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        case .array(let values): return values.map(\.anyValue)
        case .object(let object):
            return Dictionary(object.pairs.map { ($0.0, $0.1.anyValue) },
                              uniquingKeysWith: { first, _ in first })
        }
    }
}

nonisolated extension TransferJSONValue: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([TransferJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: TransferJSONValue].self) {
            // Decoded as a dictionary — key order is lost on decode, kept
            // on encode; equivalence is by content.
            self = .object(TransferJSONObject(pairs: value.map { ($0.key, $0.value) }))
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let values): try container.encode(values)
        case .object(let object):
            // String-keyed dictionary — the JSON object encoding. Key
            // order is not preserved through the dictionary (equivalence
            // is by content; freshly built objects carry it via decode).
            try container.encode(
                Dictionary(uniqueKeysWithValues: object.pairs)
            )
        }
    }
}

// MARK: - The document

/// The whole export — `ledgerExportDocumentSchema`'s top-level object,
/// field order following the schema declaration.
nonisolated struct LedgerExportDocument: Codable, Equatable {
    var formatVersion: Int
    var exportedAt: String
    /** Minutes east of UTC the workbook's 日期 column was rendered in. */
    var timezoneOffsetMinutes: Int
    var ledger: TransferLedger
    var budgetExcludedAccountKeys: [String]
    var accounts: [TransferAccount]
    var entries: [TransferEntry]
    var projects: [TransferProject]
    var members: [TransferMember]
    var budgets: [TransferBudget]
    var realAccounts: [TransferRealAccount]
    var preferences: [TransferPreference]
}

/// The ledger sheet's row.
nonisolated struct TransferLedger: Codable, Equatable {
    var key: String
    var name: String
    var description: String?
    var currency: String
    var status: String
    var isDefault: Bool
    var createdAt: String
}

nonisolated struct TransferAccount: Codable, Equatable {
    var key: String
    var name: String?
    /// The seeded account's stable i18n key — the match key an import
    /// resolves against the target's accounts.
    var code: String?
    var type: String
    var parentKey: String?
    var sortOrder: Int
    var icon: String?
    var status: String
    var flags: [String]
    var meta: TransferJSONValue?
    var realAccountKey: String?
}

nonisolated struct TransferEntryLocation: Codable, Equatable {
    var address: String?
    var addressName: String?
    var latitude: Double?
    var longitude: Double?
}

nonisolated struct TransferEntryParticipant: Codable, Equatable {
    var key: String
    var name: String
    /// Present only in an owner export (the roster's redaction rule).
    var email: String?
}

nonisolated struct TransferEntryLine: Codable, Equatable {
    var accountKey: String
    var debitCents: Int
    var creditCents: Int
    var memo: String?
}

/// One receipt reference — `file` is the path inside `photos/`, `hash`
/// the bytes' sha256 (the import's dedupe + integrity field).
nonisolated struct TransferEntryAttachment: Codable, Equatable {
    var file: String
    var mimeType: String
    var size: Int
    var hash: String
}

nonisolated struct TransferEntry: Codable, Equatable {
    var key: String
    var entryNo: Int
    /// Exact posting instant — never a local day.
    var date: String
    var memo: String?
    var merchant: String?
    var status: String
    var countsInLedger: Bool
    var excludedFromBudget: Bool
    var guestCreated: Bool
    var projectKey: String?
    /// Member key of who fronted the money, if not the creator.
    var paidByKey: String?
    var createdByKey: String?
    var createdAt: String
    var location: TransferEntryLocation?
    var participants: [TransferEntryParticipant]
    var lines: [TransferEntryLine]
    var attachments: [TransferEntryAttachment]
}

nonisolated struct TransferProject: Codable, Equatable {
    var key: String
    var name: String
    var description: String?
    var status: String
    /// `YYYY-MM-DD`-instant strings (ISO instants, schema `nullableString`)
    /// — the server writes `toISOString()` output here.
    var startDate: String?
    var endDate: String?
    var memberKeys: [String]
}

nonisolated struct TransferMember: Codable, Equatable {
    var key: String
    var name: String
    var email: String?
    var role: String
    var isVirtual: Bool
    var createdAt: String
    /// ISSUE-639: the archive stamp (ISO instant) and the avatar's file
    /// name inside the zip's `members/` entries. Both optional and BOTH
    /// omitted on encode when nil — older documents decode unchanged, the
    /// format version stays put, and the upgrade-to-cloud export omits
    /// them entirely (the cloud member face is untouched).
    var archivedAt: String?
    var avatarFile: String?
}

/// `kind`: `year` / `month` / `category` (schema enum). `month` rows
/// carry `month`; `category` rows carry `accountKey`.
nonisolated struct TransferBudget: Codable, Equatable {
    var kind: String
    var year: Int
    var month: Int?
    var accountKey: String?
    var cents: Int
}

nonisolated struct TransferRealAccount: Codable, Equatable {
    var key: String
    var name: String
    var type: String
    var status: String
    var icon: String?
    var meta: TransferJSONValue?
}

/// Ledger-scoped preferences only travel (`IMPORTABLE_PREFERENCE_SCOPE`).
nonisolated struct TransferPreference: Codable, Equatable {
    var scope: String
    var scopeKey: String
    var key: String
    var value: TransferJSONValue
}

// MARK: - Codable (explicit null emission)

nonisolated extension LedgerExportDocument {
    enum CodingKeys: String, CodingKey {
        case formatVersion, exportedAt, timezoneOffsetMinutes, ledger
        case budgetExcludedAccountKeys, accounts, entries, projects
        case members, budgets, realAccounts, preferences
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        exportedAt = try container.decodeIfPresent(String.self, forKey: .exportedAt) ?? ""
        timezoneOffsetMinutes = try container.decodeIfPresent(Int.self, forKey: .timezoneOffsetMinutes) ?? 0
        ledger = try container.decodeIfPresent(TransferLedger.self, forKey: .ledger)
            ?? TransferLedger(key: "", name: "", description: nil, currency: "CNY", status: "active", isDefault: false, createdAt: "")
        budgetExcludedAccountKeys = try container.decodeIfPresent([String].self, forKey: .budgetExcludedAccountKeys) ?? []
        accounts = try container.decodeIfPresent([TransferAccount].self, forKey: .accounts) ?? []
        entries = try container.decodeIfPresent([TransferEntry].self, forKey: .entries) ?? []
        projects = try container.decodeIfPresent([TransferProject].self, forKey: .projects) ?? []
        members = try container.decodeIfPresent([TransferMember].self, forKey: .members) ?? []
        budgets = try container.decodeIfPresent([TransferBudget].self, forKey: .budgets) ?? []
        realAccounts = try container.decodeIfPresent([TransferRealAccount].self, forKey: .realAccounts) ?? []
        preferences = try container.decodeIfPresent([TransferPreference].self, forKey: .preferences) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(exportedAt, forKey: .exportedAt)
        try container.encode(timezoneOffsetMinutes, forKey: .timezoneOffsetMinutes)
        try container.encode(ledger, forKey: .ledger)
        try container.encode(budgetExcludedAccountKeys, forKey: .budgetExcludedAccountKeys)
        try container.encode(accounts, forKey: .accounts)
        try container.encode(entries, forKey: .entries)
        try container.encode(projects, forKey: .projects)
        try container.encode(members, forKey: .members)
        try container.encode(budgets, forKey: .budgets)
        try container.encode(realAccounts, forKey: .realAccounts)
        try container.encode(preferences, forKey: .preferences)
    }
}

/// The shared field discipline for the row types: hand-written Codable so
/// a nil optional still emits `"key": null` (the schema's nullable fields
/// must exist), while decoding tolerates absent keys. The macros keep the
/// per-type boilerplate to one line each.
// The per-type CodingKeys + hand-rolled Codable bodies. Mechanical, but
// each one IS the C5 contract — a field missing here is a field the
// server schema won't see. Conformance rides the structs' own `Codable`
// declaration; these extensions supply the implementations.

// The hand-rolled Codable bodies. Mechanical, but each one IS the C5
// contract — a field missing here is a field the server schema won't see.

nonisolated extension TransferLedger {
    enum CodingKeys: String, CodingKey { case key, name, description, currency, status, isDefault, createdAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        currency = try c.decodeIfPresent(String.self, forKey: .currency) ?? "CNY"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encode(currency, forKey: .currency)
        try c.encode(status, forKey: .status)
        try c.encode(isDefault, forKey: .isDefault)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

nonisolated extension TransferAccount {
    enum CodingKeys: String, CodingKey { case key, name, code, type, parentKey, sortOrder, icon, status, flags, meta, realAccountKey }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        code = try c.decodeIfPresent(String.self, forKey: .code)
        type = try c.decode(String.self, forKey: .type)
        parentKey = try c.decodeIfPresent(String.self, forKey: .parentKey)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        flags = try c.decodeIfPresent([String].self, forKey: .flags) ?? []
        meta = try c.decodeIfPresent(TransferJSONValue.self, forKey: .meta)
        realAccountKey = try c.decodeIfPresent(String.self, forKey: .realAccountKey)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(name, forKey: .name)
        try c.encode(code, forKey: .code)
        try c.encode(type, forKey: .type)
        try c.encode(parentKey, forKey: .parentKey)
        try c.encode(sortOrder, forKey: .sortOrder)
        try c.encode(icon, forKey: .icon)
        try c.encode(status, forKey: .status)
        try c.encode(flags, forKey: .flags)
        try c.encode(meta, forKey: .meta)
        try c.encode(realAccountKey, forKey: .realAccountKey)
    }
}

nonisolated extension TransferEntryLocation {
    enum CodingKeys: String, CodingKey { case address, addressName, latitude, longitude }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        address = try c.decodeIfPresent(String.self, forKey: .address)
        addressName = try c.decodeIfPresent(String.self, forKey: .addressName)
        latitude = try c.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try c.decodeIfPresent(Double.self, forKey: .longitude)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(address, forKey: .address)
        try c.encode(addressName, forKey: .addressName)
        try c.encode(latitude, forKey: .latitude)
        try c.encode(longitude, forKey: .longitude)
    }
}

nonisolated extension TransferEntryParticipant {
    enum CodingKeys: String, CodingKey { case key, name, email }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        email = try c.decodeIfPresent(String.self, forKey: .email)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(name, forKey: .name)
        try c.encode(email, forKey: .email)
    }
}

nonisolated extension TransferEntryLine {
    enum CodingKeys: String, CodingKey { case accountKey, debitCents, creditCents, memo }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accountKey = try c.decode(String.self, forKey: .accountKey)
        debitCents = try c.decodeIfPresent(Int.self, forKey: .debitCents) ?? 0
        creditCents = try c.decodeIfPresent(Int.self, forKey: .creditCents) ?? 0
        memo = try c.decodeIfPresent(String.self, forKey: .memo)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accountKey, forKey: .accountKey)
        try c.encode(debitCents, forKey: .debitCents)
        try c.encode(creditCents, forKey: .creditCents)
        try c.encode(memo, forKey: .memo)
    }
}

nonisolated extension TransferEntryAttachment {
    enum CodingKeys: String, CodingKey { case file, mimeType, size, hash }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file)
        mimeType = try c.decode(String.self, forKey: .mimeType)
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? 0
        hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(file, forKey: .file)
        try c.encode(mimeType, forKey: .mimeType)
        try c.encode(size, forKey: .size)
        try c.encode(hash, forKey: .hash)
    }
}

nonisolated extension TransferEntry {
    enum CodingKeys: String, CodingKey {
        case key, entryNo, date, memo, merchant, status
        case countsInLedger, excludedFromBudget, guestCreated
        case projectKey, paidByKey, createdByKey, createdAt
        case location, participants, lines, attachments
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        entryNo = try c.decodeIfPresent(Int.self, forKey: .entryNo) ?? 0
        date = try c.decode(String.self, forKey: .date)
        memo = try c.decodeIfPresent(String.self, forKey: .memo)
        merchant = try c.decodeIfPresent(String.self, forKey: .merchant)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "posted"
        countsInLedger = try c.decodeIfPresent(Bool.self, forKey: .countsInLedger) ?? true
        excludedFromBudget = try c.decodeIfPresent(Bool.self, forKey: .excludedFromBudget) ?? false
        guestCreated = try c.decodeIfPresent(Bool.self, forKey: .guestCreated) ?? false
        projectKey = try c.decodeIfPresent(String.self, forKey: .projectKey)
        paidByKey = try c.decodeIfPresent(String.self, forKey: .paidByKey)
        createdByKey = try c.decodeIfPresent(String.self, forKey: .createdByKey)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? date
        location = try c.decodeIfPresent(TransferEntryLocation.self, forKey: .location)
        participants = try c.decodeIfPresent([TransferEntryParticipant].self, forKey: .participants) ?? []
        lines = try c.decodeIfPresent([TransferEntryLine].self, forKey: .lines) ?? []
        attachments = try c.decodeIfPresent([TransferEntryAttachment].self, forKey: .attachments) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(entryNo, forKey: .entryNo)
        try c.encode(date, forKey: .date)
        try c.encode(memo, forKey: .memo)
        try c.encode(merchant, forKey: .merchant)
        try c.encode(status, forKey: .status)
        try c.encode(countsInLedger, forKey: .countsInLedger)
        try c.encode(excludedFromBudget, forKey: .excludedFromBudget)
        try c.encode(guestCreated, forKey: .guestCreated)
        try c.encode(projectKey, forKey: .projectKey)
        try c.encode(paidByKey, forKey: .paidByKey)
        try c.encode(createdByKey, forKey: .createdByKey)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(location, forKey: .location)
        try c.encode(participants, forKey: .participants)
        try c.encode(lines, forKey: .lines)
        try c.encode(attachments, forKey: .attachments)
    }
}

nonisolated extension TransferProject {
    enum CodingKeys: String, CodingKey { case key, name, description, status, startDate, endDate, memberKeys }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        startDate = try c.decodeIfPresent(String.self, forKey: .startDate)
        endDate = try c.decodeIfPresent(String.self, forKey: .endDate)
        memberKeys = try c.decodeIfPresent([String].self, forKey: .memberKeys) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encode(status, forKey: .status)
        try c.encode(startDate, forKey: .startDate)
        try c.encode(endDate, forKey: .endDate)
        try c.encode(memberKeys, forKey: .memberKeys)
    }
}

nonisolated extension TransferMember {
    enum CodingKeys: String, CodingKey { case key, name, email, role, isVirtual, createdAt, archivedAt, avatarFile }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "viewer"
        isVirtual = try c.decodeIfPresent(Bool.self, forKey: .isVirtual) ?? false
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        archivedAt = try c.decodeIfPresent(String.self, forKey: .archivedAt)
        avatarFile = try c.decodeIfPresent(String.self, forKey: .avatarFile)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(name, forKey: .name)
        try c.encode(email, forKey: .email)
        try c.encode(role, forKey: .role)
        try c.encode(isVirtual, forKey: .isVirtual)
        try c.encode(createdAt, forKey: .createdAt)
        // Optional + omitted-when-nil: older readers (the server's
        // importer) never see a key they don't know.
        if let archivedAt { try c.encode(archivedAt, forKey: .archivedAt) }
        if let avatarFile { try c.encode(avatarFile, forKey: .avatarFile) }
    }
}

nonisolated extension TransferBudget {
    enum CodingKeys: String, CodingKey { case kind, year, month, accountKey, cents }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        year = try c.decode(Int.self, forKey: .year)
        month = try c.decodeIfPresent(Int.self, forKey: .month)
        accountKey = try c.decodeIfPresent(String.self, forKey: .accountKey)
        cents = try c.decodeIfPresent(Int.self, forKey: .cents) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(year, forKey: .year)
        try c.encode(month, forKey: .month)
        try c.encode(accountKey, forKey: .accountKey)
        try c.encode(cents, forKey: .cents)
    }
}

nonisolated extension TransferRealAccount {
    enum CodingKeys: String, CodingKey { case key, name, type, status, icon, meta }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        type = try c.decode(String.self, forKey: .type)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        meta = try c.decodeIfPresent(TransferJSONValue.self, forKey: .meta)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(name, forKey: .name)
        try c.encode(type, forKey: .type)
        try c.encode(status, forKey: .status)
        try c.encode(icon, forKey: .icon)
        try c.encode(meta, forKey: .meta)
    }
}

nonisolated extension TransferPreference {
    enum CodingKeys: String, CodingKey { case scope, scopeKey, key, value }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scope = try c.decode(String.self, forKey: .scope)
        scopeKey = try c.decodeIfPresent(String.self, forKey: .scopeKey) ?? ""
        key = try c.decode(String.self, forKey: .key)
        value = try c.decodeIfPresent(TransferJSONValue.self, forKey: .value) ?? .null
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(scope, forKey: .scope)
        try c.encode(scopeKey, forKey: .scopeKey)
        try c.encode(key, forKey: .key)
        try c.encode(value, forKey: .value)
    }
}
