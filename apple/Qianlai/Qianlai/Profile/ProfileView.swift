//
//  ProfileView.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/26.
//

import PhotosUI
import SwiftUI

/// Account hub: avatar/name/password management plus links to real accounts,
/// ledger management, and language — with the journal, chart of accounts,
/// and reports grouped under the active ledger.
///
/// Project-scoped guests don't have ledger chrome to manage — the entire
/// `ledgerSection` (which uses the active ledger name as its header) is
/// hidden, and the "Ledgers" link in `manageSection` opens with guest
/// ledgers expanded into their projects, so the project member never
/// sees a ledger name from the profile tab.
struct ProfileView: View {
    @Environment(AuthManager.self) private var auth
    @Environment(LedgerStore.self) private var ledgerStore
    @Environment(ProjectStore.self) private var projectStore
    @Environment(LocaleSettings.self) private var localeSettings
    @Environment(AccentSettings.self) private var accentSettings
    @Environment(PrivacySettings.self) private var privacySettings
    @Environment(AppLockController.self) private var appLock
    @Environment(ToastCenter.self) private var toast
    @State private var store = ProfileStore()
    @State private var isShowingLedgerForm = false
    @State private var isShowingNewProject = false
    @State private var isShowingJoin = false
    @State private var isShowingNameSheet = false
    @State private var isShowingPasswordSheet = false
    @State private var isShowingImporter = false
    @State private var avatarItem: PhotosPickerItem?

    /// True when the viewer is project-scoped on the active ledger —
    /// they shouldn't see ledger-management chrome anywhere on this tab.
    private var isGuest: Bool {
        ledgerStore.activeLedger?.isGuest ?? false
    }

    /// The tab arrangement only applies to a plain ledger scope — guests
    /// and project scopes render the fixed bar (same rule as the tab bar
    /// itself), so the customization entry hides there.
    private var isTabCustomizationAvailable: Bool {
        guard let ledger = ledgerStore.activeLedger else { return true }
        let isProjectScoped = projectStore
            .scopedProject(in: ledger.id, isGuestLedger: ledger.isGuest) != nil
        return !PreferenceStore.isTabBarFixed(isGuest: isGuest, isProjectScoped: isProjectScoped)
    }

    /// Mirrors the projects list's create gate exactly: the project form
    /// posts into the active ledger, so it needs one, active, with the
    /// caller at editor or above.
    private var canCreateProject: Bool {
        guard let ledger = ledgerStore.activeLedger else { return false }
        return LedgerPolicy.canManageProjects(role: ledger.myRole, ledgerActive: ledger.isActive)
    }

