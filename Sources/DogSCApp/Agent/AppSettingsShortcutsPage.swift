import SwiftUI

struct AppSettingsShortcutsPage: View {
    var body: some View {
        SettingsPageLead(text: "编辑器里最常用的操作")
            .padding(.bottom, 12)
        EditorShortcutReference()
    }
}
