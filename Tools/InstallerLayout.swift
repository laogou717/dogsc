// From the repository root:
// swiftc Sources/DogSCApp/DesignSystem/{AppTypography,EditorDesignTokens,AppLineIcon}.swift Tools/InstallerLayout.swift -o /tmp/dogsc-layout
// /tmp/dogsc-layout Resources/DMGBackground.png
// Pass --preview after a different output path to check the Finder icon positions.
import SwiftUI

/// The volume is a native Finder window. Only the instruction layer is baked
/// into the image. Leave both real icons, selection rings and labels to Finder.
private struct Installation: View {
    let preview: Bool

    var body: some View {
        ZStack {
            EditorTheme.panelSurface
            Text("将 DogSC 拖到「应用程序」")
                .font(.appUI(size: 23, weight: .bold, design: .rounded))
                .foregroundStyle(EditorTheme.primaryText)
                .position(x: 320, y: 65)
            HStack(spacing: 5) {
                ForEach(1...3, id: \.self) { step in
                    Circle().opacity(Double(step) * 0.23).frame(width: 4, height: 4)
                }
                AppLineIcon(kind: .arrowRight, size: 32)
            }
            .foregroundStyle(EditorTheme.accent)
            .position(x: 320, y: 176)
            Text("复制完成后，从「应用程序」打开 DogSC。")
                .font(.appUI(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(EditorTheme.bodyText)
                .position(x: 320, y: 289)
            EditorFadingHairline().frame(width: 560).position(x: 320, y: 325)
            HStack(alignment: .top, spacing: 10) {
                AppLineIcon(kind: .shield, size: 19)
                VStack(alignment: .leading, spacing: 6) {
                    Text("此版本尚未通过 Apple 公证。请先确认下载来源可信。")
                    Text("首次打开若被拦截，可前往「系统设置」→「隐私与安全性」点「仍要打开」。")
                }
                .font(.appUI(size: 12, weight: .medium))
            }
            .foregroundStyle(EditorTheme.secondaryText)
            .fixedSize()
            .position(x: 320, y: 366)

            if preview {
                if let app = NSImage(contentsOfFile: "Resources/AppIcon.icns") {
                    finderIcon(app, "DogSC", x: 188)
                }
                finderIcon(NSWorkspace.shared.icon(forFile: "/Applications"), "应用程序", x: 452)
            }
        }
        .frame(width: 640, height: 420)
        .environment(\.colorScheme, .light)
    }

    private func finderIcon(_ image: NSImage, _ title: String, x: CGFloat) -> some View {
        let copy = image.copy() as? NSImage ?? image
        copy.size = .init(width: 112, height: 112)
        return Image(nsImage: copy).resizable().interpolation(.high).frame(width: 112, height: 112)
            .overlay(alignment: .bottom) {
                Text(title).font(.appUI(size: 13)).foregroundStyle(.black).offset(y: 21)
            }
            .position(x: x, y: 176)
    }
}

@main @MainActor
private enum InstallerLayout {
    static func main() throws {
        let args = CommandLine.arguments
        guard let destination = args.dropFirst().first, destination.hasSuffix(".png") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let renderer = ImageRenderer(content: Installation(preview: args.contains("--preview")))
        renderer.scale = 2
        renderer.isOpaque = true
        guard let cg = renderer.cgImage, cg.width == 1280, cg.height == 840,
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: URL(fileURLWithPath: destination), options: .atomic)
    }
}
