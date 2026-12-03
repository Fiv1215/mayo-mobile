import Foundation
import WebKit
import SceneKit
import UIKit

// MARK: - 数据

struct ConvertedMesh {
    let positions: [Float]
    let indices: [UInt32]
    let faces: Int
    let triangles: Int
    let milliseconds: Int
}

enum StepMeshError: LocalizedError {
    case unreadable
    case timeout
    case engine(String)

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "没法读取这个文件，可能已被移动或损坏。"
        case .timeout:
            return "转换超时，模型可能过于复杂。"
        case let .engine(message):
            return message
        }
    }
}

// MARK: - 把 Web 目录映射成 mayo-asset:// 资源，绕开 file:// 下 WASM 取不到的问题

final class MayoAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "mayo-asset"

    private func fileURL(for path: String) -> URL? {
        var name = path
        if name.hasPrefix("/") { name.removeFirst() }
        if name.isEmpty { name = "step.html" }

        if let direct = Bundle.main.resourceURL?.appendingPathComponent("Web").appendingPathComponent(name),
           FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }

        let nsName = name as NSString
        let ext = nsName.pathExtension
        let leaf = (nsName.deletingPathExtension as NSString).lastPathComponent
        let folder = (nsName.deletingPathExtension as NSString).deletingLastPathComponent

        if !folder.isEmpty,
           let nested = Bundle.main.url(forResource: leaf, withExtension: ext, subdirectory: "Web/" + folder) {
            return nested
        }
        return Bundle.main.url(forResource: leaf, withExtension: ext, subdirectory: "Web")
            ?? Bundle.main.url(forResource: leaf, withExtension: ext)
    }

    private func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": return "text/html"
        case "js": return "text/javascript"
        case "wasm": return "application/wasm"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let requestURL = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(StepMeshError.unreadable)
            return
        }
        guard let fileURL = fileURL(for: requestURL.path), let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(StepMeshError.unreadable)
            return
        }

        let headers = [
            "Content-Type": mimeType(for: requestURL.path),
            "Content-Length": String(data.count),
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "max-age=86400"
        ]
        if let response = HTTPURLResponse(url: requestURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(response)
        }
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

// MARK: - 转换器：WKWebView + OpenCASCADE(WASM)

final class StepMesher: NSObject, ObservableObject {
    @Published private(set) var status: String = ""
    @Published private(set) var isWorking: Bool = false

    /// 三角化精度，单位跟模型一致（一般 mm）。数值越小越细，0.3 对机械件够用。
    var tolerance: Double = 0.3

    private var webView: WKWebView?
    private var pageReady = false
    private var pageContinuation: CheckedContinuation<Void, Error>?

    private struct BeginMeta: Decodable {
        let ok: Bool
        let vertices: Int?
        let triangles: Int?
        let faces: Int?
        let tolerance: Double?
        let milliseconds: Int?
        let positionsLength: Int?
        let indicesLength: Int?
        let error: String?
        let stage: String?
    }

    @MainActor
    func convert(url: URL) async throws -> ConvertedMesh {
        if let cached = MeshCache.load(for: url) { return cached }

        isWorking = true
        defer { isWorking = false }

        status = "读取 STEP 文件…"
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { throw StepMeshError.unreadable }

        let view = try await readyWebView()

        status = "解析几何…"
        let beginRaw = try await call(view, body: "return await window.mayoBegin(input, tol);",
                                      arguments: ["input": data.base64EncodedString(), "tol": tolerance])
        guard let beginText = beginRaw as? String, let beginData = beginText.data(using: .utf8),
              let meta = try? JSONDecoder().decode(BeginMeta.self, from: beginData) else {
            let detail = await diagnose(view)
            throw StepMeshError.engine("转换没有返回结果。" + detail)
        }
        guard meta.ok else {
            var message = meta.error ?? "转换失败"
            if let stage = meta.stage, !stage.isEmpty { message = "（\(stage)）" + message }
            throw StepMeshError.engine(message)
        }

        let positionChars = meta.positionsLength ?? 0
        let indexChars = meta.indicesLength ?? 0
        guard positionChars > 0, indexChars > 0 else {
            throw StepMeshError.engine("网格为空（\(meta.faces ?? 0) 个面）。")
        }

        status = "传输网格…"
        let posB64 = try await pull(view, which: "p", total: positionChars)
        let idxB64 = try await pull(view, which: "i", total: indexChars)

        _ = try? await call(view, body: "return window.mayoEnd();", arguments: [:])

        guard let positionData = Data(base64Encoded: posB64), let indexData = Data(base64Encoded: idxB64) else {
            throw StepMeshError.engine("网格数据校验失败。")
        }

        var positions = [Float](repeating: 0, count: positionData.count / 4)
        _ = positions.withUnsafeMutableBytes { positionData.copyBytes(to: $0) }
        var indices = [UInt32](repeating: 0, count: indexData.count / 4)
        _ = indices.withUnsafeMutableBytes { indexData.copyBytes(to: $0) }

        guard positions.count >= 9, indices.count >= 3 else {
            throw StepMeshError.engine("网格为空（\(meta.faces ?? 0) 个面）。")
        }

        let mesh = ConvertedMesh(
            positions: positions,
            indices: indices,
            faces: meta.faces ?? 0,
            triangles: indices.count / 3,
            milliseconds: meta.milliseconds ?? 0
        )
        MeshCache.save(mesh, for: url)
        status = ""
        return mesh
    }

