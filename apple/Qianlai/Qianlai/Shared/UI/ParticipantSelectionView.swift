//
//  ParticipantSelectionView.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/28.
//

import SwiftUI

/// Someone who can be tagged on an entry or picked in a filter: a roster
/// member (the owner or a virtual family member), or a project person
/// whose only membership is the project row (their share of a project
/// entry is a real consumption fact). Selection is keyed by **userId** —
/// entries tag participants by user — so `id` IS the userId.
struct EntryPerson: Identifiable, Hashable {
    let userId: String
    let displayName: String
    /// The member's avatar file reference (a `LocalAvatarStore` name);
    /// nil renders the initial circle (the fallback chain).
    var avatarFile: String?

    var id: String { userId }

    init(userId: String, displayName: String, avatarFile: String? = nil) {
        self.userId = userId
        self.displayName = displayName
        self.avatarFile = avatarFile
    }

    /// The monogram letter, matching the uppercase-first initial every
    /// avatar surface derives.
    var avatarInitial: String {
        String(displayName.prefix(1)).uppercased()
    }
}

extension LedgerMember {
    var entryPerson: EntryPerson {
        EntryPerson(userId: userId, displayName: displayName, avatarFile: user?.avatar)
    }
}

extension ProjectMemberRow {
    var entryPerson: EntryPerson {
        EntryPerson(userId: userId, displayName: displayName)
    }
}

/// Multi-select person sheet behind quick entry's Participants row: toggles
/// apply to a local copy and only land in `selection` on the confirmation
/// button, so Cancel really discards. The full person list no longer
/// crowds the entry form. With the ledger + host store passed in
/// (ISSUE-639), the sheet's bottom carries the「管理成员」push — the
/// roster is editable from right where it's consumed.
struct ParticipantSelectionView: View {
    @Environment(\.dismiss) private var dismiss

    let members: [EntryPerson]
    @Binding var selection: Set<String>
    /// The「管理成员」row's push target — nil hides the row (the
    /// surface didn't opt into roster management).
    var ledger: QianlaiLedger? = nil
    var memberStore: MemberStore? = nil

    @State private var pending: Set<String>

    init(
        members: [EntryPerson],
        selection: Binding<Set<String>>,
        ledger: QianlaiLedger? = nil,
        memberStore: MemberStore? = nil
    ) {
        self.members = members
        _selection = selection
        self.ledger = ledger
        self.memberStore = memberStore
        _pending = State(initialValue: selection.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(members) { member in
                        row(for: member)
                    }
                }
                if let ledger, let memberStore {
                    Section {
                        NavigationLink {
                            MemberManageView(ledger: ledger, memberStore: memberStore)
                        } label: {
                            Label(
                                L10n.string("members.manage", defaultValue: "管理成员"),
                                systemImage: "person.2"
                            )
                        }
                    }
                }
            }
            .navigationTitle(Text(L10n.string("quick.participants", defaultValue: "Participants")))
            .inlineNavigationBarTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("common.done", defaultValue: "Done")) {
                        selection = pending
                        dismiss()
                    }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    private func row(for member: EntryPerson) -> some View {
        Button {
            if pending.contains(member.userId) {
                pending.remove(member.userId)
            } else {
                pending.insert(member.userId)
            }
        } label: {
            HStack(spacing: 12) {
                avatar(for: member)
                Text(member.displayName)
                    .foregroundStyle(.primary)
                Spacer()
                if pending.contains(member.userId) {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The roster-row avatar look — the photo when the member carries
    /// one (the shared avatar view, ISSUE-639), else the 36pt accent
    /// initial circle.
    private func avatar(for member: EntryPerson) -> some View {
        MemberAvatarView(
            avatarFile: member.avatarFile,
            displayName: member.displayName,
            diameter: 36
        )
    }
}
