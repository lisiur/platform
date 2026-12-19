//
//  SyncDiagnosticsView.swift
//  Qianlai
//
//  The iCloud sync diagnostics surface (ISSUE-141): what the sync
//  engine is doing, whether this device registered with APNs, whether
//  CloudKit pushes ever arrive, and a manual sync pass — so the
//  cross-device sync's failure layer is identifiable from the app
//  itself, without a Console capture:
//  - registration FAILED → entitlement/portal problem (the App ID's
//    Push Notifications capability);
//  - registered, pushes never arrive → CloudKit subscription side
//    (engine's own subscriptions);
//  - pushes arrive but data doesn't change → the engine's fetch/apply,
//    which the `[cloudsync]` log then pinpoints;
//  - a manual pass that lands the other device's entry proves delivery
//    end-to-end and isolates the push channel as the broken part.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct SyncDiagnosticsView: View {
    @State private var status = CloudSyncEngine.shared.status
    @State private var push = PushRegistration.shared
    @State private var isShowingResetConfirm = false
    /// Receipts still flagged pending-sync — the count the quota path
    /// parks on-device (AC3.4's「照片待同步」). Refreshed on appear and
    /// after each manual pass.
    @State private var pendingPhotos = 0

    var body: some View {
        List {
            engineSection
            quotaSection
            pushSection
            manualPassSection
            repairSection
            guideSection
        }
        .appBackgroundSink()
        .navigationTitle(Text(L10n.string("sync.diagnostics.title", defaultValue: "iCloud Sync")))
        .task { await refreshPendingPhotos() }
        .confirmationDialog(
            Text(L10n.string(
                "sync.diagnostics.reset.confirm",
                defaultValue: "重置后引擎会重新拉取全部云端数据（本地数据不受影响，已有的本机记录原样保留）。用于抢救旧版本卡住的记录或卡死的引擎。"
            )),
            isPresented: $isShowingResetConfirm,
            titleVisibility: .visible
        ) {
            Button(
                L10n.string("sync.diagnostics.reset.confirm.button", defaultValue: "重置"),
                role: .destructive
            ) {
                CloudSyncEngine.shared.resetSyncState()
            }
        }
    }

    // MARK: - Sections

    private var engineSection: some View {
        Section(L10n.string("sync.diagnostics.engine", defaultValue: "Sync Engine")) {
            row(
                L10n.string("sync.diagnostics.localMode", defaultValue: "Local Ledger Mode"),
                value: LocalStoreGateway.shared.database != nil
                    ? L10n.string("sync.diagnostics.active", defaultValue: "Active")
                    : L10n.string("sync.diagnostics.inactive", defaultValue: "Not Active"),
                systemImage: "externaldrive"
            )
            row(
                L10n.string("sync.diagnostics.state", defaultValue: "Status"),
                value: stateLabel,
                systemImage: "arrow.triangle.2.circlepath"
            )
            if pendingPhotos > 0 {
                row(
                    L10n.string("sync.diagnostics.pendingPhotos", defaultValue: "照片待同步"),
                    value: L10n.string(
                        "sync.diagnostics.pendingPhotos.value",
                        defaultValue: "%lld 张（已保存在本机，恢复同步后自动上传）",
                        pendingPhotos
                    ),
                    systemImage: "photo.on.rectangle.angled"
                )
            }
            if let message = status.lastErrorMessage {
                row(
                    L10n.string("sync.diagnostics.lastError", defaultValue: "Last Error"),
                    value: message,
                    systemImage: "exclamationmark.triangle"
                )
            }
        }
    }

    /// Q2②'s quota surface (AC3.4): the space-full state never blocks
    /// bookkeeping — text data rides on, photos stay local — so the copy
    /// says exactly that and hands over the management entry.
    @ViewBuilder
    private var quotaSection: some View {
        if status.state == .quotaExceeded {
            Section {
                Label(
                    L10n.string(
                        "sync.diagnostics.quota.title",
                        defaultValue: "iCloud 空间不足"
                    ),
                    systemImage: "exclamationmark.icloud"
                )
                .foregroundStyle(.orange)
                Text(L10n.string(
                    "sync.diagnostics.quota.body",
                    defaultValue: "记录不受影响：文字数据照常保存与同步，照片暂存本机、待空间恢复后自动上传。"
                ))
                .font(.footnote)
                .foregroundStyle(.secondary)
                Button {
                    openStorageManagement()
                } label: {
                    Label(
                        L10n.string("sync.diagnostics.quota.manage", defaultValue: "管理 iCloud 空间"),
                        systemImage: "icloud"
                    )
                }
                .appCardRow()
            } footer: {
                Text(L10n.string(
                    "sync.diagnostics.quota.footer",
                    defaultValue: "管理入口也可从系统「设置 → 你的姓名 → iCloud」到达。"
                ))
            }
        }
    }

    private func openStorageManagement() {
        #if os(iOS)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.preferences.AppleIDPrefPane.iCloud") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    private func refreshPendingPhotos() async {
        guard let store = LocalStoreGateway.shared.attachmentStore else {
            pendingPhotos = 0
            return
        }
        pendingPhotos = (try? await store.pendingSyncCount()) ?? 0
    }

    private var pushSection: some View {
        Section {
            row(
                L10n.string("sync.diagnostics.pushRegistration", defaultValue: "Push Registration"),
                value: pushStateLabel,
                systemImage: "antenna.radiowave.left.and.right"
            )
            row(
                L10n.string("sync.diagnostics.lastPush", defaultValue: "Last Push Received"),
                value: lastPushLabel,
                systemImage: "bell"
            )
        } header: {
            Text(L10n.string("sync.diagnostics.push", defaultValue: "APNs Push"))
        } footer: {
            Text(L10n.string(
                "sync.diagnostics.push.footer",
                defaultValue: "「已注册但从未收到」指向 CloudKit 订阅侧；「注册失败」指向 App ID 的 Push Notifications 能力或描述文件。"
            ))
        }
    }

    private var manualPassSection: some View {
        Section {
            Button {
                CloudSyncEngine.shared.syncNow()
                Task { await refreshPendingPhotos() }
            } label: {
                Label(
                    L10n.string("sync.diagnostics.syncNow", defaultValue: "Sync Now"),
                    systemImage: status.state == .syncing ? "hourglass" : "bolt.fill"
                )
            }
            .disabled(status.state == .syncing)
            .appCardRow()
        } footer: {
            Text(L10n.string(
                "sync.diagnostics.syncNow.footer",
                defaultValue: "手动发起一次完整同步（发出本机变更 + 拉取其他设备变更）。若手动同步后对端数据到达，说明链路正常、仅推送通道有问题。"
            ))
        }
    }

    private var repairSection: some View {
        Section {
            Button(role: .destructive) {
                isShowingResetConfirm = true
            } label: {
                Label(
                    L10n.string("sync.diagnostics.reset", defaultValue: "Reset Sync State"),
                    systemImage: "arrow.counterclockwise.circle"
                )
            }
            .appCardRow()
        } footer: {
            Text(L10n.string(
                "sync.diagnostics.reset.footer",
                defaultValue: "引擎清空本地同步状态后从零重新拉取与补发（本地数据不变）。用于记录卡住、乱序丢失或引擎假死后的修复。"
            ))
        }
    }

    private var guideSection: some View {
        Section(L10n.string("sync.diagnostics.guide", defaultValue: "Log Capture")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string(
                    "sync.diagnostics.guide.body",
                    defaultValue: "从 Xcode 运行时看控制台，或 macOS 的「控制台」App 按子系统 top.hapaul.qianlai.local 过滤；所有同步行为都打在 [cloudsync] 前缀下。反馈问题时把两侧从启动到记账的完整日志贴回。"
                ))
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .appCardRow()
        }
    }

    // MARK: - Rows

    private func row(_ title: String, value: String, systemImage: String) -> some View {
        HStack(alignment: .top) {
            Label(title, systemImage: systemImage)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .appCardRow()
    }

    // MARK: - Labels

    private var stateLabel: String {
        switch status.state {
        case .idle:
            return L10n.string("sync.diagnostics.state.idle", defaultValue: "Up to Date")
        case .syncing:
            return L10n.string("sync.diagnostics.state.syncing", defaultValue: "Syncing…")
        case .icloudUnavailable:
            return L10n.string("sync.diagnostics.state.icloudUnavailable", defaultValue: "iCloud Unavailable")
        case .quotaExceeded:
            return L10n.string("sync.diagnostics.state.quotaExceeded", defaultValue: "iCloud Storage Full")
        case .error:
            return L10n.string("sync.diagnostics.state.error", defaultValue: "Error")
        }
    }

    private var pushStateLabel: String {
        switch push.state {
        case .notRequested:
            return L10n.string("sync.diagnostics.push.notRequested", defaultValue: "Not Requested")
        case .registering:
            return L10n.string("sync.diagnostics.push.registering", defaultValue: "Registering…")
        case .registered(let tokenPrefix):
            return L10n.string(
                "sync.diagnostics.push.registered",
                defaultValue: "Registered (\(tokenPrefix)…)"
            )
        case .failed(let reason):
            return L10n.string("sync.diagnostics.push.failed", defaultValue: "Failed: \(reason)")
        }
    }

    private var lastPushLabel: String {
        guard let at = push.lastPushReceivedAt else {
            return L10n.string("sync.diagnostics.lastPush.never", defaultValue: "Never")
        }
        return at.formatted(date: .abbreviated, time: .standard)
    }
}
