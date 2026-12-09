#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
destination=upload
case "$#:${1:-}" in
  0:) ;;
  1:--verify-signed-export) destination=export ;;
  *) echo "Unknown release arguments" >&2; exit 1 ;;
esac
for name in ASC_KEY_ID ASC_ISSUER_ID TEAM_ID BUILD_NUMBER APP_VERSION; do
  if [[ -z "${!name:-}" ]]; then echo "Missing required configuration: $name" >&2; exit 1; fi
done
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || { echo "Invalid team ID"; exit 1; }
[[ "$ASC_KEY_ID" =~ ^[A-Za-z0-9]+$ ]] || exit 1
[[ "$ASC_ISSUER_ID" =~ ^[A-Fa-f0-9-]{36}$ ]] || exit 1
[[ "$BUILD_NUMBER" =~ ^[1-9][0-9]{0,3}\.20\.[1-9][0-9]?$ ]] || exit 1
[[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
tmp="$(mktemp -d)"
keychain="$tmp/signing.keychain-db"
profile_path=""
verify_hotspot_entitlement() {
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.networking.HotspotConfiguration' "$1" 2>/dev/null)" == 'true' ]] || {
    echo "Missing Hotspot Configuration entitlement ($2)." >&2
    return 1
  }
  echo "Verified Hotspot Configuration entitlement ($2)."
}
verify_signed_hotspot() {
  /usr/bin/codesign -d --entitlements - --xml "$1" > "$tmp/signed-entitlements.plist" 2>/dev/null || {
    echo "Could not inspect the signed app entitlements." >&2
    return 1
  }
  if ! /usr/bin/plutil -lint "$tmp/signed-entitlements.plist" >/dev/null 2>&1; then
    echo "Code signature entitlement output was not a readable plist; Wi-Fi permission is unverified." >&2
    return 1
  fi
  verify_hotspot_entitlement "$tmp/signed-entitlements.plist" "code signature"
}
cleanup() {
  if [[ -f "$keychain" ]]; then security delete-keychain "$keychain" >/dev/null 2>&1 || true; fi
  if [[ -n "$profile_path" ]]; then rm -f "$profile_path"; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
key="$tmp/AuthKey_$ASC_KEY_ID.p8"
if [[ -n "${ASC_API_PRIVATE_KEY:-}" ]]; then
  printf '%s\n' "$ASC_API_PRIVATE_KEY" > "$key"
elif [[ -n "${ASC_KEY_BASE64:-}" ]]; then
  printf '%s' "$ASC_KEY_BASE64" | base64 -D > "$key"
else
  echo "Missing App Store Connect API private key" >&2; exit 1
fi
openssl pkey -in "$key" -noout >/dev/null
verify_hotspot_entitlement CPAPSync/Generated.entitlements "generated project"
auth=(-allowProvisioningUpdates -authenticationKeyPath "$key" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
archive=(xcodebuild -project CPAPSync.xcodeproj -scheme CPAPSync -configuration Release -destination 'generic/platform=iOS' -archivePath build/CPAPSync.xcarchive DEVELOPMENT_TEAM="$TEAM_ID" MARKETING_VERSION="$APP_VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER")
mode="${SIGNING_MODE:-automatic}"
profile_name=""
case "$mode" in
 automatic)
  # An archive normally requests an iOS development profile. New Apple teams
  # without registered devices cannot satisfy that, and overriding the code
  # signing identity with Apple Distribution conflicts with automatic signing.
  # Build the archive unsigned; exportArchive with signingStyle=automatic and
  # method=app-store-connect selects Apple's distribution signing instead.
  # Keep API-key auth on export only, where cloud provisioning happens.
  "${archive[@]}" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO archive
  # Fail if archive unexpectedly carries a development signature.
  [[ ! -d build/CPAPSync.xcarchive/Products/Applications/CPAPSync.app/_CodeSignature ]] || {
    echo "Expected unsigned archive before distribution export" >&2; exit 1;
  }
  ;;
 manual)
  for name in P12_BASE64 P12_PASSWORD PROFILE_BASE64; do
    if [[ -z "${!name:-}" ]]; then echo "Missing manual signing configuration: $name" >&2; exit 1; fi
  done
  printf '%s' "$P12_BASE64" | base64 -D > "$tmp/cert.p12"
  printf '%s' "$PROFILE_BASE64" | base64 -D > "$tmp/profile.mobileprovision"
  password="$(openssl rand -hex 24)"
  security create-keychain -p "$password" "$keychain"
  security set-keychain-settings -lut 3600 "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  security import "$tmp/cert.p12" -k "$keychain" -P "$P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security
  security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
  security list-keychains -d user -s "$keychain" login.keychain-db
  security cms -D -i "$tmp/profile.mobileprovision" > "$tmp/profile.plist"
  uuid="$(/usr/libexec/PlistBuddy -c 'Print UUID' "$tmp/profile.plist")"
  profile_name="$(/usr/libexec/PlistBuddy -c 'Print Name' "$tmp/profile.plist")"
  profile_dir="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
  mkdir -p "$profile_dir"
  profile_path="$profile_dir/$uuid.mobileprovision"
  cp "$tmp/profile.mobileprovision" "$profile_path"
  "${archive[@]}" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Distribution" PROVISIONING_PROFILE_SPECIFIER="$profile_name" archive
  verify_signed_hotspot build/CPAPSync.xcarchive/Products/Applications/CPAPSync.app
  ;;
 *) echo "Unknown signing mode" >&2; exit 1 ;;
