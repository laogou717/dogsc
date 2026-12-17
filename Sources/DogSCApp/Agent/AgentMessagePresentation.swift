import AppKit
import os
import RecorderCore
import SwiftUI

// MARK: - Block-Level Markdown Parser & Cache

/// Lightweight, fast block-level Markdown parser supporting headings, bullet and
/// numbered lists, blockquotes, horizontal rules, fenced code blocks (with
/// language labels & copy buttons), and inline formatting.
enum AgentMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: AttributedString)
    case paragraph(text: AttributedString)
    case bulletItem(text: AttributedString)
    case orderedItem(number: String, text: AttributedString)
    case quote(text: AttributedString)
    case codeBlock(language: String?, code: String)
    case divider
}

enum AgentMarkdownParser {
    static func parse(_ source: String) -> [AgentMarkdownBlock] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [AgentMarkdownBlock] = []
        var paragraphLines: [String] = []
        var index = 0

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let joined = paragraphLines.joined(separator: "\n")
            paragraphLines.removeAll(keepingCapacity: true)
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(.paragraph(text: inline(joined)))
            }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block: ```lang
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let nextTrimmed = lines[index].trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.hasPrefix("```") {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Blank line separates paragraphs
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            // Horizontal rule (---, ***, ___)
            if trimmed.count >= 3,
               (trimmed.allSatisfy({ $0 == "-" || $0 == " " }) && trimmed.filter({ $0 == "-" }).count >= 3)
                || (trimmed.allSatisfy({ $0 == "*" || $0 == " " }) && trimmed.filter({ $0 == "*" }).count >= 3) {
                flushParagraph()
                blocks.append(.divider)
                index += 1
                continue
            }

            // Heading (# .. ####)
            if trimmed.hasPrefix("#") {
                var level = 0
                for ch in trimmed {
                    if ch == "#" { level += 1 } else { break }
                }
                if (1...4).contains(level), trimmed.dropFirst(level).first == " " {
                    flushParagraph()
                    let content = String(trimmed.dropFirst(level + 1)).trimmingCharacters(in: .whitespaces)
                    if !content.isEmpty {
                        blocks.append(.heading(level: level, text: inline(content)))
                    }
                    index += 1
                    continue
                }
            }

            // Blockquote (> ...)
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                var quoteLines: [String] = []
                while index < lines.count {
                    let q = lines[index].trimmingCharacters(in: .whitespaces)
                    if q.hasPrefix("> ") {
                        quoteLines.append(String(q.dropFirst(2)))
                        index += 1
                    } else if q == ">" {
                        quoteLines.append("")
                        index += 1
                    } else {
                        break
                    }
                }
                let joined = quoteLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty {
                    blocks.append(.quote(text: inline(joined)))
                }
                continue
            }

            // Bullet list item (- / * / •)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                let content = String(trimmed.dropFirst(2))
                blocks.append(.bulletItem(text: inline(content)))
                index += 1
                continue
            }

            // Ordered list item (1. / 2. / 10.)
            if let dot = trimmed.firstIndex(of: "."), dot > trimmed.startIndex {
                let prefix = trimmed[..<dot]
                let afterDot = trimmed.index(after: dot)
                if prefix.count <= 3, prefix.allSatisfy(\.isNumber),
                   afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
                    flushParagraph()
                    let content = String(trimmed[trimmed.index(after: afterDot)...])
                    blocks.append(.orderedItem(number: String(prefix), text: inline(content)))
                    index += 1
                    continue
                }
            }

            paragraphLines.append(line)
            index += 1
        }

        flushParagraph()
        return blocks
    }

    static func inline(_ source: String) -> AttributedString {
        (try? AttributedString(markdown: source,
                               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(source)
    }
}

/// Thread-safe synchronous-read cache so finished messages render immediately
/// without a raw-Markdown flash on scroll or layout refresh.
final class AgentMarkdownCache: @unchecked Sendable {
    static let shared = AgentMarkdownCache()

    private final class BlockBox: NSObject {
        let blocks: [AgentMarkdownBlock]
        init(_ blocks: [AgentMarkdownBlock]) { self.blocks = blocks }
    }

    private final class TextBox: NSObject {
        let text: AttributedString
        init(_ text: AttributedString) { self.text = text }
    }

    private let cache = NSCache<NSString, BlockBox>()
    private let textCache = NSCache<NSString, TextBox>()

    private init() {
        cache.countLimit = 160
        cache.totalCostLimit = 2_000_000
        textCache.countLimit = 128
        textCache.totalCostLimit = 1_000_000
    }

    func text(_ source: String) async -> AttributedString? {
        guard !Task.isCancelled else { return nil }
        if let value = textCache.object(forKey: source as NSString) { return value.text }
        let parsed = AgentMarkdownParser.inline(source)
        guard !Task.isCancelled else { return nil }
        textCache.setObject(TextBox(parsed), forKey: source as NSString, cost: source.utf8.count)
        return parsed
    }

    func blocks(for source: String, store: Bool = true) -> [AgentMarkdownBlock] {
        if let hit = cache.object(forKey: source as NSString) { return hit.blocks }
        let parsed = AgentMarkdownParser.parse(source)
        if store {
            cache.setObject(BlockBox(parsed), forKey: source as NSString, cost: source.utf8.count)
        }
        return parsed
    }

    /// Incremental Markdown parsing for live streaming replies: completed
    /// leading paragraphs outside open fenced code blocks are parsed once and
    /// served from `NSCache`, so only the active trailing paragraph is re-parsed
    /// per streaming tick ($O(1)$ amortized instead of $O(N^2)$).
    func streamingBlocks(for source: String) -> [AgentMarkdownBlock] {
        let (stable, tail) = Self.splitStableStreamingPrefix(source)
        guard !stable.isEmpty else {
            return AgentMarkdownParser.parse(source)
        }
        let prefixBlocks = blocks(for: stable, store: true)
        guard !tail.isEmpty else { return prefixBlocks }
        return prefixBlocks + AgentMarkdownParser.parse(tail)
    }

    /// Splits a streaming Markdown buffer after the last blank line outside any
    /// open fenced code block (` ``` ` or `~~~`).
    static func splitStableStreamingPrefix(_ source: String) -> (stable: String, tail: String) {
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLength = 0
        var lastSafeBoundary: String.Index?
        var index = source.startIndex

        while index < source.endIndex {
            let lineEnd = source[index...].firstIndex(of: "\n") ?? source.endIndex
            let nextIndex = lineEnd < source.endIndex ? source.index(after: lineEnd) : source.endIndex
            var line = source[index..<lineEnd]
            if line.last == "\r" { line = line.dropLast() }

            // Strip up to 3 leading spaces per CommonMark fence rules.
            var trimmed = line
            var leadingSpaces = 0
            while leadingSpaces < 3, trimmed.first == " " {
                trimmed = trimmed.dropFirst()
                leadingSpaces += 1
            }

            if !inFence {
                if let first = trimmed.first, (first == "`" || first == "~") {
                    let count = trimmed.prefix(while: { $0 == first }).count
                    if count >= 3 {
                        let rest = trimmed.dropFirst(count)
                        // Backtick info strings cannot contain backticks.
                        if first == "~" || !rest.contains("`") {
                            inFence = true
                            fenceChar = first
                            fenceLength = count
                        }
                    }
                } else if trimmed.allSatisfy({ $0 == " " || $0 == "\t" }), index > source.startIndex, nextIndex < source.endIndex {
                    lastSafeBoundary = nextIndex
                }
            } else if trimmed.first == fenceChar {
                let count = trimmed.prefix(while: { $0 == fenceChar }).count
                if count >= fenceLength, trimmed.dropFirst(count).allSatisfy({ $0 == " " || $0 == "\t" }) {
                    inFence = false
                }
            }

            index = nextIndex
        }

        guard let boundary = lastSafeBoundary, boundary > source.startIndex else {
            return ("", source)
        }
        return (String(source[..<boundary]), String(source[boundary...]))
    }
}

/// Renders assistant Markdown replies with headings, lists, blockquotes, and
/// copyable fenced code blocks. Uses incremental prefix caching while streaming
/// and synchronous full-document cache hits for finished replies.
struct AgentMarkdownView: View {
    let text: String
    var isStreaming: Bool = false
    @State private var expanded = false
    @State private var fullHeight: CGFloat = 0
    @State private var foldedHeight: CGFloat = 0

    private var blocks: [AgentMarkdownBlock] {
        if isStreaming {
            return AgentMarkdownCache.shared.streamingBlocks(for: text)
        }
        return AgentMarkdownCache.shared.blocks(for: text, store: true)
    }

    var body: some View {
        let rendered = blocks
        let shouldFold = !isStreaming && !expanded && text.count > 700
        VStack(alignment: .leading, spacing: 6) {
            blockStack(rendered)
                .frame(maxHeight: shouldFold ? 260 : nil, alignment: .topLeading)
                .clipped()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if shouldFold { foldedHeight = height }
                }
                .background(alignment: .topLeading) {
                    if shouldFold {
                        blockStack(rendered)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                    }
                }
            if !isStreaming, (expanded || (shouldFold && fullHeight > foldedHeight + 4)) {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text(appLocalized(expanded ? "收起" : "展开全文"))
                        AppLineIcon(kind: expanded ? .chevronUp : .chevronDown, size: 10)
                    }
                    .font(.appUI(size: 12))
                    .foregroundStyle(EditorTheme.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(appLocalized(expanded ? "已展开" : "已收起"))
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockStack(_ blocks: [AgentMarkdownBlock]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .heading(level, attributed):
                    Text(attributed)
                        .font(.appUI(size: level == 1 ? 16 : level == 2 ? 15 : 14, weight: .semibold))
                        .foregroundStyle(EditorTheme.primaryText)
                        .padding(.top, level <= 2 ? 4 : 2)
                case let .paragraph(attributed):
                    Text(attributed)
                        .font(.appUI(size: 14))
                        .lineSpacing(4)
                        .foregroundStyle(EditorTheme.primaryText)
                case let .bulletItem(attributed):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•")
                            .font(.appUI(size: 14, weight: .semibold))
                            .foregroundStyle(EditorTheme.secondaryText)
                        Text(attributed)
                            .font(.appUI(size: 14))
                            .lineSpacing(3)
                            .foregroundStyle(EditorTheme.primaryText)
                    }
                    .padding(.leading, 4)
                case let .orderedItem(number, attributed):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(number).")
                            .font(.appUI(size: 13, weight: .medium).monospacedDigit())
                            .foregroundStyle(EditorTheme.secondaryText)
                        Text(attributed)
                            .font(.appUI(size: 14))
                            .lineSpacing(3)
                            .foregroundStyle(EditorTheme.primaryText)
                    }
                    .padding(.leading, 4)
                case let .quote(attributed):
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(EditorTheme.accent.opacity(0.55))
                            .frame(width: 2.5)
                        Text(attributed)
                            .font(.appUI(size: 13.5))
                            .lineSpacing(3)
                            .foregroundStyle(EditorTheme.secondaryText)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case let .codeBlock(language, code):
                    AgentCodeBlockView(language: language, code: code)
                case .divider:
                    Rectangle()
                        .fill(EditorTheme.hairline)
                        .frame(height: 1)
                        .padding(.vertical, 2)
                }
            }
        }
    }
}

