import AppKit
import RecorderCore
import SwiftUI

/// Resting motion/zoom marks share one drawing and one hover region. Selected
/// clips, live edits and insertion previews retain their individual controls.
struct TimelineEffectDrawing: TimelineLaneContent {
    enum Mark: Equatable, Sendable {
        case zoom(TimelineZoomSegment, TimelineZoomProfile?)
        case motion(EditorMotionTimelineClip, joined: Bool)

        var removal: EditorTimelineDeleteTarget {
            switch self {
            case .zoom(let segment, _): .zoom(segment.id)
            case .motion(let clip, _): clip.track == .screen ? .screenMotion(clip.id) : .cameraMotion(clip.id)
            }
        }

        var selection: EditorSelection {
            switch self {
            case .zoom(let segment, _): .zoom(segment.id)
            case .motion(let clip, _): clip.track == .screen ? .screenMotion(clip.id) : .cameraMotion(clip.id)
            }
        }
    }

    struct Item: Equatable, Identifiable, Sendable {
        let index: Int
        let mark: Mark
        let frame: CGRect
        var id: EditorSelection { mark.selection }
    }

    let window: TimelineLaneWindow
    let items: [Item]

    @MainActor func draw(in view: TimelineDrawingView) {
        let curves = CGMutablePath(), keys = CGMutablePath()
        for item in items {
            switch item.mark {
            case let .zoom(clip, profile):
                view.focus(frame: item.frame, segment: clip, profile: profile, selected: false,
                           lines: curves, viewport: window.viewport)
            case let .motion(clip, joined):
                let camera = clip.track == .camera
                let label = String(format: appLocalized(camera ? "运镜 %lld" : "3D %lld"), Int64(item.index + 1))
                view.motion(frame: item.frame, selected: false, title: label, kind: camera ? .motion : .cube,
                            contours: keys, viewport: window.viewport)
                if joined {
                    let divider = CGRect(x: item.frame.minX - 0.75, y: item.frame.height * 0.17,
                                         width: 1.5, height: item.frame.height * 0.66)
                    view.rect(divider, view.panel.cut, 0)
                }
            }
        }
        if !curves.isEmpty {
            view.fill(curves.copy(strokingWithWidth: 1.25, lineCap: .round, lineJoin: .round, miterLimit: 2), view.panel.zoomLine)
        }
        view.fill(keys, view.panel.curve)
    }
}

extension EditorTimelineView {
    func effectBand(_ band: TimelineEffectDrawing, height: CGFloat, track: EditorMotionTimelineTrack? = nil) -> some View {
        let path = Path { path in
            for item in band.items { path.addRect(item.frame) }
        }
        let hover = track == nil ? hoveredZoomID.map { EditorSelection.zoom($0) } :
            hoveredMotionClip.flatMap { clip -> EditorSelection? in
                guard clip.track == track else { return nil }
                return clip.track == .screen ? .screenMotion(clip.id) : .cameraMotion(clip.id)
            }
        let hovered = band.items.first { $0.id == hover }
        return Color.clear
            .frame(width: band.window.width, height: height)
            .overlay {
                TimelineLaneDrawing(content: band).equatable().allowsHitTesting(false)
            }
            .overlay(alignment: .leading) {
                if let hovered {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(EditorTheme.chrome(0.065))
                        .padding(.horizontal, 0.75)
                        .overlay {
                            EditorTimelineClipSelectionChrome(cornerRadius: 6, emphasis: .hovered,
                                showsHandles: hovered.frame.width >= TimelineTrimGrip.minimumInsideWidth,
                                tint: EditorTheme.bodyText)
                        }
                        .frame(width: hovered.frame.width, height: height)
                        .offset(x: hovered.frame.minX)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(path)
            .onContinuousHover { phase in
                let item: TimelineEffectDrawing.Item?
                if case .active(let point) = phase {
                    item = band.items.last { $0.frame.contains(point) }
                } else {
                    item = nil
                }
                if case let .zoom(segment, _) = item?.mark {
                    if hoveredZoomID != segment.id { hoveredZoomID = segment.id }
                } else if case let .motion(clip, _) = item?.mark {
                    if hoveredMotionClip != clip { hoveredMotionClip = clip }
                } else if let hovered {
                    switch hovered.mark {
                    case .zoom(let segment, _) where hoveredZoomID == segment.id: hoveredZoomID = nil
                    case .motion(let clip, _) where hoveredMotionClip == clip: hoveredMotionClip = nil
                    default: break
                    }
                }
            }
            .contextMenu {
                EditorDeferredMenuContent {
                    let clicked = clipboardContextTime.flatMap { time in
                        let x = time * band.window.scale - band.window.origin
                        return band.items.last { $0.frame.minX <= x && x < $0.frame.maxX }
                    }
                    if let item = clicked ?? hovered {
                        clipClipboardMenu(for: item.id)
                        Divider()
                        Button(role: .destructive) { removeTimelineTarget(item.mark.removal) } label: {
                            EditorSymbolLabel(track == nil ? "删除缩放动画" : "删除动画", systemImage: "trash")
                        }
                    }
                }
            }
            .help(appLocalized(track == nil ? "单击选中；拖动移动；拖两端调整保持时间；右键可删除" :
                               "单击选中；拖动移动过渡；拖两端调整时长；右键可删除"))
            .accessibilityChildren {
                ZStack(alignment: .topLeading) {
                    ForEach(band.items) { item in
                        effectAccess(item)
                            .frame(width: item.frame.width, height: height)
                            .offset(x: item.frame.minX)
                    }
                }
                .frame(width: band.window.width, height: height, alignment: .topLeading)
            }
            .offset(x: band.window.origin)
    }

    @ViewBuilder
    private func effectAccess(_ item: TimelineEffectDrawing.Item) -> some View {
        switch item.mark {
        case let .zoom(clip, _):
            let title = appLocalized(clip.target == .overlayVideo ? "叠加视频" : (clip.origin == .manual ? "手动" : "自动"))
            Button(String(format: appLocalized("缩放动画 %d"), item.index + 1)) { activateTimelineSelection(item.id) }
                .accessibilityValue(String(format: appLocalized("%@ 至 %@，%@ 倍，%@"),
                    timelineTimestamp(clip.startTime), timelineTimestamp(clip.endTime),
                    EditorSliderValueFormat.compact(clip.scale, digits: 1), title))
                .accessibilityIdentifier("editor.timeline.zoom.\(clip.id.uuidString)")
        case let .motion(clip, _):
            let screen = clip.track == .screen
            Button(String(format: appLocalized(screen ? "屏幕 3D %d" : "摄像运动 %d"), item.index + 1)) {
                activateTimelineSelection(item.id)
            }
            .accessibilityValue(String(format: appLocalized("%@ 至 %@"),
                timelineTimestamp(clip.timing.startTime), timelineTimestamp(clip.timing.endTime)))
            .accessibilityIdentifier("editor.timeline.motion.\(screen ? "screen" : "camera").\(clip.id.uuidString)")
        }
    }
}
