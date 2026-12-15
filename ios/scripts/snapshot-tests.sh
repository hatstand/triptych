#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT="$IOS_DIR/Triptych.xcodeproj"
SCHEME="TriptychSnapshotTests"
TEST_TARGET="TriptychSnapshotTests"

RECORD=0
PLATFORM="all"
DERIVED_DATA="${TMPDIR:-/tmp}/triptych-snapshot-dd"
RESULT_DIR=""
# Pin exact runtime identifier matching GitHub Actions (.github/workflows/snapshot-tests.yml)
# to prevent minor iOS point-release layout drift between local Macs and CI.
IOS_RUNTIME="${SNAPSHOT_IOS_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-27-0}"
USE_TEMPLATE=1
if [[ -n "${CI:-}" ]]; then
  USE_TEMPLATE=0
fi
ONLY_TESTING=()
SIM_BUILT=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --record                     Record golden PNGs instead of verifying
  --platform PLATFORM          Target platform: all | iphone | ipad (default: all)
  --only-testing ID            Restrict to TestClass[/testMethod] (repeatable; auto-prefixes ${TEST_TARGET}/)
  --derived-data PATH          DerivedData directory (default: \$TMPDIR/triptych-snapshot-dd)
  --result-dir PATH            Directory to write .xcresult bundles (optional)
  --runtime ID                 Override pinned iOS SimRuntime (default: \$SNAPSHOT_IOS_RUNTIME or $IOS_RUNTIME)
  --no-template                Disable APFS template simulator cloning (auto-disabled when \$CI is set)
  -h, --help                   Show this help message
EOF
}

require_value() {
  local flag="$1"
  local remaining="$2"
  if [[ "$remaining" -lt 2 ]]; then
    echo "Error: $flag requires a value." >&2
    usage >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --record)
      RECORD=1
      shift
      ;;
    --platform)
      require_value "$1" "$#"
      PLATFORM="$2"
      shift 2
      ;;
    --derived-data)
      require_value "$1" "$#"
      DERIVED_DATA="$2"
      shift 2
      ;;
    --result-dir)
      require_value "$1" "$#"
      RESULT_DIR="$2"
      shift 2
      ;;
    --runtime)
      require_value "$1" "$#"
      IOS_RUNTIME="$2"
      shift 2
      ;;
    --only-testing)
      require_value "$1" "$#"
      ONLY_TESTING+=("$2")
      shift 2
      ;;
    --no-template)
      USE_TEMPLATE=0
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

case "$PLATFORM" in
  all|iphone|ipad) ;;
  *)
    echo "Unsupported --platform '$PLATFORM' (expected all, iphone, or ipad)" >&2
    exit 2
    ;;
esac

CREATED_UDIDS=()
cleanup() {
  local udid
  for udid in ${CREATED_UDIDS[@]+"${CREATED_UDIDS[@]}"}; do
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

verify_pinned_runtime() {
  local device_type="$1"
  local runtime="$2"
  python3 - "$device_type" "$runtime" <<'PY'
import json
import subprocess
import sys

device_type, runtime_id = sys.argv[1], sys.argv[2]
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "available", "-j"]))
runtimes = data.get("runtimes", [])

available_ios = [
    rt for rt in runtimes
    if rt.get("isAvailable") and "SimRuntime.iOS-" in rt.get("identifier", "")
]

target = next((rt for rt in available_ios if rt.get("identifier") == runtime_id), None)
if target is None:
    installed = ", ".join(rt["identifier"] for rt in available_ios) or "(none)"
    sys.stderr.write(
        f"Error: Pinned simulator runtime '{runtime_id}' is not installed.\n"
        f"Installed iOS runtimes: {installed}\n"
        f"Install the matching iOS Simulator runtime via Xcode Settings > Components "
        f"(or `xcodebuild -downloadPlatform iOS`), or override with --runtime / SNAPSHOT_IOS_RUNTIME.\n"
    )
    sys.exit(1)

supported = {dt.get("identifier") for dt in target.get("supportedDeviceTypes", [])}
if device_type not in supported:
    sys.stderr.write(
        f"Error: Pinned runtime '{runtime_id}' does not support device type '{device_type}'.\n"
    )
    sys.exit(1)