private struct AgentCodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(language?.isEmpty == false ? language! : "code")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(EditorTheme.tertiaryText)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    HStack(spacing: 3) {
                        AppLineIcon(kind: copied ? .check : .paste, size: 11)
                        Text(appLocalized(copied ? "已复制" : "复制"))
                            .font(.appUI(size: 11))
                    }
                    .foregroundStyle(copied ? EditorTheme.accent : EditorTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(EditorTheme.chrome(0.04))

            Rectangle().fill(EditorTheme.hairline).frame(height: 1)

            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(EditorTheme.primaryText)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(EditorTheme.panelRaised))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(EditorTheme.hairline, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Step Grouping & Foldable Plain Text

/// Display and prompt grouping share a summary. The saved steps are unchanged.
struct AgentStepGroup: Identifiable {
    let steps: [AgentChatModel.Step]
    var id: UUID { steps[0].id }
    var isRepeatedRead: Bool { steps.count > 1 && steps[0].readOnlyMethod != nil }
    var title: String {
        guard isRepeatedRead else { return steps[0].title }
        // Per-page counts vary. Show them on the individual rows only.
        switch steps[0].readOnlyMethod {
        case "audio.transcribe": return appLocalized("转写了音频")
        case "canvas.review": return appLocalized("对照了原片画面")
        default: return steps[0].title
        }
    }

    static func collect(_ steps: [AgentChatModel.Step]) -> [Self] {
        var groups: [Self] = []
        var current: [AgentChatModel.Step] = []
        for step in steps {
            if let method = step.readOnlyMethod,
               current.last?.readOnlyMethod == method {
                current.append(step)
            } else {
                if !current.isEmpty { groups.append(Self(steps: current)) }
                current = [step]
            }
        }
        if !current.isEmpty { groups.append(Self(steps: current)) }
        return groups
    }
}

/// Measure the real wrapped text, so a wide panel and a narrow panel fold at
/// the same number of lines. The full original string remains selectable.
struct AIFoldableText: View {
    let text: String
    var lineLimit = 6
    var lineSpacing: CGFloat = 4
    @State private var expanded = false
    @State private var fullHeight: CGFloat = 0
    @State private var foldedHeight: CGFloat = 0

    private var textView: some View {
        Text(verbatim: text)
            .font(.appUI(size: 14))
            .lineSpacing(lineSpacing)
            .foregroundStyle(EditorTheme.primaryText)
    }

    /// Short single-line messages cannot wrap past `lineLimit`, so skip the
    /// hidden duplicate Text layout measurement pass.
    private var canOverflowLineLimit: Bool {
        text.count >= 80 || text.contains("\n")
    }

    var body: some View {
        let needsMeasurement = canOverflowLineLimit
        VStack(alignment: .leading, spacing: 5) {
            if needsMeasurement {
                textView
                    .lineLimit(expanded ? nil : lineLimit)
                    .textSelection(.enabled)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if !expanded { foldedHeight = height }
                    }
                    .background(alignment: .topLeading) {
                        textView
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                    }
                if fullHeight > foldedHeight + 2 {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(appLocalized(expanded ? "收起" : "展开全文"))
                            AppLineIcon(kind: expanded ? .chevronUp : .chevronDown, size: 10)
                        }
                        .font(.appUI(size: 12))
                        .foregroundStyle(EditorTheme.accent)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(appLocalized(expanded ? "已展开" : "已收起"))
                }
            } else {
                textView
                    .textSelection(.enabled)
            }
        }
    }
}