    /// 必须用带 completionHandler 的重载：直接 `try await view.callAsyncJavaScript(...)`
    /// 在这里会落到返回 Void 的那个重载上，JS 的返回值永远拿不到。
    @MainActor
    private func call(_ view: WKWebView, body: String, arguments: [String: Any]) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            view.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                continuation.resume(with: result)
            }
        }
    }

    /// 一次几十 MB 的字符串过桥不稳定，按 256KB 分片取回来再拼
    @MainActor
    private func pull(_ view: WKWebView, which: String, total: Int) async throws -> String {
        let chunkSize = 262_144
        var buffer = ""
        buffer.reserveCapacity(total)

        var offset = 0
        while offset < total {
            let piece = try await call(
                view,
                body: "return window.mayoChunk(which, start, length);",
                arguments: ["which": which, "start": offset, "length": chunkSize]
            )
            guard let text = piece as? String, !text.isEmpty else {
                throw StepMeshError.engine("网格传输中断（\(offset)/\(total)）。")
            }
            buffer += text
            offset += text.count
        }
        return buffer
    }

    @MainActor
    private func diagnose(_ view: WKWebView) async -> String {
        guard let raw = try? await call(view, body: "return window.mayoDiagnose();", arguments: [:]),
              let text = raw as? String else { return "" }
        return " 内核状态：\(text)"
    }

    // MARK: WebView 生命周期

    @MainActor
    private func readyWebView() async throws -> WKWebView {
        if let view = webView, pageReady { return view }

        let view = webView ?? makeWebView()
        webView = view
        attach(view)

        pageReady = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pageContinuation = continuation
            view.load(URLRequest(url: URL(string: "\(MayoAssetSchemeHandler.scheme)://local/step.html")!))
        }
        return view
    }

    @MainActor
    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(MayoAssetSchemeHandler(), forURLScheme: MayoAssetSchemeHandler.scheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.suppressesIncrementalRendering = true

        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.isUserInteractionEnabled = false
        return view
    }

    /// 挂在窗口里（小到看不见），保证 WebContent 进程正常调度
    @MainActor
    private func attach(_ view: WKWebView) {
        guard view.superview == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return }
        view.frame = CGRect(x: -6, y: -6, width: 3, height: 3)
        view.alpha = 0.02
        window.addSubview(view)
    }

    private static func floats(fromBase64 text: String) -> [Float] {
        guard let data = Data(base64Encoded: text) else { return [] }
        var out = [Float](repeating: 0, count: data.count / 4)
        _ = out.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return out
    }

    private static func uints(fromBase64 text: String) -> [UInt32] {
        guard let data = Data(base64Encoded: text) else { return [] }
        var out = [UInt32](repeating: 0, count: data.count / 4)
        _ = out.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return out
    }
}

extension StepMesher: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.pageReady = true
            self.pageContinuation?.resume()
            self.pageContinuation = nil
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.pageContinuation?.resume(throwing: StepMeshError.engine("内核页面加载失败：\(error.localizedDescription)"))
            self.pageContinuation = nil
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.pageContinuation?.resume(throwing: StepMeshError.engine("内核资源缺失：\(error.localizedDescription)"))
            self.pageContinuation = nil
        }
    }
}

// MARK: - 三角网格缓存：转一次，之后秒开

enum MeshCache {
    private static let magic = Array("MAYOMESH".utf8)

