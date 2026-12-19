//
//  ProfileView.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import SwiftUI

/// Settings hub: links to real accounts, ledger management, and language —
/// with the journal, chart of accounts, budgets, projects, and reports
/// grouped under the active ledger. No account surfaces: the local-only
/// product line has no account surfaces; the iCloud
/// sync section stays (the local ledger's cross-device sync rides it).
struct ProfileView: View {
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    @Environment(LocaleSettings.self) private var localeSettings
    @Environment(AccentSettings.self) private var accentSettings
    @Environment(PrivacySettings.self) private var privacySettings
    @Environment(AppLockController.self) private var appLock
    @Environment(ToastCenter.self) private var toast
    @State private var isShowingLedgerForm = false
    @State private var isShowingNewProject = false

    /// The tab arrangement only applies to a plain ledger scope — a
    /// project scope renders the fixed bar (same rule as the tab bar
    /// itself), so the customization entry hides there.
    private var isTabCustomizationAvailable: Bool {
        guard let ledger = ledgerStore.activeLedger else { return true }
        let isProjectScoped = projectStore.scopedProject(in: ledger.id) != nil
        return !PreferenceStore.isTabBarFixed(isProjectScoped: isProjectScoped)
    }

    /// The create menu (bare plus icon): a new ledger, or a new project in
    /// the active ledger. Both are local operations; the project form
    /// needs an active ledger to post into.
    private var createMenu: some View {
        Menu {
            Button {
                isShowingLedgerForm = true
            } label: {
                Label(
                    L10n.string("ledgers.create", defaultValue: "Create Ledger"),
                    systemImage: "book.badge.plus"
                )
            }
            if canCreateProject {
                Button {
                    isShowingNewProject = true
                } label: {
                    Label(
                        L10n.string("projects.create", defaultValue: "New Project"),
                        systemImage: "folder.badge.plus"
                    )
                }
            }
        } label: {
            Image(systemName: "plus")
        }
    }

    /// Mirrors the projects list's create gate: the project form posts
    /// into the active ledger, so it needs one that is active.
    private var canCreateProject: Bool {
        ledgerStore.activeLedger?.isActive == true
    }

    var body: some View {
        List {
            manageSection
            ledgerSection
            languageSection
            privacySection
            syncSection
            localFootnoteSection
        }
        .appBackgroundSink()
        .navigationTitle(Text(L10n.string("profile.title", defaultValue: "Me")))
        .toolbar {
            // The create menu: a ledger, or a project in the active ledger.
            #if os(iOS)
            ToolbarItem(placement: .platformTopBarTrailing) {
                createMenu
            }
            #else
            ToolbarItem(placement: .primaryAction) {
                createMenu
            }
            #endif
        }
        .sheet(isPresented: $isShowingLedgerForm) {
            NavigationStack {
                LedgerFormView(ledger: nil)
            }
        }
        .sheet(isPresented: $isShowingNewProject) {
            // The form posts into the active ledger; the menu item is only
            // reachable when one exists, but re-check so a ledger switch
            // mid-presentation can't present a target-less form.
            if ledgerStore.activeLedger != nil {
                NavigationStack {
                    ProjectFormView(project: nil)
                }
            }
        }
    }

    // MARK: - Sections

    private var manageSection: some View {
        Section(L10n.string("profile.manage", defaultValue: "Manage")) {
            NavigationLink {
                RealAccountsView()
            } label: {
                Label(L10n.string("realAccounts.entryLabel", defaultValue: "Assets"), systemImage: "creditcard")
            }
            .appCardRow()
            NavigationLink {
                LedgersView()
                    .appBackgroundSink()
            } label: {
                Label(L10n.string("ledgers.title", defaultValue: "Ledgers"), systemImage: "text.book.closed")
            }
            .appCardRow()
        }
    }

    /// The journal, accounts, and reports belong to a ledger, so they live
    /// under the active ledger's name.
    private var ledgerSection: some View {
        Section {
            NavigationLink {
                AccountsView()
            } label: {
                Label(L10n.string("accounts.title", defaultValue: "Accounts"), systemImage: "chart.bar.doc.horizontal")
            }
            .appCardRow()
            NavigationLink {
                CategoriesManageView()
                    .appBackgroundSink()
            } label: {
                Label(L10n.string("categories.title", defaultValue: "Categories"), systemImage: "tag")
            }
            .appCardRow()
            // The budget is ledger-scoped shared state, so the entry lives
            // in the active-ledger section next to the categories it
            // filters — not in the personal settings section. The page's
            // tabs cover both budget systems (monthly + annual categories).
            NavigationLink {
                BudgetSettingsView()
                    .appBackgroundSink()
            } label: {
                Label(L10n.string("budget.settings.title", defaultValue: "Budget Settings"), systemImage: "gauge.with.needle")
            }
            .appCardRow()
            NavigationLink {
                ProjectsView()
            } label: {
                Label(L10n.string("projects.title", defaultValue: "Projects"), systemImage: "folder")
            }
            .appCardRow()
            // The ledger's journal page — the same view the journal tab
            // mounts (one shared store, so window and filters carry over).
            NavigationLink {
                JournalView()
            } label: {
                Label(L10n.string("journal.title", defaultValue: "Journal"), systemImage: "list.bullet.rectangle")
            }
            .appCardRow()
            NavigationLink {
                ReportsView()
            } label: {
                Label(L10n.string("reports.title", defaultValue: "Reports"), systemImage: "chart.pie")
            }
            .appCardRow()
        } header: {
            Text(ledgerStore.activeLedger?.name ?? L10n.string("ledger.none", defaultValue: "No ledger"))
        }
    }

