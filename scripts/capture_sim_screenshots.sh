#!/usr/bin/env bash
set -euo pipefail

BUNDLE_ID="app.bitlocal.bitlocal"
DEVICE_NAME="iPhone 17"
UDID=""
APP_PATH=""
OUTPUT_DIR="build/screenshots"
WAIT_ONBOARDING_SECONDS=3
WAIT_MAP_SECONDS=8

usage() {
  cat <<'EOF'
Usage: scripts/capture_sim_screenshots.sh --app <path/to/bitlocal.app> [options]

Options:
  --app <path>       Path to compiled bitlocal.app bundle (required)
  --udid <udid>      Simulator UDID (auto-resolves an available iPhone if omitted)
  --device <name>    Preferred simulator name when auto-resolving (default: "iPhone 17")
  --output <dir>     Directory to write PNG screenshots (default: build/screenshots)
  --resolve-udid     Print the resolved simulator UDID and exit
  -h, --help         Show this help
EOF
}

RESOLVE_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      APP_PATH="$2"
      shift 2
      ;;
    --udid)
      UDID="$2"
      shift 2
      ;;
    --device)
      DEVICE_NAME="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --resolve-udid)
      RESOLVE_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

resolve_udid() {
  xcrun simctl list devices available -j | python3 -c '
import json, sys
preferred = sys.argv[1]
data = json.load(sys.stdin)
devices = []
for runtime, items in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for item in items:
        if item.get("isAvailable"):
            devices.append((runtime, item))
def runtime_version(runtime):
    # e.g. com.apple.CoreSimulator.SimRuntime.iOS-26-10 -> (26, 10); compare numerically so
    # iOS 26.10 sorts after 26.2.
    tail = runtime.rsplit("iOS-", 1)[-1]
    parts = []
    for piece in tail.split("-"):
        try:
            parts.append(int(piece))
        except ValueError:
            parts.append(0)
    return tuple(parts)
devices.sort(key=lambda pair: runtime_version(pair[0]), reverse=True)
for _, item in devices:
    if item.get("name") == preferred:
        print(item["udid"])
        sys.exit(0)
for _, item in devices:
    if "iPhone" in item.get("name", ""):
        print(item["udid"])
        sys.exit(0)
sys.exit(1)
' "$DEVICE_NAME"
}

if [[ -z "$UDID" ]]; then
  UDID="$(resolve_udid)"
fi

if [[ -z "$UDID" ]]; then
  echo "Error: could not resolve an available iOS Simulator device." >&2
  exit 1
fi

if [[ "$RESOLVE_ONLY" -eq 1 ]]; then
  echo "$UDID"
  exit 0
fi

if [[ -z "$APP_PATH" || ! -d "$APP_PATH" ]]; then
  echo "Error: --app must point to an existing .app bundle." >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR"

cleanup() {
  xcrun simctl status_bar "$UDID" clear >/dev/null 2>&1 || true
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Using simulator UDID: $UDID"
xcrun simctl boot "$UDID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$UDID" -b

# Normalize status bar and simulate a merchant-dense city (Austin, TX).
xcrun simctl status_bar "$UDID" override \
  --time "9:41" \
  --batteryState charged \
  --batteryLevel 100 \
  --wifiBars 3 \
  --cellularBars 4
xcrun simctl location "$UDID" set 30.2672,-97.7431

# Fresh install for deterministic state.
xcrun simctl uninstall "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP_PATH"

# Pre-grant location so the map shots aren't covered by the system permission alert
# (onboarding is skipped via launch arguments, so nothing else would answer it).
xcrun simctl privacy "$UDID" grant location "$BUNDLE_ID" >/dev/null 2>&1 || \
  xcrun simctl privacy "$UDID" grant location-always "$BUNDLE_ID" >/dev/null 2>&1 || true

capture() {
  local name="$1"
  local appearance="$2"
  local wait_secs="$3"
  shift 3

  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl ui "$UDID" appearance "$appearance"
  xcrun simctl launch "$UDID" "$BUNDLE_ID" "$@" >/dev/null
  sleep "$wait_secs"

  local out_file="${OUTPUT_DIR}/${name}.png"
  xcrun simctl io "$UDID" screenshot "$out_file"
  if [[ ! -s "$out_file" ]]; then
    echo "Error: screenshot $out_file was not written." >&2
    exit 1
  fi
  echo "Captured $out_file"
}

capture "01-onboarding-light" light "$WAIT_ONBOARDING_SECONDS"
capture "02-onboarding-dark" dark "$WAIT_ONBOARDING_SECONDS"
# Warm the merchant cache once so the map shots show pins instead of "Updating merchants…"
# on a cold install (the CDN snapshot can take longer than the fixed capture wait).
warm_merchant_cache() {
  local data_dir
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  xcrun simctl launch "$UDID" "$BUNDLE_ID" -didCompleteOnboarding YES -lastSeenHintCampaignID v1 >/dev/null
  data_dir="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data 2>/dev/null || true)"
  if [[ -z "$data_dir" ]]; then
    echo "Warning: could not locate app data container; skipping cache warm-up." >&2
    return
  fi
  for _ in $(seq 1 90); do
    if [[ -s "$data_dir/Library/Caches/btcmap_elements_v4.json" ]]; then
      echo "Merchant cache ready."
      sleep 2
      return
    fi
    sleep 1
  done
  echo "Warning: merchant cache not written after 90s; map shots may show the loading state." >&2
}

warm_merchant_cache
capture "03-map-sheet-light" light "$WAIT_MAP_SECONDS" -didCompleteOnboarding YES -lastSeenHintCampaignID v1
capture "04-map-sheet-dark" dark "$WAIT_MAP_SECONDS" -didCompleteOnboarding YES -lastSeenHintCampaignID v1

echo "All screenshots captured in $OUTPUT_DIR"
