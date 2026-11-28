import CloudKit
import Foundation
import Observation

@MainActor
@Observable
final class SavedPlacesStore {
    static let shared = SavedPlacesStore()

    private(set) var savedIDs: Set<String>

    private static let userDefaultsKey = "bitlocal.savedPlaceIDs.v1"
    private static let pendingAdditionsKey = "bitlocal.savedPlacePendingAdditions.v1"
    private static let pendingRemovalsKey = "bitlocal.savedPlacePendingRemovals.v1"
    /// IDs this device has seen in (or written to) iCloud. A local ID is only dropped when it
    /// was known remotely and has since disappeared, i.e. another device un-saved it.
    private static let knownRemoteIDsKey = "bitlocal.savedPlaceKnownRemoteIDs.v1"
    private static let cloudUserRecordNameKey = "bitlocal.savedPlaceCloudUserRecordName.v1"
    private static let cloudKitContainerIdentifier = "iCloud.app.bitlocal.bitlocal"
    private static let recordType = "SavedPlace"
    private static let placeIDField = "placeID"
    private static let recordNamePrefix = "saved-"

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let enableCloudKitSync: Bool
    @ObservationIgnored private lazy var container = CKContainer(identifier: Self.cloudKitContainerIdentifier)
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var lastSyncStartedAt: Date?
    @ObservationIgnored private var pendingAdditions: Set<String>
    @ObservationIgnored private var pendingRemovals: Set<String>
    @ObservationIgnored private var knownRemoteIDs: Set<String>
    /// Single serial worker that pushes queued saves/removals to CloudKit one at a time,
    /// so a quick save → un-save can never land in CloudKit out of order.
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherFlush = false
    /// IDs touched locally or written to CloudKit recently. CloudKit queries are eventually
    /// consistent, so a fetch right after a write can still miss (or still include) that record;
    /// reconciliation leaves these IDs alone until the grace interval passes.
    @ObservationIgnored private var recentWriteDates: [String: Date] = [:]
    static let recentWriteGraceInterval: TimeInterval = 120

    var pendingAdditionIDs: Set<String> { pendingAdditions }
    var pendingRemovalIDs: Set<String> { pendingRemovals }

    init(userDefaults: UserDefaults = .standard, enableCloudKitSync: Bool = true) {
        self.userDefaults = userDefaults
        self.enableCloudKitSync = enableCloudKitSync
        self.savedIDs = Set(userDefaults.stringArray(forKey: Self.userDefaultsKey) ?? [])
        self.pendingAdditions = Set(userDefaults.stringArray(forKey: Self.pendingAdditionsKey) ?? [])
        self.pendingRemovals = Set(userDefaults.stringArray(forKey: Self.pendingRemovalsKey) ?? [])
        self.knownRemoteIDs = Set(userDefaults.stringArray(forKey: Self.knownRemoteIDsKey) ?? [])

        if enableCloudKitSync {
            Task { [weak self] in
                await self?.syncFromCloudIfAvailable()
            }
        }
    }

    func isSaved(_ placeID: String) -> Bool {
        savedIDs.contains(placeID)
    }

    func toggleSaved(_ placeID: String, referenceDate: Date = .now) {
        guard !placeID.isEmpty else { return }

        if savedIDs.contains(placeID) {
            savedIDs.remove(placeID)
            pendingAdditions.remove(placeID)
            pendingRemovals.insert(placeID)
        } else {
            savedIDs.insert(placeID)
            pendingRemovals.remove(placeID)
            pendingAdditions.insert(placeID)
        }
        recentWriteDates[placeID] = referenceDate

        persistToUserDefaults()

        guard enableCloudKitSync else { return }
        scheduleFlush()
    }

