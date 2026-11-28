//
//  bitlocalApp.swift
//  bitlocal
//
//  Created by Joe Castagnaro on 4/6/25.
//

import SwiftUI
import Foundation // for Debug logging

extension EnvironmentValues {
    @Entry var bitLocalWindowSceneID: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}

@main
struct bitlocalApp: App {
    @UIApplicationDelegateAdaptor(BitLocalAppDelegate.self) private var appDelegate

    private let merchantAlertsManager = MerchantAlertsManager.shared
    private let intentRouter = BitLocalAppIntentRouter.shared

    init() {
        MyFont.registerFonts()
    }

    var body: some Scene {
        WindowGroup {
            BitLocalWindowScene(
                merchantAlertsManager: merchantAlertsManager,
                intentRouter: intentRouter
            )
        }
    }
}

/// Owns per-window state so multi-window iPad / iPhone Duo scenes each keep
/// isolated map, navigation, and scene-phase lifecycles instead of sharing `App` state.
private struct BitLocalWindowScene: View {
    let merchantAlertsManager: MerchantAlertsManager
    let intentRouter: BitLocalAppIntentRouter

    @Environment(\.scenePhase) private var scenePhase
    @State private var windowSceneID = UUID()
    @State private var contentViewModel = ContentViewModel()

    // Track scene phase timing to avoid false triggers
    @State private var lastActiveTime: Date = .now
    @State private var lastBackgroundTime: Date?
    @State private var scenePhaseTask: Task<Void, Never>?

    var body: some View {
        RootView()
            .environment(contentViewModel)
            .environment(merchantAlertsManager)
            .environment(intentRouter)
            .environment(\.bitLocalWindowSceneID, windowSceneID)
            .task {
                _ = await merchantAlertsManager.refreshStatus()
            }
            .onChange(of: NetworkReachabilityMonitor.shared.isOffline) { _, isOffline in
                // Flush bookmarks queued while offline as soon as the network is back.
                guard !isOffline else { return }
                Task {
                    await SavedPlacesStore.shared.syncFromCloudIfAvailable()
                }
            }
            .onChange(of: scenePhase) { oldPhase, newPhase in
                Debug.log("scenePhase changed from \(oldPhase) to: \(newPhase)")

                // Cancel any pending task
                scenePhaseTask?.cancel()
                scenePhaseTask = nil

                // Batch state changes to minimize UI updates
                handleScenePhaseChange(from: oldPhase, to: newPhase)
            }
    }

    private func handleScenePhaseChange(from oldPhase: ScenePhase, to newPhase: ScenePhase) {
        switch newPhase {
        case .active:
            handleActiveState(from: oldPhase)
            Task {
                _ = await merchantAlertsManager.refreshStatus()
            }
            Task {
                // Pick up saves/removals from other devices and retry anything queued.
                await SavedPlacesStore.shared.syncFromCloudIfAvailable(force: false)
            }

        case .inactive:
            Debug.log("Scene became inactive")
            // Don't immediately update - batch with potential background state
            scenePhaseTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                // Only update if we're still inactive (haven't moved to background)
                if scenePhase == .inactive {
                    contentViewModel.handleAppBecameInactive()
                }
            }

        case .background:
            Debug.log("Scene entered background")
            lastBackgroundTime = .now
            // Update state immediately since we know we're backgrounded
            contentViewModel.handleAppEnteredBackground()

        @unknown default:
            Debug.log("Unknown scene phase: \(newPhase)")
        }
    }

    private func handleActiveState(from oldPhase: ScenePhase) {
        let now = Date.now

        // Calculate time since last background (if any)
        let timeSinceBackground = lastBackgroundTime?.timeIntervalSince(now) ?? 0
        let backgroundDuration = abs(timeSinceBackground)

        // Calculate time since last active
        let timeSinceLastActive = now.timeIntervalSince(lastActiveTime)

        Debug.log("Scene became active - from: \(oldPhase)")
        Debug.log("Time since last active: \(timeSinceLastActive)s")
        Debug.log("Background duration: \(backgroundDuration)s")

        lastActiveTime = now

        // Always update to active state first
        contentViewModel.handleAppBecameActive()

        // But debounce fetching behavior for rapid transitions
        if timeSinceLastActive < 2.0 {
            Debug.log("Rapid active transition detected - skipping fetch")
            return
        }

        // Only fetch if coming from meaningful background time
        let shouldFetch = shouldFetchOnActive(
            fromPhase: oldPhase,
            backgroundDuration: backgroundDuration,
            timeSinceLastActive: timeSinceLastActive
        )

        if shouldFetch {
            Debug.log("Scheduling additional fetchElements() - meaningful app return")

            // Small delay to let UI settle, especially after true app return
            scenePhaseTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                // Only fetch if still active
                if contentViewModel.appState == .active {
                    contentViewModel.fetchElements()
                }
            }
        } else {
            Debug.log("Skipping additional fetchElements() - not a meaningful app return")
        }
    }

    private func shouldFetchOnActive(
        fromPhase: ScenePhase,
        backgroundDuration: TimeInterval,
        timeSinceLastActive: TimeInterval
    ) -> Bool {
        // Don't fetch if transitioning from inactive (likely rapid transition)
        if fromPhase == .inactive && backgroundDuration < 5.0 {
            Debug.log("Not fetching: rapid inactive→active transition")
            return false
        }

        // Don't fetch if we were active very recently (simulator glitch)
        if timeSinceLastActive < 10.0 {
            Debug.log("Not fetching: was active recently (\(timeSinceLastActive)s ago)")
            return false
        }

        // Fetch if coming from background and it's been a while
        if fromPhase == .background && backgroundDuration > 30.0 {
            Debug.log("Fetching: returning from background after \(backgroundDuration)s")
            return true
        }

        // Fetch if it's been more than 5 minutes since last active
        if timeSinceLastActive > 300.0 {
            Debug.log("Fetching: been inactive for \(timeSinceLastActive)s")
            return true
        }

        Debug.log("Not fetching: conditions not met")
        return false
    }
}
