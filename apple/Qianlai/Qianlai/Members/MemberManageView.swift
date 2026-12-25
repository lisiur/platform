//
//  MemberManageView.swift
//  Qianlai
//

import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The local ledger's virtual-member management page (ISSUE-639): the
/// active roster (the owner row locked — 不可删、不可归档、不可改名) and
/// the archived partition (restore / hard delete). Adding takes a name
/// (required, duplicates warned but allowed — 拍板③) and an optional
/// album photo (PHPicker — no photo-library permission needed); the hard
/// delete confirms with words when the member is referenced (拍板①: the
/// confirm names the reference clearing).
///
/// Presentation discipline (知识库《SwiftUI呈现状态挂载》): every
/// sheet/alert state lives on the page root — never inside a lazy List
/// block, where a scrolled-away host tears the flag down mid-presentation.
///
/// Mutations run through the gateway's member repository and re-pull the
/// host's `MemberStore` afterwards, so any picker sheet open behind this
/// page follows the roster at once (the sync notification covers the
/// other device; local writes notify nobody — their stores reload
/// directly).
struct MemberManageView: View {
    let ledger: QianlaiLedger
    /// The host's roster store — reloaded after every mutation here so
    /// open pickers/filters stay true.
    let memberStore: MemberStore

    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    /// One row's page-local shape: the serialized member plus the
    /// row-level archive flag the sections and menus key on.
    private struct ManagedMember: Identifiable {
        let member: LedgerMember
        let isArchived: Bool

        var id: String { member.id }
    }

    @State private var activeMembers: [ManagedMember] = []
    @State private var archivedMembers: [ManagedMember] = []
    @State private var isAddPresented = false
    /// The member whose edit sheet (avatar + rename) is up.
    @State private var editTarget: ManagedMember?
    /// The member pending hard delete — the confirmation alert's host.
    @State private var deletionTarget: ManagedMember?
    /// Whether the pending delete carries references (the confirm's
    /// message wording).
    @State private var deletionHasReferences = false