    private var languageSection: some View {
        Section(L10n.string("profile.settings", defaultValue: "Settings")) {
            if isTabCustomizationAvailable {
                NavigationLink {
                    TabCustomizationView()
                } label: {
                    Label(
                        L10n.string("preferences.tabs.title", defaultValue: "Customize Tabs"),
                        systemImage: "slider.horizontal.3"
                    )
                }
                .appCardRow()
            }
            NavigationLink {
                BackgroundSettingsView()
            } label: {
                Label(
                    L10n.string("profile.theme", defaultValue: "Theme"),
                    systemImage: "paintpalette"
                )
            }
            .appCardRow()
            Picker(
                selection: Binding(
                    get: { localeSettings.identifier },
                    set: { localeSettings.set(identifier: $0) }
                )
            ) {
                Text(L10n.string("profile.followSystem", defaultValue: "Follow system")).tag(LocaleSettings.systemIdentifier)
                Text(verbatim: "English")
                    .tag("en")
                Text(verbatim: "简体中文")
                    .tag("zh-Hans")
            } label: {
                Label(L10n.string("profile.language", defaultValue: "Language"), systemImage: "globe")
            }
            // The system-rendered picker value reads the env-bridged
            // accentColor, which goes stale on accent change; a concrete
            // local tint plus an identity rebuild keeps the value live.
            .tint(accentSettings.accent.color)
            .id(accentSettings.accent)
            .appCardRow()
        }
    }

    /// iCloud 同步诊断: engine state, push registration, manual pass —
    /// the cross-device sync's failure layer, identifiable from the app
    /// (ISSUE-141 field triage).
    private var syncSection: some View {
        Section(L10n.string("profile.sync", defaultValue: "iCloud")) {
            NavigationLink {
                SyncDiagnosticsView()
            } label: {
                Label(
                    L10n.string("profile.sync.diagnostics", defaultValue: "iCloud Sync"),
                    systemImage: "arrow.triangle.2.circlepath.icloud"
                )
            }
            .appCardRow()
        }
    }

    /// 隐私模式: the in-app amount mask and the app lock. Local-only
    /// switches — masking flows through `Money.format` (the app's re-render
    /// rides the tab-page `.id` remount, the widget's its own timelines),
    /// and the lock's scene gating lives on `AppLockController`. 隐藏金额
    /// owns BOTH halves of the mask: the ¥*** figures AND the iOS-only
    /// switcher/Control Center blur curtain, which is why the footer names
    /// it as the single condition for both.
    private var privacySection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { privacySettings.hideAmounts },
                set: { privacySettings.setHideAmounts($0) }
            )) {
                Label(
                    L10n.string("profile.privacy.hideAmounts", defaultValue: "Hide Amounts"),
                    systemImage: "eye.slash"
                )
            }
            .appCardRow()
            #if os(iOS)
            Toggle(isOn: Binding(
                get: { privacySettings.appLockEnabled },
                set: { enabled in
                    Task { await setAppLock(enabled) }
                }
            )) {
                Label(
                    L10n.string("profile.privacy.appLock", defaultValue: "App Lock"),
                    systemImage: "lock"
                )
            }
            .appCardRow()
            #endif
        } header: {
            Text(L10n.string("profile.privacy", defaultValue: "Privacy"))
        } footer: {
            #if os(iOS)
            Text(L10n.string(
                "profile.privacy.footer",
                defaultValue: "Amounts appear as ¥*** across the app and its widgets while Hide Amounts is on, and the app blurs in the app switcher. With App Lock on, leaving the app locks it until it is unlocked with Face ID or the device passcode."
            ))
            #else
            // The app lock row above is iOS-only — macOS copy drops it, and
            // with it the switcher blur: the shield window (and the curtain
            // it renders) is iOS-only, so macOS never blurs the app.
            Text(L10n.string(
                "profile.privacy.footer.hideAmounts",
                defaultValue: "Amounts appear as ¥*** across the app and its widgets while Hide Amounts is on."
            ))
            #endif
        }
    }

    /// The local product line's one-line disclosure — what this version is
    /// and where the data lives (F4). Deliberately does NOT say "完全
    /// 离线": the ledger still syncs through the user's own iCloud.
    private var localFootnoteSection: some View {
        Section {
            Text(L10n.string(
                "profile.localFootnote",
                defaultValue: "Qianlai 本地版：无账号、无 Qianlai 云端服务；账本数据保存在本设备，并通过你的 iCloud 同步。"
            ))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .listRowBackground(Color.clear)
        }
    }

    #if os(iOS)
    /// Arming runs one owner evaluation first — a device without a
    /// passcode can't host the lock (nothing would be able to unlock it),
    /// and a failed check leaves the toggle off. The binding reads the
    /// store, so a failed arm reverts the switch by itself.
    private func setAppLock(_ enabled: Bool) async {
        guard enabled else {
            privacySettings.setAppLockEnabled(false)
            return
        }
        switch await appLock.verifyForEnable() {
        case .success:
            privacySettings.setAppLockEnabled(true)
        case .passcodeNotSet:
            toast.show(L10n.string("profile.privacy.appLock.passcodeRequired", defaultValue: "Set a device passcode before enabling App Lock."))
        case .failed:
            toast.show(L10n.string("profile.privacy.appLock.enableFailed", defaultValue: "Couldn't enable App Lock. Try again."))
        }
    }
    #endif
}
