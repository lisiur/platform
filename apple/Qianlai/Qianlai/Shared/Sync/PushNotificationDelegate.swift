//
//  PushNotificationDelegate.swift
//  Qianlai
//
//  APNs registration for CKSyncEngine's push-driven fetch (ISSUE-141).
//
//  CKSyncEngine responds to CloudKit's pushes at the system level on its
//  own — there is no forwarding API. What the app must provide is the
//  registration itself: without `registerForRemoteNotifications()` the
//  app never appears on APNs, CloudKit's pushes have nowhere to land,
//  and other devices' changes only arrive on the engine's long
//  scheduled passes. The iOS `didReceiveRemoteNotification` handler
//  just ends the background-fetch allotment (`.newData`) while the
//  engine's own fetch runs (the pattern in Apple's CKSyncEngine sample).
//
//  Portal prerequisite (one-time, developer account): the App ID's
//  Push Notifications capability enabled, so the signing profile
//  carries the aps-environment entitlement. No APNs key or SSL
//  certificate is needed — those authenticate a third-party push
//  SENDER; here Apple's CloudKit servers send the pushes themselves.
//
//  The outcomes (registered / failed reason / last push arrival) land
//  in `PushRegistration.shared`, which the sync diagnostics surface
//  (`SyncDiagnosticsView`) presents — triage without touching Console.
//

import SwiftUI

/// The observable record of this device's APNs push registration and
/// delivery — the sync diagnostics surface reads it so the user can
/// tell "registration failed" (portal/profile problem) from
/// "registered but pushes never arrive" (CloudKit subscription
/// problem) from "pushes arrive" (delivery is fine, look elsewhere).
@MainActor
@Observable
final class PushRegistration {
    static let shared = PushRegistration()

    enum State: Equatable {
        /// The delegate hasn't asked yet (fresh launch, first tick).
        case notRequested
        /// `registerForRemoteNotifications` called, system answer pending.
        case registering
        /// Token received — APNs knows this install.
        case registered(tokenPrefix: String)
        /// Registration refused — usually the App ID's Push Notifications
        /// capability is off, so the profile carries no aps-environment.
        case failed(reason: String)
    }

    private(set) var state: State = .notRequested

    /// The last time a CloudKit push reached this device (nil = never) —
    /// a registered-but-never-reached state points at the subscription
    /// side, not the entitlement side.
    private(set) var lastPushReceivedAt: Date?

    /// The delegate's write path (app delegate callbacks are main-thread;
    /// these run there via `MainActor.assumeIsolated`).
    func record(_ newState: State) {
        state = newState
    }

    func recordPushArrival() {
        lastPushReceivedAt = Date()
    }

    private init() {}
}

#if os(iOS)
import UIKit

/// iOS push registration (installed via `@UIApplicationDelegateAdaptor`
/// in `QianlaiApp`).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // The system no-ops on repeat registration; call it every launch.
        application.registerForRemoteNotifications()
        CloudSyncEngine.logLine("push: registerForRemoteNotifications requested")
        MainActor.assumeIsolated {
            PushRegistration.shared.record(.registering)
        }
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        CloudSyncEngine.logLine("push: registered with APNs (token \(token.prefix(12))…)")
        MainActor.assumeIsolated {
            PushRegistration.shared.record(.registered(tokenPrefix: String(token.prefix(12))))
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Most common cause: the App ID lacks the Push Notifications
        // capability, so the provisioning profile carries no
        // aps-environment entitlement.
        CloudSyncEngine.logLine("push: registration FAILED: \(error.localizedDescription)")
        MainActor.assumeIsolated {
            PushRegistration.shared.record(.failed(reason: error.localizedDescription))
        }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        // The engine handles the push itself; this only tells the system
        // there was data while it does (background-fetch allotment).
        CloudSyncEngine.logLine("push: notification received")
        MainActor.assumeIsolated {
            PushRegistration.shared.recordPushArrival()
        }
        completionHandler(.newData)
    }
}

