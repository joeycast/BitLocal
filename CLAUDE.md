# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

BitLocal is an iOS app that helps users discover physical businesses accepting Bitcoin payments. It displays an interactive map with merchant locations from the BTC Map API, plus communities, merchant alerts, and hybrid search (events are built but hidden behind a feature flag).

**Key facts:**
- 100% SwiftUI, iOS 18.0+, zero external dependencies
- Universal app (iPhone + iPad with distinct layouts)
- Bundle ID: `app.bitlocal.bitlocal`
- Scheme name: `bitlocal` (lowercase)

## Build Commands

```bash
# Build for simulator (preferred destination from AGENTS.md)
xcodebuild -scheme bitlocal \
  -destination 'platform=iOS Simulator,id=840CF0E4-5453-4CD9-90A4-89EE18CA9F00'

# Run unit tests
xcodebuild test -scheme bitlocal \
  -destination 'platform=iOS Simulator,id=840CF0E4-5453-4CD9-90A4-89EE18CA9F00'
```

Or use Xcode: `Cmd+B` to build, `Cmd+R` to run, `Cmd+U` for tests.

**Test target:** `bitlocalTests` (Swift Testing). CI builds and tests on both Xcode 26.3 (`build`) and Xcode 27.2 (`build-xcode-27`, which compiles the `#if compiler(>=6.4)` iPhone Duo code). Covers V4 mapping/sync helpers, search normalizer, merge, LRU cache, feature hints, merchant alerts models, etc.

## Architecture

**MVVM Pattern:**
- Feature folders under `Businesses/`, `Map/`, `Settings/`, `Onboarding/`, `Shared/`
- `ContentViewModel` is the central composition root (location, map session, search, communities, deep links, lifecycle)
- Networking/sync lives in `BTCMapRepository` + versioned clients (v4 merchants; v2/v3 community areas)

**Key Files:**
- `bitlocalApp.swift` — `@main` entry with scene-phase handling
- `Shared/ViewModels/ContentViewModel.swift` — primary app state
- `Shared/Helpers/BTCMapV4Support.swift` — v4 client, repository, snapshot/incremental sync
- `Shared/Helpers/BTCMapV4Contracts.swift` — v4 DTOs + sync state
- `Shared/Helpers/BTCMapRepository.swift` — v4 snapshot/incremental sync, in-memory catalog memo shared by all windows, actor-coalesced refreshes
- `Map/Models/ViewportClusterEngine.swift` — viewport pin selection + world-anchored grid clustering (no distance cap)
- `Shared/Helpers/SavedPlacesStore.swift` — saved places with two-way CloudKit sync and offline retry queue
- `Businesses/Models/Element.swift` — merchant model (identity by place `id`)
- `Shared/Helpers/MerchantAlerts.swift` — CloudKit merchant alert digests
- `Map/Views/MapView.swift` — `MKMapView` bridge + annotation coordinator
- `Shared/Helpers/MerchantElementStore.swift`, `MerchantSpatialIndex.swift`, `MerchantSearchEngine.swift`, `MerchantSearchPersistence.swift` — merchant storage, viewport lookup, and search extracted from `ContentViewModel`
- `Shared/Helpers/PlaceDeepLinkResolver.swift` — place share URL parsing
- `Shared/Helpers/CommunityAreasLoader.swift` — community areas fetch
- `Shared/Helpers/ReleaseNotes.swift` — in-app "What's New" catalog (keep in sync with `RELEASE_NOTES.md`)
- `Shared/Helpers/Extensions.swift` — `FeatureFlags` (events UI is off via `isEventsUIEnabled`)

**Folder Structure:**
```
bitlocal/
├── Businesses/      # Merchant features (models, forms, detail, lists)
├── Map/             # MapKit views and annotations
├── Settings/        # Preferences, merchant alerts UI
├── Shared/          # Networking, ContentViewModel, common UI
├── Onboarding/      # First-launch experience
├── Fonts/           # Custom font registration
├── Resources/       # Font files, BundledCities.sqlite
├── bitlocalTests/   # Unit tests
├── bitlocal-maestro/ # Maestro UI test flows
├── scripts/         # CloudKit digest sync, city index builder, keepalive
└── docs/            # Feature notes (e.g. CloudKit alerts)
```

## Data Flow (v4 preferred)

