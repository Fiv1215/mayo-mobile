import SwiftUI
import SceneKit
import simd
import ModelIO
import SceneKit.ModelIO

/// 三维视口的引擎层：负责装载模型、相机轨道/平移/缩放手势、棱线显示与标准视图。
final class ViewerEngine: ObservableObject {
    let scene = SCNScene()
    let contentRoot = SCNNode()
    let edgeRoot = SCNNode()
    let cameraNode = SCNNode()

    @Published private(set) var nodeNames: [String] = []
    /// 转换结果摘要，直接显示在视口里，参数是不是真生效一眼能看出来
    @Published private(set) var stats: String = ""
    @Published private(set) var loadError: String?
    /// 当前选中的实体下标（模型树里同步高亮）
    @Published private(set) var selectedIndex: Int?
    /// 被隐藏的实体下标（模型树与工具栏共用同一份状态）
    @Published private(set) var hiddenIndices: Set<Int> = []
    /// 边线总开关（用户在设置里关掉之后，线框模式仍要能临时把线拿出来）
    private var edgesEnabled = true
    private var wireframeOn = false

    /// CAD 里的选中色：橙，浅灰底上一眼能认出来
    static let selectionColor = UIColor(red: 1.0, green: 0.585, blue: 0.12, alpha: 1)
    private static let selectionGlow = UIColor(red: 0.34, green: 0.16, blue: 0.0, alpha: 1)
    private static let bodyColor = UIColor(white: 0.965, alpha: 1)

    // 相机用「轨道参数」维护，手势与预置视图都改这几个量，避免直接摆机位产生的别扭感
    /// 旋转轴固定为零件自身中心，平移只改相机侧向偏移，转起来不会甩出去
    private var pivot = SCNVector3Zero
    private var shift = SIMD3<Float>(repeating: 0)
    private var distance: Float = 240
    /// 相机朝向用四元数维护，纵轴可以一直翻，没有卡死的天花板
    private var orientation = simd_quatf(angle: 0, axis: [0, 1, 0])
    private var modelRadius: Float = 100
    private var viewSize = SIMD2<Float>(390, 844)

    /// 渲染视图（弱引用，避免 SceneKit 和引擎互相持有）
    weak var hostView: OrbitSCNView?
    private var didAutoFrame = false

    private var edgeNodes: [SCNNode] = []
    private var creaseEdges: SCNGeometry?
    /// 每个实体自己的棱线节点，和 contentRoot.childNodes 一一对应；
    /// 拆开之后「隐藏实体」才能把它的线一起藏掉。
    private var partEdgeNodes: [SCNNode?] = []
    private var partEdgePositions: [Float] = []
    private var parts: [MeshPart] = []
    /// 没有 B-rep 边线时（重件会跳过），现场按实体算棱角线要用到原网格
    private var sourceMesh: ConvertedMesh?
    private var hiddenParts: Set<Int> = []
    /// 用户手动给实体上的颜色（存 hex，方便和色板比对），没上过色的用默认浅灰
    private var partColors: [Int: UInt32] = [:]

    init() {
        scene.rootNode.addChildNode(contentRoot)
        scene.rootNode.addChildNode(edgeRoot)

        let camera = SCNCamera()
        camera.fieldOfView = 32
        camera.automaticallyAdjustsZRange = true
        camera.wantsHDR = false
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)

        // 布光固定挂在相机上：光永远来自「你看屏幕的方向」，转到哪都是同一套明暗
        func lamp(_ intensity: CGFloat, _ euler: SCNVector3, white: CGFloat = 1.0) -> SCNNode {
            let node = SCNNode()
            node.light = SCNLight()
            node.light?.type = .directional
            node.light?.color = UIColor(white: white, alpha: 1)
            node.light?.intensity = intensity
            node.light?.castsShadow = false       // 不要产品阴影，只要明暗
            node.eulerAngles = euler
            cameraNode.addChildNode(node)
            return node
        }

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.color = UIColor(white: 0.60, alpha: 1)
        ambient.light?.castsShadow = false
        scene.rootNode.addChildNode(ambient)

        // 正视补光（和视线同轴，保证正面永远不发黑）
        _ = lamp(300, SCNVector3(-Float.pi / 2, 0, 0))
        // 左上主光，负责形体
        _ = lamp(400, SCNVector3(-Float.pi / 2 - 0.55, 0.42, 0))
        // 右下弱补光，收掉一侧的死灰
        _ = lamp(180, SCNVector3(-Float.pi / 2 + 0.35, -0.55, 0), white: 0.96)
        // 下方托底光，朝下的面也有体积
        _ = lamp(110, SCNVector3(-Float.pi / 2 + 0.9, 0, 0), white: 0.92)