    static func cacheURL(for model: URL) -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("." + model.deletingPathExtension().lastPathComponent + ".mayomesh")
    }

    static func load(for model: URL) -> ConvertedMesh? {
        guard let data = try? Data(contentsOf: cacheURL(for: model)), data.count > 24 else { return nil }
        guard Array(data.prefix(8)) == magic else { return nil }

        var fields = [UInt32](repeating: 0, count: 4)
        _ = fields.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 8..<24) }
        let faces = Int(fields[0]), triangles = Int(fields[1])
        let vertexCount = Int(fields[2]), indexCount = Int(fields[3])
        guard vertexCount > 0, indexCount > 0 else { return nil }

        let expected = 24 + vertexCount * 12 + indexCount * 4
        guard data.count == expected else { return nil }

        var positions = [Float](repeating: 0, count: vertexCount * 3)
        var indices = [UInt32](repeating: 0, count: indexCount)
        _ = positions.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 24..<(24 + vertexCount * 12)) }
        _ = indices.withUnsafeMutableBytes { data.copyBytes(to: $0, from: (24 + vertexCount * 12)..<expected) }

        return ConvertedMesh(positions: positions, indices: indices, faces: faces, triangles: triangles, milliseconds: 0)
    }

    static func save(_ mesh: ConvertedMesh, for model: URL) {
        var data = Data(magic)
        let fields = [UInt32(mesh.faces), UInt32(mesh.triangles), UInt32(mesh.positions.count / 3), UInt32(mesh.indices.count)]
        data.append(fields.withUnsafeBufferPointer { Data(buffer: $0) })
        data.append(mesh.positions.withUnsafeBufferPointer { Data(buffer: $0) })
        data.append(mesh.indices.withUnsafeBufferPointer { Data(buffer: $0) })
        try? data.write(to: cacheURL(for: model), options: .atomic)
    }

    static func remove(for model: URL) {
        try? FileManager.default.removeItem(at: cacheURL(for: model))
    }
}

// MARK: - 网格 → SceneKit 几何

enum MeshFactory {
    static func geometry(from mesh: ConvertedMesh) -> SCNGeometry {
        let count = mesh.positions.count / 3
        let normals = smoothNormals(positions: mesh.positions, indices: mesh.indices, vertexCount: count)

        let positionData = mesh.positions.withUnsafeBufferPointer { Data(buffer: $0) }
        let normalData = normals.withUnsafeBufferPointer { Data(buffer: $0) }
        let indexData = mesh.indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let positionSource = SCNGeometrySource(
            data: positionData,
            semantic: .vertex,
            vectorCount: count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let normalSource = SCNGeometrySource(
            data: normalData,
            semantic: .normal,
            vectorCount: count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: mesh.indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [positionSource, normalSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.diffuse.contents = UIColor(white: 0.82, alpha: 1)
        material.metalness.contents = 0.05
        material.roughness.contents = 0.5
        material.isDoubleSided = true
        geometry.materials = [material]
        return geometry
    }

    /// 面积加权的顶点法线，PBR 下才不会看到三角面棱。
    private static func smoothNormals(positions: [Float], indices: [UInt32], vertexCount: Int) -> [Float] {
        var normals = [Float](repeating: 0, count: vertexCount * 3)
        var i = 0
        while i + 2 < indices.count {
            let ia = Int(indices[i]), ib = Int(indices[i + 1]), ic = Int(indices[i + 2])
            i += 3
            guard ia < vertexCount, ib < vertexCount, ic < vertexCount else { continue }
            let a = ia * 3, b = ib * 3, c = ic * 3

            let ux = positions[b] - positions[a]
            let uy = positions[b + 1] - positions[a + 1]
            let uz = positions[b + 2] - positions[a + 2]
            let vx = positions[c] - positions[a]
            let vy = positions[c + 1] - positions[a + 1]
            let vz = positions[c + 2] - positions[a + 2]

            let nx = uy * vz - uz * vy
            let ny = uz * vx - ux * vz
            let nz = ux * vy - uy * vx

            normals[a] += nx; normals[a + 1] += ny; normals[a + 2] += nz
            normals[b] += nx; normals[b + 1] += ny; normals[b + 2] += nz
            normals[c] += nx; normals[c + 1] += ny; normals[c + 2] += nz
        }

        var k = 0
        while k < normals.count {
            let x = normals[k], y = normals[k + 1], z = normals[k + 2]
            let length = (x * x + y * y + z * z).squareRoot()
            if length > 0.000_001 {
                normals[k] = x / length
                normals[k + 1] = y / length
                normals[k + 2] = z / length
            } else {
                normals[k] = 0; normals[k + 1] = 0; normals[k + 2] = 1
            }
            k += 3
        }
        return normals
    }
}