    /// Two-way (three-way) reconciliation with the CloudKit private database:
    /// - remote IDs missing locally are added (saved on another device), unless removed here and still queued;
    /// - local IDs that were known remotely but are now gone are dropped (un-saved on another device),
    ///   unless re-added here and still queued;
    /// - local IDs iCloud has never had (e.g. after switching Apple ID) are kept and queued for upload;
    /// - IDs written within `recentWriteGraceInterval` are left as they are, because the query may be stale.
    func applyCloudMerge(remoteIDs: Set<String>, referenceDate: Date = .now) {
        recentWriteDates = recentWriteDates.filter {
            referenceDate.timeIntervalSince($0.value) < Self.recentWriteGraceInterval
        }
        let protectedIDs = Set(recentWriteDates.keys)

        var merged = savedIDs
        for placeID in remoteIDs where !merged.contains(placeID) {
            guard !pendingRemovals.contains(placeID), !protectedIDs.contains(placeID) else { continue }
            merged.insert(placeID)
        }
        for placeID in savedIDs where !remoteIDs.contains(placeID) {
            guard !pendingAdditions.contains(placeID), !protectedIDs.contains(placeID) else { continue }
            if knownRemoteIDs.contains(placeID) {
                merged.remove(placeID)
            } else {
                pendingAdditions.insert(placeID)
            }
        }

        // Keep "known" as what iCloud actually holds, plus recent writes that the query may
        // not reflect yet, so the next sync can tell remote deletions from never-uploaded IDs.
        knownRemoteIDs = remoteIDs.union(protectedIDs.intersection(knownRemoteIDs))
        if merged != savedIDs {
            savedIDs = merged
        }
        persistToUserDefaults()
    }

    /// Flushes queued changes and reconciles with iCloud. Safe to call often (launch,
    /// returning to the foreground, network coming back): overlapping calls are dropped.
    func syncFromCloudIfAvailable(force: Bool = true) async {
        guard enableCloudKitSync else { return }
        guard !isSyncing else { return }
        // Foreground activations are frequent (Control Center, app switcher); skip the
        // iCloud round-trip when one ran moments ago unless a caller forces it.
        if !force, let lastSyncStartedAt, Date.now.timeIntervalSince(lastSyncStartedAt) < 60 {
            return
        }
        lastSyncStartedAt = .now
        isSyncing = true
        defer { isSyncing = false }

        guard await isCloudKitAvailable() else { return }

        // A different iCloud account has a different private database: forget what the old
        // one held so its absence isn't read as "deleted on another device".
        if let userRecordName = try? await container.userRecordID().recordName,
           userDefaults.string(forKey: Self.cloudUserRecordNameKey) != userRecordName {
            knownRemoteIDs = []
            userDefaults.set(userRecordName, forKey: Self.cloudUserRecordNameKey)
            persistToUserDefaults()
        }

        scheduleFlush()
        await flushTask?.value

        do {
            let database = container.privateCloudDatabase
            let query = CKQuery(recordType: Self.recordType, predicate: NSPredicate(value: true))
            var remoteIDs = Set<String>()

            let initialPage = try await database.records(
                matching: query,
                desiredKeys: [Self.placeIDField]
            )
            for (_, result) in initialPage.matchResults {
                if case .success(let record) = result, let placeID = placeID(from: record) {
                    remoteIDs.insert(placeID)
                }
            }

            var cursor = initialPage.queryCursor
            while let activeCursor = cursor {
                let nextPage = try await database.records(
                    continuingMatchFrom: activeCursor,
                    desiredKeys: [Self.placeIDField]
                )
                for (_, result) in nextPage.matchResults {
                    if case .success(let record) = result, let placeID = placeID(from: record) {
                        remoteIDs.insert(placeID)
                    }
                }
                cursor = nextPage.queryCursor
            }

            applyCloudMerge(remoteIDs: remoteIDs)
            if !pendingAdditions.intersection(savedIDs).isEmpty {
                scheduleFlush()
            }
        } catch {
            // CloudKit sync is best-effort; a failed query (offline, schema not deployed)
            // must never drop local bookmarks, so skip reconciliation entirely.
        }
    }

