//
//  LocalLedgerSyncBanner.swift
//  Qianlai
//

import SwiftUI

/// The local active ledger's sync-status banner (T4.2's AC3.4) — the
/// in-ledger surface for Q2's pinned cases, alongside the diagnostics
/// page (whose quota rows this complements):
/// - `.icloudUnavailable` →「未在同步」: no iCloud account; local data
///   untouched, signing in resumes the sync (Q2①);
/// - `.quotaExceeded` → storage full: bookkeeping unaffected, text rides
///   on, receipts parked locally with the count (Q2②);
/// - `.error` → the engine hit a retryable problem; records are safe
///   on-device;
/// - any state with receipts still flagged pending → the「照片待同步」
///   count (the parked-by-quota rows above included).
///
/// Quiet by design: it only mounts when there is something to say
/// (non-idle/syncing state, or photos waiting), and it never gates the
/// page — Q2③ has local reads/writes proceed regardless of iCloud state.
/// The tap pushes the diagnostics page, where the manual pass, the reset,
/// and the storage-management entry live. Card chrome matches the
/// dashboard's other summary cards (corner 20, card surface, glass rim).
@MainActor
struct LocalLedgerSyncBanner: View {
    @Environment(BackgroundSettings.self) private var backgroundSettings
    @State private var status = CloudSyncEngine.shared.status
    @State private var pendingPhotos = 0

    /// Presents the diagnostics page (page-level navigation flag).
    let onOpen: () -> Void

    var body: some View {
        if let copy = statusCopy {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: iconName)
                        .font(.subheadline)
                        .foregroundStyle(tint)
                    Text(copy)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(backgroundSettings.cardSurface)
                )
                .glassRim(cornerRadius: 20)
            }
            .buttonStyle(.plain)
            // The parked-photos count follows the state: it reads after
            // each transition (a quota pass parks more rows; a successful
            // pass clears them).
            .task(id: status.state) { await refreshPendingPhotos() }
            // The stack's own 10 + this 10 keeps the banner→overview pair
            // at the summary's 20pt rhythm (the gap the overview card
            // normally inherits as the stack's first child).
            .padding(.bottom, 10)
        }
    }

    // MARK: - Copy

    /// The one-line summary for the current state, or nil when the banner
    /// should not mount at all: idle/syncing with nothing pending.
    private var statusCopy: String? {
        switch status.state {
        case .icloudUnavailable:
            return L10n.string(
                "sync.banner.icloudUnavailable",
                defaultValue: "未在同步：未登录 iCloud。记录仍保存在本机，登录后自动继续同步。"
            )
        case .quotaExceeded:
            return pendingPhotos > 0
                ? L10n.string(
                    "sync.banner.quota.photos",
                    defaultValue: "iCloud 空间不足：记录照常保存，%lld 张照片待同步。",
                    pendingPhotos
                )
                : L10n.string(
                    "sync.banner.quota",
                    defaultValue: "iCloud 空间不足：记录照常保存与同步。"
                )
        case .error:
            return L10n.string(
                "sync.banner.error",
                defaultValue: "同步出现问题：记录已保存在本机，恢复后自动重试。"
            )
        case .idle, .syncing:
            return pendingPhotos > 0
                ? L10n.string(
                    "sync.banner.pendingPhotos",
                    defaultValue: "%lld 张照片待同步。",
                    pendingPhotos
                )
                : nil
        }
    }

    private var iconName: String {
        switch status.state {
        case .icloudUnavailable: "icloud.slash"
        case .quotaExceeded: "exclamationmark.icloud"
        case .error: "exclamationmark.triangle"
        case .idle, .syncing: "photo.on.rectangle.angled"
        }
    }

    private var tint: Color {
        switch status.state {
        case .icloudUnavailable: .secondary
        case .quotaExceeded, .error: .orange
        case .idle, .syncing: .secondary
        }
    }

    private func refreshPendingPhotos() async {
        guard let store = LocalStoreGateway.shared.attachmentStore else {
            pendingPhotos = 0
            return
        }
        pendingPhotos = (try? await store.pendingSyncCount()) ?? 0
    }
}
