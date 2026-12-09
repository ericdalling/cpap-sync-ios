#!/usr/bin/env bash
# Static guard against losing entitlement metadata before the App Store Connect export.
set -euo pipefail
grep -Fq '"${archive[@]}" CODE_SIGN_IDENTITY=- AD_HOC_CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic archive' scripts/release.sh
grep -Fq 'verify_signed_hotspot "$archive_app"' scripts/release.sh
grep -Fq '[[ ! -e "$archive_app/embedded.mobileprovision" ]]' scripts/release.sh
! grep -Fq 'CODE_SIGNING_ALLOWED=NO' scripts/release.sh
! grep -Fq 'CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY=' scripts/release.sh
grep -Fq '"signingStyle": mode' scripts/release.sh
grep -Fq '"method": "app-store-connect"' scripts/release.sh
grep -Fq 'xcodebuild -exportArchive' scripts/release.sh
grep -Fq 'verify_hotspot_entitlement CPAPSync/Generated.entitlements' scripts/release.sh
grep -Fq 'verify_signed_hotspot "$inspect/Payload/CPAPSync.app"' scripts/release.sh
grep -Fq '/usr/bin/codesign -d --entitlements - --xml "$1"' scripts/release.sh
grep -Fq '1:--verify-signed-export) destination=export' scripts/release.sh
grep -Fq '"destination": destination' scripts/release.sh
grep -Fq 'CPAP-Release: verify-signed-export' .github/workflows/testflight.yml
grep -Fq 'true) bash scripts/release.sh --verify-signed-export' .github/workflows/testflight.yml
grep -Fq '/usr/bin/plutil -lint "$tmp/signed-entitlements.plist"' scripts/release.sh
echo 'Signing orchestration checks passed'
