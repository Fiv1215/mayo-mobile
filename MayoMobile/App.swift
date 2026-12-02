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
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var library: ModelLibrary

    var body: some View {
        TabView {
            LibraryScreen()
                .tabItem { Label("模型", systemImage: "cube") }

            SettingsScreen()
                .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
        }
        .onAppear { library.reload() }
    }
}