Merchants come from BTC Map **v4 only** (the legacy v2 merchant fallback was removed in #80).

1. On launch: load cached merchants from disk if present  
   - v4: `Caches/btcmap_elements_v4.json` + `btcmap_v4_sync_state.json`  
2. Show cached merchants immediately when available
3. If no v4 cache: bootstrap from CDN snapshot  
   `https://cdn.static.btcmap.org/api/v4/places.json`  
   (may use placeholder names until incremental/detail hydration)
4. Incremental sync:  
   `GET https://api.btcmap.org/v4/places?updated_since=<anchor>&include_deleted=true&fields=...`
5. Merge by place id, drop deleted, persist cache + sync anchor
6. Map region changes debounce (~500ms) and refresh annotations across the whole viewport; above 300 visible merchants they switch to world-anchored grid clusters, and the list gets the 400 nearest (boosted first)

**Other API surfaces:**
- Search: `v4/places/search/`
- Events: `v4/events` (fetch skipped while `FeatureFlags.isEventsUIEnabled` is false)
- Communities/areas: v2/v3 area endpoints
- Deep links: place share URLs → single-place fetch

**Caching / invalidation:**
- Geocoding LRU + `geocoding_cache.json`
- App marketing version change clears v4 cache files and any leftover legacy `elements.json` (`BTCMapRepository`)
- Sync schema version on `V4SyncState` drives one-time name backfill when needed

**User-Agent:** `BitLocal-iOS/<version> (<build>; iOS)` via `BTCMapRequestMetadata.appUserAgent`

## Code Patterns

**Debug logging:**
- `Debug.log()`, `Debug.logAPI`, `Debug.logCache`, `Debug.logMap`, `Debug.logTiming`
- Map logs gated by `BITLOCAL_MAP_LOGS=1`
- Disabled in Release automatically

**Threading:**
- API/cache I/O on background queues
- UI updates on main thread
- Geocoding single-flight + backoff
- `LRUCache` is lock-protected

## Important Conventions

- Follow **`DESIGN.md`** for visual design tokens, typography (`Fredoka-Medium` display wordmark + SF Pro Dynamic Type), translucent material hierarchy, `BitLocalMotion`, and accessibility floors (`≥ 44×44pt` tap targets, Reduce Motion, VoiceOver labels).
- Follow **`docs/VERIFICATION.md`** for feature verification: run `./scripts/verify_design_conventions.sh` (also enforced in CI), maintain `bitlocalTests/` unit tests for new logic, and keep `bitlocal-maestro/` flows in sync with core user journeys.
- Adaptive layout (`AppLayoutMode`): shell switches by size class + container geometry + vertical toolbar environment (never `UIDevice.current.userInterfaceIdiom` or `UIScreen.main`)
  - Standard iPhone, Split View / Slide Over, and all iPhone Duo poses: unified collapsible sheet shell (full-width bottom sheet on compact/portrait, leading-side collapsible sheet in iPhone Duo unfolded landscape, with native vertical side-rail toolbar controls when active)
  - Wide regular canvas without vertical toolbar (iPad regular width): `NavigationSplitView` sidebar + map
- Value-based navigation: all `NavigationStack` pushes route through `BitLocalNavigationRoute` (`.place`, `.placeComments`, `.allEvents`); community detail uses `.navigationDestination(item: $viewModel.presentedCommunityArea)`.
- Saved places & offline mode: `SavedPlacesStore` persists bookmarks locally, syncs both ways with the CloudKit private DB, and retries its queues (`pendingAdditions`/`pendingRemovals`) on launch, on foreground, and when the network returns; `NetworkReachabilityMonitor` drives debounced Offline Travel Mode UI; `BitLocalAppIntents` exposes Siri/Shortcuts actions via `BitLocalAppIntentRouter`.
- Map uses Bitcoin-orange markers (`MarkerColor`); boosted merchants use system orange tint
- No pin distance cap: everything in the viewport is shown, clustered when dense
- Location permission: “When In Use” only (privacy-first)

## External References

- **DESIGN.md** — visual design system, tokens, components, and do's/don'ts
- **docs/VERIFICATION.md** — feature verification matrix, test commands, and iPhone Duo/a11y release checklist
- **SPEC.md** — product specification (features, OSM tags, categories)
- **BTC Map API** — https://api.btcmap.org (v2/v3/v4; read-only, no auth)
- **Data attribution** — BTC Map + OpenStreetMap (credited in-app)