esac
app_plist="build/CPAPSync.xcarchive/Products/Applications/CPAPSync.app/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app_plist")" == "$APP_VERSION" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app_plist")" == "$BUILD_NUMBER" ]]
echo "Verified signed archive version $APP_VERSION build $BUILD_NUMBER"
python3 - "$tmp/export.plist" "$TEAM_ID" "$mode" "$profile_name" "$destination" <<'PY'
import plistlib, sys
path, team, mode, profile, destination = sys.argv[1:]
options = {"method": "app-store-connect", "destination": destination, "teamID": team,
           "signingStyle": mode, "manageAppVersionAndBuildNumber": False}
if mode == "manual":
    options.update(signingCertificate="Apple Distribution",
                   provisioningProfiles={"com.ericdalling.cpapsync": profile})
with open(path, "wb") as f:
    plistlib.dump(options, f)
PY
# A verification-only run keeps the signed IPA inside the disposable directory.
# Ordinary runs continue to use Xcode's standard direct upload.
export_path=build/export
if [[ "$destination" == "export" ]]; then export_path="$tmp/export"; fi
xcodebuild -exportArchive -archivePath build/CPAPSync.xcarchive -exportPath "$export_path" -exportOptionsPlist "$tmp/export.plist" "${auth[@]}"
# Destination=upload may not retain an IPA locally, but if it does, inspect its
# distribution provisioning signature without ever dumping sensitive contents.
ipa="$(find "$export_path" -maxdepth 2 -name '*.ipa' -print -quit 2>/dev/null || true)"
if [[ -n "$ipa" ]]; then
  inspect="$tmp/ipa"
  mkdir -p "$inspect"
  unzip -qq "$ipa" 'Payload/CPAPSync.app/*' -d "$inspect"
  security cms -D -i "$inspect/Payload/CPAPSync.app/embedded.mobileprovision" > "$tmp/export-profile.plist"
  get_task_allow="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:get-task-allow' "$tmp/export-profile.plist" 2>/dev/null || true)"
  [[ "$get_task_allow" != "true" ]] || { echo "Refusing development-signed distribution profile" >&2; exit 1; }
  echo "Export contains an embedded distribution provisioning profile."
  if [[ "$destination" == "export" ]]; then
    if [[ "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.networking.HotspotConfiguration' "$tmp/export-profile.plist" 2>/dev/null || true)" == 'true' ]]; then
      echo "Exported distribution profile authorizes Hotspot Configuration."
    else
      echo "Exported distribution profile does not list Hotspot Configuration as enabled."
    fi
  fi
  verify_signed_hotspot "$inspect/Payload/CPAPSync.app"
elif [[ "$destination" == "export" ]]; then
  echo "Verification failed: no signed IPA was exported." >&2
  exit 1
elif [[ "$mode" == "automatic" ]]; then
  echo "Upload export retained no IPA; final code-signing entitlement was not inspectable."
fi
if [[ "$destination" == "export" ]]; then
  echo "Distribution-signed Wi-Fi entitlement verified; no build was uploaded."
else
  echo "Upload command succeeded. Verify App Store Connect processing and internal TestFlight separately."
fi
