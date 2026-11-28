import Foundation
import Testing
@testable import bitlocal

@MainActor
@Suite(.tags(.persistence))
final class SavedPlacesStoreTests {
    private let suiteName: String
    private let defaults: UserDefaults

    init() {
        suiteName = "SavedPlacesStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    deinit {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    @Test func toggleSavedPersistsAcrossInstances() {
        let store = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        #expect(store.isSaved("place-1") == false)

        store.toggleSaved("place-1")
        #expect(store.isSaved("place-1"))
        #expect(store.savedIDs == ["place-1"])
        #expect(store.pendingAdditionIDs == ["place-1"])
        #expect(store.pendingRemovalIDs.isEmpty)

        // Fresh store instance reading the same defaults should restore saved IDs and pending queues.
        let reloaded = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        #expect(reloaded.isSaved("place-1"))
        #expect(reloaded.pendingAdditionIDs == ["place-1"])
    }

    @Test func toggleUnsaveMovesPlaceFromPendingAdditionsToPendingRemovals() {
        let store = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        store.toggleSaved("place-42")
        #expect(store.pendingAdditionIDs == ["place-42"])

        store.toggleSaved("place-42")
        #expect(store.isSaved("place-42") == false)
        #expect(store.pendingAdditionIDs.isEmpty)
        #expect(store.pendingRemovalIDs == ["place-42"])

        // Re-saving removes from pendingRemovals and re-queues in pendingAdditions.
        store.toggleSaved("place-42")
        #expect(store.isSaved("place-42"))
        #expect(store.pendingAdditionIDs == ["place-42"])
        #expect(store.pendingRemovalIDs.isEmpty)
    }

    @Test func toggleIgnoresEmptyPlaceID() {
        let store = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        store.toggleSaved("")
        #expect(store.savedIDs.isEmpty)
        #expect(store.pendingAdditionIDs.isEmpty)
        #expect(store.pendingRemovalIDs.isEmpty)
    }

    @Test func applyCloudMergeAddsRemoteIDsWithoutResurrectingPendingRemovals() {
        let store = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        store.toggleSaved("local-only")
        store.toggleSaved("deleted-locally")
        store.toggleSaved("deleted-locally") // Now in pendingRemovals

        store.applyCloudMerge(remoteIDs: ["remote-new", "deleted-locally", "local-only"])

        #expect(store.savedIDs == ["local-only", "remote-new"])
        #expect(store.isSaved("deleted-locally") == false)

        // Verify merged set was persisted.
        let reloaded = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        #expect(reloaded.savedIDs == ["local-only", "remote-new"])
    }

    @Test func applyCloudMergeDropsPlacesUnsavedOnAnotherDevice() {
        // Simulates places saved and confirmed in iCloud earlier (known remotely, not pending, not recent).
        defaults.set(["synced-place", "still-remote"], forKey: "bitlocal.savedPlaceIDs.v1")
        defaults.set(["synced-place", "still-remote"], forKey: "bitlocal.savedPlaceKnownRemoteIDs.v1")
        let store = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)

        store.applyCloudMerge(remoteIDs: ["still-remote"])

        #expect(store.savedIDs == ["still-remote"])
        let reloaded = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        #expect(reloaded.savedIDs == ["still-remote"])
    }

    @Test func applyCloudMergeKeepsAndQueuesLocalPlacesICloudNeverHad() {
        // e.g. bookmarks from before sync existed, or after switching Apple ID.
        defaults.set(["never-uploaded"], forKey: "bitlocal.savedPlaceIDs.v1")
        let store = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)

        store.applyCloudMerge(remoteIDs: ["other-device"])

        #expect(store.savedIDs == ["never-uploaded", "other-device"])
        #expect(store.pendingAdditionIDs == ["never-uploaded"])
    }

    @Test func applyCloudMergeLeavesRecentlyTouchedPlacesAloneUntilGraceExpires() {
        defaults.set(["confirmed"], forKey: "bitlocal.savedPlaceIDs.v1")
        let store = SavedPlacesStore(userDefaults: defaults, enableCloudKitSync: false)
        let touchedAt = Date(timeIntervalSince1970: 1_000_000)

        // Save then un-save quickly; both changes are recent, so a stale query that still
        // lists the record must not bring it back.
        store.toggleSaved("flicker", referenceDate: touchedAt)
        store.toggleSaved("flicker", referenceDate: touchedAt)
        store.applyCloudMerge(remoteIDs: ["confirmed", "flicker"], referenceDate: touchedAt.addingTimeInterval(5))
        #expect(store.isSaved("flicker") == false)

        // After the grace interval a pending removal still wins over the remote record.
        store.applyCloudMerge(
            remoteIDs: ["confirmed", "flicker"],
            referenceDate: touchedAt.addingTimeInterval(SavedPlacesStore.recentWriteGraceInterval + 1)
        )
        #expect(store.isSaved("flicker") == false)
        #expect(store.isSaved("confirmed"))
    }
}