    /// The relocated create/join menu (bare plus icon) — the gates live
    /// in the toolbar comment above.
    private var collaborationMenu: some View {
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
            Button {
                isShowingJoin = true
            } label: {
                Label(L10n.string("dashboard.joinViaQrcode", defaultValue: "Join via qrcode"), systemImage: "qrcode")
            }
        } label: {
            Image(systemName: "plus")
        }
    }

    var body: some View {
        List {
            userSection
            manageSection
            if !isGuest {
                ledgerSection
            }
            languageSection
            privacySection
            syncSection
            if auth.isLoggedIn {
                Section {
                    Button(role: .destructive) {
                        Task { await auth.logout() }
                    } label: {
                        Label(L10n.string("profile.signOut", defaultValue: "Sign Out"), systemImage: "rectangle.portrait.and.arrow.right")
                            .foregroundStyle(.red)
                    }
                    .appCardRow()
                }
            }
        }
        .appBackgroundSink()
        .navigationTitle(Text(L10n.string("profile.title", defaultValue: "Me")))
        .toolbar {
            // The dashboard toolbar's former plus menu, relocated here:
            // create a ledger (any signed-in user can own one), create a
            // project in the active ledger (editor+, the same gate the
            // projects list uses), and join someone else's ledger with a
            // share code. Inviting lives on the members page (ledger) and
            // the projects list (project).
            #if os(iOS)
            ToolbarItem(placement: .platformTopBarTrailing) {
                if auth.isLoggedIn {
                    collaborationMenu
                }
            }
            #else
            ToolbarItem(placement: .primaryAction) {
                if auth.isLoggedIn {
                    collaborationMenu
                }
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
        #if os(iOS)
        .sheet(isPresented: $isShowingJoin) {
            JoinLedgerScanView()
        }
        #endif
        .sheet(isPresented: $isShowingNameSheet) {
            NavigationStack {
                EditNameView(store: store)
            }
        }
        .sheet(isPresented: $isShowingPasswordSheet) {
            NavigationStack {
                ChangePasswordView(store: store)
            }
        }
        .photosPicker(
            isPresented: $isShowingImporter,
            selection: $avatarItem,
            matching: .images
        )
        .onChange(of: avatarItem) { _, item in
            guard let item else { return }
            avatarItem = nil
            Task { await uploadAvatar(from: item) }
        }
    }

    // MARK: - Sections

    private var userSection: some View {
        Section {
            if auth.isLoggedIn {
                HStack(spacing: 14) {
                    avatar
                    VStack(alignment: .leading, spacing: 4) {
                        Text(auth.currentUser?.name ?? L10n.string("profile.unnamedUser", defaultValue: "Unnamed user"))
                            .font(.body.weight(.semibold))
                        if let email = auth.currentUser?.email {
                            Text(email)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
                .appCardRow()
                Button {
                    isShowingNameSheet = true
                } label: {
                    Label(L10n.string("profile.editName", defaultValue: "Edit Name"), systemImage: "pencil")
                }
                .appCardRow()
                Button {
                    isShowingPasswordSheet = true
                } label: {
                    Label(L10n.string("profile.changePassword", defaultValue: "Change Password"), systemImage: "key")
                }
                .appCardRow()
            } else {
                // Signed out (F9): the identity section becomes the
                // persistent login entry (AC9.5's functional core — the
                // exact presentation is human-acceptance scope).
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.string("profile.signedOut.title", defaultValue: "未登录"))
                        .font(.body.weight(.semibold))
                    Text(L10n.string(
                        "profile.signedOut.subtitle",
                        defaultValue: "登录后可使用云账本与多人共享；本地账本无需登录。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                .appCardRow()
                NavigationLink {
                    LoginView()
                } label: {
                    Label(L10n.string("profile.signIn", defaultValue: "登录 / 注册"), systemImage: "person.crop.circle.badge.plus")
                }
                .appCardRow()
            }
        }
    }

    private var manageSection: some View {
        Section(L10n.string("profile.manage", defaultValue: "Manage")) {
            NavigationLink {
                RealAccountsView()
            } label: {
                Label(L10n.string("realAccounts.entryLabel", defaultValue: "Assets"), systemImage: "creditcard")
            }
            .appCardRow()
            NavigationLink {
                // Expanded for guests: guest-ledger rows render as their
                // projects, never as ledger names.
                LedgersView(expandGuestLedgers: isGuest)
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
            if let ledger = ledgerStore.activeLedger {
                NavigationLink {
                    MembersView(ledger: ledger, isModal: false)
                        .appBackgroundSink()
                } label: {
                    Label(L10n.string("members.title", defaultValue: "Members"), systemImage: "person.2")
                }
                .appCardRow()
            }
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

    private var avatar: some View {
        let user = auth.currentUser
        let url = ProfileStore.absoluteAvatarURL(user?.avatar, baseURL: auth.apiBaseURL)
        let initial = String((user?.name ?? user?.email ?? "?").prefix(1)).uppercased()
        return ZStack(alignment: .bottomTrailing) {
            CachedAvatarImage(url: url, initial: initial)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(Circle().fill(Color.accentColor))
                .clipShape(Circle())

            Menu {
                Button {
                    isShowingImporter = true
                } label: {
                    Label(L10n.string("profile.chooseImage", defaultValue: "Choose Image…"), systemImage: "photo")
                }
            } label: {
                Image(systemName: "camera.fill")
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(Circle().fill(Color.accentColor))
                    .overlay(Circle().stroke(.background, lineWidth: 1.5))
            }
            .offset(x: 2, y: 2)
        }
    }

    // MARK: - Avatar upload

    private func uploadAvatar(from item: PhotosPickerItem) async {
        do {
            guard let image = try await item.loadTransferable(type: AvatarImage.self) else {
                toast.show(L10n.string("profile.uploadFailed", defaultValue: "Upload failed"))
                return
            }
            guard let data = ProfileStore.avatarJPEG(image.data) else {
                toast.show(L10n.string("profile.uploadFailed", defaultValue: "Upload failed"))
                return
            }
            guard data.count <= 5 * 1024 * 1024 else {
                toast.show(L10n.string("profile.fileTooLarge", defaultValue: "File is too large. Max 5MB."))
                return
            }
            try await store.uploadAvatar(
                data: data,
                fileName: "avatar.jpg",
                mimeType: "image/jpeg",
                auth: auth
            )
            toast.show(L10n.string("profile.avatarUpdated", defaultValue: "Avatar updated"))
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}

/// Display-name editor.
struct EditNameView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthManager.self) private var auth
    @Environment(ToastCenter.self) private var toast
    let store: ProfileStore

    @State private var name = ""
    @State private var error: String?
    @State private var isSaving = false

    var body: some View {
        Form {
            Section {
                FormField(title: L10n.string("common.name", defaultValue: "Name"), error: nil) {
                    TextField(L10n.string("common.yourName", defaultValue: "Your name"), text: $name)
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .onSubmit { dismissKeyboard() }
                }
                .listRowBackground(Color.clear)
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }
        }
        .navigationTitle(Text(L10n.string("profile.editName", defaultValue: "Edit Name")))
        .inlineNavigationBarTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L10n.string("common.cancel", defaultValue: "Cancel")) { dismiss() }
                    .disabled(isSaving)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSaving ? L10n.string("common.saving", defaultValue: "Saving…") : L10n.string("common.save", defaultValue: "Save")) {
                    Task { await save() }
                }
                .disabled(isSaving)
            }
        }
        .onAppear {
            name = auth.currentUser?.name ?? ""
        }
    }

    private func save() async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            error = L10n.string("profile.nameRequired", defaultValue: "Name is required")
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.updateName(trimmed, auth: auth)
            toast.show(L10n.string("profile.updated", defaultValue: "Profile updated"))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Password change form (server enforces 10–256 chars w/ letters + digits).
struct ChangePasswordView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    let store: ProfileStore

    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var error: String?
    @State private var isSaving = false

    var body: some View {
        Form {
            Section {
                FormField(title: L10n.string("profile.currentPassword", defaultValue: "Current Password"), error: nil) {
                    SecureField(L10n.string("profile.currentPasswordPlaceholder", defaultValue: "Enter your current password"), text: $currentPassword)
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .onSubmit { dismissKeyboard() }
                }
                .listRowBackground(Color.clear)
                FormField(title: L10n.string("profile.newPassword", defaultValue: "New Password"), error: nil) {
                    SecureField(L10n.string("common.passwordMin", defaultValue: "At least 10 characters"), text: $newPassword)
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .onSubmit { dismissKeyboard() }
                }
                .listRowBackground(Color.clear)
                FormField(title: L10n.string("profile.confirmPassword", defaultValue: "Confirm New Password"), error: nil) {
                    SecureField(L10n.string("profile.repeatPassword", defaultValue: "Repeat the new password"), text: $confirmPassword)
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .onSubmit { dismissKeyboard() }
                }
                .listRowBackground(Color.clear)
            } footer: {
                Text(L10n.string("profile.passwordRule", defaultValue: "10–256 characters with both letters and numbers."))
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }
        }
        .navigationTitle(Text(L10n.string("profile.changePassword", defaultValue: "Change Password")))
        .inlineNavigationBarTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L10n.string("common.cancel", defaultValue: "Cancel")) { dismiss() }
                    .disabled(isSaving)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSaving ? L10n.string("profile.changing", defaultValue: "Changing…") : L10n.string("profile.changePassword", defaultValue: "Change")) {
                    Task { await save() }
                }
                .disabled(isSaving)
            }
        }
    }

    private func save() async {
        guard !currentPassword.isEmpty else {
            error = L10n.string("profile.currentPasswordRequired", defaultValue: "Current password is required")
            return
        }
        guard newPassword.count >= 10 else {
            error = L10n.string("profile.newPasswordMin", defaultValue: "New password must be 10–256 characters with letters and numbers")
            return
        }
        guard newPassword == confirmPassword else {
            error = L10n.string("profile.passwordsMismatch", defaultValue: "The passwords don't match")
            return
        }
        error = nil
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.changePassword(current: currentPassword, new: newPassword)
            toast.show(L10n.string("profile.passwordChanged", defaultValue: "Password changed"))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
