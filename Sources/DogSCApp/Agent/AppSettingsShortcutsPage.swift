import SwiftUI

struct AppSettingsShortcutsPage: View {
    var body: some View {
        SettingsPageHeader(title: "快捷键", lead: "编辑器里最常用的操作")
        EditorShortcutReference()
    }
}
