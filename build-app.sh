#!/bin/bash
# Build a complete, locally signed development app from this checkout.
set -euo pipefail

cd "$(dirname "$0")"
project_root="$PWD"
app_output="$project_root/.build/local/DogSC Dev.app"
replace_running_dev=0
if [[ $# -eq 1 && "${1:-}" == --replace-running-dev ]]; then
  replace_running_dev=1
elif [[ $# -ne 0 ]]; then
  echo "Usage: bash build-app.sh [--replace-running-dev]" >&2
  exit 2
fi
signing_identity="${DOGSC_SIGNING_IDENTITY:-}"

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo "DogSC currently requires an Apple Silicon Mac." >&2
  exit 1
fi
if [[ ! "$signing_identity" =~ ^[[:xdigit:]]{40}$ ]]; then
  echo "Set DOGSC_SIGNING_IDENTITY to your Apple Development certificate's SHA-1 fingerprint." >&2
  echo "List available identities with: security find-identity -v -p codesigning" >&2
  exit 1
fi
if ! security find-identity -v -p codesigning | grep -F "$signing_identity" >/dev/null; then
  echo "The specified signing identity is not available in your keychain." >&2
  exit 1
fi
# Keep the default quit-first policy. An explicit refresh can only replace
# this checkout's known development bundle, never a different app or symlink.
check_dev_replacement() {
  if [[ -L "$app_output" ]]; then
    echo "Refusing to replace a symbolic link at $app_output." >&2
    exit 1
  fi
  [[ -e "$app_output" ]] || return 0
  if [[ "$replace_running_dev" == 1 ]]; then
    if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_output/Contents/Info.plist")" != cn.laogou.dogsc.dev ]]; then
      echo "Expected an existing DogSC Dev bundle at $app_output." >&2
      exit 1
    fi
  elif pgrep -x DogSC >/dev/null; then
    echo "Save your work and quit DogSC before replacing an existing development app." >&2
    exit 1
  fi
}

check_dev_replacement
swift build -c release --product DogSC
swift build -c release --product dogsc-mcp
binary_dir="$(swift build -c release --show-bin-path)"
sparkle_source="$project_root/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
[[ -f "$binary_dir/DogSC" && -d "$sparkle_source" ]]

staging_dir="$(mktemp -d "${TMPDIR:-/tmp/}dogsc-build.XXXXXX")"
trap 'rm -rf "$staging_dir"' EXIT
app="$staging_dir/DogSC Dev.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp "$binary_dir/DogSC" "$app/Contents/MacOS/DogSC"
cp "$binary_dir/dogsc-mcp" "$app/Contents/MacOS/dogsc-mcp"
cp Resources/Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName DogSC Dev' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName DogSC Dev' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier cn.laogou.dogsc.dev' "$app/Contents/Info.plist"
preview_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
if [[ -f ".github/release-notes/v${preview_version}.md" ]]; then
  cp ".github/release-notes/v${preview_version}.md" "$app/Contents/Resources/UpdatePreview.md"
fi
cp Resources/AppIcon.icns "$app/Contents/Resources/"
for resource in en.lproj zh-Hans.lproj Fonts Onboarding Support Agent; do
  ditto "Resources/$resource" "$app/Contents/Resources/$resource"
  diff -qr "Resources/$resource" "$app/Contents/Resources/$resource"
done
# InfoPlist.strings takes precedence over Info.plist, including in permission
# prompts. Check every locale so a release-name override cannot hide "Dev".
for localized_info in "$app/Contents/Resources/"*.lproj/InfoPlist.strings; do
  [[ -f "$localized_info" ]] || continue
  plutil -lint "$localized_info" >/dev/null
  for identity_key in CFBundleName CFBundleDisplayName CFBundleIdentifier; do
    expected_identity="$(/usr/libexec/PlistBuddy -c "Print :$identity_key" "$app/Contents/Info.plist")"
    if localized_identity="$(plutil -extract "$identity_key" raw -o - "$localized_info" 2>/dev/null)"; then
      if [[ "$localized_identity" != "$expected_identity" ]]; then
        echo "Localized $identity_key overrides the development identity in $localized_info." >&2
        exit 1
      fi
    fi
  done
done
(cd "$app/Contents/Resources/Fonts" && shasum -a 256 -c SHA256SUMS)
ditto "$sparkle_source" "$app/Contents/Frameworks/Sparkle.framework"

framework="$app/Contents/Frameworks/Sparkle.framework"
framework_version="$framework/Versions/B"
codesign --force --options runtime --sign "$signing_identity" \
  "$framework_version/XPCServices/Installer.xpc"
codesign --force --options runtime --preserve-metadata=entitlements --sign "$signing_identity" \
  "$framework_version/XPCServices/Downloader.xpc"
for component in "$framework_version/Autoupdate" "$framework_version/Updater.app" "$framework"; do
  codesign --force --options runtime --sign "$signing_identity" "$component"
done
codesign --force --options runtime --sign "$signing_identity" "$app/Contents/MacOS/dogsc-mcp"
codesign --force --options runtime --entitlements Resources/DogSC.entitlements \
  --sign "$signing_identity" "$app"
codesign --verify --deep --strict "$app"

signature_details="$(codesign -dvvv "$app" 2>&1)"
grep -F 'Authority=Apple Development:' <<< "$signature_details" >/dev/null
grep -F 'flags=0x10000(runtime)' <<< "$signature_details" >/dev/null
[[ "$(lipo -archs "$app/Contents/MacOS/DogSC")" = arm64 ]]
otool -l "$app/Contents/MacOS/DogSC" | grep -F '@executable_path/../Frameworks' >/dev/null

# Recheck after compilation and signing in case the destination changed.
check_dev_replacement
mkdir -p "$(dirname "$app_output")"
if [[ -e "$app_output" ]]; then
  mv "$app_output" "$staging_dir/previous.app"
fi
if ! mv "$app" "$app_output"; then
  if [[ -d "$staging_dir/previous.app" ]]; then
    mv "$staging_dir/previous.app" "$app_output"
  fi
  exit 1
fi
printf 'Built: %s\n' "$app_output"
if [[ "$replace_running_dev" == 1 ]] && pgrep -x DogSC >/dev/null; then
  echo "Reopen DogSC Dev to load the new build."
fi
