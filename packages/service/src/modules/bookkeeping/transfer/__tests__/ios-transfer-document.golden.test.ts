import { describe, expect, it } from "vitest";
import {
  LEDGER_EXPORT_FORMAT_VERSION,
  ledgerExportDocumentSchema,
  photoFileName,
} from "../format";

/**
 * The iOS export document's golden twin (contract C5, T3.1's server half).
 *
 * The Swift side pins its export against a golden document transcribed
 * from `ledgerExportDocumentSchema` v1
 * (`apple/Qianlai/QianlaiTests/LocalTransferDocumentTests.swift`) — this
 * file is the same fixture built ON the schema's inferred type, so the
 * TypeScript compiler itself refuses a field the schema renamed, retyped
 * or dropped. Keep the two files in lockstep: the fixture dataset, field
 * for field, is the round-trip contract the upgrade path rides on.
 */
describe("iOS transfer document golden (contract C5)", () => {
  // The same dataset the Swift golden test exports from the local store:
  // one real account, three accounts (seeded-code asset + named food +
  // named snack child with meta), two entries (one with a photo, a
  // participant and a location; one budget-excluded), a project with a
  // member, all three budget kinds, an excluded category, and the
  // quickEntry preference.
  const fixture = {
    formatVersion: LEDGER_EXPORT_FORMAT_VERSION,
    exportedAt: "2026-02-02T03:20:00.000Z",
    timezoneOffsetMinutes: 480,
    ledger: {
      key: "acc-ledger",
      name: "golden 账本",
      description: "fixture ledger",
      currency: "CNY",
      status: "active",
      isDefault: false,
      createdAt: "2026-02-02T03:20:00.000Z",
    },
    budgetExcludedAccountKeys: ["acc-food"],
    accounts: [
      {
        key: "acc-asset",
        name: null,
        code: "defaultAccount",
        type: "asset",
        parentKey: null,
        sortOrder: 5,
        icon: "👛",
        status: "active",
        flags: ["builtin", "defaultDebit", "defaultCredit"],
        meta: null,
        realAccountKey: "acc-real",
      },
      {
        key: "acc-food",
        name: "餐饮",
        code: "food",
        type: "expense",
        parentKey: null,
        sortOrder: 200,
        icon: "🍜",
        status: "active",
        flags: [],
        meta: null,
        realAccountKey: null,
      },
      {
        key: "acc-snack",
        name: "零食",
        code: null,
        type: "expense",
        parentKey: "acc-food",
        sortOrder: 0,
        icon: "🍿",
        status: "active",
        flags: [],
        meta: { custom: true },
        realAccountKey: null,
      },
    ],
    entries: [
      {
        key: "acc-entry-1",
        entryNo: 1,
        date: "2026-01-15T18:00:00.000Z",
        memo: "午餐拉面",
        merchant: "一兰拉面",
        status: "posted",
        countsInLedger: true,
        excludedFromBudget: false,
        guestCreated: false,
        projectKey: "acc-project",
        paidByKey: "usr_alice",
        createdByKey: "install-identity",
        createdAt: "2026-02-02T03:20:00.000Z",
        location: {
          address: "京都府",
          addressName: "一兰",
          latitude: 35.003,
          longitude: 135.778,
        },
        participants: [
          {
            key: "usr_alice",
            name: "Alice",
            email: "alice@example.com",
          },
        ],
        lines: [
          {
            accountKey: "acc-food",
            debitCents: 3250,
            creditCents: 0,
            memo: null,
          },
          {
            accountKey: "acc-asset",
            debitCents: 0,
            creditCents: 3250,
            memo: "master card",
          },
        ],
        attachments: [
          {
            file: photoFileName(1, 1, "png"),
            mimeType: "image/png",
            size: 12,
            hash: "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90",
          },
        ],
      },
      {
        key: "acc-entry-2",
        entryNo: 2,
        date: "2026-01-16T21:46:40.000Z",
        memo: "兼职工资",
        merchant: null,
        status: "posted",
        countsInLedger: false,
        excludedFromBudget: true,
        guestCreated: false,
        projectKey: null,
        paidByKey: "install-identity",
        createdByKey: "install-identity",
        createdAt: "2026-02-02T03:20:00.000Z",
        location: null,
        participants: [],
        lines: [
          {
            accountKey: "acc-asset",
            debitCents: 30000,
            creditCents: 0,
            memo: null,
          },
          {
            accountKey: "acc-food",
            debitCents: 0,
            creditCents: 30000,
            memo: null,
          },
        ],
        attachments: [],
      },
    ],
    projects: [
      {
        key: "acc-project",
        name: "京都之行",
        description: null,
        status: "active",
        startDate: "2025-10-09T08:53:20.000Z",
        endDate: null,
        memberKeys: ["install-identity", "usr_alice"],
      },
    ],
    members: [
      {
        key: "install-identity",
        name: "我",
        email: null,
        role: "owner",
        isVirtual: false,
        createdAt: "2026-02-02T03:20:00.000Z",
      },
      {
        key: "usr_alice",
        name: "Alice",
        email: "alice@example.com",
        role: "viewer",
        isVirtual: true,
        createdAt: "2026-02-02T03:20:00.000Z",
      },
    ],
    budgets: [
      {
        kind: "year",
        year: 2026,
        month: null,
        accountKey: null,
        cents: 500000,
      },
      { kind: "month", year: 2026, month: 3, accountKey: null, cents: 600000 },
      {
        kind: "category",
        year: 2026,
        month: null,
        accountKey: "acc-food",
        cents: 120000,
      },
    ],
    realAccounts: [
      {
        key: "acc-real",
        name: "招商卡",
        type: "asset",
        status: "active",
        icon: "💳",
        meta: null,
      },
    ],
    preferences: [
      {
        scope: "ledger",
        scopeKey: "acc-ledger",
        key: "quickEntry",
        value: { chipFields: ["amount", "category"] },
      },
    ],
  } satisfies LedgerExportDocument;

  it("fixture is schema-valid — the Swift golden must parse server-side", () => {
    const parsed = ledgerExportDocumentSchema.safeParse(fixture);
    expect(
      parsed.success,
      `schema rejected the iOS golden fixture: ${parsed.success ? "" : parsed.error.issues.map((issue) => `${issue.path.join(".")}: ${issue.message}`).join("; ")}`,
    ).toBe(true);
  });

  it("pins format version 1 and the photo name rule the archive relies on", () => {
    expect(LEDGER_EXPORT_FORMAT_VERSION).toBe(1);
    expect(photoFileName(1, 1, "png")).toBe("E000001-1.png");
    expect(photoFileName(12345, 9, "png")).toBe("E012345-9.png");
    expect(fixture.entries[0].attachments[0].file).toBe("E000001-1.png");
  });

  it("carries every document array the local import reads", () => {
    const keys = Object.keys(fixture).sort();
    expect(keys).toEqual(
      [
        "accounts",
        "budgetExcludedAccountKeys",
        "budgets",
        "entries",
        "exportedAt",
        "formatVersion",
        "ledger",
        "members",
        "preferences",
        "projects",
        "realAccounts",
        "timezoneOffsetMinutes",
      ].sort(),
    );
    // Nullable fields the local importer decodes leniently must exist as
    // explicit nulls here — exactly what the Swift encoder emits.
    expect(fixture.accounts[0].name).toBeNull();
    expect(fixture.accounts[1].code).not.toBeNull();
    expect(fixture.accounts[2].code).toBeNull();
    expect(fixture.entries[0].location).not.toBeNull();
    expect(fixture.entries[1].location).toBeNull();
    expect(fixture.budgets[0].month).toBeNull();
    expect(fixture.budgets[2].accountKey).not.toBeNull();
    expect(fixture.members[0].email).toBeNull();
  });
});
