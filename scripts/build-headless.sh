#!/bin/bash
# Build a local DogSC pseudo-headless bundle (`.build/local/DogSC Headless.app`)
# that works on Apple Silicon Macs with ONLY CommandLineTools (Swift 6.4+),
# requiring ZERO Xcode installation and ZERO paid Apple Developer certificate.
#
# When full Xcode is installed, pass `--full-gui` to also build the full
# dual-mode desktop `.app` (`DogSC Dev.app`, supporting both GUI and --headless-*).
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
  swift build -c "$config" --product DogSC
  swift build -c "$config" --product dogsc-mcp
  binary_dir="$(swift build -c "$config" --show-bin-path)"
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
  codesign --force --deep --sign "$signing_identity" "$app"
  app_output="$project_root/.build/local/DogSC Dev.app"
  mkdir -p "$(dirname "$app_output")"
  rm -rf "$app_output"
  mv "$app" "$app_output"
  echo "Built full dual-mode app: $app_output"
  exit 0
fi

# --- Standalone Pseudo-Headless Mode (Zero Xcode Required) ---
echo "[build-headless] Building SwiftPM dependencies ($config): RecorderCore, MotionPixels, DogSCAgentProtocol, dogsc-mcp..."
swift build -c "$config" --target RecorderCore
swift build -c "$config" --target MotionPixels
swift build -c "$config" --target DogSCAgentProtocol
swift build -c "$config" --product dogsc-mcp

bin_dir="$(swift build -c "$config" --show-bin-path)"
mod_dir="$bin_dir/Modules"
out_obj_dir="$project_root/.build/headless-build-$config"
mkdir -p "$out_obj_dir"

# Generate modulemap for C target MotionPixels
mp_modulemap="$out_obj_dir/MotionPixels.modulemap"
cat > "$mp_modulemap" <<EOF
module MotionPixels {
  header "$project_root/Sources/MotionPixels/include/MotionPixels.h"
  export *
}
EOF

# Collect all compiled object files for RecorderCore, MotionPixels, DogSCAgentProtocol
python3 - "$project_root" "$config" "$out_obj_dir" <<'PYEOF'
import os, re, sys

repo, config, out_dir = sys.argv[1], sys.argv[2], sys.argv[3]
cfg_cap = "Release" if config == "release" else "Debug"
base = os.path.join(repo, "Sources/DogSCApp")

# 1. Exact core non-@State Swift sources
core = []
for dirpath, _, fns in os.walk(base):
    for fn in sorted(fns):
        if not fn.endswith(".swift"):
            continue
        fp = os.path.join(dirpath, fn)
        rel = os.path.relpath(fp, base)
        txt = open(fp, encoding="utf-8", errors="replace").read()
        if re.search(r"@State\b|Sparkle|SPU|@main\b", txt):
            continue
        if rel in (
            "Editor/Canvas/EditorCanvasDragFeedback.swift",
            "Editor/Inspector/EditorSegmentSceneEditing.swift",
            "Editor/Library/EditorMediaSelection.swift",
            "Editor/Timeline/EditorTimelineMotionEditing.swift",
            "Editor/Timeline/EditorVoiceover.swift",
            "Editor/Playback/EditorPlaybackSurface.swift",
            "Export/EditorExportPreferences.swift",
            "Export/ExportedFilePreview.swift",
            "MediaEngine/SharedRenderedPreviewSurface.swift",
            "MediaEngine/SharedPreviewLayerRetirement.swift",
            "MediaEngine/SharedPreviewWindowVisibility.swift",
            "MediaEngine/WaveformEnvelopeWork.swift",
            "Persistence/RecordingProjectEditor.swift",
            "Persistence/RecordingRecoveryJournal.swift",
        ):
            continue
        if rel.startswith(("Headless/", "Persistence/", "Export/", "MediaEngine/", "Editor/Playback/")):
            core.append(fp)
        elif ("extension EditorStore" in txt or "extension ProjectDocument" in txt or "extension RecorderProject" in txt) and not rel.startswith("Editor/Inspector/") and not re.search(r": View\b|extension CanvasPreview\b|extension EditorTimelineView\b|extension EditorView\b|EditorTheme\b|Binding<", txt):
            core.append(fp)
        elif rel.startswith("Agent/") and not re.search(r": View\b|: NSViewRepresentable\b", txt) and os.path.basename(rel) not in ("AgentFileLinks.swift", "AgentComposerInputBridge.swift", "AppSettingsShortcutsPage.swift", "AgentProjectCommands.swift"):
            core.append(fp)
        elif rel in (
            "Editor/Shell/EditorStore.swift",
            "Editor/Shell/EditorStore+Commands.swift",
            "Editor/Shell/EditorStore+PostProduction.swift",
            "Editor/Shell/EditorStoreTypes.swift",
            "Editor/Shell/EditorSessionContext.swift",
            "Editor/Shell/EditorMediaSession.swift",
            "Editor/Shell/EditorInteractionLifecycle.swift",
            "Editor/Shell/EditorMainRunLoop.swift",
            "Editor/Shell/EditorShortcuts.swift",
            "Editor/Shell/EditorThumbnailPermits.swift",
            "Editor/Shell/ProjectReducer.swift",
            "Editor/Shell/EditorRecordingMedia.swift",
            "Editor/Shell/EditorRecordingAssetPreview.swift",
            "Editor/Canvas/EditorCanvasPreviewSupport.swift",
            "Editor/Timeline/EditorTimelineInteractionState.swift",
            "Editor/Timeline/EditorTimelineRecordingMarkers.swift",
            "Editor/Timeline/TimelineTrackLocks.swift",
            "Capture/CameraCaptureClock.swift",
            "Capture/CameraLetterboxAnalysis.swift",
            "Capture/CameraBeautyRenderer.swift",
            "Capture/CameraBeautyTracking.swift",
            "App/AppIdentity.swift",
            "App/AppLocalization.swift",
            "App/AppPreferences.swift",
        ):
            core.append(fp)

core = sorted(set(core))
core.append(os.path.join(repo, "Sources/DogSCHeadlessEntry/HeadlessShims.swift"))
core.append(os.path.join(repo, "Sources/DogSCHeadlessEntry/main.swift"))
open(os.path.join(out_dir, "sources.list"), "w").write("\n".join(core) + "\n")

# 2. Collect merged or per-file .o archives for RecorderCore, MotionPixels, DogSCAgentProtocol
objs = []
bin_products = os.path.join(repo, ".build/out/Products", cfg_cap)
for name in ("RecorderCore.o", "MotionPixels.o", "DogSCAgentProtocol.o"):
    cand = os.path.join(bin_products, name)
    if os.path.isfile(cand):
        objs.append(cand)
if not objs:
    for root_candidate in [
        os.path.join(repo, ".build/out/Intermediates.noindex/DogSC.build", cfg_cap),
        os.path.join(repo, ".build/arm64-apple-macosx", config),
    ]:
        if not os.path.isdir(root_candidate):
            continue
        for dirpath, _, fns in os.walk(root_candidate):
            if any(t in dirpath for t in ("RecorderCore.build", "MotionPixels.build", "DogSCAgentProtocol.build")):
                for fn in sorted(fns):
                    if fn.endswith(".o"):
                        objs.append(os.path.join(dirpath, fn))
open(os.path.join(out_dir, "objects.list"), "w").write("\n".join(sorted(set(objs))) + "\n")
print(f"[build-headless] Resolved {len(core)} Swift files and {len(objs)} dependency object files.")
PYEOF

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
