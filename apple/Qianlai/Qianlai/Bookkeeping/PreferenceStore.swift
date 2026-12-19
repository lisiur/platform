//
//  PreferenceStore.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/9/8.
//

import Foundation
import Observation

/// Local personalization: the bottom-tab arrangement and the quick-entry
/// chip layout per ledger / project, mirrored into UserDefaults. The tab
/// arrangement mirror is what lets the bar render the last-known
/// arrangement on launch instead of flashing the shipped one; the chip
/// layouts are mirrored the same way: quick entry reads them on every
/// presentation, so a cold start renders the saved split, not the
/// shipped one.
@MainActor
@Observable
final class PreferenceStore {
    private static let cachedTabsKey = "qianlai.preferences.user.tabs"
    private static let cachedLedgerChipsKey = "qianlai.preferences.ledger.quickEntry.chipFields"
    private static let cachedProjectChipsKey = "qianlai.preferences.project.quickEntry.chipFields"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Seed before the first render; didSet doesn't fire in init, so
        // seeding never rewrites what was just read.
        self.configuredTabs = defaults.stringArray(forKey: Self.cachedTabsKey)
            .flatMap(Self.resolveTabs)
        self.ledgerChipFields = Self.readCachedChipFields(Self.cachedLedgerChipsKey, in: defaults)
        self.projectChipFields = Self.readCachedChipFields(Self.cachedProjectChipsKey, in: defaults)
    }

    /// Simultaneously visible configurable tabs — the bar holds dashboard
    /// plus these plus profile (the add pill is the tab bar's own). Capped
    /// at two so the bar never exceeds the system's five-item capacity and
    /// never collapses into the system "More" page.
    static let tabLimits = 1...2

    /// The shipped middle arrangement; also the fallback for invalid or
    /// empty payloads.
    static let defaultTabs: [AppTab] = [.journal]

    /// The bottom bar where the arrangement doesn't apply — a project
    /// claims scope: 账本/流水/我的, always.
    static let fixedTabs: [AppTab] = [.dashboard, .journal, .profile]

    /// Whether the current context pins the bar to `fixedTabs`: a project
    /// scope gets no tab arrangement — and no customization entry; the
    /// profile gates its link on this same rule.
    static func isTabBarFixed(isProjectScoped: Bool) -> Bool {
        isProjectScoped
    }

    /// User-scope tab arrangement (the configurable middle only); nil means
    /// no config — `visibleTabs` falls back to `defaultTabs`. Every mutation
    /// mirrors straight into UserDefaults so the next launch starts from
    /// this exact state. Internal setter so tests can seed state.
    var configuredTabs: [AppTab]? {
        didSet { Self.persist(configuredTabs, in: defaults) }
    }

    private static func persist(_ tabs: [AppTab]?, in defaults: UserDefaults) {
        if let tabs {
            defaults.set(tabs.map(\.rawValue), forKey: cachedTabsKey)
        } else {
            defaults.removeObject(forKey: cachedTabsKey)
        }
    }

    /// Maps raw tab strings onto a valid arrangement — unknown values (a
    /// stale cache from an older build) are dropped rather than failing,
    /// and whatever survives is clamped to the current rules. Shared by
    /// the local cache read so it enters the UI validated; nil means
    /// "client default".
    private static func resolveTabs(_ raw: [String]) -> [AppTab]? {
        let tabs = raw.compactMap(AppTab.init(rawValue:)).filter(\.isConfigurable)
        return tabLimits.contains(tabs.count) ? tabs : nil
    }

    /// Ledger/project-scope quick-entry chip arrangements. Presence IS the
    /// config — an empty array is meaningful (every field lives in the more
    /// sheet), absence falls back to `.standard`. Every mutation mirrors
    /// straight into UserDefaults so the next launch starts from this
    /// exact state.
    var ledgerChipFields: [String: [QuickEntryField]] = [:] {
        didSet { Self.persistChipFields(ledgerChipFields, key: Self.cachedLedgerChipsKey, in: defaults) }
    }
    var projectChipFields: [String: [QuickEntryField]] = [:] {
        didSet { Self.persistChipFields(projectChipFields, key: Self.cachedProjectChipsKey, in: defaults) }
    }

    /// Decodes a mirrored chip dictionary, dropping unknown field raw
    /// values (a stale cache from an older build) the same way a fresh
    /// write is validated; undecodable data degrades to "no cached scopes".
    private static func readCachedChipFields(
        _ key: String,
        in defaults: UserDefaults
    ) -> [String: [QuickEntryField]] {
        let raw = defaults.dictionary(forKey: key) as? [String: [String]] ?? [:]
        return raw.mapValues { $0.compactMap(QuickEntryField.init(rawValue:)) }
    }

    private static func persistChipFields(
        _ fields: [String: [QuickEntryField]],
        key: String,
        in defaults: UserDefaults
    ) {
        // An empty dictionary holds no scopes — drop the mirror entirely so
        // the next launch reads "absent" and falls back to `.standard`.
        if fields.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(fields.mapValues { $0.map(\.rawValue) }, forKey: key)
        }
    }

    // MARK: - Reads

    /// The full tab list: dashboard pinned first, profile pinned last, the
    /// configurable middle from the user's saved arrangement. A fixed
    /// context (project scope) renders `fixedTabs` and ignores the
    /// arrangement entirely.
    func visibleTabs(isProjectScoped: Bool) -> [AppTab] {
        if Self.isTabBarFixed(isProjectScoped: isProjectScoped) {
            return Self.fixedTabs
        }
        var middle = configuredTabs ?? Self.defaultTabs
        if middle.isEmpty {
            // An explicit empty arrangement reads as "no config" — the
            // shipped middle applies.
            middle = Self.defaultTabs
        }
        return [.dashboard] + middle.prefix(Self.tabLimits.upperBound) + [.profile]
    }

    /// Chip layout for a quick-entry scope: the pinned project's config,
    /// else the ledger's, else `.standard`. A stored (possibly empty) list
    /// always wins over the default.
    func quickEntryLayout(ledgerId: String?, projectId: String?) -> QuickEntryLayout {
        if let projectId, let fields = projectChipFields[projectId] {
            return QuickEntryLayout(chipFields: fields)
        }
        if let ledgerId, let fields = ledgerChipFields[ledgerId] {
            return QuickEntryLayout(chipFields: fields)
        }
        return .standard
    }

    // MARK: - Load

    /// Local-only store: the UserDefaults mirrors ARE the persistence, so
    /// loading is a no-op — kept so the app-root's startup task reads the
    /// same shape as before.
    func load() async {
    }

    // MARK: - Writes (local mirror only)

    func setTabs(_ tabs: [AppTab]) {
        configuredTabs = tabs
    }

    func restoreTabs() {
        configuredTabs = nil
    }

    /// Persists the chip arrangement for the quick-entry scope — the
    /// project when one is pinned, else the ledger.
    func setChipFields(ledgerId: String, projectId: String?, _ fields: [QuickEntryField]) {
        if let projectId {
            projectChipFields[projectId] = fields
        } else {
            ledgerChipFields[ledgerId] = fields
        }
    }

    /// Drops the scope's stored arrangement — the next read resolves to
    /// `.standard`.
    func restoreChipFields(ledgerId: String, projectId: String?) {
        if let projectId {
            projectChipFields[projectId] = nil
        } else {
            ledgerChipFields[ledgerId] = nil
        }
    }
}