        scene.background.contents = Self.makeBackdrop()

        setView(yaw: 0.62, pitch: 0.42)
        updateCamera()
    }

    /// 浅灰渐变背景，和 UG 的默认视口一致：上方略亮、下方略沉，零件浮起来
    private static func makeBackdrop() -> UIImage {
        let size = CGSize(width: 4, height: 512)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let colors = [UIColor(white: 0.975, alpha: 1).cgColor,
                          UIColor(white: 0.905, alpha: 1).cgColor]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                      colors: colors as CFArray, locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(gradient,
                                             start: CGPoint(x: 0, y: 0),
                                             end: CGPoint(x: 0, y: size.height),
                                             options: [])
        }
    }

    // MARK: - 装载

    func load(url: URL, showEdges: Bool) {
        loadError = nil
        edgesEnabled = showEdges
        resetContent()
        do {
            let root = try Self.makeSceneRoot(url: url)
            for child in root.childNodes {
                child.removeFromParentNode()
                contentRoot.addChildNode(child)
            }
            contentRoot.childNodes.forEach(prepare(_:))
            if showEdges { rebuildEdges() }
            nodeNames = contentRoot.childNodes.map { $0.name ?? "实体" }
        stats = ""
            frameAll()
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// STEP 转换出来的三角网格直接喂给 SceneKit
    func load(mesh: ConvertedMesh, showEdges: Bool) {
        loadError = nil
        edgesEnabled = showEdges
        resetContent()
        partEdgePositions = mesh.edgePositions

        let parts = mesh.parts.isEmpty
            ? [MeshPart(name: "实体", vertexOffset: 0, vertexCount: mesh.positions.count / 3,
                        indexOffset: 0, indexCount: mesh.indices.count)]
            : mesh.parts
        self.parts = parts
        // 能按实体拆线就不建整条大几何，省一份和边线等大的显存
        let canSplit = parts.count > 1 && parts.contains { $0.edgeCount > 0 }
        creaseEdges = canSplit
            ? nil
            : (mesh.edgePositions.isEmpty ? MeshFactory.edges(from: mesh) : MeshFactory.lines(from: mesh.edgePositions))
        sourceMesh = (!canSplit && mesh.edgePositions.isEmpty) ? mesh : nil

        for part in parts {
            let node = SCNNode(geometry: MeshFactory.geometry(from: mesh, part: part))
            node.name = part.name
            contentRoot.addChildNode(node)
            prepare(node)
        }
        if showEdges { rebuildEdges() }
        nodeNames = parts.map { $0.name }
        let tris = NumberFormatter.localizedString(from: NSNumber(value: mesh.triangles), number: .decimal)
        let edges = NumberFormatter.localizedString(from: NSNumber(value: mesh.edgePositions.count / 6), number: .decimal)
        let edgeText = mesh.edgePositions.isEmpty ? "棱角线" : "\(edges) 段边线"
        stats = "\(tris) 三角面 · \(edgeText) · 弦高 \(String(format: "%.3f", mesh.tolerance))mm · 角度 \(String(format: "%.1f", mesh.angular * 180 / .pi))°"
        if !mesh.note.isEmpty { stats += " · " + mesh.note }

        // 旋转轴和取景都直接用零件自身的包围盒中心，不用等 SceneKit 算 boundingBox
        if let (newPivot, radius) = Self.boundsOf(positions: mesh.positions) {
            pivot = newPivot
            shift = .zero
            modelRadius = radius
            distance = fitDistance
            didAutoFrame = true
            updateCamera()
        } else {
            frameAll()
        }
    }

    /// 直接从顶点数据算包围盒中心与半径（世界坐标 = 顶点坐标，网格节点没有额外变换）
    private static func boundsOf(positions: [Float]) -> (SCNVector3, Float)? {
        guard positions.count >= 3 else { return nil }
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var i = 0
        while i + 2 < positions.count {
            let p = SIMD3<Float>(positions[i], positions[i + 1], positions[i + 2])
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
            i += 3
        }
        guard lo.x <= hi.x else { return nil }
        let center = (lo + hi) / 2
        let radius = max(simd_length(hi - lo) / 2, 0.001)
        return (SCNVector3(center.x, center.y, center.z), radius)
    }

    // MARK: - 选中

    /// 高亮某个实体；传 nil 取消选中
    func select(_ index: Int?) {
        guard index != selectedIndex else { return }
        selectedIndex = index
        repaintAll()
        requestRedraw()
        hostView?.setNeedsDisplay()
    }

    /// 给某个实体上色；传 nil 恢复默认浅灰
    func setColor(_ hex: UInt32?, at index: Int) {
        guard contentRoot.childNodes.indices.contains(index) else { return }
        if let hex {
            partColors[index] = hex
        } else {
            partColors.removeValue(forKey: index)
        }
        repaintAll()
        requestRedraw()
    }

    func color(at index: Int) -> UInt32? {
        partColors[index]
    }

    private func repaintAll() {
        for (i, node) in contentRoot.childNodes.enumerated() {
            paint(node, index: i, selected: i == selectedIndex)
            node.isHidden = hiddenParts.contains(i)
            node.opacity = wireframeOn ? (i == selectedIndex ? 0.34 : 0) : 1
        }
        applyEdgeVisibility()
    }

    private func paint(_ node: SCNNode, index: Int, selected: Bool) {
        let base = partColors[index].map { UIColor(hex: $0) } ?? Self.bodyColor
        node.enumerateHierarchy { n, _ in
            guard let geometry = n.geometry else { return }
            for material in geometry.materials {
                material.diffuse.contents = selected ? Self.selectionColor : base
                material.emission.contents = selected ? Self.selectionGlow : UIColor(white: 0, alpha: 1)
            }
        }
    }

    /// 命中检测用：把命中的节点反查成第几个实体
    func partIndex(for node: SCNNode) -> Int? {
        var current: SCNNode? = node
        while let candidate = current {
            if candidate.parent === contentRoot {
                return contentRoot.childNodes.firstIndex(where: { $0 === candidate })
            }
            current = candidate.parent
        }
        return nil
    }

    func report(_ message: String) {
        loadError = message
    }

    private func resetContent() {
        contentRoot.childNodes.forEach { $0.removeFromParentNode() }
        clearEdges()
        creaseEdges = nil
        partEdgePositions = []
        parts = []
        sourceMesh = nil
        hiddenParts = []
        hiddenIndices = []
        partColors = [:]
        selectedIndex = nil
    }

    private var hasLines: Bool { !partEdgePositions.isEmpty || creaseEdges != nil }

    private static func makeSceneRoot(url: URL) throws -> SCNNode {
        let ext = url.pathExtension.lowercased()
        if ["stl", "obj", "ply"].contains(ext) {
            let asset = MDLAsset(url: url)
            asset.loadTextures()
            let scene = SCNScene(mdlAsset: asset)
            let node = SCNNode()
            for child in scene.rootNode.childNodes {
                child.removeFromParentNode()
                node.addChildNode(child)
            }
            return node
        }
        let scene = try SCNScene(url: url, options: [.checkConsistency: true])
        let node = SCNNode()
        for child in scene.rootNode.childNodes {
            child.removeFromParentNode()
            node.addChildNode(child)
        }
        return node
    }

    private func prepare(_ node: SCNNode) {
        node.enumerateHierarchy { n, _ in
            guard let geometry = n.geometry else { return }
            for material in geometry.materials {
                material.lightingModel = .lambert
                material.specular.contents = UIColor(white: 0.02, alpha: 1)
                material.diffuse.contents = UIColor(white: 0.965, alpha: 1)
            }
        }
    }

    // MARK: - 棱线

    /// STEP 网格只在「真的有折角」的地方画线，不再把三角面全都描出来
    func rebuildEdges() {
        clearEdges()
        guard contentRoot.childNodes.contains(where: { $0.geometry != nil }) else { return }

        let lineMaterial = SCNMaterial()
        lineMaterial.lightingModel = .constant
        lineMaterial.diffuse.contents = UIColor(white: 0.17, alpha: 1)
        lineMaterial.writesToDepthBuffer = false      // 线不参与深度写入，避免互相叠粗
        lineMaterial.readsFromDepthBuffer = true      // 但被实体挡住的部分要隐藏
        lineMaterial.isDoubleSided = true
        lineMaterial.blendMode = .replace

        // 首选：每个实体一条独立的线，隐藏实体时线跟着一起消失
        if parts.count == contentRoot.childNodes.count, parts.contains(where: { $0.edgeCount > 1 }) {
            partEdgeNodes = Array(repeating: nil, count: parts.count)
            var built = 0
            for (index, part) in parts.enumerated() {
                let start = part.edgeOffset * 3
                let stop = min(start + part.edgeCount * 3, partEdgePositions.count)
                guard stop > start else { continue }
                let slice = Array(partEdgePositions[start..<stop])
                guard let node = Self.lineNode(positions: slice, material: lineMaterial) else { continue }
                node.name = "棱线 \(part.name)"
                node.renderingOrder = 50
                node.castsShadow = false
                edgeRoot.addChildNode(node)
                partEdgeNodes[index] = node
                built += 1
            }
            if built > 0 {
                applyEdgeVisibility()
                requestRedraw()
                return
            }
            partEdgeNodes.removeAll()
        }

        // 重件跳过了 B-rep 边线：按实体各自算一份棱角线，隐藏实体时才不会留下线
        if partEdgePositions.isEmpty, let mesh = sourceMesh,
           parts.count == contentRoot.childNodes.count, parts.count > 1 {
            partEdgeNodes = Array(repeating: nil, count: parts.count)
            var built = 0
            for (index, part) in parts.enumerated() {
                guard let geometry = MeshFactory.edges(from: mesh, part: part) else { continue }
                geometry.materials = [lineMaterial]
                let node = SCNNode(geometry: geometry)
                node.name = "棱线 \(part.name)"
                node.renderingOrder = 50
                node.castsShadow = false
                edgeRoot.addChildNode(node)
                partEdgeNodes[index] = node
                built += 1
            }
            if built > 0 {
                applyEdgeVisibility()
                requestRedraw()
                return
            }
            partEdgeNodes.removeAll()
        }

        if let geometry = creaseEdges {
            geometry.materials = [lineMaterial]

            let node = SCNNode(geometry: geometry)
            node.name = "棱线"
            node.renderingOrder = 50                  // 实体画完再画线，边界干净
            node.castsShadow = false
            edgeRoot.addChildNode(node)
            edgeNodes.append(node)
            applyEdgeVisibility()
            return
        }

        // 最后的兜底：没有 B-rep 边线（STL 之类）就把三角面按线段描一遍
        let triangleMaterial = SCNMaterial()
        triangleMaterial.fillMode = .lines
        triangleMaterial.lightingModel = .constant
        triangleMaterial.diffuse.contents = UIColor(white: 0.22, alpha: 1)
        triangleMaterial.writesToDepthBuffer = true

        var targets: [SCNNode] = []
        contentRoot.enumerateHierarchy { node, _ in
            if node.geometry != nil { targets.append(node) }
        }
        for node in targets {
            guard let geometry = (node.geometry?.copy() as? SCNGeometry) else { continue }
            geometry.materials = [triangleMaterial]
            let copy = SCNNode(geometry: geometry)
            copy.name = (node.name ?? "edge") + "-edge"
            copy.scale = SCNVector3(1.0004, 1.0004, 1.0004)
            node.addChildNode(copy)
            edgeNodes.append(copy)
        }
        requestRedraw()
    }

    /// 把一段成对的点坐标做成线段几何
    private static func lineNode(positions: [Float], material: SCNMaterial) -> SCNNode? {
        let count = positions.count / 3
        guard count >= 2 else { return nil }
        let data = positions.withUnsafeBufferPointer { Data(buffer: $0) }
        let source = SCNGeometrySource(
            data: data,
            semantic: .vertex,
            vectorCount: count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        var indices = [UInt32](repeating: 0, count: count)
        for i in 0..<count { indices[i] = UInt32(i) }
        let indexData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .line,
            primitiveCount: count / 2,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )
        let geometry = SCNGeometry(sources: [source], elements: [element])
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    func setWireframe(_ on: Bool) {
        wireframeOn = on
        if hasLines {
            // 有 B-rep 轮廓线：实体透明化，只显示零件边界，就是 NX 那种线框显示
            if on, edgeNodes.isEmpty, partEdgeNodes.isEmpty { rebuildEdges() }
            for (i, node) in contentRoot.childNodes.enumerated() {
                node.opacity = on ? (i == selectedIndex ? 0.34 : 0) : 1
            }
            applyEdgeVisibility()
        } else {
            // 没有轮廓线（STL 之类）：退回三角线框
            contentRoot.enumerateHierarchy { node, _ in
                guard let geometry = node.geometry, !(node.name ?? "").hasSuffix("-edge") else { return }
                geometry.materials.forEach { $0.fillMode = on ? .lines : .fill }
            }
            edgeNodes.forEach { $0.isHidden = on }
        }
        requestRedraw()
    }

    /// 关掉双面渲染：背面不画，装配体内部和挖空的地方能直接看进去
    func setBackfaceHidden(_ hidden: Bool) {
        contentRoot.enumerateHierarchy { node, _ in
            node.geometry?.materials.forEach { $0.isDoubleSided = !hidden }
        }
        requestRedraw()
    }

    /// 一键恢复所有被隐藏的实体
    func showAll() {
        guard !hiddenParts.isEmpty else { return }
        hiddenParts = []
        hiddenIndices = []
        repaintAll()
        requestRedraw()
    }

    func toggleHidden(_ index: Int) {
        setHidden(!hiddenParts.contains(index), at: index)
    }

    func setHidden(_ hidden: Bool, at index: Int) {
        guard index >= 0, index < contentRoot.childNodes.count else { return }
        if hidden { hiddenParts.insert(index) } else { hiddenParts.remove(index) }
        hiddenIndices = hiddenParts
        contentRoot.childNodes[index].isHidden = hidden
        if hidden, selectedIndex == index { select(nil) }
        applyEdgeVisibility()
        requestRedraw()
    }

    /// 棱线的显隐统一在这里判断：线跟着实体走，实体藏起来线也必须一起藏
    private func applyEdgeVisibility() {
        if !partEdgeNodes.isEmpty {
            for (i, node) in partEdgeNodes.enumerated() {
                node?.isHidden = hiddenParts.contains(i) || (wireframeOn ? false : !edgesEnabled)
            }
        }
        if !partEdgeNodes.isEmpty { return }
        edgeNodes.forEach { $0.isHidden = wireframeOn ? false : !edgesEnabled }
    }

    func clearEdges() {
        edgeNodes.forEach { $0.removeFromParentNode() }
        edgeNodes.removeAll()
        partEdgeNodes.removeAll()
    }

    // MARK: - 相机

    private var bounds: (center: SCNVector3, radius: Float) {
        var minV = SCNVector3(Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
        var maxV = SCNVector3(-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)

        contentRoot.enumerateHierarchy { node, _ in
            guard node.geometry != nil else { return }
            let (lo, hi) = node.boundingBox
            let corners = [
                SCNVector3(lo.x, lo.y, lo.z), SCNVector3(hi.x, lo.y, lo.z),
                SCNVector3(lo.x, hi.y, lo.z), SCNVector3(hi.x, hi.y, lo.z),
                SCNVector3(lo.x, lo.y, hi.z), SCNVector3(hi.x, lo.y, hi.z),
                SCNVector3(lo.x, hi.y, hi.z), SCNVector3(hi.x, hi.y, hi.z)
            ]
            for corner in corners {
                let world = node.convertPosition(corner, to: nil)
                minV = SCNVector3(min(minV.x, world.x), min(minV.y, world.y), min(minV.z, world.z))
                maxV = SCNVector3(max(maxV.x, world.x), max(maxV.y, world.y), max(maxV.z, world.z))
            }
        }

        guard minV.x <= maxV.x else { return (SCNVector3Zero, 100) }
        let center = SCNVector3((minV.x + maxV.x) / 2, (minV.y + maxV.y) / 2, (minV.z + maxV.z) / 2)
        let dx = maxV.x - minV.x, dy = maxV.y - minV.y, dz = maxV.z - minV.z
        return (center, max(1, sqrt(dx * dx + dy * dy + dz * dz) / 2))
    }

    private func updateCamera() {
        let offset = orientation.act(shift + SIMD3<Float>(0, 0, distance))
        cameraNode.simdPosition = SIMD3<Float>(pivot.x, pivot.y, pivot.z) + offset
        cameraNode.simdOrientation = orientation
        requestRedraw()
    }

    /// SceneKit 在静止（isPlaying=false）时不会自己重画，必须显式要一帧
    func requestRedraw() {
        hostView?.setNeedsDisplay()
    }

    /// 相机做过渡动画时临时打开连续渲染，动画结束立刻关掉，既不卡也不费电
    func pulseRendering(_ seconds: Double = 0.36) {
        guard let hostView else { return }
        hostView.isPlaying = true
        hostView.setNeedsDisplay()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak hostView] in
            hostView?.isPlaying = false
             hostView?.setNeedsDisplay()
        }
    }

    /// 带过渡的相机切换，和苹果自家 App 的视角切换一样是滑过去的
    private func animateCamera(_ body: () -> Void, duration: Double = 0.34) {
        SCNTransaction.begin()
        SCNTransaction.animationDuration = duration
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        body()
        SCNTransaction.commit()
        pulseRendering(duration + 0.1)
    }

    private func setView(yaw: Float, pitch: Float) {
        orientation = simd_quatf(angle: yaw, axis: [0, 1, 0])
            * simd_quatf(angle: -pitch, axis: [1, 0, 0])
    }

    private var fitDistance: Float {
        let fovY = Float(cameraNode.camera?.fieldOfView ?? 32) * .pi / 180
        let aspect = max(viewSize.x, 1) / max(viewSize.y, 1)
        let fovX = 2 * atanf(tanf(fovY / 2) * aspect)
        let fov = min(fovY, fovX)          // 竖屏时横向视野更窄，按它算才不会左右切边
        return modelRadius / sinf(fov / 2) * 1.16
    }

    func updateViewportSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        let next = SIMD2<Float>(Float(size.width), Float(size.height))
        guard next != viewSize else { return }
        viewSize = next
        if didAutoFrame {
            distance = fitDistance
            updateCamera()
        }
    }

    func frameAll() {
        animateCamera {
            let (newCenter, radius) = bounds
            pivot = newCenter
            shift = .zero
            modelRadius = radius
            distance = fitDistance
            didAutoFrame = true
            updateCamera()
        }
    }

    // MARK: 手势

    /// 单指拖 = 绕模型转
    func orbit(dx: Float, dy: Float) {
        // 完全跟手：两个方向都绕「相机自己的屏幕轴」转，不挂世界坐标的竖直轴，
        // 所以翻到任何角度之后，横滑仍然是横着转、竖滑仍然是竖着翻，没有死角也不用限位。
        guard viewSize.y > 1 else { return }
        let k = 2 * Float.pi / (viewSize.y * 1.45)   // 滑满约 1.45 屏 = 转一圈

        let yawQ = simd_quatf(angle: -dx * k, axis: [0, 1, 0])   // 绕屏幕竖轴：右滑 → 零件往右转
        let pitchQ = simd_quatf(angle: -dy * k, axis: [1, 0, 0]) // 绕屏幕横轴：下滑 → 往上看顶面
        orientation = simd_normalize(orientation * pitchQ * yawQ)
        updateCamera()
    }

    /// 双指拖 = 平移模型（相机跟着走，和桌面 CAD 的平移手感一致）
    func pan(dx: Float, dy: Float, viewHeight: Float) {
        guard viewHeight > 1 else { return }
        let halfFov = Float(cameraNode.camera?.fieldOfView ?? 32) * .pi / 360
        let worldPerPoint = 2 * distance * tanf(halfFov) / viewHeight

        shift.x += (-dx) * worldPerPoint
        shift.y += dy * worldPerPoint
        updateCamera()
    }

    /// 双指捏合 = 推拉镜头
    func zoom(scale: Float) {
        guard scale > 0 else { return }
        let lower = max(modelRadius * 0.03, 0.01)
        let upper = modelRadius * 60
        distance = min(max(distance / scale, lower), upper)
        updateCamera()
    }

    private static func normalize(_ v: SCNVector3) -> SCNVector3 {
        let length = max(sqrt(v.x * v.x + v.y * v.y + v.z * v.z), 1e-6)
        return SCNVector3(v.x / length, v.y / length, v.z / length)
    }

    enum StandardView { case iso, front, back, left, right, top, bottom }

    func apply(_ view: StandardView) {
        animateCamera {
            switch view {
            case .iso:    setView(yaw: 0.62, pitch: 0.42)
            case .front:  setView(yaw: 0, pitch: 0)
            case .back:   setView(yaw: .pi, pitch: 0)
            case .left:   setView(yaw: -.pi / 2, pitch: 0)
            case .right:  setView(yaw: .pi / 2, pitch: 0)
            case .top:    setView(yaw: 0, pitch: 1.45)
            case .bottom: setView(yaw: 0, pitch: -1.45)
            }
            distance = fitDistance
            updateCamera()
        }
    }
}

