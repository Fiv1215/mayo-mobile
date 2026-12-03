import SwiftUI

@main
struct MayoMobileApp: App {
    @StateObject private var settings = AppSettings()
    @StateObject private var library = ModelLibrary()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(library)
                .preferredColorScheme(.light)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    enum Tab: Hashable { case models, settings }

    @EnvironmentObject private var library: ModelLibrary
    @State private var tab: Tab = .models

    var body: some View {
        TabView(selection: $tab) {
            LibraryScreen()
                .tabItem { Label("模型", systemImage: "cube") }
                .tag(Tab.models)

            SettingsScreen()
                .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
                .tag(Tab.settings)
        }
        .onAppear { library.reload() }
        .onOpenURL { url in
            // 微信 / 文件 App 的「用其他应用打开」会走到这里
            if library.importFile(url) != nil {
                tab = .models
            }
        }
    }
}
