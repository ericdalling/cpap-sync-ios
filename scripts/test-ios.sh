#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
version_args=()
if [[ -n "${APP_VERSION:-}" || -n "${BUILD_NUMBER:-}" ]]; then
  version_args=(MARKETING_VERSION="${APP_VERSION:?}" CURRENT_PROJECT_VERSION="${BUILD_NUMBER:?}")
fi
# Xcode versions on stable runners offer different simulator models.
# Pick an available iPhone instead of assuming the iPhone 17 exists.
destination="$(xcrun simctl list devices available | sed -nE 's/^[[:space:]]*(iPhone[^()]*) \(([0-9A-Fa-f-]{36})\).*/\2/p' | head -1)"
if [[ -z "$destination" ]]; then
  echo "No available iPhone simulator runtime found" >&2
  xcrun simctl list devices available >&2
  exit 1
fi
mode="${1:-all}"
case "$mode" in
  boot|build|run|all) ;;
  *) echo "Usage: $0 [boot|build|run|all]" >&2; exit 2 ;;
esac
if [[ "$mode" == boot || "$mode" == all ]]; then
  xcrun simctl bootstatus "$destination" -b 2>&1 | tee build/simulator-boot.log
fi
if [[ "$mode" == build || "$mode" == all ]]; then
# Expose only the debug simulator app's Documents folder to the real Files picker.
plist=CPAPSync/GeneratedInfo.plist
cp "$plist" build/Info.before-files-test.plist
trap 'cp build/Info.before-files-test.plist "$plist"' EXIT
/usr/libexec/PlistBuddy -c "Add :UIFileSharingEnabled bool true" "$plist"
/usr/libexec/PlistBuddy -c "Add :LSSupportsOpeningDocumentsInPlace bool true" "$plist"
xcodebuild -project CPAPSync.xcodeproj -scheme CPAPSync \
  -destination "platform=iOS Simulator,id=$destination" \
  -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO \
  ${version_args[@]+"${version_args[@]}"} build-for-testing 2>&1 | tee build/test-build.log
cp build/Info.before-files-test.plist "$plist"
trap - EXIT
fi
if [[ "$mode" == run || "$mode" == all ]]; then
xcodebuild -project CPAPSync.xcodeproj -scheme CPAPSync \
  -destination "platform=iOS Simulator,id=$destination" \
  -derivedDataPath build/DerivedData -resultBundlePath build/Tests.xcresult \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 120 -maximum-test-execution-time-allowance 240 \
  CODE_SIGNING_ALLOWED=NO ${version_args[@]+"${version_args[@]}"} test-without-building 2>&1 | tee build/test.log
fi
