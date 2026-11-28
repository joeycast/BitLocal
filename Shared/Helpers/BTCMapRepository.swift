import Foundation

private actor BTCMapRefreshCoordinator {
    private var isInFlight = false
    private var pendingCompletions: [@Sendable ([Element]?) -> Void] = []

    func enqueue(_ completion: @escaping @Sendable ([Element]?) -> Void) -> Bool {
        pendingCompletions.append(completion)
        guard !isInFlight else {
            return false
        }
        isInFlight = true
        return true
    }

    func pendingCount() -> Int {
        pendingCompletions.count
    }

    func finish() -> [@Sendable ([Element]?) -> Void] {
        let callbacks = pendingCompletions
        pendingCompletions.removeAll()
        isInFlight = false
        return callbacks
    }
}

final class BTCMapRepository: BTCMapRepositoryProtocol, @unchecked Sendable {
    static let shared = BTCMapRepository()
    static let epochISO8601 = "1970-01-01T00:00:00Z"

    private let v2AreasClient = BTCMapV2AreasClient()
    private let v3Client = BTCMapV3AreasClient()
    private let v4Client: BTCMapV4ClientProtocol
    private let userDefaults: UserDefaults
    private let cacheDirectory: URL
    private let lastAppVersionKey = "btcmap_last_app_version"
    private let cacheIOQueue = DispatchQueue(label: "app.bitlocal.btcmap-cache-io", qos: .utility)
    private let refreshCoordinator = BTCMapRefreshCoordinator()
    /// Last decoded or saved v4 catalog. Only touched on `cacheIOQueue`. Lets every window
    /// (and `hasCachedData()` checks) share one in-memory copy instead of re-decoding ~30k
    /// merchants from disk per call.
    private var memoizedV4Elements: [Element]?

    init(
        v4Client: BTCMapV4ClientProtocol = BTCMapV4Client(),
        userDefaults: UserDefaults = .standard,
        cacheDirectory: URL = .cachesDirectory
    ) {
        self.v4Client = v4Client
        self.userDefaults = userDefaults
        self.cacheDirectory = cacheDirectory
        clearV4CacheIfAppVersionChanged()
    }

    /// Clears v4 on-disk cache (and any leftover legacy v2 `elements.json`) when the
    /// app marketing version changes so migrations / mapping changes are not stuck on stale JSON.
    private func clearV4CacheIfAppVersionChanged() {
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let storedVersion = userDefaults.string(forKey: lastAppVersionKey)
        guard storedVersion != currentVersion else { return }

        if let storedVersion {
            Debug.logCache("App version changed from \(storedVersion) to \(currentVersion); clearing v4 merchant cache")
        } else {
            Debug.logCache("Recording app version \(currentVersion); clearing any pre-tracking v4 merchant cache")
        }
        cacheIOQueue.sync {
            memoizedV4Elements = nil
            try? FileManager.default.removeItem(at: v4ElementsFileURL)
            try? FileManager.default.removeItem(at: v4SyncStateFileURL)
            try? FileManager.default.removeItem(at: cacheDirectory.appending(path: "elements.json"))
        }
        userDefaults.set(currentVersion, forKey: lastAppVersionKey)
    }

    private var v4ElementsFileURL: URL {
        cacheDirectory.appending(path: "btcmap_elements_v4.json")
    }

    private var v4SyncStateFileURL: URL {
        cacheDirectory.appending(path: "btcmap_v4_sync_state.json")
    }

    func loadCachedElements() -> [Element]? {
        loadV4Elements()
    }

    func hasCachedData() -> Bool {
        hasV4CachedData()
    }