    private func scheduleFlush() {
        needsAnotherFlush = true
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            guard let self else { return }
            while self.needsAnotherFlush {
                self.needsAnotherFlush = false
                let completed = await self.flushPendingChangesOnce()
                // Stop on failure (offline / iCloud unavailable); the queue persists and is
                // retried on the next sync trigger instead of spinning.
                if !completed { break }
            }
            self.flushTask = nil
        }
    }

    /// Pushes every queued change once, serially. Returns `false` when CloudKit is unreachable.
    private func flushPendingChangesOnce() async -> Bool {
        guard await isCloudKitAvailable() else { return false }

        for placeID in pendingAdditions.intersection(savedIDs).sorted() {
            guard await saveRecordToCloud(placeID: placeID) else { return false }
        }
        for placeID in pendingRemovals.subtracting(savedIDs).sorted() {
            guard await deleteRecordFromCloud(placeID: placeID) else { return false }
        }
        return true
    }

    private func persistToUserDefaults() {
        userDefaults.set(Array(savedIDs).sorted(), forKey: Self.userDefaultsKey)
        if pendingAdditions.isEmpty {
            userDefaults.removeObject(forKey: Self.pendingAdditionsKey)
        } else {
            userDefaults.set(Array(pendingAdditions).sorted(), forKey: Self.pendingAdditionsKey)
        }
        if pendingRemovals.isEmpty {
            userDefaults.removeObject(forKey: Self.pendingRemovalsKey)
        } else {
            userDefaults.set(Array(pendingRemovals).sorted(), forKey: Self.pendingRemovalsKey)
        }
        userDefaults.set(Array(knownRemoteIDs).sorted(), forKey: Self.knownRemoteIDsKey)
    }

    private func isCloudKitAvailable() async -> Bool {
        do {
            let status = try await container.accountStatus()
            return status == .available
        } catch {
            return false
        }
    }

    private func recordID(for placeID: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "\(Self.recordNamePrefix)\(placeID)")
    }

    private func placeID(from record: CKRecord) -> String? {
        if let placeID = record[Self.placeIDField] as? String, !placeID.isEmpty {
            return placeID
        }
        let recordName = record.recordID.recordName
        if recordName.hasPrefix(Self.recordNamePrefix) {
            let suffix = String(recordName.dropFirst(Self.recordNamePrefix.count))
            return suffix.isEmpty ? nil : suffix
        }
        return nil
    }

    /// Returns `false` only for errors worth retrying later (network, iCloud unavailable).
    private func saveRecordToCloud(placeID: String) async -> Bool {
        guard savedIDs.contains(placeID) else { return true }

        let record = CKRecord(recordType: Self.recordType, recordID: recordID(for: placeID))
        record[Self.placeIDField] = placeID as CKRecordValue

        do {
            _ = try await container.privateCloudDatabase.save(record)
        } catch let ckError as CKError where ckError.code == .serverRecordChanged {
            // Record already exists in iCloud; treat as saved.
        } catch {
            return false
        }
        pendingAdditions.remove(placeID)
        knownRemoteIDs.insert(placeID)
        recentWriteDates[placeID] = .now
        persistToUserDefaults()
        return true
    }

    private func deleteRecordFromCloud(placeID: String) async -> Bool {
        guard !savedIDs.contains(placeID) else { return true }

        do {
            _ = try await container.privateCloudDatabase.deleteRecord(withID: recordID(for: placeID))
        } catch let ckError as CKError where ckError.code == .unknownItem {
            // Already gone.
        } catch {
            return false
        }
        // Only clear the removal if the user didn't re-save while the delete was in flight;
        // a re-save re-queues an addition, which the serial flush loop handles next.
        if !savedIDs.contains(placeID) {
            pendingRemovals.remove(placeID)
        }
        knownRemoteIDs.remove(placeID)
        recentWriteDates[placeID] = .now
        persistToUserDefaults()
        return true
    }
}
