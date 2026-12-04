import SwiftUI
import SceneKit

struct ViewerScreen: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    let item: ModelItem

    @StateObject private var engine = ViewerEngine()
    @StateObject private var mesher = StepMesher()
    @State private var showTree = false
    @State private var showColors = false
    @State private var showWireframe = false
    @State private var isLoaded = false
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
                if let index = engine.selectedIndex,
                   index < engine.nodeNames.count {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Theme.selection)
                            .frame(width: 6, height: 6)
                        Text(engine.nodeNames[index])
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.label)
                        Button {
                            engine.select(nil)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Theme.tertiary)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .padding(.vertical, 5)
                    .glass(radius: 999, strength: 0.85)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
                if !engine.stats.isEmpty {
                    Text(engine.stats)
                        .font(Theme.body(10))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .glass(radius: 999, strength: 0.5)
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
        .sheet(isPresented: $showColors) {
            PartColorSheet(
                index: engine.selectedIndex,
                name: engine.selectedIndex.flatMap { $0 < engine.nodeNames.count ? engine.nodeNames[$0] : nil },
                current: engine.selectedIndex.flatMap { engine.color(at: $0) },
                onPick: { hex in
                    guard let index = engine.selectedIndex else { return }
                    engine.setColor(hex, at: index)
                },
                onClose: { showColors = false }
            )
            .presentationDetents([.height(268)])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(22)
        }
        .sheet(isPresented: $showTree) {
            ModelTreeSheet(
                names: engine.nodeNames.isEmpty ? [item.name] : engine.nodeNames,
                hidden: engine.hiddenIndices,
                selected: engine.selectedIndex,
                onSelect: { index in
                    if engine.hiddenIndices.contains(index) { engine.setHidden(false, at: index) }
                    engine.select(index)
                },
                onToggleHidden: { index in engine.toggleHidden(index) }
            )
            .presentationDetents([.height(220), .medium])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(22)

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
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .glass(radius: 999, strength: 0.85)
            }

            Spacer(minLength: 0)

            CircleIconButton(systemName: "paintpalette") {
                showColors = true
            }
            .opacity(engine.selectedIndex == nil ? 0.5 : 1)
        }
    }

    // MARK: - 底部：视图与显示开关

    private var bottomBar: some View {
        HStack(spacing: 2) {
            ToolGlyph(systemName: "arrow.up.left.and.arrow.down.right", active: false) {
                engine.frameAll()
            }

            // 三个视图键合成一个下拉：七种标准视图都在这儿
            ViewMenuButton { view in engine.apply(view) }

            ToolGlyph(
                systemName: "eye.slash",
                active: !engine.hiddenIndices.isEmpty,
                onDoubleTap: { engine.showAll() }
            ) {
                guard let index = engine.selectedIndex else { return }
                engine.setHidden(true, at: index)
            }
            .opacity(engine.selectedIndex == nil && engine.hiddenIndices.isEmpty ? 0.4 : 1)

            ToolGlyph(systemName: "cube.transparent", active: showWireframe) {
                showWireframe.toggle()
                engine.setWireframe(showWireframe)
            }
            ToolGlyph(systemName: "list.bullet.indent", active: showTree) {
                showTree = true
            }
        }
        .padding(6)
        .glass(radius: 999)
    }
}

private struct CircleIconButton: View {
    let systemName: String
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Theme.label)
            .frame(width: 44, height: 44)
            .glass(radius: 22)
            .contentShape(Circle())
            .scaleEffect(pressed ? 0.92 : 1)
            .animation(.spring(response: 0.18, dampingFraction: 0.72), value: pressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressed else { return }
                        pressed = true
                        Haptics.tap()
                        action()
                    }
                    .onEnded { _ in pressed = false }
            )
    }
}

private struct ViewMenuButton: View {
    let onPick: (ViewerEngine.StandardView) -> Void

    private static let items: [(String, ViewerEngine.StandardView)] = [
        ("等轴测", .iso),
        ("前视", .front),
        ("后视", .back),
        ("左视", .left),
        ("右视", .right),
        ("俯视", .top),
        ("仰视", .bottom)
    ]

    var body: some View {
        Menu {
            ForEach(Array(Self.items.enumerated()), id: \.offset) { _, item in
                Button {
                    Haptics.tap()
                    onPick(item.1)
                } label: {
                    Label(item.0, systemImage: "cube")
                }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "cube")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(Theme.label.opacity(0.66))
                Image(systemName: "chevron.down")
                    .font(.system(size: 6.5, weight: .bold))
                    .foregroundStyle(Theme.tertiary)
                    .offset(x: 4, y: 2)
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
    }
}

private struct ToolGlyph: View {
    let systemName: String
    let active: Bool
    /// 连点两下（0.45s 内）触发，用来做「全部显示」这类快捷动作
    var onDoubleTap: (() -> Void)? = nil
    let action: () -> Void
    @State private var pressed = false
    @State private var lastFire = Date.distantPast