PY
}

# Creates (or reuses) a shut-down, pre-migrated template simulator under a per-template flock
# and clones an isolated ephemeral simulator from it in ~1s.
create_ephemeral_sim_from_template() {
  local device_type="$1"
  local runtime="$2"
  local device_tag="$3"
  local sim_name="$4"
  local runtime_short="${runtime##*.}"
  local template_name="triptych-snap-template-${device_tag}-${runtime_short}"

  python3 - "$device_type" "$runtime" "$template_name" "$sim_name" <<'PY'
import fcntl
import json
import os
import subprocess
import sys
import time

device_type, runtime, template_name, sim_name = sys.argv[1:5]
lock_dir = os.path.expanduser("~/Library/Caches/triptych-sim-templates")
os.makedirs(lock_dir, exist_ok=True)
lock_path = os.path.join(lock_dir, f"{template_name}.lock")


def find_device(name):
    raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"])
    data = json.loads(raw)
    for rt, devs in data.get("devices", {}).items():
        if rt != runtime:
            continue
        for dev in devs:
            if dev.get("name") == name and dev.get("isAvailable", True):
                return dev
    return None


def wait_until_shutdown(udid, timeout=60):
    deadline = time.time() + timeout
    while time.time() < deadline:
        raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"])
        data = json.loads(raw)
        for devs in data.get("devices", {}).values():
            for dev in devs:
                if dev.get("udid") == udid:
                    if dev.get("state") == "Shutdown":
                        return
        time.sleep(0.5)
    raise RuntimeError(f"Timed out waiting for template simulator {udid} to reach Shutdown state")


with open(lock_path, "w") as lock_file:
    fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
    dev = find_device(template_name)
    if dev is None:
        sys.stderr.write(f"==> Creating pre-migrated template simulator '{template_name}' (one-time setup)...\n")
        template_udid = subprocess.check_output(
            ["xcrun", "simctl", "create", template_name, device_type, runtime],
            text=True,
        ).strip()
        try:
            subprocess.check_call(["xcrun", "simctl", "boot", template_udid], stdout=sys.stderr)
            subprocess.check_call(["xcrun", "simctl", "bootstatus", template_udid, "-b"], stdout=sys.stderr)
            subprocess.check_call(["xcrun", "simctl", "shutdown", template_udid], stdout=sys.stderr)
            wait_until_shutdown(template_udid)
        except BaseException:
            subprocess.run(["xcrun", "simctl", "shutdown", template_udid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run(["xcrun", "simctl", "delete", template_udid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            raise
    else:
        template_udid = dev["udid"]
        if dev.get("state") != "Shutdown":
            subprocess.run(["xcrun", "simctl", "shutdown", template_udid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            wait_until_shutdown(template_udid)

    cloned_udid = subprocess.check_output(
        ["xcrun", "simctl", "clone", template_udid, sim_name],
        text=True,
    ).strip()
    print(cloned_udid)
PY
}

provision_and_boot_sim() {
  local device_type="$1"
  local runtime="$2"
  local device_tag="$3"
  local attempt

  for attempt in 1 2; do
    local sim_name="Triptych-Snapshot-${device_tag}-$$-${attempt}"
    local udid=""

    if [[ "$USE_TEMPLATE" -eq 1 ]]; then
      echo "==> [$device_tag] Cloning ephemeral simulator from template ($device_type on $runtime, attempt $attempt)" >&2
      udid="$(create_ephemeral_sim_from_template "$device_type" "$runtime" "$device_tag" "$sim_name")" || return 1
    else
      echo "==> [$device_tag] Creating ephemeral simulator ($device_type on $runtime, attempt $attempt)" >&2
      udid="$(xcrun simctl create "$sim_name" "$device_type" "$runtime")" || return 1
    fi

    echo "==> [$device_tag] Booting simulator $udid" >&2
    if xcrun simctl boot "$udid" >&2 && xcrun simctl bootstatus "$udid" -b >&2; then
      echo "$udid"
      return 0
    fi

    echo "==> [$device_tag] Simulator boot failed on attempt $attempt; deleting $udid..." >&2
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  done

  echo "==> [$device_tag] Failed to boot ephemeral simulator after 2 attempts." >&2
  return 1
}

normalize_only_testing() {
  local raw="$1"
  if [[ "$raw" == "$TEST_TARGET" || "$raw" == "$TEST_TARGET/"* ]]; then
    echo "$raw"
  else
    echo "${TEST_TARGET}/${raw}"
  fi
}

run_platform() {
  local plat="$1"
  local device_type=""
  local device_tag=""

  case "$plat" in
    iphone)
      device_type="com.apple.CoreSimulator.SimDeviceType.iPhone-17"
      device_tag="iPhone"
      ;;
    ipad)
      device_type="com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4"
      device_tag="iPad"
      ;;
    *)
      echo "Unknown platform: $plat" >&2
      return 1
      ;;
  esac

  verify_pinned_runtime "$device_type" "$IOS_RUNTIME" || return 1

  local udid
  udid="$(provision_and_boot_sim "$device_type" "$IOS_RUNTIME" "$device_tag")" || return 1
  CREATED_UDIDS+=("$udid")

  local common_args=(
    -project "$PROJECT"
    -scheme "$SCHEME"
    -destination "platform=iOS Simulator,id=$udid"
    -derivedDataPath "$DERIVED_DATA"
    CODE_SIGNING_ALLOWED=NO
  )

  if [[ "$SIM_BUILT" -eq 0 ]]; then
    echo "==> [$device_tag] Building for testing (shared across iOS/iPadOS simulators)..."
    xcodebuild build-for-testing "${common_args[@]}" || return 1
    SIM_BUILT=1
  else
    echo "==> [$device_tag] Reusing existing iOS Simulator build-for-testing products..."
  fi

  local test_args=("${common_args[@]}")

  if [[ "${#ONLY_TESTING[@]}" -eq 0 ]]; then
    test_args+=("-only-testing:${TEST_TARGET}")
  else
    local only_id
    for only_id in "${ONLY_TESTING[@]}"; do
      test_args+=("-only-testing:$(normalize_only_testing "$only_id")")
    done
  fi

  if [[ -n "$RESULT_DIR" ]]; then
    mkdir -p "$RESULT_DIR"
    local result_bundle="$RESULT_DIR/SnapshotTests-${device_tag}.xcresult"
    rm -rf "$result_bundle"
    test_args+=(-resultBundlePath "$result_bundle")
  fi

  local runner_env=(
    "TEST_RUNNER_SNAPSHOT_DEVICE_TAG=$device_tag"
    "TEST_RUNNER_SNAPSHOT_TEST_HOST=1"
  )
  if [[ "$RECORD" -eq 1 ]]; then
    runner_env+=("TEST_RUNNER_SNAPSHOT_RECORD=1")
  fi

  echo "==> [$device_tag] Running snapshot tests (record=$RECORD)..."
  if [[ "$RECORD" -eq 1 ]]; then
    local record_log
    record_log="$(mktemp "${TMPDIR:-/tmp}/triptych-record-${device_tag}.XXXXXX")"
    # Record mode intentionally fails assertions after writing reference PNGs.
    set +e
    env "${runner_env[@]}" xcodebuild test-without-building "${test_args[@]}" 2>&1 | tee "$record_log"
    local rc=${PIPESTATUS[0]}
    set -e
    if grep -qE "Record mode is on|Automatically recorded snapshot" "$record_log"; then
      rm -f "$record_log"
      echo "==> [$device_tag] Record pass finished (exit code $rc). Run without --record to verify."
      return 0
    else
      rm -f "$record_log"
      echo "==> [$device_tag] Record pass failed without recording any snapshots (exit code $rc)." >&2
      return 1
    fi
  else
    env "${runner_env[@]}" xcodebuild test-without-building "${test_args[@]}" || return 1
  fi
}

overall=0
if [[ "$PLATFORM" == "all" ]]; then
  run_platform iphone || overall=1
  run_platform ipad || overall=1
else
  run_platform "$PLATFORM" || overall=1
fi

exit "$overall"
