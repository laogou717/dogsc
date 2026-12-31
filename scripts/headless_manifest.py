#!/usr/bin/env python3
import os
import re
import sys

EXCLUDED_REL_PATHS = {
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
}

EXCLUDED_AGENT_FILES = {
    "AgentFileLinks.swift",
    "AgentComposerInputBridge.swift",
    "AppSettingsShortcutsPage.swift",
    "AgentProjectCommands.swift",
}

EXPLICIT_CORE_FILES = {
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
    "Editor/Canvas/CanvasParameterFeedback.swift",
    "Editor/Canvas/MotionElementTarget.swift",
    "Editor/Timeline/EditorTimelineLane.swift",
    "Editor/Timeline/AudioDropPlacement.swift",
    "Editor/Timeline/EditorTimelinePolicies.swift",
    "Editor/Timeline/VoiceoverMicrophone.swift",
    "Editor/Timeline/EditorTimelineInteractionState.swift",
    "Editor/Timeline/EditorTimelineRecordingMarkers.swift",
    "Editor/Timeline/TimelineTrackLocks.swift",
    "Export/ExportSheetSession.swift",
    "MediaEngine/PreviewLayerRetirementRequest.swift",
    "ProjectLibrary/ProjectLibraryIndex.swift",
    "Capture/CameraCaptureClock.swift",
    "Capture/CameraLetterboxAnalysis.swift",
    "Capture/CameraBeautyRenderer.swift",
    "Capture/CameraBeautyTracking.swift",
    "App/AppIdentity.swift",
    "App/AppLocalization.swift",
    "App/AppPreferences.swift",
    "App/AppPreferenceKeys.swift",
    "App/WindowAppearanceTransition.swift",
}


def collect_manifest(repo: str, config: str, out_dir: str) -> None:
    cfg_cap = "Release" if config == "release" else "Debug"
    base = os.path.join(repo, "Sources/DogSCApp")

    core = []
    for dirpath, _, fns in os.walk(base):
        for fn in sorted(fns):
            if not fn.endswith(".swift"):
                continue
            fp = os.path.join(dirpath, fn)
            rel = os.path.relpath(fp, base)
            if rel in EXCLUDED_REL_PATHS:
                continue
            txt = open(fp, encoding="utf-8", errors="replace").read()
            if re.search(r"@State\b|Sparkle|SPU|@main\b", txt):
                continue
            if rel in EXPLICIT_CORE_FILES:
                core.append(fp)
            elif rel.startswith(("Headless/", "Persistence/", "Export/", "MediaEngine/", "Editor/Playback/")):
                core.append(fp)
            elif (
                ("extension EditorStore" in txt or "extension ProjectDocument" in txt or "extension RecorderProject" in txt)
                and not rel.startswith("Editor/Inspector/")
                and not re.search(r": View\b|extension CanvasPreview\b|extension EditorTimelineView\b|extension EditorView\b|EditorTheme\b|Binding<", txt)
            ):
                core.append(fp)
            elif (
                rel.startswith("Agent/")
                and not re.search(r": View\b|: NSViewRepresentable\b", txt)
                and os.path.basename(rel) not in EXCLUDED_AGENT_FILES
            ):
                core.append(fp)

    core = sorted(set(core))
    core.append(os.path.join(repo, "Sources/DogSCHeadlessEntry/HeadlessShims.swift"))
    core.append(os.path.join(repo, "Sources/DogSCHeadlessEntry/main.swift"))
    with open(os.path.join(out_dir, "sources.list"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(core) + "\n")

    objs = []
    bin_products = os.path.join(repo, ".build/out/Products", cfg_cap)
    for name in ("RecorderCore.o", "MotionPixels.o", "DogSCAgentProtocol.o"):
        cand = os.path.join(bin_products, name)
        if os.path.isfile(cand):
            objs.append(cand)
    if not objs:
        for root_candidate in (
            os.path.join(repo, ".build/out/Intermediates.noindex/DogSC.build", cfg_cap),
            os.path.join(repo, ".build/arm64-apple-macosx", config),
        ):
            if not os.path.isdir(root_candidate):
                continue
            for dirpath, _, fns in os.walk(root_candidate):
                if any(t in dirpath for t in ("RecorderCore.build", "MotionPixels.build", "DogSCAgentProtocol.build")):
                    for fn in sorted(fns):
                        if fn.endswith(".o"):
                            objs.append(os.path.join(dirpath, fn))
    with open(os.path.join(out_dir, "objects.list"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(sorted(set(objs))) + "\n")
    print(f"[build-headless] Resolved {len(core)} Swift files and {len(objs)} dependency object files.")


if __name__ == "__main__":
    collect_manifest(sys.argv[1], sys.argv[2], sys.argv[3])
