#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
GATE_SCRIPT="$REPO_ROOT/scripts/hooks/snapshot-gate.py"
PROJECT="$IOS_DIR/Triptych.xcodeproj"
SCHEME="TriptychSnapshotTests"
TEST_TARGET="TriptychSnapshotTests"

RECORD=0
VERBOSE=0
PLATFORM="all"
DERIVED_DATA="${TMPDIR:-/tmp}/triptych-snapshot-dd"
RESULT_DIR=""
CLONED_SOURCE_PACKAGES="${CLONED_SOURCE_PACKAGES:-}"
# Pin exact runtime identifier matching GitHub Actions (.github/workflows/snapshot-tests.yml)
# to prevent minor iOS point-release layout drift between local Macs and CI.
IOS_RUNTIME="${SNAPSHOT_IOS_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-27-0}"
USE_TEMPLATE=1
if [[ -n "${CI:-}" ]]; then
  USE_TEMPLATE=0
fi
ONLY_TESTING=()
HAS_ONLY_TESTING=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --record                          Record golden PNGs instead of verifying
  --platform PLATFORM               Target platform: all | ios | iphone | ipad (default: all)
  --only-testing ID                 Restrict to TestClass[/testMethod] (repeatable; auto-prefixes ${TEST_TARGET}/)
  --derived-data PATH               DerivedData directory (default: \$TMPDIR/triptych-snapshot-dd)
  --result-dir PATH                 Directory to write .xcresult bundles and logs (optional)
  --cloned-source-packages PATH     Forward -clonedSourcePackagesDirPath to xcodebuild (optional)
  --runtime ID                      Override pinned iOS SimRuntime (default: \$SNAPSHOT_IOS_RUNTIME or $IOS_RUNTIME)
  --no-template                     Disable APFS template simulator cloning (auto-disabled when \$CI is set)
  -v, --verbose                     Disable quiet/filtered xcodebuild output and stream raw logs
  -h, --help                        Show this help message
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
    --cloned-source-packages)
      require_value "$1" "$#"
      CLONED_SOURCE_PACKAGES="$2"
      shift 2
      ;;
    --runtime)
      require_value "$1" "$#"
      IOS_RUNTIME="$2"
      shift 2
      ;;
    --only-testing)
      require_value "$1" "$#"
      HAS_ONLY_TESTING=1
      spec="$2"
      if [[ "$spec" != "$TEST_TARGET" && "$spec" != "$TEST_TARGET/"* ]]; then
        spec="${TEST_TARGET}/${spec}"
      fi
      ONLY_TESTING+=("-only-testing:$spec")
      shift 2
      ;;
    --no-template)
      USE_TEMPLATE=0
      shift
      ;;
    -v|--verbose)
      VERBOSE=1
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
  all|ios|iphone|ipad) ;;
  *)
    echo "Unsupported --platform '$PLATFORM' (expected all, ios, iphone, or ipad)" >&2
    exit 2
    ;;
esac

