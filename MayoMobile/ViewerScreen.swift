import SwiftUI
import SceneKit

struct ViewerScreen: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    let item: ModelItem

    @StateObject private var engine = ViewerEngine()
    @StateObject private var mesher = StepMesher()
    @State private var showTree = false
    @State private var showWireframe = false
    @State private var isLoaded = false
    @State private var hidden: Set<Int> = []
    @State private var errorText: String?

    var body: some View {
        ZStack(alignment: .top) {
            Color.white.ignoresSafeArea()

            if isLoaded {
                SceneViewport(engine: engine)
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(Theme.secondary)
                    if !mesher.status.isEmpty {
                        Text(mesher.status)
                            .font(Theme.body(13))
                            .foregroundStyle(Theme.tertiary)
                    }
                }
            }

            topBar
                .padding(.horizontal, 14)
                .padding(.top, 4)

            VStack(spacing: 6) {
                Spacer()
                if !engine.stats.isEmpty {
                    Text(engine.stats)
                        .font(Theme.body(10))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule(style: .continuous).fill(.ultraThinMaterial)
                        )
                }
                bottomBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            if item.needsConversion {
                do {
                    let mesh = try await mesher.convert(url: item.url)
                    engine.load(mesh: mesh, showEdges: settings.showEdges && !showWireframe)
                } catch {
                    engine.report(error.localizedDescription)
                    errorText = error.localizedDescription
                }
            } else {
                engine.load(url: item.url, showEdges: settings.showEdges && !showWireframe)
            }
            engine.setBackfaceHidden(settings.hideBackFaces)
            isLoaded = true
        }
        .onChange(of: settings.hideBackFaces) { _, newValue in
            engine.setBackfaceHidden(newValue)
        }
        .alert("无法打开", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .sheet(isPresented: $showTree) {
            ModelTreeSheet(
                names: engine.nodeNames.isEmpty ? [item.name] : engine.nodeNames,
                hidden: $hidden
            )
            .presentationDetents([.height(220), .medium])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(22)
            .onChange(of: hidden) { _, newValue in
                for index in 0..<engine.nodeNames.count {
                    engine.setHidden(newValue.contains(index), at: index)
                }
            }
        }
    }

    // MARK: - 顶部：返回 / 文件名胶囊 / 关闭

    private var topBar: some View {
        HStack(spacing: 10) {
            CircleIconButton(systemName: "chevron.left") { dismiss() }

            Menu {
                Label(item.name, systemImage: "doc")
                Divider()
                Button {
                    showTree = true
                } label: {
                    Label("模型树", systemImage: "list.bullet.indent")
                }
                Button {
                    engine.frameAll()
                } label: {
                    Label("适应窗口", systemImage: "arrow.up.left.and.arrow.down.right")
                }
            } label: {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.label)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                )
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - 底部：视图与显示开关

    private var bottomBar: some View {
        HStack(spacing: 2) {
            ToolGlyph(systemName: "arrow.up.left.and.arrow.down.right", active: false) {
                engine.frameAll()
            }
            ToolGlyph(systemName: "cube", active: false) { engine.apply(.iso) }
            ToolGlyph(systemName: "rectangle", active: false) { engine.apply(.front) }
            ToolGlyph(systemName: "square", active: false) { engine.apply(.top) }
            ToolGlyph(systemName: "grid", active: showWireframe) {
                showWireframe.toggle()
                engine.setWireframe(showWireframe)
            }
            ToolGlyph(systemName: "list.bullet.indent", active: showTree) {
                showTree = true
            }
        }
        .padding(5)
        .background(
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.06), radius: 14, x: 0, y: 4)
    }
}

private struct CircleIconButton: View {
    let systemName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.label)
                .frame(width: 38, height: 38)
                .background(Circle().fill(.ultraThinMaterial))
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }
}

private struct ToolGlyph: View {
    let systemName: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(active ? Color.white : Theme.label)
                .frame(width: 44, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(active ? Theme.accent : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct ModelTreeSheet: View {
    let names: [String]
    @Binding var hidden: Set<Int>

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                    HStack(spacing: 12) {
                        Image(systemName: "cube")
                            .font(.system(size: 14, weight: .light))
                            .foregroundStyle(Theme.tertiary)
                            .frame(width: 20)

                        Text(name)
                            .font(Theme.body(15))
                            .foregroundStyle(hidden.contains(index) ? Theme.tertiary : Theme.label)
                            .lineLimit(1)

                        Spacer()

                        Button {
                            if hidden.contains(index) { hidden.remove(index) } else { hidden.insert(index) }
                        } label: {
                            Image(systemName: hidden.contains(index) ? "eye.slash" : "eye")
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(Theme.tertiary)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Theme.grouped))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)

                    if index < names.count - 1 {
                        Hairline().padding(.leading, 52)
                    }
                }
            }
            .padding(.top, 10)
        }
        .background(Color.white)
    }
}