// MARK: - 手势：单指旋转、双指平移、捏合缩放、双击复位

final class OrbitSCNView: SCNView {
    weak var engine: ViewerEngine?
    /// 渲染分辨率倍数（1.3 / 1.5 就是超采样，配合 4× MSAA 达到更高观感）
    var supersample: CGFloat = 1.0 {
        didSet { if supersample != oldValue { applyScale() } }
    }

    private func applyScale() {
        let desired = UIScreen.main.scale * supersample
        if abs(layer.contentsScale - desired) > 0.001 { layer.contentsScale = desired }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyScale()
    }

    override init(frame: CGRect, options: [String: Any]? = nil) {
        super.init(frame: frame, options: options)
        setUpGestures()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUpGestures()
    }

    private func setUpGestures() {
        isUserInteractionEnabled = true

        let orbitGesture = UIPanGestureRecognizer(target: self, action: #selector(handleOrbit(_:)))
        orbitGesture.minimumNumberOfTouches = 1
        orbitGesture.maximumNumberOfTouches = 1
        orbitGesture.delegate = self
        addGestureRecognizer(orbitGesture)

        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.minimumNumberOfTouches = 2
        panGesture.maximumNumberOfTouches = 2
        panGesture.delegate = self
        addGestureRecognizer(panGesture)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        addGestureRecognizer(doubleTap)

        // 单击 = 选实体。这里故意不去等双击判定：require(toFail:) 会让高亮晚
        // 三百多毫秒才出来，手感就是“点了没反应”。双击照样能复位视角。
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = self
        addGestureRecognizer(singleTap)
    }

    @objc private func handleOrbit(_ gesture: UIPanGestureRecognizer) {
        guard let engine else { return }
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        engine.orbit(dx: Float(delta.x), dy: Float(delta.y))
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let engine else { return }
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        engine.pan(dx: Float(delta.x), dy: Float(delta.y), viewHeight: Float(bounds.height))
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let engine else { return }
        engine.zoom(scale: Float(gesture.scale))
        gesture.scale = 1
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        engine?.frameAll()
    }

    /// 点空白处取消选中，点到实体就选中它
    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard let engine else { return }
        let point = gesture.location(in: self)
        let hits = hitTest(point, options: [
            .searchMode: SCNHitTestSearchMode.all.rawValue,
            .ignoreHiddenNodes: true,
            .backFaceCulling: false
        ])
        for hit in hits {
            if let index = engine.partIndex(for: hit.node) {
                engine.select(index)
                Haptics.tap()
                return
            }
        }
        engine.select(nil)
    }
}

