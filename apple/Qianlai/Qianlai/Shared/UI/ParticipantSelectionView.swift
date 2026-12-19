//
//  ParticipantSelectionView.swift
//  Qianlai
//
//  Created by Lisiur Day on 2026/8/28.
//

import SwiftUI

/// Someone who can be tagged on an entry or picked in a filter: the
/// ledger's owner, or a project person whose only membership is the
/// project row (their share of a project entry is a real consumption
/// fact). Selection is keyed by **userId** — entries tag participants by
/// user — so `id` IS the userId.
struct EntryPerson: Identifiable, Hashable {
    let userId: String
    let displayName: String

    var id: String { userId }

    /// The monogram letter, matching the uppercase-first initial every
    /// avatar surface derives.
    var avatarInitial: String {
        String(displayName.prefix(1)).uppercased()
    }
}

extension LedgerMember {
    var entryPerson: EntryPerson {
        EntryPerson(userId: userId, displayName: displayName)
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
/// crowds the entry form.
struct ParticipantSelectionView: View {
    @Environment(\.dismiss) private var dismiss

    let members: [EntryPerson]
    @Binding var selection: Set<String>

    @State private var pending: Set<String>

    init(members: [EntryPerson], selection: Binding<Set<String>>) {
        self.members = members
        _selection = selection
        _pending = State(initialValue: selection.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            List(members) { member in
                row(for: member)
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

    /// The roster-row avatar look (36pt accent circle, white initial) —
    /// this sheet is a person picker.
    private func avatar(for member: EntryPerson) -> some View {
        Text(member.avatarInitial)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(Circle().fill(Color.accentColor.opacity(0.85)))
            .clipShape(Circle())
    }
}