#else
import AppKit

/// macOS push registration (installed via `@NSApplicationDelegateAdaptor`
/// in `QianlaiApp`).
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Bounded auto-retry: a stale apsd (the App ID's push capability
    /// was just enabled and the daemon hasn't refreshed) refuses the
    /// first registration with `OSStatus error 13` and usually accepts
    /// a retry after it refreshes. One retry per launch — a persistent
    /// failure is a real entitlement/profile problem no retry fixes.
    private var hasRetried = false
    private var retryWorkItem: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        register()
        activateSyncEngineAtLaunch()
    }

    /// W1 (ISSUE-224): the engine's fetch is latched on the app
    /// ACTIVATION notification — and a cold start fires that exactly
    /// once, long before SwiftUI's `.task` gets through
    /// `restoreSession`. Creating the engine HERE (before the
    /// activation lands) lets the engine itself consume the cold-start
    /// trigger and run a real startup fetch, so data other devices
    /// wrote while this Mac was closed is visible without switching
    /// apps. The local database is opened synchronously in `App.init`,
    /// so it is ready by the time this delegate callback runs; the
    /// `.task` activation stays as the idempotent fallback (activate()
    /// re-enters to just tick()).
    private func activateSyncEngineAtLaunch() {
        // The tab-shell demo harness must stay engine-free (the same
        // gate the .task path uses). The test host too (ISSUE-235): a
        // live engine drains the shared outbox from the main actor,
        // racing the suites' outbox assertions — the skip is logged so
        // a full-suite run shows the gate fired.
        guard !ProcessInfo.processInfo.isTabShellDemo else { return }
        guard !ProcessInfo.processInfo.isRunningTests else {
            CloudSyncEngine.logLine("activate: skipped (test host)")
            return
        }
        // Install the widget reload hook BEFORE activation — the
        // engine's fetched events call it the moment the startup fetch
        // lands content.
        WidgetSyncReloadHook.reload = { WidgetSync.reloadTimelines() }
        guard let database = LocalStoreGateway.shared.database else {
            CloudSyncEngine.logLine(
                "activate: database unavailable at didFinishLaunching (falling back to task path)"
            )
            return
        }
        CloudSyncEngine.shared.activate(database: database)
        CloudSyncEngine.logLine("activate: cold-start fetch path armed (didFinishLaunching)")
    }

    private func register() {
        NSApplication.shared.registerForRemoteNotifications()
        CloudSyncEngine.logLine("push: registerForRemoteNotifications requested")
        MainActor.assumeIsolated {
            PushRegistration.shared.record(.registering)
        }
    }

    func application(
        _ application: NSApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        CloudSyncEngine.logLine("push: registered with APNs (token \(token.prefix(12))…)")
        MainActor.assumeIsolated {
            PushRegistration.shared.record(.registered(tokenPrefix: String(token.prefix(12))))
        }
    }

    func application(
        _ application: NSApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // OSStatus 13 here is classically a stale apsd or a mac
        // provisioning profile predating the push capability.
        CloudSyncEngine.logLine("push: registration FAILED: \(error.localizedDescription)")
        MainActor.assumeIsolated {
            PushRegistration.shared.record(.failed(reason: error.localizedDescription))
        }
        guard !hasRetried else { return }
        hasRetried = true
        CloudSyncEngine.logLine("push: retrying registration in 6s")
        let item = DispatchWorkItem { [weak self] in self?.register() }
        retryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: item)
    }

    func application(
        _ application: NSApplication,
        didReceiveRemoteNotification userInfo: [String: Any]
    ) {
        // The engine handles the push itself — arrival visibility only.
        CloudSyncEngine.logLine("push: notification received")
        MainActor.assumeIsolated {
            PushRegistration.shared.recordPushArrival()
        }
    }
}
#endif