    func lastSuccessfulSyncAtISO8601() -> String? {
        let state = loadV4SyncState()
        if let value = state.lastSuccessfulSyncAt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
            return value
        }
        // Fall back to incremental anchor / snapshot time when lastSuccessfulSyncAt
        // was not recorded (older caches).
        if let anchor = state.incrementalAnchorUpdatedSince?.trimmingCharacters(in: .whitespacesAndNewlines),
           !anchor.isEmpty {
            return anchor
        }
        return Self.rfc1123ToISO8601(state.snapshotLastModifiedRFC1123)
    }

    /// Number of callers currently waiting on the in-flight refresh (tests use this to
    /// release a held fetch only after every caller has joined, instead of sleeping).
    func pendingRefreshCallbackCount() async -> Int {
        await refreshCoordinator.pendingCount()
    }

    func refreshElements(completion: @escaping @Sendable ([Element]?) -> Void) {
        Debug.logAPI("BTCMapRepository: refreshing v4 merchants")
        refreshV4(completion: completion)
    }

    func searchPlaces(query: V4SearchQuery, completion: @escaping @Sendable (Result<[V4PlaceRecord], Error>) -> Void) {
        v4Client.searchPlaces(query: query, completion: completion)
    }

    func fetchPlace(id: String, completion: @escaping @Sendable (Result<V4PlaceRecord, Error>) -> Void) {
        v4Client.fetchPlace(id: id, completion: completion)
    }

    func fetchEvents(query: V4EventsQuery, completion: @escaping @Sendable (Result<[V4EventRecord], Error>) -> Void) {
        v4Client.fetchEvents(query: query, completion: completion)
    }

    func fetchV3Areas(updatedSince: String, limit: Int, completion: @escaping @Sendable (Result<[V3AreaRecord], Error>) -> Void) {
        v3Client.fetchAreas(updatedSince: updatedSince, limit: limit, completion: completion)
    }

    func fetchV2Areas(updatedSince: String, limit: Int, completion: @escaping @Sendable (Result<[V2AreaRecord], Error>) -> Void) {
        v2AreasClient.fetchAreas(updatedSince: updatedSince, limit: limit, completion: completion)
    }

    func fetchV3Area(id: Int, completion: @escaping @Sendable (Result<V3AreaRecord, Error>) -> Void) {
        v3Client.fetchArea(id: id, completion: completion)
    }

    func fetchV3AreaElements(areaID: Int, updatedSince: String, limit: Int, completion: @escaping @Sendable (Result<[V3AreaElementRecord], Error>) -> Void) {
        v3Client.fetchAreaElements(areaID: areaID, updatedSince: updatedSince, limit: limit, completion: completion)
    }

    func fetchPlaceComments(placeID: String, completion: @escaping @Sendable (Result<[V4PlaceCommentRecord], Error>) -> Void) {
        v4Client.fetchPlaceComments(placeID: placeID, completion: completion)
    }

    private func refreshV4(completion: @escaping @Sendable ([Element]?) -> Void) {
        let coordinator = refreshCoordinator
        Task { [weak self] in
            let shouldStartRefresh = await coordinator.enqueue(completion)
            guard shouldStartRefresh else {
                Debug.logTiming("sync", "coalescing refresh onto in-flight v4 sync")
                return
            }

            guard let self else {
                let completions = await coordinator.finish()
                completions.forEach { $0(nil) }
                return
            }

            let hadV4Cache = self.hasV4CachedData()
            let finishRefresh: @Sendable ([Element]?) -> Void = { [weak self] elements in
                if let self {
                    self.finishV4Refresh(elements: elements)
                } else {
                    Task {
                        let completions = await coordinator.finish()
                        completions.forEach { $0(elements) }
                    }
                }
            }
            let startIncremental: @Sendable (String?, [Element]?, V4SyncState?) -> Void = { [weak self] initialAnchorOverride, initialExistingOverride, initialSyncStateOverride in
                guard let self else {
                    finishRefresh(nil)
                    return
                }
                Debug.logTiming("sync", "starting v4 incremental sync (hadCache=\(hadV4Cache))")
                self.performV4IncrementalSync(
                    initialAnchorOverride: initialAnchorOverride,
                    initialExistingOverride: initialExistingOverride,
                    initialSyncStateOverride: initialSyncStateOverride,
                    completion: { [weak self] result in
                        switch result {
                        case .success(let elements):
                            Debug.logTiming("sync", "v4 incremental sync completed with \(elements.count) elements")
                            finishRefresh(elements)
                        case .failure(let error):
                            Debug.logAPI("BTCMap v4 incremental sync failed: \(error.localizedDescription)")
                            guard let self else {
                                finishRefresh(nil)
                                return
                            }
                            finishRefresh(self.loadV4Elements())
                        }
                    }
                )
            }

            if !hadV4Cache {
                Debug.logAPI("BTCMapRepository: no v4 cache, bootstrapping snapshot")
                Debug.logTiming("sync", "starting v4 snapshot bootstrap")
                self.v4Client.fetchSnapshot { [weak self] result in
                    guard let self else {
                        finishRefresh(nil)
                        return
                    }
                    switch result {
                    case .success(let payload):
                        let fallbackTimestamp = Self.rfc1123ToISO8601(payload.lastModified) ?? Self.currentISO8601()
                        let initialIncrementalAnchor = Self.rfc1123ToISO8601(payload.lastModified) ?? fallbackTimestamp
                        let mapped = payload.records.map { V4PlaceToElementMapper.snapshotRecordToElement($0, fallbackTimestamp: fallbackTimestamp) }
                        Debug.logTiming("sync", "snapshot bootstrap fetched \(mapped.count) records; initial anchor=\(initialIncrementalAnchor)")
                        self.saveV4Elements(mapped, reason: "snapshot-bootstrap")
                        var syncState = self.loadV4SyncState()
                        syncState.snapshotLastModifiedRFC1123 = payload.lastModified
                        // Follow BTC Map's recommended flow: bootstrap from the CDN snapshot,
                        // then incrementally apply only changes newer than the snapshot.
                        syncState.incrementalAnchorUpdatedSince = initialIncrementalAnchor
                        syncState.schemaVersion = V4SyncState.currentSchemaVersion
                        self.saveV4SyncState(syncState)
                        startIncremental(initialIncrementalAnchor, mapped, syncState)
                    case .failure(let error):
                        Debug.logAPI("BTCMap v4 snapshot bootstrap failed: \(error.localizedDescription)")
                        finishRefresh(nil)
                    }
                }
                return
            }

            startIncremental(nil, nil, nil)
        }
    }

    private func finishV4Refresh(elements: [Element]?) {
        let coordinator = refreshCoordinator
        Task {
            let completions = await coordinator.finish()
            completions.forEach { $0(elements) }
        }
    }

    private func performV4IncrementalSync(
        initialAnchorOverride: String? = nil,
        initialExistingOverride: [Element]? = nil,
        initialSyncStateOverride: V4SyncState? = nil,
        completion: @escaping @Sendable (Result<[Element], Error>) -> Void
    ) {
        let existing = initialExistingOverride ?? loadV4Elements() ?? []
        var syncState = initialSyncStateOverride ?? loadV4SyncState()
        var anchor = initialAnchorOverride
            ?? syncState.incrementalAnchorUpdatedSince
            ?? Self.rfc1123ToISO8601(syncState.snapshotLastModifiedRFC1123)
            ?? Self.epochISO8601
        var maxPages = 20

        if shouldForceFullNameBackfill(existing: existing, syncState: syncState) {
            anchor = Self.epochISO8601
            syncState.incrementalAnchorUpdatedSince = Self.epochISO8601
            maxPages = 200
            Debug.logAPI("BTCMapRepository: forcing one-time full v4 backfill to replace stale merchant names")
        }

        Debug.logTiming("sync", "incremental sync stepper ready (existing=\(existing.count), anchor=\(anchor), maxPages=\(maxPages))")

        runV4IncrementalSyncPage(
            anchor: anchor,
            merged: existing,
            syncState: syncState,
            pageCount: 1,
            maxPages: maxPages,
            completion: completion
        )
    }

    private func runV4IncrementalSyncPage(
        anchor: String,
        merged: [Element],
        syncState: V4SyncState,
        pageCount: Int,
        maxPages: Int,
        completion: @escaping @Sendable (Result<[Element], Error>) -> Void
    ) {
        Debug.logTiming("sync", "requesting incremental page \(pageCount) from anchor \(anchor)")
        v4Client.fetchPlaces(updatedSince: anchor, includeDeleted: true) { [weak self] result in
            guard let self else {
                completion(.success(merged))
                return
            }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let records):
                Debug.logTiming("sync", "received incremental page \(pageCount) with \(records.count) records")
                var nextSyncState = syncState
                if records.isEmpty {
                    nextSyncState.schemaVersion = V4SyncState.currentSchemaVersion
                    nextSyncState.lastSuccessfulSyncAt = Self.currentISO8601()
                    self.saveV4Elements(merged, reason: "incremental-empty-page")
                    self.saveV4SyncState(nextSyncState)
                    completion(.success(merged))
                    return
                }

                let incoming = records.map(V4PlaceToElementMapper.placeRecordToElement)
                let nextMerged = Self.mergeElements(existing: merged, incoming: incoming)
                var nextAnchor = anchor

                if let maxUpdated = records.compactMap({ $0.updatedAt }).max(),
                   self.parseFlexibleDate(maxUpdated) != nil {
                    nextAnchor = maxUpdated
                    nextSyncState.incrementalAnchorUpdatedSince = maxUpdated
                }

                self.saveV4SyncState(nextSyncState)

                if records.count >= 5000 && pageCount < maxPages {
                    self.runV4IncrementalSyncPage(
                        anchor: nextAnchor,
                        merged: nextMerged,
                        syncState: nextSyncState,
                        pageCount: pageCount + 1,
                        maxPages: maxPages,
                        completion: completion
                    )
                } else {
                    nextSyncState.schemaVersion = V4SyncState.currentSchemaVersion
                    nextSyncState.lastSuccessfulSyncAt = Self.currentISO8601()
                    self.saveV4Elements(nextMerged, reason: "incremental-final-page")
                    self.saveV4SyncState(nextSyncState)
                    completion(.success(nextMerged))
                }
            }
        }
    }

    private func shouldForceFullNameBackfill(existing: [Element], syncState: V4SyncState) -> Bool {
        guard syncState.schemaVersion < V4SyncState.currentSchemaVersion else { return false }
        guard !existing.isEmpty else { return false }
        return existing.contains { element in
            let name = element.osmJSON?.tags?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.hasPrefix("BTC Map Place #")
        }
    }

    private func loadV4Elements() -> [Element]? {
        cacheIOQueue.sync {
            loadV4ElementsUnlocked()
        }
    }

    private func loadV4ElementsUnlocked() -> [Element]? {
        if let memoizedV4Elements {
            return memoizedV4Elements.isEmpty ? nil : memoizedV4Elements
        }
        do {
            let start = CFAbsoluteTimeGetCurrent()
            let data = try Data(contentsOf: v4ElementsFileURL)
            let readMS = (CFAbsoluteTimeGetCurrent() - start) * 1000
            let decodeStart = CFAbsoluteTimeGetCurrent()
            let elements = try JSONDecoder().decode([Element].self, from: data)
            let decodeMS = (CFAbsoluteTimeGetCurrent() - decodeStart) * 1000
            Debug.logTiming(
                "sync",
                "loadV4Elements count=\(elements.count) bytes=\(data.count) readMS=\(String(format: "%.1f", readMS)) decodeMS=\(String(format: "%.1f", decodeMS))"
            )
            memoizedV4Elements = elements
            return elements.isEmpty ? nil : elements
        } catch {
            return nil
        }
    }

    private func saveV4Elements(_ elements: [Element], reason: String = "unspecified") {
        cacheIOQueue.async {
            self.memoizedV4Elements = elements
            do {
                let start = CFAbsoluteTimeGetCurrent()
                let data = try JSONEncoder().encode(elements)
                let encodeMS = (CFAbsoluteTimeGetCurrent() - start) * 1000
                let writeStart = CFAbsoluteTimeGetCurrent()
                try data.write(to: self.v4ElementsFileURL, options: .atomic)
                let writeMS = (CFAbsoluteTimeGetCurrent() - writeStart) * 1000
                Debug.logCache(
                    "Saved \(elements.count) v4 elements (\(data.count) bytes) to \(self.v4ElementsFileURL.lastPathComponent) [reason=\(reason)] encodeMS=\(String(format: "%.1f", encodeMS)) writeMS=\(String(format: "%.1f", writeMS))"
                )
                Debug.logTiming(
                    "sync",
                    "saveV4Elements count=\(elements.count) bytes=\(data.count) encodeMS=\(String(format: "%.1f", encodeMS)) writeMS=\(String(format: "%.1f", writeMS)) reason=\(reason)"
                )
            } catch {
                Debug.logCache("Failed to save v4 elements: \(error.localizedDescription)")
            }
        }
    }

    private func hasV4CachedData() -> Bool {
        cacheIOQueue.sync {
            if let memoizedV4Elements {
                return !memoizedV4Elements.isEmpty
            }
            guard FileManager.default.fileExists(atPath: v4ElementsFileURL.path) else { return false }
            return (loadV4ElementsUnlocked()?.isEmpty == false)
        }
    }

    private func loadV4SyncState() -> V4SyncState {
        cacheIOQueue.sync {
            do {
                let data = try Data(contentsOf: v4SyncStateFileURL)
                return try JSONDecoder().decode(V4SyncState.self, from: data)
            } catch {
                return .empty
            }
        }
    }

    private func saveV4SyncState(_ state: V4SyncState) {
        cacheIOQueue.async {
            do {
                let data = try JSONEncoder().encode(state)
                try data.write(to: self.v4SyncStateFileURL, options: .atomic)
            } catch {
                Debug.logCache("Failed to save v4 sync state: \(error.localizedDescription)")
            }
        }
    }

    static func mergeElements(existing: [Element], incoming: [Element]) -> [Element] {
        var dictionary = IdentifiableIndex.byID(existing)
        for element in incoming {
            let isDeleted = !(element.deletedAt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if isDeleted {
                dictionary.removeValue(forKey: element.id)
                continue
            }

            if let current = dictionary[element.id] {
                if shouldPreferIncoming(element, over: current) || isIncomingNewer(element, than: current) {
                    dictionary[element.id] = element
                }
            } else {
                dictionary[element.id] = element
            }
        }
        return Array(dictionary.values)
    }

    private static func shouldPreferIncoming(_ incoming: Element, over current: Element) -> Bool {
        let currentName = current.osmJSON?.tags?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incomingName = incoming.osmJSON?.tags?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let currentIsPlaceholder = currentName.hasPrefix("BTC Map Place #")
        let incomingIsPlaceholder = incomingName.hasPrefix("BTC Map Place #")
        return currentIsPlaceholder && !incomingIsPlaceholder && !incomingName.isEmpty
    }

    private static func isIncomingNewer(_ incoming: Element, than current: Element) -> Bool {
        switch (incoming.updatedAt, current.updatedAt) {
        case let (.some(incomingValue), .some(currentValue)):
            guard let incomingDate = parseStaticFlexibleDate(incomingValue),
                  let currentDate = parseStaticFlexibleDate(currentValue) else {
                return incomingValue >= currentValue
            }
            return incomingDate >= currentDate
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            return true
        }
    }

    private func parseFlexibleDate(_ value: String) -> Date? {
        Self.parseStaticFlexibleDate(value)
    }

    private static func parseStaticFlexibleDate(_ value: String) -> Date? {
        BTCMapDateParser.parse(value)
    }

    private final class LockedRFC1123Parser: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
            return formatter
        }()

        func parse(_ header: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return formatter.date(from: header)
        }
    }

    private static let rfc1123Parser = LockedRFC1123Parser()

    private static func rfc1123ToISO8601(_ header: String?) -> String? {
        guard let header, let date = rfc1123Parser.parse(header) else { return nil }
        return date.ISO8601Format()
    }

    private static func currentISO8601() -> String {
        Date.now.ISO8601Format()
    }
}
