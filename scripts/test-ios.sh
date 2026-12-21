#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
version_args=()
if [[ -n "${APP_VERSION:-}" || -n "${BUILD_NUMBER:-}" ]]; then
  version_args=(MARKETING_VERSION="${APP_VERSION:?}" CURRENT_PROJECT_VERSION="${BUILD_NUMBER:?}")
fi
mode="${1:-all}"
case "$mode" in
  boot|build|run|all) ;;
  *) echo "Usage: $0 [boot|build|run|all]" >&2; exit 2 ;;
esac

if [[ "$mode" == build || "$mode" == all ]]; then
  # Resolve a compatible iPhone without booting it, so compile failures are
  # separated from simulator boot and UI execution.
  destination="$(xcrun simctl list devices available | sed -nE 's/^[[:space:]]*(iPhone[^()]*) \(([0-9A-Fa-f-]{36})\).*/\2/p' | sed -n '1p')"
  if [[ -z "$destination" ]]; then
    echo "No available iPhone simulator runtime found" >&2
    xcrun simctl list devices available >&2
    exit 1
  fi
  printf '%s\n' "$destination" > build/test-device-id
  printf 'Building simulator tests for %s (no simulator boot requested)\n' "$destination" | tee build/test-build.log

  # Expose the test app's Documents folder to the real Files picker.
  plist=CPAPSync/GeneratedInfo.plist
  cp "$plist" build/Info.before-files-test.plist
  trap 'cp build/Info.before-files-test.plist "$plist"' EXIT
  /usr/libexec/PlistBuddy -c "Add :UIFileSharingEnabled bool true" "$plist"
  /usr/libexec/PlistBuddy -c "Add :LSSupportsOpeningDocumentsInPlace bool true" "$plist"
  rm -rf build/TestBuild.xcresult
  xcodebuild -project CPAPSync.xcodeproj -scheme CPAPSync \
    -destination "platform=iOS Simulator,id=$destination" \
    -derivedDataPath build/DerivedData -resultBundlePath build/TestBuild.xcresult CODE_SIGNING_ALLOWED=NO \
    ${version_args[@]+"${version_args[@]}"} build-for-testing 2>&1 | tee -a build/test-build.log
  cp build/Info.before-files-test.plist "$plist"
  trap - EXIT
fi

if [[ "$mode" == boot || "$mode" == run || "$mode" == all ]]; then
  if ! read -r destination < build/test-device-id || [[ ! "$destination" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
    echo "No simulator ID from build-for-testing; run the build stage first" >&2
    exit 1
  fi
fi
if [[ "$mode" == boot || "$mode" == all ]]; then
  xcrun simctl bootstatus "$destination" -b 2>&1 | tee build/simulator-boot.log
fi
if [[ "$mode" == run || "$mode" == all ]]; then
  python3 - xcodebuild -project CPAPSync.xcodeproj -scheme CPAPSync \
    -destination "platform=iOS Simulator,id=$destination" \
    -derivedDataPath build/DerivedData -resultBundlePath build/Tests.xcresult \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 120 -maximum-test-execution-time-allowance 240 \
    CODE_SIGNING_ALLOWED=NO ${version_args[@]+"${version_args[@]}"} test-without-building 2>&1 <<'PY' | tee build/test.log
import os
import signal
import subprocess
import sys

# GitHub's job timeout previously canceled the entire job before evidence
# could upload. Fail inside the run step, including on an XCTest startup hang
# before XCTest's own per-test deadline has begun.
print("Starting XCTest on the booted simulator without cloning", flush=True)
test = subprocess.Popen(sys.argv[1:], start_new_session=True)
try:
    result = test.wait(timeout=480)
except subprocess.TimeoutExpired:
    print("XCTest exceeded 8 minutes; stopping it so CI can upload evidence.", flush=True)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(test.pid, sig)
        except ProcessLookupError:
            break
        if sig == signal.SIGTERM:
            try:
                test.wait(timeout=15)
            except subprocess.TimeoutExpired:
                pass
    test.wait(timeout=5)
    sys.exit(124)
sys.exit(result if result >= 0 else 128 - result)
PY
fi