    var body: some View {
        ZStack {
            if active {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Theme.accent.opacity(0.13))
            }
            Image(systemName: systemName)
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(active ? Theme.accent : Theme.label.opacity(0.66))
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .scaleEffect(pressed ? 0.92 : 1)
        .animation(.spring(response: 0.18, dampingFraction: 0.72), value: pressed)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressed else { return }
                    pressed = true
                    Haptics.tap()
                    let now = Date()
                    if let onDoubleTap, now.timeIntervalSince(lastFire) < 0.45 {
                        lastFire = .distantPast
                        onDoubleTap()
                    } else {
                        lastFire = now
                        action()             // 手指一落下就执行，不等抬手，不再有“点了没反应”的错觉
                    }
                }
                .onEnded { _ in pressed = false }
        )
    }
}

private struct ModelTreeSheet: View {
    let names: [String]
    let hidden: Set<Int>
    let selected: Int?
    let onSelect: (Int) -> Void
    let onToggleHidden: (Int) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                    HStack(spacing: 12) {
                        Image(systemName: selected == index ? "cube.fill" : "cube")
                            .font(.system(size: 14, weight: .light))
                            .foregroundStyle(selected == index ? Theme.selection : Theme.tertiary)
                            .frame(width: 20)

                        Text(name)
                            .font(selected == index ? Theme.title(15) : Theme.body(15))
                            .foregroundStyle(hidden.contains(index) ? Theme.tertiary : (selected == index ? Theme.selection : Theme.label))
                            .lineLimit(1)

                        Spacer()

                        Button {
                            onToggleHidden(index)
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
                    .background {
                        if selected == index {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Theme.selection.opacity(0.10))
                                .padding(.horizontal, 12)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onSelect(index)
                        Haptics.tap()
                    }

                    if index < names.count - 1 {
                        Hairline().padding(.leading, 52)
                    }
                }
            }
            .padding(.top, 10)
        }
        .glass(radius: 22)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}

// MARK: - 实体配色

private struct PartColorSheet: View {
    let index: Int?
    let name: String?
    let current: UInt32?
    let onPick: (UInt32?) -> Void
    let onClose: () -> Void

    /// 默认浅灰 + 一组在浅色背景上都压得住的高饱和色
    private static let palette: [(String, UInt32)] = [
        ("默认", 0xF6F6F8),
        ("橙", 0xFF951F),
        ("蓝", 0x0A84FF),
        ("青", 0x30B0C7),
        ("绿", 0x34C759),
        ("黄", 0xFFD60A),
        ("红", 0xFF453A),
        ("紫", 0xAF52DE),
        ("粉", 0xFF6482),
        ("石墨", 0x8E8E93)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(name.map { "给「\($0)」上色" } ?? "实体配色")
                    .font(Theme.title(16))
                    .foregroundStyle(Theme.label)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.tertiary)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Theme.grouped))
                }
                .buttonStyle(.plain)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 5), spacing: 16) {
                ForEach(Array(Self.palette.enumerated()), id: \.offset) { _, item in
                    swatch(item.0, item.1)
                }
            }

            Text(index == nil ? "先在模型上点选一个实体" : "颜色会一直保留，切换线框和选中都不影响")
                .font(Theme.body(11))
                .foregroundStyle(Theme.tertiary)
        }
        .padding(.horizontal, 22)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .glass(radius: 22)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func swatch(_ label: String, _ hex: UInt32) -> some View {
        let picked = (hex == 0xF6F6F8) ? (current == nil) : (current == hex)
        return Button {
            onPick(hex == 0xF6F6F8 ? nil : hex)
            Haptics.tap()
        } label: {
            ZStack {
                Circle()
                    .fill(Color(hex: hex))
                    .frame(width: 44, height: 44)
                    .overlay(
                        Circle().stroke(Color.black.opacity(hex == 0xF6F6F8 ? 0.10 : 0.06), lineWidth: 1)
                    )
                    .overlay(
                        Circle()
                            .stroke(Theme.label.opacity(picked ? 0.85 : 0), lineWidth: 2)
                            .padding(-3)
                    )
                if picked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(hex == 0xF6F6F8 || hex == 0xFFD60A ? Theme.label : .white)
                }
            }
            .frame(height: 50)
            .accessibilityLabel(label)
        }
        .buttonStyle(.plain)
        .disabled(index == nil)
    }
}