extension OrbitSCNView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true   // 双指平移与捏合要能同时生效
    }
}

// MARK: - SwiftUI 桥接

struct SceneViewport: UIViewRepresentable {
    /// SceneKit 只有 2×/4× MSAA，更高的档位用「4× MSAA + 超采样」叠出来
    static func antialiasing(for level: Int) -> SCNAntialiasingMode {
        level >= 4 ? .multisampling4X : .none
    }

    static func supersample(for level: Int) -> CGFloat {
        switch level {
        case 16: return 1.5
        case 8: return 1.3
        default: return 1.0
        }
    }

    @EnvironmentObject private var settings: AppSettings
    let engine: ViewerEngine

    func makeUIView(context: Context) -> OrbitSCNView {
        let view = OrbitSCNView(frame: .zero)
        view.engine = engine
        view.scene = engine.scene
        view.pointOfView = engine.cameraNode
        view.backgroundColor = UIColor(white: 0.94, alpha: 1)
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = Self.antialiasing(for: settings.aaLevel)
        view.supersample = Self.supersample(for: settings.aaLevel)
        view.preferredFramesPerSecond = settings.adaptiveRefresh ? UIScreen.main.maximumFramesPerSecond : 60
        view.rendersContinuously = false
        view.isPlaying = false
        engine.hostView = view
        return view
    }

    func updateUIView(_ view: OrbitSCNView, context: Context) {
        view.engine = engine
        engine.updateViewportSize(view.bounds.size)
        view.antialiasingMode = Self.antialiasing(for: settings.aaLevel)
        view.supersample = Self.supersample(for: settings.aaLevel)
        view.preferredFramesPerSecond = settings.adaptiveRefresh ? UIScreen.main.maximumFramesPerSecond : 60
        view.pointOfView = engine.cameraNode
        engine.hostView = view
    }
}
