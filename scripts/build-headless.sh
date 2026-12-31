#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
project_root="$PWD"

config="release"
mode="headless"
for arg in "$@"; do
  case "$arg" in
    --debug) config="debug" ;;
    --release) config="release" ;;
    --full-gui) mode="full-gui" ;;
    --headless) mode="headless" ;;
    -h|--help)
      echo "Usage: bash scripts/build-headless.sh [--debug|--release] [--headless|--full-gui]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo "DogSC currently requires an Apple Silicon Mac." >&2
  exit 1
fi

signing_identity="${DOGSC_SIGNING_IDENTITY:--}"

if [[ "$mode" == "full-gui" ]]; then
  if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
  sdk_args=()
  if [[ ! -d "${DEVELOPER_DIR:-/nonexistent}" && ! -d /Applications/Xcode.app/Contents/Developer \
     && ! -f /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib \
     && -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk_args=(--sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk)
    echo "[build-headless] Using MacOSX26.5.sdk for CommandLineTools SwiftUI build..."
  fi
  swift build -c "$config" "${sdk_args[@]}" --product DogSC
  swift build -c "$config" "${sdk_args[@]}" --product dogsc-mcp
  binary_dir="$(swift build -c "$config" "${sdk_args[@]}" --show-bin-path)"
  sparkle_source="$project_root/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
  [[ -f "$binary_dir/DogSC" && -f "$binary_dir/dogsc-mcp" && -d "$sparkle_source" ]]

  staging_dir="$(mktemp -d "${TMPDIR:-/tmp/}dogsc-fullgui.XXXXXX")"
  trap 'rm -rf "$staging_dir"' EXIT
  app="$staging_dir/DogSC Dev.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
  cp "$binary_dir/DogSC" "$app/Contents/MacOS/DogSC"
  cp "$binary_dir/dogsc-mcp" "$app/Contents/MacOS/dogsc-mcp"
  cp Resources/Info.plist "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleName DogSC Dev' "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName DogSC Dev' "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier cn.laogou.dogsc.dev' "$app/Contents/Info.plist"
  cp Resources/AppIcon.icns "$app/Contents/Resources/"
  for resource in en.lproj zh-Hans.lproj Fonts Support Agent; do
    ditto "Resources/$resource" "$app/Contents/Resources/$resource"
  done
  ditto "$sparkle_source" "$app/Contents/Frameworks/Sparkle.framework"
  framework_version="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
  codesign --force --sign "$signing_identity" "$framework_version/XPCServices/Installer.xpc"
  codesign --force --sign "$signing_identity" "$framework_version/XPCServices/Downloader.xpc"
  for component in "$framework_version/Autoupdate" "$framework_version/Updater.app" "$app/Contents/Frameworks/Sparkle.framework"; do
    codesign --force --sign "$signing_identity" "$component"
  done
  codesign --force --sign "$signing_identity" "$app/Contents/MacOS/dogsc-mcp"
  codesign --force --deep --sign "$signing_identity" "$app"
  codesign --verify --deep --strict "$app"
  app_output="$project_root/.build/local/DogSC Dev.app"
  mkdir -p "$(dirname "$app_output")"
  rm -rf "$app_output"
  mv "$app" "$app_output"
  echo "Built full dual-mode app: $app_output"
  exit 0
fi

echo "[build-headless] Building SwiftPM dependencies ($config): RecorderCore, MotionPixels, DogSCAgentProtocol, dogsc-mcp..."
swift build -c "$config" --target RecorderCore
swift build -c "$config" --target MotionPixels
swift build -c "$config" --target DogSCAgentProtocol
swift build -c "$config" --product dogsc-mcp

bin_dir="$(swift build -c "$config" --show-bin-path)"
mod_dir="$bin_dir/Modules"
out_obj_dir="$project_root/.build/headless-build-$config"
mkdir -p "$out_obj_dir"

mp_modulemap="$out_obj_dir/MotionPixels.modulemap"
cat > "$mp_modulemap" <<EOF
module MotionPixels {
  header "$project_root/Sources/MotionPixels/include/MotionPixels.h"
  export *
}
EOF

python3 "$project_root/scripts/headless_manifest.py" "$project_root" "$config" "$out_obj_dir"

opt_flag="-Onone"
if [[ "$config" == "release" ]]; then
  opt_flag="-O"
fi

sdk_path="$(xcrun --show-sdk-path)"
swift_files=()
while IFS= read -r line; do [[ -n "$line" ]] && swift_files+=("$line"); done < "$out_obj_dir/sources.list"
obj_files=()
while IFS= read -r line; do [[ -n "$line" ]] && obj_files+=("$line"); done < "$out_obj_dir/objects.list"

headless_bin="$out_obj_dir/dogsc-headless"
echo "[build-headless] Compiling native arm64 dogsc-headless ($opt_flag)..."
swiftc \
  "$opt_flag" \
  -num-threads 8 \
  -DDOGSC_HEADLESS_ONLY \
  -swift-version 6 \
  -target arm64-apple-macosx14.0 \
  -sdk "$sdk_path" \
  -I "$mod_dir" \
  -I "$bin_dir" \
  -Xcc "-fmodule-map-file=$mp_modulemap" \
  -module-name DogSCHeadless \
  -o "$headless_bin" \
  "${swift_files[@]}" \
  "${obj_files[@]}" \
  -framework AppKit \
  -framework AVFoundation \
  -framework AudioToolbox \
  -framework CoreAudio \
  -framework CoreImage \
  -framework CoreMedia \
  -framework CoreText \
  -framework ImageIO \
  -framework IOKit \
  -framework Metal \
  -framework Network \
  -framework QuartzCore \
  -framework Speech \
  -framework UniformTypeIdentifiers \
  -framework VideoToolbox \
  -framework WebKit

staging_dir="$(mktemp -d "${TMPDIR:-/tmp/}dogsc-headless-app.XXXXXX")"
trap 'rm -rf "$staging_dir"' EXIT
app="$staging_dir/DogSC Headless.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$headless_bin" "$app/Contents/MacOS/dogsc-headless"
cp "$bin_dir/dogsc-mcp" "$app/Contents/MacOS/dogsc-mcp"
cp Resources/Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable dogsc-headless' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName DogSC Headless' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName DogSC Headless' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier cn.laogou.dogsc.dev' "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
for resource in en.lproj zh-Hans.lproj Fonts Support Agent; do
  ditto "Resources/$resource" "$app/Contents/Resources/$resource"
done

codesign --force --sign "$signing_identity" "$app/Contents/MacOS/dogsc-mcp"
codesign --force --sign "$signing_identity" "$app/Contents/MacOS/dogsc-headless"
codesign --force --sign "$signing_identity" "$app"

app_output="$project_root/.build/local/DogSC Headless.app"
mkdir -p "$(dirname "$app_output")"
rm -rf "$app_output"
mv "$app" "$app_output"

echo "Built: $app_output"
echo "  Headless CLI: $app_output/Contents/MacOS/dogsc-headless --headless-help"
echo "  MCP Server  : $app_output/Contents/MacOS/dogsc-mcp"
