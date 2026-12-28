import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum AgentFileLinks {
    /// Markdown parses </Users/…> as a URL without a scheme. Decode URL paths
    /// once, and keep the cache of parsed replies independent of the open chat.
    static func fileURL(_ link: URL, relativeTo base: URL?) -> URL? {
        let host = link.host() ?? ""
        guard link.scheme == nil || link.isFileURL,
              host.isEmpty || (link.isFileURL && host.lowercased() == "localhost"),
              link.user() == nil, link.port == nil else { return nil }
        let path = link.path(percentEncoded: false)
        guard !path.isEmpty, !path.hasPrefix("//"), !path.contains("\0") else { return nil }
        if path.hasPrefix("/") || (!link.isFileURL && path.hasPrefix("~/")) { return URL(filePath: path) }
        guard !link.isFileURL, let base, !path.hasPrefix("~") else { return nil }
        return URL(filePath: path, relativeTo: base).absoluteURL
    }

    /// Return nil for normal prose, so the streaming and selection behavior of
    /// ordinary SwiftUI Text stays intact. No filesystem work during layout.
    static func resolving(_ original: AttributedString, relativeTo base: URL?) -> AttributedString? {
        var result = original
        var found = false
        for run in original.runs {
            let target: URL?
            if let link = run.link ?? run.imageURL {
                target = fileURL(link, relativeTo: base)
            } else if run.inlinePresentationIntent?.contains(.code) == true {
                // A path in backticks is literal, including any # or % in its name.
                let path = String(original[run.range].characters)
                guard (path.hasPrefix("/") && !path.hasPrefix("//")) || path.hasPrefix("~/"),
                      !path.contains("\n"), !path.contains("\0") else { continue }
                target = URL(filePath: path)
            } else {
                continue
            }
            guard let target else { continue }
            result[run.range].link = target
            found = true
        }
        return found ? result : nil
    }
}

enum AgentFileAction: Int, CaseIterable {
    case open, reveal, copyPath

    var title: String {
        switch self {
        case .open: appLocalized("打开文件")
        case .reveal: appLocalized("在访达中显示")
        case .copyPath: appLocalized("复制文件路径")
        }
    }

    @MainActor func perform(on url: URL) {
        guard url.isFileURL, (url.host() ?? "").isEmpty else { return }
        let path = url.path(percentEncoded: false)
        if self == .copyPath {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
            return
        }
        guard FileManager.default.fileExists(atPath: path) else {
            AppDialogPresenter.present(AppDialog(title: "找不到文件", message: "文件可能已移动、已删除或无法访问。",
                itemTitle: url.lastPathComponent, actions: [.init(id: "ok", title: "好", role: .primary)]))
            return
        }
        let workspace = NSWorkspace.shared
        if self == .open {
            // Generated links can also name programs or scripts. Show those
            // in Finder instead of launching them from an assistant reply.
            let type = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType
            if type?.conforms(to: .application) != true, type?.conforms(to: .executable) != true,
               type?.conforms(to: .script) != true, workspace.open(url) { return }
        }
        workspace.activateFileViewerSelecting([url])
    }
}

extension View {
    func agentFileActions(_ path: String) -> some View {
        let url = URL(filePath: path)
        return onTapGesture { AgentFileAction.open.perform(on: url) }
            .contextMenu {
                ForEach(AgentFileAction.allCases, id: \.rawValue) { action in
                    Button(action.title) { action.perform(on: url) }
                }
            }
    }
}

/// A paragraph may contain several files and web links. Use TextKit's actual
/// glyph positions for the contextual menu, including on wrapped link labels.
struct AgentLinkedText: NSViewRepresentable {
    let text: AttributedString
    let size: CGFloat
    let spacing: CGFloat
    let heading: Bool
    let quote: Bool
    @Environment(\.openURL) private var openURL

    func makeNSView(context: Context) -> AgentLinkTextView {
        let view = AgentLinkTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.linkTextAttributes = [.foregroundColor: SkyInk.action, .cursor: NSCursor.pointingHand]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: AgentLinkTextView, context: Context) {
        view.openWebLink = { [openURL] url in openURL(url) }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = spacing
        let value = NSMutableAttributedString(attributedString: NSAttributedString(text))
        let full = NSRange(location: 0, length: value.length)
        value.addAttributes([.paragraphStyle: style, .foregroundColor: quote ? SkyInk.secondary : SkyInk.title], range: full)
        value.enumerateAttribute(.inlinePresentationIntent, in: full) { attribute, range, _ in
            let intent = InlinePresentationIntent(rawValue: (attribute as? NSNumber)?.uintValue ?? 0)
            let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : heading ? .semibold : .regular
            var font = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                                             : NSFont.systemFont(ofSize: size, weight: weight)
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            value.addAttribute(.font, value: font, range: range)
            if intent.contains(.strikethrough) {
                value.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
        if !view.attributedString().isEqual(to: value) { view.textStorage?.setAttributedString(value) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentLinkTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let layout = nsView.layoutManager, let container = nsView.textContainer else { return nil }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }
}

final class AgentLinkTextView: NSTextView {
    var openWebLink: (URL) -> Void = { _ in }
    var performFileAction: (AgentFileAction, URL) -> Void = { $0.perform(on: $1) }

    override func clicked(onLink link: Any, at charIndex: Int) {
        guard let url = link as? URL else { return }
        if url.isFileURL {
            performFileAction(.open, url)
        } else {
            openWebLink(url)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url = file(at: convert(event.locationInWindow, from: nil)) else { return super.menu(for: event) }
        let menu = NSMenu()
        for action in AgentFileAction.allCases {
            let item = menu.addItem(withTitle: action.title, action: #selector(fileCommand(_:)), keyEquivalent: "")
            item.target = self
            item.tag = action.rawValue
            item.representedObject = url
        }
        return menu
    }

    @objc private func fileCommand(_ item: NSMenuItem) {
        guard let action = AgentFileAction(rawValue: item.tag), let url = item.representedObject as? URL else { return }
        performFileAction(action, url)
    }

    func file(at point: NSPoint) -> URL? {
        guard let layoutManager, let textContainer, let textStorage else { return nil }
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: local, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
              layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(local),
              let url = textStorage.attribute(.link, at: layoutManager.characterIndexForGlyph(at: glyph),
                                              effectiveRange: nil) as? URL, url.isFileURL else { return nil }
        return url
    }
}