    var body: some View {
        List {
            activeSection
            if !archivedMembers.isEmpty {
                archivedSection
            }
        }
        .navigationTitle(Text(L10n.string("members.title", defaultValue: "Members")))
        .inlineNavigationBarTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    isAddPresented = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text(L10n.string("members.add", defaultValue: "Add Member")))
            }
        }
        .sheet(isPresented: $isAddPresented) {
            MemberFormSheet(ledgerId: ledger.id) {
                await refresh()
            }
        }
        .sheet(item: $editTarget) { target in
            MemberFormSheet(ledgerId: ledger.id, editing: target.member) {
                await refresh()
            }
        }
        .alert(
            deletionHasReferences
                ? L10n.string("members.delete.referencedTitle", defaultValue: "Delete Member and Clear References?")
                : L10n.string("members.delete.title", defaultValue: "Delete Member?"),
            isPresented: Binding(
                get: { deletionTarget != nil },
                set: { if !$0 { deletionTarget = nil } }
            )
        ) {
            Button(L10n.string("members.delete.confirm", defaultValue: "Delete"), role: .destructive) {
                if let target = deletionTarget {
                    Task { await delete(target) }
                }
                deletionTarget = nil
            }
            Button(L10n.string("common.cancel", defaultValue: "Cancel"), role: .cancel) {
                deletionTarget = nil
            }
        } message: {
            Text(deletionHasReferences
                ? L10n.string(
                    "members.delete.referencedMessage",
                    defaultValue: "Their payer/participant references in your flows will be cleared. Their historical entries are kept."
                )
                : L10n.string("members.delete.message", defaultValue: "Their historical entries are kept.")
            )
        }
        .task(id: ledger.id) {
            await refresh()
        }
    }

    // MARK: - Sections

    private var activeSection: some View {
        Section {
            ForEach(activeMembers) { row in
                memberRow(row, isOwnerRow: row.member.userId == LocalIdentity.userId)
            }
        } header: {
            Text(L10n.string("members.section.active", defaultValue: "Members"))
        } footer: {
            if activeMembers.count <= 1 {
                Text(L10n.string("members.section.activeEmpty", defaultValue: "Add family members — they can pay for or join any entry."))
            }
        }
    }

    private var archivedSection: some View {
        Section {
            ForEach(archivedMembers) { row in
                memberRow(row, isOwnerRow: false)
            }
        } header: {
            Text(L10n.string("members.section.archived", defaultValue: "Archived"))
        } footer: {
            Text(L10n.string("members.section.archivedFooter", defaultValue: "Archived members leave the pickers for new entries; their history, stats, and member turnover stay."))
        }
    }

    @ViewBuilder
    private func memberRow(_ row: ManagedMember, isOwnerRow: Bool) -> some View {
        let member = row.member
        HStack(spacing: 12) {
            MemberAvatarView(
                avatarFile: member.user?.avatar,
                displayName: member.displayName,
                diameter: 36
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(member.displayName)
                    .foregroundStyle(.primary)
                if isOwnerRow {
                    Text(L10n.string("members.role.owner", defaultValue: "Owner"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if row.isArchived {
                    Text(L10n.string("members.role.archived", defaultValue: "Archived"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !isOwnerRow {
                Menu {
                    if row.isArchived {
                        Button(L10n.string("members.restore", defaultValue: "Restore Member")) {
                            Task { await restore(row) }
                        }
                    } else {
                        Button(L10n.string("members.edit", defaultValue: "编辑")) {
                            editTarget = row
                        }
                        Button(L10n.string("members.archive", defaultValue: "Archive")) {
                            Task { await archive(row) }
                        }
                    }
                    Button(L10n.string("members.delete", defaultValue: "Delete"), role: .destructive) {
                        Task { await confirmDeletion(row) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(Text(L10n.string("members.actions", defaultValue: "Member Actions")))
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            // The same actions as the menu — the roster rows'
            // tap-and-hold affordance.
            if !isOwnerRow {
                if row.isArchived {
                    Button(L10n.string("members.restore", defaultValue: "Restore Member")) {
                        Task { await restore(row) }
                    }
                } else {
                    Button(L10n.string("members.edit", defaultValue: "编辑")) {
                        editTarget = row
                    }
                    Button(L10n.string("members.archive", defaultValue: "Archive")) {
                        Task { await archive(row) }
                    }
                }
                Button(L10n.string("members.delete", defaultValue: "Delete"), role: .destructive) {
                    Task { await confirmDeletion(row) }
                }
            }
        }
    }

    // MARK: - Actions

    /// Re-reads the roster (host store first — the pickers behind this
    /// page follow), then splits the rows into the page's partitions.
    private func refresh() async {
        await memberStore.reload()
        let repository = LocalStoreGateway.shared.memberRepository
        guard let rows = try? await repository?.roster(ledgerId: ledger.id) ?? [] else { return }
        let resolver = await loadResolver(rows: rows)
        var active: [ManagedMember] = []
        var archived: [ManagedMember] = []
        for row in rows {
            let member = LedgerMember(
                id: row.id,
                ledgerId: row.ledgerId,
                userId: row.userId,
                role: row.userId == LocalIdentity.userId
                    ? .owner
                    : LedgerRole(rawValue: row.role) ?? .viewer,
                createdAt: LocalValues.date(fromTimestamp: row.createdAt) ?? .distantPast,
                user: resolver.userRef(for: row.userId)
            )
            let managed = ManagedMember(member: member, isArchived: row.isArchived)
            if row.isArchived {
                archived.append(managed)
            } else {
                active.append(managed)
            }
        }
        activeMembers = active
        archivedMembers = archived
    }

    /// The resolution point's loader with a graceful degradation (the
    /// rows themselves carry the ids — only the names/avatars need the
    /// resolver, and a failed read renders initials instead).
    private func loadResolver(rows: [LocalLedgerMemberRow]) async -> LocalMemberResolver {
        guard let repository = LocalStoreGateway.shared.memberRepository,
              let built = try? await repository.resolver(ledgerId: ledger.id)
        else {
            return LocalMemberRepository.makeResolver(roster: rows, names: [])
        }
        return built
    }

    private func archive(_ row: ManagedMember) async {
        do {
            try await LocalStoreGateway.shared.memberRepository?.archive(memberRowId: row.id)
            toast.show(L10n.string("members.toast.archived", defaultValue: "Archived"))
            await refresh()
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func restore(_ row: ManagedMember) async {
        do {
            try await LocalStoreGateway.shared.memberRepository?.restore(memberRowId: row.id)
            toast.show(L10n.string("members.toast.restored", defaultValue: "Restored"))
            await refresh()
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func confirmDeletion(_ row: ManagedMember) async {
        let repository = LocalStoreGateway.shared.memberRepository
        var referenced = false
        if let hasReferences = try? await repository?.hasEntryReferences(
            ledgerId: ledger.id, userId: row.member.userId
        ) {
            referenced = hasReferences
        }
        deletionHasReferences = referenced
        deletionTarget = row
    }

    private func delete(_ row: ManagedMember) async {
        do {
            try await LocalStoreGateway.shared.memberRepository?.delete(memberRowId: row.id)
            toast.show(L10n.string("members.toast.deleted", defaultValue: "Deleted; references cleared"))
            await refresh()
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}

// MARK: - Add / edit sheet

/// One sheet for both add and edit: the name field (required; duplicates
/// warn but never block — 拍板③) and the avatar picker (PHPicker, square
/// 256px thumbnail). In edit mode an「移除头像」row clears the reference.
struct MemberFormSheet: View {
    let ledgerId: String
    /// nil = add; set = edit that member.
    var editing: LedgerMember? = nil
    /// Runs after a successful save (the host's refresh).
    var onSaved: (() async -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    @State private var name: String = ""
    /// The freshly picked avatar bytes (pending save).
    @State private var pickedAvatarData: Data?
    /// The member's stored avatar file at sheet-open — the「keep」state.
    @State private var storedAvatarFile: String?
    /// Whether the user asked to remove the stored avatar.
    @State private var wantsAvatarRemoved = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var isDuplicateName = false
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        avatarPicker
                        TextField(
                            L10n.string("members.form.namePlaceholder", defaultValue: "Member name"),
                            text: $name
                        )
                    }
                } footer: {
                    if isDuplicateName {
                        Text(L10n.string("members.form.duplicateName", defaultValue: "A member with this name already exists. You can still save."))
                    }
                }
                if editing != nil && storedAvatarFile != nil && !wantsAvatarRemoved {
                    Section {
                        Button(role: .destructive) {
                            wantsAvatarRemoved = true
                            pickedAvatarData = nil
                        } label: {
                            Text(L10n.string("members.form.removeAvatar", defaultValue: "Remove Photo"))
                        }
                    }
                }
            }
            .navigationTitle(Text(editing == nil
                ? L10n.string("members.add", defaultValue: "Add Member")
                : L10n.string("members.edit", defaultValue: "Edit Member")
            ))
            .inlineNavigationBarTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("common.cancel", defaultValue: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("common.save", defaultValue: "Save")) {
                        Task { await save() }
                    }
                    .disabled(trimmedName.isEmpty || isSaving)
                }
            }
            .onChange(of: pickerItems) {
                Task { await consumePickedItem() }
            }
            .onChange(of: name) {
                Task { await checkDuplicateName() }
            }
            .task(id: editing?.id) {
                if let editing {
                    name = editing.displayName
                    storedAvatarFile = editing.user?.avatar
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The avatar slot: the picked photo (pending save), the member's
    /// stored one, or the add-glyph — all one PhotosPicker label.
    @ViewBuilder
    private var avatarPicker: some View {
        PhotosPicker(selection: $pickerItems, maxSelectionCount: 1, matching: .images) {
            Group {
                if let pickedAvatarData, let image = PlatformImage(data: pickedAvatarData) {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else if let storedAvatarFile, !wantsAvatarRemoved {
                    MemberAvatarView(avatarFile: storedAvatarFile, displayName: trimmedName.isEmpty ? "?" : trimmedName, diameter: 56)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.title2)
                        Text(L10n.string("members.form.addAvatar", defaultValue: "Photo"))
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(width: 56, height: 56)
            .background(Color.primary.opacity(0.06), in: Circle())
            .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(L10n.string("members.form.addAvatar", defaultValue: "Photo")))
    }

    /// Drains the library pick into the pending avatar bytes: square
    /// 256px JPEG (the sync/backup budget — the receipts' pipeline,
    /// sized for a face).
    private func consumePickedItem() async {
        guard let item = pickerItems.first else { return }
        pickerItems = []
        if let data = try? await item.loadTransferable(type: Data.self) {
            pickedAvatarData = MemberAvatarImage.squareThumbnail(data)
            wantsAvatarRemoved = false
        }
    }

    /// The duplicate-name probe — a soft warning (拍板③): duplicates
    /// are allowed, the footer names the fact, saving stays enabled.
    private func checkDuplicateName() async {
        guard let repository = LocalStoreGateway.shared.memberRepository else { return }
        isDuplicateName = (try? await repository.hasDuplicateName(
            ledgerId: ledgerId,
            name: trimmedName,
            excludingUserId: editing?.userId
        )) ?? false
    }

    private func save() async {
        guard !trimmedName.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            let repository = LocalStoreGateway.shared.memberRepository
            if let editing {
                try await repository?.rename(memberRowId: editing.id, to: trimmedName)
                // Avatar: a fresh pick overwrites; an explicit removal
                // clears; no touch keeps the stored photo (no write).
                if let data = pickedAvatarData {
                    try await repository?.setAvatar(memberRowId: editing.id, data: data)
                } else if wantsAvatarRemoved {
                    try await repository?.setAvatar(memberRowId: editing.id, data: nil)
                }
            } else {
                // The roster's single Pro gate sits inside `add` (恒放行
                // today — 拍板③).
                _ = try await repository?.add(
                    ledgerId: ledgerId, name: trimmedName, avatarData: pickedAvatarData
                )
            }
            await onSaved?()
            dismiss()
        } catch {
            toast.show(error.localizedDescription)
        }
    }
}

/// The avatar image pipeline (ISSUE-639): downsample to at most 256px on
/// the longest side, center-crop to a square, re-encode JPEG — one face
/// thumbnail lands well under both the CKRecord field budget and the
/// backup zip's comfort. ImageIO keeps this identical on iOS and macOS.
nonisolated enum MemberAvatarImage {
    nonisolated static func squareThumbnail(_ data: Data, maxDimension: CGFloat = 256) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let width = thumbnail.width
        let height = thumbnail.height
        let side = min(width, height)
        let x = (width - side) / 2
        let y = (height - side) / 2
        let square = thumbnail.cropping(to: CGRect(x: x, y: y, width: side, height: side)) ?? thumbnail
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination, square,
            [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