if [[ ${#ONLY_TESTING[@]} -eq 0 ]]; then
  ONLY_TESTING=("-only-testing:${TEST_TARGET}")
fi

SPM_ARGS=()
if [[ -n "$CLONED_SOURCE_PACKAGES" ]]; then
  SPM_ARGS+=(-clonedSourcePackagesDirPath "$CLONED_SOURCE_PACKAGES")
fi

SIM_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/triptych-snap.XXXXXX")"
BG_BOOT_PIDS=()
IOS_XCTESTRUN=""
TEMP_LOG_DIR=""
LOG_DIR=""

cleanup() {
  local pid
  for pid in ${BG_BOOT_PIDS[@]+"${BG_BOOT_PIDS[@]}"}; do
    [[ -n "$pid" ]] || continue
    kill "$pid" >/dev/null 2>&1 || true
    pkill -P "$pid" >/dev/null 2>&1 || true
    wait "$pid" >/dev/null 2>&1 || true
  done
  if [[ -f "$SIM_STATE_DIR/all.udids" ]]; then
    local udid
    while IFS= read -r udid; do
      [[ -n "$udid" ]] || continue
      xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
      xcrun simctl delete "$udid" >/dev/null 2>&1 || true
    done < "$SIM_STATE_DIR/all.udids"
  fi
  rm -rf "$SIM_STATE_DIR"
  if [[ -n "$TEMP_LOG_DIR" && -d "$TEMP_LOG_DIR" ]]; then
    rm -rf "$TEMP_LOG_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "$VERBOSE" == "0" ]]; then
  if [[ -n "$RESULT_DIR" ]]; then
    LOG_DIR="$RESULT_DIR/logs"
    mkdir -p "$LOG_DIR"
  else
    TEMP_LOG_DIR="$(mktemp -d)"
    LOG_DIR="$TEMP_LOG_DIR"
  fi
fi

dump_failure_log() {
  local kind="$1"
  local label="$2"
  local log_file="$3"
  [[ -s "$log_file" ]] || return 0

  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    echo "::group::Full ${kind} log (${label})"
    cat "$log_file"
    echo "::endgroup::"
  fi

  if [[ "$kind" == "build" ]]; then
    python3 - "$log_file" <<'PY' >&2
import re, sys

with open(sys.argv[1], errors="replace") as f:
    lines = f.readlines()

error_idx = [
    i for i, l in enumerate(lines)
    if re.search(r"(^|\s)(error:|xcodebuild: error:|\*\* TEST BUILD FAILED \*\*|The following build commands failed:)", l)
]

if error_idx:
    # Include a small window around each error plus everything from "The following build commands failed:".
    keep = set()
    for i in error_idx:
        if "The following build commands failed:" in lines[i]:
            keep.update(range(i, len(lines)))
        else:
            keep.update(range(max(0, i - 1), min(len(lines), i + 4)))
    excerpt = [lines[i] for i in sorted(keep)]
    if len(excerpt) > 120:
        excerpt = excerpt[:120] + [f"... ({len(excerpt) - 120} more error lines truncated)\n"]
    sys.stdout.writelines(excerpt)
else:
    sys.stdout.writelines(lines[-80:])
PY
  else
    # For test failures, filtered output already printed failing test cases and error lines.
    # Only print the tail when no test-level error was emitted (e.g. simulator or test host crash).
    if ! grep -Eq "(Test Case '.*' failed|:[0-9]+:[[:space:]]*error:|failed -)" "$log_file"; then
      tail -n 80 "$log_file" >&2
    fi
  fi

  if [[ -n "$RESULT_DIR" ]]; then
    echo "==> Full ${kind} log saved to $log_file" >&2
  fi
}

filter_test_output() {
  python3 -u -c '
import re, sys

sys.stdin.reconfigure(errors="replace")
sys.stdout.reconfigure(errors="replace")

pattern = re.compile(
    r"^(Test Suite \x27.+\x27 (passed|failed)|"
    r"Test Case \x27.+\x27 (passed|failed)|"
    r"\s+Executed \d+ test|"
    r"\*\* TEST .+\*\*|"
    r"Testing failed:|"
    r"Failing tests:|"
    r"\t.+\(\)$|"
    r".*xcodebuild: error:|"
    r".*:\d+:\s*error:|"
    r".*\bfailed\s*-)"
)
for line in sys.stdin:
    if pattern.search(line):
        sys.stdout.write(line)
        sys.stdout.flush()
'
}

run_xcodebuild_build() {
  local label="$1"
  local log_name="$2"
  shift 2

  echo "==> Building ${SCHEME} for $label"
  if [[ "$VERBOSE" == "1" ]]; then
    xcodebuild build-for-testing "$@"
    return $?
  fi

  local build_log="$LOG_DIR/$log_name"
  local start_ts=$SECONDS
  local had_errexit=0
  [[ $- == *e* ]] && had_errexit=1
  set +e
  xcodebuild build-for-testing -quiet "$@" >"$build_log" 2>&1
  local status=$?
  (( had_errexit )) && set -e
  local elapsed=$((SECONDS - start_ts))

  if [[ "$status" -eq 0 ]]; then
    echo "==> Built ${SCHEME} for $label (${elapsed}s)"
  else
    echo "==> Build failed for $label (exit=$status, ${elapsed}s)" >&2
    dump_failure_log "build" "$label" "$build_log" || true
  fi
  return "$status"
}

run_xcodebuild_test() {
  local device_tag="$1"
  shift

  echo "==> [$device_tag] Running snapshot tests (record=$RECORD, filter=${ONLY_TESTING[*]})"
  local runner_env=(
    "TEST_RUNNER_SNAPSHOT_DEVICE_TAG=$device_tag"
    "TEST_RUNNER_SNAPSHOT_TEST_HOST=1"
  )
  if [[ "$RECORD" -eq 1 ]]; then
    runner_env+=("TEST_RUNNER_SNAPSHOT_RECORD=1")
  fi

  local had_errexit=0
  [[ $- == *e* ]] && had_errexit=1

  local test_log=""
  local temp_record_log=""
  if [[ "$VERBOSE" == "1" ]]; then
    if [[ "$RECORD" -eq 1 ]]; then
      temp_record_log="$(mktemp "${TMPDIR:-/tmp}/triptych-record-${device_tag}.XXXXXX")"
      test_log="$temp_record_log"
      set +e
      env "${runner_env[@]}" xcodebuild test-without-building "$@" 2>&1 | tee "$test_log"
      local status="${PIPESTATUS[0]}"
      (( had_errexit )) && set -e
    else
      set +e
      env "${runner_env[@]}" xcodebuild test-without-building "$@"
      local status=$?
      (( had_errexit )) && set -e
      return "$status"
    fi
  else
    test_log="$LOG_DIR/test-${device_tag}.log"
    set +e
    env "${runner_env[@]}" xcodebuild test-without-building "$@" 2>&1 | tee "$test_log" | filter_test_output
    local status="${PIPESTATUS[0]}"
    (( had_errexit )) && set -e
  fi

  if [[ "$RECORD" -eq 1 ]]; then
    local recorded=0
    if grep -qE "Record mode is on|Automatically recorded snapshot" "$test_log"; then
      recorded=1
    fi
    if [[ -n "$temp_record_log" ]]; then
      rm -f "$temp_record_log"
    fi
    if [[ "$recorded" -eq 1 ]]; then
      echo "==> [$device_tag] Record pass finished (exit code $status). Run without --record to verify."
      return 0
    else
      echo "==> [$device_tag] Record pass failed without recording any snapshots (exit code $status)." >&2
      if [[ "$VERBOSE" == "0" ]]; then
        dump_failure_log "test" "$device_tag" "$test_log" || true
      fi
      return 1
    fi
  fi

  if [[ "$status" -ne 0 && "$VERBOSE" == "0" ]]; then
    dump_failure_log "test" "$device_tag" "$test_log" || true
  fi
  return "$status"
}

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
            subprocess.check_call(["xcrun", "simctl", "bootstatus", template_udid, "-b"], stdout=subprocess.DEVNULL, stderr=sys.stderr)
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

boot_sim() {
  local udid="$1"
  xcrun simctl boot "$udid" || return 1
  xcrun simctl bootstatus "$udid" -b >/dev/null || return 1
}

find_xctestrun() {
  local platform_glob="$1"
  local matches=()
  shopt -s nullglob
  matches=("$DERIVED_DATA/Build/Products/${SCHEME}_${platform_glob}"*.xctestrun)
  shopt -u nullglob
  if [[ ${#matches[@]} -eq 0 ]]; then
    echo "Error: no .xctestrun matching '${SCHEME}_${platform_glob}*.xctestrun' in $DERIVED_DATA/Build/Products" >&2
    return 1
  fi
  # If multiple exist, pick the most recently modified one.
  ls -t "${matches[@]}" | head -n 1
}

prepare_sim() {
  local device_tag="$1"
  local device_type="$2"
  local runtime="$3"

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
    echo "$udid" >> "$SIM_STATE_DIR/all.udids"

    echo "==> [$device_tag] Booting simulator $udid" >&2
    if boot_sim "$udid"; then
      echo "$udid" > "$SIM_STATE_DIR/${device_tag}.udid"
      touch "$SIM_STATE_DIR/${device_tag}.ready"
      echo "==> [$device_tag] Simulator $udid is booted and ready" >&2
      return 0
    fi

    echo "==> [$device_tag] Simulator boot failed on attempt $attempt; deleting $udid..." >&2
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
  done

  echo "==> [$device_tag] Failed to boot ephemeral simulator after 2 attempts." >&2
  return 1
}

wait_for_sim_ready() {
  local device_tag="$1"
  local pid="$2"
  while [[ ! -f "$SIM_STATE_DIR/${device_tag}.ready" ]]; do
    if [[ -f "$SIM_STATE_DIR/${device_tag}.failed" ]] || ! kill -0 "$pid" 2>/dev/null; then
      [[ -f "$SIM_STATE_DIR/${device_tag}.ready" ]] && return 0
      return 1
    fi
    sleep 0.5
  done
}

build_ios_sim() {
  [[ -n "$IOS_XCTESTRUN" ]] && return 0
  rm -f "$DERIVED_DATA/Build/Products/${SCHEME}_iphonesimulator"*.xctestrun
  run_xcodebuild_build "iOS Simulator" "build-ios.log" \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -destination "generic/platform=iOS Simulator" \
    -derivedDataPath "$DERIVED_DATA" \
    ${SPM_ARGS[@]+"${SPM_ARGS[@]}"} \
    CODE_SIGNING_ALLOWED=NO || return 1
  IOS_XCTESTRUN="$(find_xctestrun "iphonesimulator")" || return 1
}

run_sim_tests() {
  local device_tag="$1"
  local udid="$2"

  local extra_args=()
  if [[ -n "$RESULT_DIR" ]]; then
    mkdir -p "$RESULT_DIR"
    local result_bundle="$RESULT_DIR/SnapshotTests-${device_tag}.xcresult"
    rm -rf "$result_bundle"
    extra_args+=(-resultBundlePath "$result_bundle")
  fi

  local status=0
  run_xcodebuild_test "$device_tag" \
    -xctestrun "$IOS_XCTESTRUN" \
    -destination "platform=iOS Simulator,id=$udid" \
    "${ONLY_TESTING[@]}" \
    ${extra_args[@]+"${extra_args[@]}"} || status=$?

  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$udid" >/dev/null 2>&1 || true

  return "$status"
}

run_sim_platform() {
  local device_tag="$1"
  local device_type="$2"

  verify_pinned_runtime "$device_type" "$IOS_RUNTIME" || return 1

  # Overlap simulator creation/boot with build-for-testing.
  (
    prepare_sim "$device_tag" "$device_type" "$IOS_RUNTIME" || touch "$SIM_STATE_DIR/${device_tag}.failed"
  ) &
  local boot_pid=$!
  BG_BOOT_PIDS+=("$boot_pid")

  build_ios_sim || return 1

  if ! wait_for_sim_ready "$device_tag" "$boot_pid"; then
    echo "Error: failed to prepare simulator for $device_tag" >&2
    return 1
  fi
  local udid
  udid="$(cat "$SIM_STATE_DIR/${device_tag}.udid")"
  run_sim_tests "$device_tag" "$udid"
}

run_ios_all() {
  local status=0

  verify_pinned_runtime "com.apple.CoreSimulator.SimDeviceType.iPhone-17" "$IOS_RUNTIME" || return 1
  verify_pinned_runtime "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4" "$IOS_RUNTIME" || return 1

  # Pipeline simulator boots one at a time in the background while building, keeping at most
  # 1 simulator booting and at most 2 simulators booted concurrently.
  (
    prepare_sim "iPhone" "com.apple.CoreSimulator.SimDeviceType.iPhone-17" "$IOS_RUNTIME" || touch "$SIM_STATE_DIR/iPhone.failed"
    prepare_sim "iPad" "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4" "$IOS_RUNTIME" || touch "$SIM_STATE_DIR/iPad.failed"
  ) &
  local boot_queue_pid=$!
  BG_BOOT_PIDS+=("$boot_queue_pid")

  build_ios_sim || return 1

  if wait_for_sim_ready "iPhone" "$boot_queue_pid"; then
    local iphone_udid
    iphone_udid="$(cat "$SIM_STATE_DIR/iPhone.udid")"
    run_sim_tests "iPhone" "$iphone_udid" || status=1
  else
    echo "Error: failed to prepare simulator for iPhone" >&2
    status=1
  fi

  if wait_for_sim_ready "iPad" "$boot_queue_pid"; then
    local ipad_udid
    ipad_udid="$(cat "$SIM_STATE_DIR/iPad.udid")"
    run_sim_tests "iPad" "$ipad_udid" || status=1
  else
    echo "Error: failed to prepare simulator for iPad" >&2
    status=1
  fi

  wait "$boot_queue_pid" 2>/dev/null || true
  return "$status"
}

SNAPSHOT_PRE_RUN_FP=""
if [[ "$RECORD" -eq 0 && ("$PLATFORM" == "all" || "$PLATFORM" == "ios") && "$HAS_ONLY_TESTING" -eq 0 && -x "$GATE_SCRIPT" ]]; then
  SNAPSHOT_PRE_RUN_FP="$("$GATE_SCRIPT" --print-fingerprint "$REPO_ROOT" || true)"
fi

overall=0
case "$PLATFORM" in
  all|ios)
    run_ios_all || overall=$?
    ;;
  iphone)
    run_sim_platform "iPhone" "com.apple.CoreSimulator.SimDeviceType.iPhone-17" || overall=$?
    ;;
  ipad)
    run_sim_platform "iPad" "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4" || overall=$?
    ;;
esac

if [[ "$overall" -eq 0 && -n "$SNAPSHOT_PRE_RUN_FP" ]]; then
  "$GATE_SCRIPT" --write-stamp "$REPO_ROOT" --expected "$SNAPSHOT_PRE_RUN_FP" || true
fi

exit "$overall"
