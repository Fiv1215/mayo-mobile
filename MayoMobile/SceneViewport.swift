import SwiftUI
import SceneKit
import ModelIO
import SceneKit.ModelIO

/// 三维视口的引擎层：负责装载 STL / OBJ / USDZ / DAE、生成网格地面与描边、以及标准视图切换。
final class ViewerEngine: ObservableObject {
    let scene = SCNScene()
    let contentRoot = SCNNode()
    let cameraNode = SCNNode()

    @Published private(set) var nodeNames: [String] = []
    @Published private(set) var loadError: String?

    private var edgeNodes: [SCNNode] = []

    init() {
        scene.rootNode.addChildNode(contentRoot)

        let camera = SCNCamera()
        camera.fieldOfView = 32
        camera.automaticallyAdjustsZRange = true
        camera.wantsHDR = false
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0, 220)
        scene.rootNode.addChildNode(cameraNode)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.color = UIColor(white: 0.62, alpha: 1)
        scene.rootNode.addChildNode(ambient)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.color = UIColor(white: 1.0, alpha: 1)
        key.light?.intensity = 780
        key.eulerAngles = SCNVector3(-Float.pi / 3.2, Float.pi / 4, 0)
        scene.rootNode.addChildNode(key)

        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .directional
        fill.light?.color = UIColor(white: 0.85, alpha: 1)
        fill.light?.intensity = 320
        fill.eulerAngles = SCNVector3(-Float.pi / 5, -Float.pi * 0.75, 0)
        scene.rootNode.addChildNode(fill)

        scene.background.contents = UIColor.white
    }

    // MARK: - 装载

    func load(url: URL, showEdges: Bool) {
        loadError = nil
        contentRoot.childNodes.forEach { $0.removeFromParentNode() }
        edgeNodes.removeAll()

        do {
            let root = try Self.makeSceneRoot(url: url)
            for child in root.childNodes {
                child.removeFromParentNode()
                contentRoot.addChildNode(child)
            }
            contentRoot.childNodes.forEach(prepare(_:))
            if showEdges { rebuildEdges() }
            nodeNames = contentRoot.childNodes.map { $0.name ?? "实体" }
            frameAll()
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// STEP 转换出来的三角网格直接喂给 SceneKit
    func load(mesh: ConvertedMesh, showEdges: Bool) {
        loadError = nil
        contentRoot.childNodes.forEach { $0.removeFromParentNode() }
        edgeNodes.removeAll()

        let node = SCNNode(geometry: MeshFactory.geometry(from: mesh))
        node.name = "实体"
        contentRoot.addChildNode(node)
        prepare(node)
        if showEdges { rebuildEdges() }
        nodeNames = ["实体"]
        frameAll()
    }

    func report(_ message: String) {
        loadError = message
    }

    private static func makeSceneRoot(url: URL) throws -> SCNNode {
        let ext = url.pathExtension.lowercased()
        if ["stl", "obj", "ply"].contains(ext) {
            // STL/OBJ 走 ModelIO，SceneKit 原生不支持这两种格式的直接读取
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
                material.lightingModel = .physicallyBased
                material.metalness.contents = 0.05
                material.roughness.contents = 0.55
                if material.diffuse.contents == nil {
                    material.diffuse.contents = UIColor(white: 0.80, alpha: 1)
                }
            }
        }
    }

    // MARK: - 描边：几何副本 + 线框材质，得到干净的黑色细边

    func rebuildEdges() {
        edgeNodes.forEach { $0.removeFromParentNode() }
        edgeNodes.removeAll()

        let lineMaterial = SCNMaterial()
        lineMaterial.fillMode = .lines
        lineMaterial.lightingModel = .constant
        lineMaterial.diffuse.contents = UIColor(white: 0.22, alpha: 1)
        lineMaterial.writesToDepthBuffer = true

        var targets: [SCNNode] = []
        contentRoot.enumerateHierarchy { node, _ in
            if node.geometry != nil { targets.append(node) }
        }
        for node in targets {
            guard let geometry = (node.geometry?.copy() as? SCNGeometry) else { continue }
            geometry.materials = [lineMaterial]
            let copy = SCNNode(geometry: geometry)
            copy.name = (node.name ?? "edge") + "-edge"
            copy.scale = SCNVector3(1.0004, 1.0004, 1.0004) // 轻微外扩，避免和实体 z-fighting
            node.addChildNode(copy)
            edgeNodes.append(copy)
        }
    }

    /// 线框：直接把实体材质切成 .lines，比叠一层几何体更省内存
    func setWireframe(_ on: Bool) {
        contentRoot.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry, !(node.name ?? "").hasSuffix("-edge") else { return }
            geometry.materials.forEach { $0.fillMode = on ? .lines : .fill }
        }
        if on { clearEdges() } else { rebuildEdges() }
    }

    func setHidden(_ hidden: Bool, at index: Int) {
        guard index >= 0, index < contentRoot.childNodes.count else { return }
        contentRoot.childNodes[index].isHidden = hidden
    }

    func clearEdges() {
        edgeNodes.forEach { $0.removeFromParentNode() }
        edgeNodes.removeAll()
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

    func frameAll() {
        let (center, radius) = bounds
        let distance = radius / tanf(.pi / 12) * 1.06
        cameraNode.position = SCNVector3(center.x, center.y, center.z + distance)
        cameraNode.look(at: center, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
    }

    enum StandardView { case iso, front, top, side }

    func apply(_ view: StandardView) {
        let (center, radius) = bounds
        let d = radius / tanf(.pi / 12) * 1.06
        switch view {
        case .iso:    cameraNode.position = SCNVector3(center.x + d * 0.62, center.y + d * 0.55, center.z + d * 0.78)
        case .front:  cameraNode.position = SCNVector3(center.x, center.y, center.z + d)
        case .top:    cameraNode.position = SCNVector3(center.x, center.y + d, center.z + 0.001)
        case .side:   cameraNode.position = SCNVector3(center.x + d, center.y, center.z + 0.001)
        }
        cameraNode.look(at: center, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
    }
}

// MARK: - SwiftUI 桥接

struct SceneViewport: UIViewRepresentable {
    @EnvironmentObject private var settings: AppSettings
    let engine: ViewerEngine

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = engine.scene
        view.pointOfView = engine.cameraNode
        view.backgroundColor = .white
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = settings.antialias4x ? .multisampling4X : .none
        view.preferredFramesPerSecond = settings.adaptiveRefresh ? UIScreen.main.maximumFramesPerSecond : 60
        view.rendersContinuously = false
        view.isPlaying = false
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        view.defaultCameraController.maximumVerticalAngle = 88
        view.defaultCameraController.minimumVerticalAngle = -88
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        view.antialiasingMode = settings.antialias4x ? .multisampling4X : .none
        view.preferredFramesPerSecond = settings.adaptiveRefresh ? UIScreen.main.maximumFramesPerSecond : 60
        view.pointOfView = engine.cameraNode
    }
}