// MARK: - Scroll Follow State

struct AIConversationBottomKey: PreferenceKey {
    static let defaultValue = AIConversationScrollMetrics(originY: 0, height: 0)
    static func reduce(value: inout AIConversationScrollMetrics, nextValue: () -> AIConversationScrollMetrics) { value = nextValue() }
}

struct AIConversationScrollMetrics: Equatable, Sendable {
    let originY: CGFloat
    let height: CGFloat
    var bottom: CGFloat { originY + height }
}

/// Content growth and async text formatting are not user scroll intent, whereas
/// explicit upward scrolling always yields control back to the reader.
@MainActor
final class AIConversationFollowState {
    enum Decision: Equatable { case atBottom, follow, readingHistory, none }
    private var previous = AIConversationBottomKey.defaultValue

    func reset() { previous = AIConversationBottomKey.defaultValue }

    func observe(_ next: AIConversationScrollMetrics, viewportHeight: CGFloat, following: Bool) -> Decision {
        let resized = abs(next.height - previous.height) > 0.5
        let scrolledUp = next.originY > previous.originY + 2.0
        let moved = abs(next.originY - previous.originY) > 0.5
        previous = next
        if next.bottom <= viewportHeight + 40 { return .atBottom }
        if scrolledUp { return .readingHistory }
        if resized { return following ? .follow : .none }
        return moved ? .readingHistory : .none
    }
}
