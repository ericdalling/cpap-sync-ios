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
# Expose only the debug simulator app's Documents folder to the real Files picker.
plist=CPAPSync/GeneratedInfo.plist
cp "$plist" build/Info.before-files-test.plist
trap 'cp build/Info.before-files-test.plist "$plist"' EXIT
/usr/libexec/PlistBuddy -c "Add :UIFileSharingEnabled bool true" "$plist"
/usr/libexec/PlistBuddy -c "Add :LSSupportsOpeningDocumentsInPlace bool true" "$plist"
xcodebuild -project CPAPSync.xcodeproj -scheme CPAPSync \
  -destination "platform=iOS Simulator,id=$destination" \
  -derivedDataPath build/DerivedData -resultBundlePath build/Tests.xcresult \
  -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO ${version_args[@]+"${version_args[@]}"} test | tee build/test.log

container="$(xcrun simctl get_app_container "$destination" com.ericdalling.cpapsync data)"
python3 - "$container/Documents/Synthetic CPAP Backup" <<'PY'
import csv
from datetime import date, timedelta
from pathlib import Path
import sys

folder = Path(sys.argv[1])
for count in (7, 30):
    with (folder / f"cpap-nightly-usage-{count}-nights.csv").open(newline="") as file:
        reader = csv.reader(file)
        assert next(reader) == ["therapy_date", "usage_minutes", "coverage_status"]
        actual = list(reader)
    expected = []
    for day in range(31, 31 - count, -1):
        usage, coverage = {2: ("0", "complete"), 3: ("", "partial"),
                           4: ("60", "complete"), 5: ("30", "complete")}.get(day, (str(92 + day), "complete"))
        expected.append([(date(2027, 1, 1) + timedelta(days=day)).isoformat(), usage, coverage])
    assert actual == expected, (actual, expected)
    print(f"Reopened Files export: {count} dates, values, coverage and order match synthetic source.")
PY
