import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var library: ModelLibrary

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker(selection: $settings.aaLevel) {
                        Text("关闭").tag(0)
                        Text("4×").tag(4)
                        Text("8×").tag(8)
                        Text("16×").tag(16)
                    } label: {
                        Label("抗锯齿", systemImage: "sparkles")
                    }
                    Toggle(isOn: $settings.hideBackFaces) {
                        Label("隐藏背面", systemImage: "square.on.square.dashed")
                    }
                    Toggle(isOn: $settings.showEdges) {
                        Label("显示边线", systemImage: "scribble")
                    }
                    Toggle(isOn: $settings.showGrid) {
                        Label("显示坐标轴", systemImage: "move.3d")
                    }
                    Toggle(isOn: $settings.adaptiveRefresh) {
                        Label("自适应屏幕刷新率", systemImage: "speedometer")
                    }
                } header: {
                    Text("显示")
                } footer: {
                    Text("自适应刷新率会跟随屏幕上限（ProMotion 最高 120Hz），静止时停止重绘以省电。隐藏背面后只能看到朝向你的面，适合看装配体内部和腔体。")
                }

                Section("库") {
                    HStack {
                        Label("模型数量", systemImage: "cube")
                        Spacer()
                        Text("\(library.items.count)")
                            .foregroundStyle(Theme.tertiary)
                    }
                    Button {
                        library.reload()
                    } label: {
                        Label("刷新列表", systemImage: "arrow.clockwise")
                    }
                }

                Section {
                    HStack {
                        Label("版本", systemImage: "info.circle")
                        Spacer()
                        Text("1.5 (30)")
                            .foregroundStyle(Theme.tertiary)
                    }
                    HStack {
                        Label("渲染", systemImage: "cpu")
                        Spacer()
                        Text("SceneKit · Metal")
                            .foregroundStyle(Theme.tertiary)
                    }
                } header: {
                    Text("关于")
                } footer: {
                    Text("Mayo 移动版，支持 STL / OBJ / USDZ / DAE。STEP 建议先在桌面端导出为 STL 或 USDZ 再导入。")
                }
            }
            .navigationTitle("设置")
        }
    }
}
