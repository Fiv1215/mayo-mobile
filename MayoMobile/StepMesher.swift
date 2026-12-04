import Foundation
import WebKit
import Compression
import SceneKit
import UIKit

// MARK: - 数据

struct ConvertedMesh {
    let positions: [Float]
    let indices: [UInt32]
    let faces: Int
    let triangles: Int
    let milliseconds: Int
    /// B-rep 面边界折线，成对的顶点坐标（x,y,z, x,y,z…），用来画 CAD 那种棱线
    var edgePositions: [Float] = []
    /// 内核按「面内光顺、面间硬棱」算好的法线，一一对应 positions
    var normals: [Float] = []
    /// 装配体拆出来的每个实体，各自对应一段顶点/索引
    var parts: [MeshPart] = []
    /// 实际生效的弦高（mm）与角度公差（rad），用来在视口里核对
    var tolerance: Double = 0
    var angular: Double = 0
    /// 有实体没解析出来时的提示（正常为空）
    var note: String = ""
}

struct MeshPart {
    var name: String
    var vertexOffset: Int
    var vertexCount: Int
    var indexOffset: Int
    var indexCount: Int
    /// 这个实体的棱线在整份边线缓冲里的起点（点数）与长度（点数，两点一段）
    var edgeOffset: Int = 0
    var edgeCount: Int = 0
}

struct PartMetadata: Codable {
    var name: String
    var vStart: Int
    var vCount: Int
    var iStart: Int
    var iCount: Int
    var eStart: Int
    var eCount: Int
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

final class MayoStatusBridge: NSObject, WKScriptMessageHandler {
    weak var owner: StepMesher?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let text = message.body as? String else { return }
        let parts = text.split(separator: "|")
        guard parts.count >= 3 else { return }
        let done = Int(parts[1]) ?? 0
        let total = Int(parts[2]) ?? 0
        Task { @MainActor [weak owner] in
            owner?.applyProgress(stage: String(parts[0]), done: done, total: total)
        }
    }
}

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

        // /localfile?p=<本地绝对路径>：把用户选的 STEP 原样交给页面，
        // 不再 base64 编码、也不再一块块过桥，打开速度直接回到「读盘」的速度
        if requestURL.path == "/localfile",
           let comps = URLComponents(url: requestURL, resolvingAgainstBaseURL: false),
           let raw = comps.queryItems?.first(where: { $0.name == "p" })?.value,
           let localURL = URL(string: raw), localURL.isFileURL,
           let data = try? Data(contentsOf: localURL, options: .mappedIfSafe) {
            let headers = [
                "Content-Type": "application/octet-stream",
                "Content-Length": String(data.count),
                "Access-Control-Allow-Origin": "*",
                "Cache-Control": "no-store"
            ]
            if let response = HTTPURLResponse(url: requestURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
                urlSchemeTask.didReceive(response)
            }
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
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
    private var statusBridge: MayoStatusBridge?
    var webViewProcessDied = false
    /// 当前阶段的中文标签，配合秒表显示「读取 STEP · 12s」
    private var progressLabel = "解析中"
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
        let edgesLength: Int?
        let edgeVertices: Int?
        let normalsLength: Int?
        let angular: Double?
        let parts: [PartMetadata]?
        let error: String?
        let stage: String?
        let skipped: Int?
        let skippedReason: String?
    }

    @MainActor
    func convert(url: URL) async throws -> ConvertedMesh {
        if let cached = MeshCache.load(for: url) { return cached }

        isWorking = true
        defer { isWorking = false }

        status = "读取 STEP 文件…"
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { throw StepMeshError.unreadable }

        let view = try await readyWebView()

        // 60MB 级的件在手机上要解析一两分钟，状态栏必须走秒，否则看着就是卡死了
        let started = Date()
        let ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.isWorking else { return }
                let seconds = Int(Date().timeIntervalSince(started))
                if seconds >= 2 { self.status = "\(self.progressLabel) · \(seconds)s" }
            }
        }
        defer { ticker.cancel() }

        // 先确认脚本真的加载了，否则后面的调用会报一句看不懂的 WKWebView 错误
        let probe = try? await call(view, body: "return String(typeof window.mayoBegin);", arguments: [:], stage: "探测脚本")
        if let kind = probe as? String, kind != "function" {
            let detail = await diagnose(view)
            throw StepMeshError.engine("转换脚本没有加载（mayoBegin=\(kind)）。" + detail)
        }

        do {
            return try await run(view: view, data: data, mode: "normal", url: url)
        } catch {
            // 新管线的边线/高精度细分在某些文件上可能撑不住，退回兼容模式至少把模型画出来
            status = "转用兼容模式重新解析…"
            await clearStoredMesh()
            do {
                return try await run(view: view, data: data, mode: "safe", url: url)
            } catch {
                let detail = webViewProcessDied
                    ? " 几何内核进程被系统回收（内存不足），已自动复位，请再打开一次。"
                    : await diagnose(view)
                throw StepMeshError.engine(error.localizedDescription + detail)
            }
        }
    }

    @MainActor
    func applyProgress(stage: String, done: Int, total: Int) {
        switch stage {
        case "mesh":   progressLabel = total > 0 ? "解析曲面 \(done)/\(total)" : "解析曲面"
        case "transfer": progressLabel = "准备数据"
        case "read":   progressLabel = "读取 STEP"
        case "write":  progressLabel = "装载内核"
        case "boot":   progressLabel = "启动几何内核"
        case "encode": progressLabel = "打包网格"
        default:       return
        }
        status = progressLabel
    }

    @MainActor
    private func run(view: WKWebView, data: Data, mode: String, url: URL) async throws -> ConvertedMesh {
        status = mode == "safe" ? "兼容模式解析…" : "解析几何…"

        // 大 STEP 直接 base64 过桥会吃掉几十 MB 内存（60MB 的件就是 84MB 字符串），
        // 这里先用 deflate 压一遍，通常能小 5～8 倍，桥接和内存都轻松很多。
        var beginText: String?

        if let packed = Self.deflate(data), packed.count > 2048, packed.count < data.count {
            status = "压缩传输…\(packed.count / 1_048_576)MB（原始 \(data.count / 1_048_576)MB）"
            do {
                try await uploadPacked(view, base64: packed.base64EncodedString())
                let raw = try await call(
                    view,
                    body: """
                    try {
                        var r = await window.mayoBeginPacked(tol, mode);
                        return (r === undefined || r === null) ? "NULLRESULT" : String(r);
                    } catch (e) {
                        return "JSERR " + ((e && e.message) ? e.message : String(e));
                    }
                    """,
                    arguments: ["tol": tolerance, "mode": mode],
                    stage: "开始解析（压缩）"
                )
                if let text = raw as? String, !text.hasPrefix("JSERR"), !text.hasPrefix("NULLRESULT") {
                    beginText = text
                }
            } catch {
                beginText = nil
            }
        }

        if beginText == nil {
            status = "传输文件…"
            try await upload(view, base64: data.base64EncodedString())
            let raw = try await call(
                view,
                body: """
                try {
                    var r = await window.mayoBeginBuffer(tol, mode);
                    return (r === undefined || r === null) ? "NULLRESULT" : String(r);
                } catch (e) {
                    return "JSERR " + ((e && e.message) ? e.message : String(e));
                }
                """,
                arguments: ["tol": tolerance, "mode": mode],
                stage: "开始解析"
            )
            beginText = raw as? String
        }

        guard let beginText, !beginText.isEmpty else {
            let detail = await diagnose(view)
            throw StepMeshError.engine("转换没有返回结果。" + detail)
        }
        guard !beginText.hasPrefix("JSERR") else {
            throw StepMeshError.engine(String(beginText.prefix(300)))
        }
        guard let beginData = beginText.data(using: .utf8),
              let meta = try? JSONDecoder().decode(BeginMeta.self, from: beginData) else {
            let detail = await diagnose(view)
            throw StepMeshError.engine("转换结果无法解析：" + String(beginText.prefix(200)) + detail)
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
        let edgeChars = meta.edgesLength ?? 0
        let edgeB64 = edgeChars > 0 ? try await pull(view, which: "e", total: edgeChars) : ""
        let normalChars = meta.normalsLength ?? 0
        let normalB64 = normalChars > 0 ? try await pull(view, which: "n", total: normalChars) : ""

        _ = try? await call(view, body: "return window.mayoEnd();", arguments: [:], stage: "收尾")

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

        var edges = [Float]()
        if let edgeData = Data(base64Encoded: edgeB64), !edgeData.isEmpty {
            edges = [Float](repeating: 0, count: edgeData.count / 4)
            _ = edges.withUnsafeMutableBytes { edgeData.copyBytes(to: $0) }
        }

        var normals = [Float]()
        if let normalData = Data(base64Encoded: normalB64), !normalData.isEmpty {
            normals = [Float](repeating: 0, count: normalData.count / 4)
            _ = normals.withUnsafeMutableBytes { normalData.copyBytes(to: $0) }
        }

        let mesh = ConvertedMesh(
            positions: positions,
            indices: indices,
            faces: meta.faces ?? 0,
            triangles: indices.count / 3,
            milliseconds: meta.milliseconds ?? 0,
            edgePositions: edges,
            normals: normals,
            parts: (meta.parts ?? []).map {
                MeshPart(name: $0.name, vertexOffset: $0.vStart, vertexCount: $0.vCount,
                         indexOffset: $0.iStart, indexCount: $0.iCount,
                         edgeOffset: $0.eStart, edgeCount: $0.eCount)
            },
            tolerance: meta.tolerance ?? 0,
            angular: meta.angular ?? 0,
            note: {
                let skipped = meta.skipped ?? 0
                guard skipped > 0 else { return "" }
                return "其中 \(skipped) 个实体超出手机端算力，已略过"
            }()
        )
        MeshCache.save(mesh, for: url)
        status = ""
        return mesh
    }

    @MainActor
    private func clearStoredMesh() async {
        guard let view = webView else { return }
        _ = try? await call(view, body: "return window.mayoEnd();", arguments: [:], stage: "收尾")
    }

    /// 必须用带 completionHandler 的重载：直接 `try await view.callAsyncJavaScript(...)`
    /// 在这里会落到返回 Void 的那个重载上，JS 的返回值永远拿不到。
    @MainActor
    private func call(_ view: WKWebView, body: String, arguments: [String: Any], stage: String = "") async throws -> Any {
        do {
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any, Error>) in
                view.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                    continuation.resume(with: result)
                }
            }
        } catch {
            let whereText = stage.isEmpty ? "" : "（\(stage)）"
            throw StepMeshError.engine("桥接异常\(whereText)：\(error.localizedDescription)")
        }
    }

    /// base64 分块推进页面（256KB 全是 4 的倍数，拼回去仍是合法 base64）
    @MainActor
    private func upload(_ view: WKWebView, base64: String) async throws {
        guard let bytes = base64.data(using: .utf8) else {
            throw StepMeshError.engine("文件编码失败。")
        }
        let chunkSize = 262_144
        let total = bytes.count
        var offset = 0
        _ = try? await call(view, body: "window.mayoBuf = ''; return 'ok';", arguments: [:])
        while offset < total {
            let end = min(offset + chunkSize, total)
            let piece = String(decoding: bytes[offset..<end], as: UTF8.self)
            let result = try await call(
                view,
                body: "return window.mayoPush(chunk);",
                arguments: ["chunk": piece],
                stage: "上传 \(offset / chunkSize + 1)/\(max(1, (total + chunkSize - 1) / chunkSize))"
            )
            guard let text = result as? String, text == "ok" else {
                throw StepMeshError.engine("文件传输中断（\(offset)/\(total)）。")
            }
            offset = end
        }
    }

    /// 压缩后的分片上传
    @MainActor
    private func uploadPacked(_ view: WKWebView, base64: String) async throws {
        guard let bytes = base64.data(using: .utf8) else { throw StepMeshError.engine("压缩数据编码失败。") }
        let chunkSize = 262_144
        let total = bytes.count
        var offset = 0
        _ = try? await call(view, body: "window.mayoPackedParts = []; return 'ok';", arguments: [:])
        while offset < total {
            let end = min(offset + chunkSize, total)
            let piece = String(decoding: bytes[offset..<end], as: UTF8.self)
            let result = try await call(
                view,
                body: "return window.mayoPushPacked(chunk);",
                arguments: ["chunk": piece],
                stage: "压缩上传 \(offset / chunkSize + 1)/\(max(1, (total + chunkSize - 1) / chunkSize))"
            )
            guard let text = result as? String, text == "ok" else {
                throw StepMeshError.engine("压缩数据上传中断（\(offset)/\(total)）。")
            }
            offset = end
        }
    }

    /// zlib(deflate) 压缩；失败就返回 nil，让上层走原始通道
    static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count > 1_048_576 else { return nil }
        let capacity = data.count + 8192
        var output = Data(count: capacity)
        let written: Int = output.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return data.withUnsafeBytes { src in
                guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstBase, capacity, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0, written < data.count else { return nil }
        output.removeSubrange(written..<output.count)
        return output
    }

    /// 一次几十 MB 的字符串过桥不稳定，按小片取回来再拼。
    /// 单片太大时 WebKit 会直接抛 JS 异常，所以这里带「失败就减半重试」的自适应分片。
    @MainActor
    private func pull(_ view: WKWebView, which: String, total: Int) async throws -> String {
        var chunk = 262_144
        var parts: [String] = []

        var offset = 0
        while offset < total {
            let length = min(chunk, total - offset)
            do {
                let piece = try await call(
                    view,
                    body: """
                    try {
                        var c = window.mayoChunk(which, start, length);
                        return (c === undefined || c === null) ? "" : String(c);
                    } catch (e) {
                        return "";
                    }
                    """,
                    arguments: ["which": which, "start": offset, "length": length],
                    stage: "回传 \(which) \(offset)/\(total)"
                )
                guard let text = piece as? String, !text.isEmpty else {
                    throw StepMeshError.engine("网格传输中断（\(offset)/\(total)）。")
                }
                parts.append(text)
                offset += text.count
            } catch {
                if chunk > 32_768 {
                    chunk /= 2          // 桥接撑不住就换更小的片，不整体失败
                    continue
                }
                throw StepMeshError.engine("网格传输中断（\(offset)/\(total)）：\(error.localizedDescription)")
            }
        }
        return parts.joined()
    }

    @MainActor
    private func diagnose(_ view: WKWebView) async -> String {
        guard let raw = try? await call(view, body: "return String(window.mayoDiagnose());", arguments: [:]),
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
        let statusBridge = MayoStatusBridge()
        statusBridge.owner = self
        configuration.userContentController.add(statusBridge, name: "mayoStatus")
        self.statusBridge = statusBridge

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

    /// 页面（含 63MB 的几何内核）被系统回收：大装配内存吃紧时会发生，
    /// 这时候所有桥接调用都会失败，必须给出明确原因并让下次能重新加载
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.pageReady = false
            self.webView = nil
            self.webViewProcessDied = true
            self.status = "内核被系统回收"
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
    /// 精度参数一变就换 magic，旧缓存整体作废，不会出现「改了参数还是旧网格」
    private static let magic = Array("MAYOMSG9".utf8)

    private struct Info: Codable {
        var tolerance: Double
        var angular: Double
    }

    static func cacheURL(for model: URL) -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("." + model.deletingPathExtension().lastPathComponent + ".mayomesh")
    }

    static func load(for model: URL) -> ConvertedMesh? {
        guard let data = try? Data(contentsOf: cacheURL(for: model)), data.count > 40 else { return nil }
        guard Array(data.prefix(8)) == magic else { return nil }

        var fields = [UInt32](repeating: 0, count: 8)
        _ = fields.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 8..<40) }
        let faces = Int(fields[0]), triangles = Int(fields[1])
        let vertexCount = Int(fields[2]), indexCount = Int(fields[3])
        let edgeVertexCount = Int(fields[4]), normalVertexCount = Int(fields[5])
        let partsLength = Int(fields[6]), infoLength = Int(fields[7])
        guard vertexCount > 0, indexCount > 0 else { return nil }

        let partsStart = 40
        let partsEnd = partsStart + partsLength
        let infoEnd = partsEnd + infoLength
        let positionEnd = infoEnd + vertexCount * 12
        let indexEnd = positionEnd + indexCount * 4
        let normalEnd = indexEnd + normalVertexCount * 12
        let expected = normalEnd + edgeVertexCount * 12
        guard data.count == expected else { return nil }

        var parts: [MeshPart] = []
        if partsLength > 0 {
            let json = data.subdata(in: partsStart..<partsEnd)
            let meta = (try? JSONDecoder().decode([PartMetadata].self, from: json)) ?? []
            parts = meta.map {
                MeshPart(name: $0.name, vertexOffset: $0.vStart, vertexCount: $0.vCount,
                         indexOffset: $0.iStart, indexCount: $0.iCount,
                         edgeOffset: $0.eStart, edgeCount: $0.eCount)
            }
        }

        let info = (try? JSONDecoder().decode(Info.self, from: data.subdata(in: partsEnd..<infoEnd)))

        var positions = [Float](repeating: 0, count: vertexCount * 3)
        var indices = [UInt32](repeating: 0, count: indexCount)
        _ = positions.withUnsafeMutableBytes { data.copyBytes(to: $0, from: infoEnd..<positionEnd) }
        _ = indices.withUnsafeMutableBytes { data.copyBytes(to: $0, from: positionEnd..<indexEnd) }

        var normals = [Float]()
        if normalVertexCount > 0 {
            normals = [Float](repeating: 0, count: normalVertexCount * 3)
            _ = normals.withUnsafeMutableBytes { data.copyBytes(to: $0, from: indexEnd..<normalEnd) }
        }

        var edges = [Float]()
        if edgeVertexCount > 0 {
            edges = [Float](repeating: 0, count: edgeVertexCount * 3)
            _ = edges.withUnsafeMutableBytes { data.copyBytes(to: $0, from: normalEnd..<expected) }
        }

        return ConvertedMesh(positions: positions, indices: indices, faces: faces,
                             triangles: triangles, milliseconds: 0,
                             edgePositions: edges, normals: normals,
                             parts: parts, tolerance: info?.tolerance ?? 0, angular: info?.angular ?? 0)
    }

    static func save(_ mesh: ConvertedMesh, for model: URL) {
        let partMeta = mesh.parts.map {
            PartMetadata(name: $0.name, vStart: $0.vertexOffset, vCount: $0.vertexCount,
                         iStart: $0.indexOffset, iCount: $0.indexCount,
                         eStart: $0.edgeOffset, eCount: $0.edgeCount)
        }
        let partsJSON = (try? JSONEncoder().encode(partMeta)) ?? Data()
        let infoJSON = (try? JSONEncoder().encode(Info(tolerance: mesh.tolerance, angular: mesh.angular))) ?? Data()

        var data = Data(magic)
        let fields = [UInt32(mesh.faces), UInt32(mesh.triangles), UInt32(mesh.positions.count / 3),
                      UInt32(mesh.indices.count), UInt32(mesh.edgePositions.count / 3),
                      UInt32(mesh.normals.count / 3), UInt32(partsJSON.count), UInt32(infoJSON.count)]
        data.append(fields.withUnsafeBufferPointer { Data(buffer: $0) })
        data.append(partsJSON)
        data.append(infoJSON)
        data.append(mesh.positions.withUnsafeBufferPointer { Data(buffer: $0) })
        data.append(mesh.indices.withUnsafeBufferPointer { Data(buffer: $0) })
        data.append(mesh.normals.withUnsafeBufferPointer { Data(buffer: $0) })
        data.append(mesh.edgePositions.withUnsafeBufferPointer { Data(buffer: $0) })
        try? data.write(to: cacheURL(for: model), options: .atomic)
    }

    static func remove(for model: URL) {
        try? FileManager.default.removeItem(at: cacheURL(for: model))
    }
}

// MARK: - 网格 → SceneKit 几何

enum MeshFactory {
    static func geometry(from mesh: ConvertedMesh) -> SCNGeometry {
        geometry(from: mesh, part: nil)
    }

    /// 装配体里每个实体各建一份几何，共用同一份缓冲，只取自己那段
    static func geometry(from mesh: ConvertedMesh, part: MeshPart?) -> SCNGeometry {
        let vertexOffset = part?.vertexOffset ?? 0
        let vertexCount = part?.vertexCount ?? (mesh.positions.count / 3)
        let indexOffset = part?.indexOffset ?? 0
        let indexCount = part?.indexCount ?? mesh.indices.count

        let positionStart = vertexOffset * 3
        let positionStop = min(positionStart + vertexCount * 3, mesh.positions.count)
        let positions = Array(mesh.positions[positionStart..<positionStop])
        let realCount = positions.count / 3

        var indices = [UInt32](repeating: 0, count: indexCount)
        for k in 0..<indexCount {
            let value = mesh.indices[indexOffset + k]
            indices[k] = value >= UInt32(vertexOffset) ? value - UInt32(vertexOffset) : value
        }

        // 内核已经按面算好法线：面内光顺、面间硬棱，杜绝自己融合出的「烂面」
        var normals: [Float]
        if mesh.normals.count == mesh.positions.count {
            normals = Array(mesh.normals[positionStart..<positionStop])
        } else {
            normals = smoothNormals(positions: positions, indices: indices, vertexCount: realCount)
        }

        let positionData = positions.withUnsafeBufferPointer { Data(buffer: $0) }
        let normalData = normals.withUnsafeBufferPointer { Data(buffer: $0) }
        let indexData = indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let positionSource = SCNGeometrySource(
            data: positionData,
            semantic: .vertex,
            vectorCount: realCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let normalSource = SCNGeometrySource(
            data: normalData,
            semantic: .normal,
            vectorCount: realCount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [positionSource, normalSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .lambert
        material.diffuse.contents = UIColor(white: 0.965, alpha: 1)
        material.specular.contents = UIColor(white: 0.02, alpha: 1)
        material.isDoubleSided = true
        geometry.materials = [material]
        return geometry
    }

    private struct PosKey: Hashable {
        let x: Int32
        let y: Int32
        let z: Int32
    }

    private static func unit(_ x: Float, _ y: Float, _ z: Float) -> (Float, Float, Float)? {
        let length = (x * x + y * y + z * z).squareRoot()
        guard length > 1e-12 else { return nil }
        return (x / length, y / length, z / length)
    }

    /// 顶点法线：
    /// 1) 先在同一个曲面的三角面之间做面积加权平滑；
    /// 2) 再按「同一位置」跨曲面融合，融合前用夹角判断——平滑过渡的地方接上，硬棱保持锋利。
    /// 这样圆柱/放样面不会有面片棱，机加工平面也不会被抹圆。
    private static func smoothNormals(positions: [Float], indices: [UInt32], vertexCount: Int) -> [Float] {
        let triangleCount = indices.count / 3
        guard triangleCount > 0, vertexCount > 0 else { return [] }

        var minV = (Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
        var maxV = (-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)
        for v in 0..<vertexCount {
            let x = positions[v * 3], y = positions[v * 3 + 1], z = positions[v * 3 + 2]
            minV = (Swift.min(minV.0, x), Swift.min(minV.1, y), Swift.min(minV.2, z))
            maxV = (Swift.max(maxV.0, x), Swift.max(maxV.1, y), Swift.max(maxV.2, z))
        }
        let dx = Double(maxV.0) - Double(minV.0)
        let dy = Double(maxV.1) - Double(minV.1)
        let dz = Double(maxV.2) - Double(minV.2)
        let diagonal = (dx * dx + dy * dy + dz * dz).squareRoot()
        let keyScale = 1e5 / Swift.max(diagonal, 1e-6)

        var local = [Float](repeating: 0, count: vertexCount * 3)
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

            local[a] += nx; local[a + 1] += ny; local[a + 2] += nz
            local[b] += nx; local[b + 1] += ny; local[b + 2] += nz
            local[c] += nx; local[c + 1] += ny; local[c + 2] += nz
        }

        // 按位置把顶点分组，顶点数特别大时跳过跨面融合，保证速度
        var normals = [Float](repeating: 0, count: vertexCount * 3)
        if vertexCount > 700_000 {
            for v in 0..<vertexCount {
                if let n = unit(local[v * 3], local[v * 3 + 1], local[v * 3 + 2]) {
                    normals[v * 3] = n.0; normals[v * 3 + 1] = n.1; normals[v * 3 + 2] = n.2
                } else {
                    normals[v * 3 + 2] = 1
                }
            }
            return normals
        }

        var keys = [PosKey](repeating: PosKey(x: 0, y: 0, z: 0), count: vertexCount)
        var groups = [PosKey: [Int32]]()
        groups.reserveCapacity(vertexCount / 2)

        for v in 0..<vertexCount {
            let key = PosKey(
                x: Int32((Double(positions[v * 3]) * keyScale).rounded()),
                y: Int32((Double(positions[v * 3 + 1]) * keyScale).rounded()),
                z: Int32((Double(positions[v * 3 + 2]) * keyScale).rounded())
            )
            keys[v] = key
            groups[key, default: []].append(Int32(v))
        }

        var merged = [PosKey: (Float, Float, Float)]()
        merged.reserveCapacity(groups.count)
        for (key, members) in groups where members.count > 0 {
            var sx: Float = 0, sy: Float = 0, sz: Float = 0
            for member in members {
                let v = Int(member)
                sx += local[v * 3]; sy += local[v * 3 + 1]; sz += local[v * 3 + 2]
            }
            if let n = unit(sx, sy, sz) { merged[key] = n }
        }

        let creaseCosine: Float = 0.60    // 夹角小于约 53° 认为同一曲面，融合
        for v in 0..<vertexCount {
            let base = v * 3
            guard let own = unit(local[base], local[base + 1], local[base + 2]) else {
                normals[base + 2] = 1
                continue
            }
            if let group = merged[keys[v]] {
                let dot = own.0 * group.0 + own.1 * group.1 + own.2 * group.2
                if dot >= creaseCosine {
                    normals[base] = group.0; normals[base + 1] = group.1; normals[base + 2] = group.2
                    continue
                }
            }
            normals[base] = own.0; normals[base + 1] = own.1; normals[base + 2] = own.2
        }
        return normals
    }

    // MARK: - 折角棱线：只在真正的折边处画线

    private struct EdgeInfo {
        var nx: Float
        var ny: Float
        var nz: Float
        var count: Int32
        var crease: Bool
    }

    /// 直接把 OCCT 给的「面边界折线」做成线几何，稍微沿中心放大一点，避免和实体表面打架
    static func lines(from edges: [Float]) -> SCNGeometry? {
        guard edges.count >= 6 else { return nil }

        var minV = (Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
        var maxV = (-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)
        var i = 0
        while i + 2 < edges.count {
            let x = edges[i], y = edges[i + 1], z = edges[i + 2]
            minV = (Swift.min(minV.0, x), Swift.min(minV.1, y), Swift.min(minV.2, z))
            maxV = (Swift.max(maxV.0, x), Swift.max(maxV.1, y), Swift.max(maxV.2, z))
            i += 3
        }
        let center = ((minV.0 + maxV.0) / 2, (minV.1 + maxV.1) / 2, (minV.2 + maxV.2) / 2)
        // 沿包围盒对角线外扩一个极小固定量，压住 z-fighting，又不会让线离开表面
        let dx = maxV.0 - minV.0, dy = maxV.1 - minV.1, dz = maxV.2 - minV.2
        let epsilon = max(sqrt(dx * dx + dy * dy + dz * dz) * 0.00035, 1e-5)

        var positions = [Float](repeating: 0, count: edges.count)
        i = 0
        while i < edges.count {
            let px = edges[i] - center.0, py = edges[i + 1] - center.1, pz = edges[i + 2] - center.2
            let length = max(sqrt(px * px + py * py + pz * pz), 1e-9)
            let k = (length + epsilon) / length
            positions[i] = center.0 + px * k
            positions[i + 1] = center.1 + py * k
            positions[i + 2] = center.2 + pz * k
            i += 3
        }

        var indices = [Int32](repeating: 0, count: positions.count / 3)
        for k in 0..<indices.count { indices[k] = Int32(k) }

        let data = positions.withUnsafeBufferPointer { Data(buffer: $0) }
        let source = SCNGeometrySource(
            data: data,
            semantic: .vertex,
            vectorCount: positions.count / 3,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let element = SCNGeometryElement(indices: indices, primitiveType: .line)
        return SCNGeometry(sources: [source], elements: [element])
    }

    /// 兜底：从三角网格里提取折角边（没有 B-rep 边界数据时用）。
    /// 曲面内部不再画三角网，看见的就只有零件本来的结构棱。
    /// 只算某一个实体自己的棱角线（重件没有 B-rep 边线时用它，隐藏实体才能把线一起藏掉）
    static func edges(from mesh: ConvertedMesh, part: MeshPart) -> SCNGeometry? {
        let pStart = part.vertexOffset * 3
        let pStop = min(pStart + part.vertexCount * 3, mesh.positions.count)
        guard pStop > pStart else { return nil }
        var positions = Array(mesh.positions[pStart..<pStop])

        let iStart = part.indexOffset
        let iStop = min(iStart + part.indexCount, mesh.indices.count)
        guard iStop > iStart else { return nil }
        var indices = Array(mesh.indices[iStart..<iStop])
        for k in indices.indices {
            indices[k] = indices[k] >= UInt32(part.vertexOffset) ? indices[k] - UInt32(part.vertexOffset) : indices[k]
        }

        let sliced = ConvertedMesh(positions: positions, indices: indices, faces: 0,
                                   triangles: indices.count / 3, milliseconds: 0)
        return edges(from: sliced)
    }

    static func edges(from mesh: ConvertedMesh) -> SCNGeometry? {
        let vertexCount = mesh.positions.count / 3
        let triangleCount = mesh.indices.count / 3
        guard vertexCount > 2, triangleCount > 0, triangleCount <= 400_000 else { return nil }

        let positions = mesh.positions
        let indices = mesh.indices

        var minV = (Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
        var maxV = (-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)
        for v in 0..<vertexCount {
            let x = positions[v * 3], y = positions[v * 3 + 1], z = positions[v * 3 + 2]
            minV = (Swift.min(minV.0, x), Swift.min(minV.1, y), Swift.min(minV.2, z))
            maxV = (Swift.max(maxV.0, x), Swift.max(maxV.1, y), Swift.max(maxV.2, z))
        }
        let dx = Double(maxV.0) - Double(minV.0)
        let dy = Double(maxV.1) - Double(minV.1)
        let dz = Double(maxV.2) - Double(minV.2)
        let diagonal = (dx * dx + dy * dy + dz * dz).squareRoot()
        let keyScale = 1e5 / Swift.max(diagonal, 1e-6)

        // 顶点按位置去重，跨曲面的同一条棱才能对上
        var seen = [PosKey: Int32](minimumCapacity: vertexCount / 2)
        var remap = [Int32](repeating: 0, count: vertexCount)
        var uniquePositions = [Float]()
        uniquePositions.reserveCapacity(vertexCount * 3)

        for v in 0..<vertexCount {
            let key = PosKey(
                x: Int32((Double(positions[v * 3]) * keyScale).rounded()),
                y: Int32((Double(positions[v * 3 + 1]) * keyScale).rounded()),
                z: Int32((Double(positions[v * 3 + 2]) * keyScale).rounded())
            )
            if let existing = seen[key] {
                remap[v] = existing
            } else {
                let index = Int32(uniquePositions.count / 3)
                seen[key] = index
                remap[v] = index
                uniquePositions.append(positions[v * 3])
                uniquePositions.append(positions[v * 3 + 1])
                uniquePositions.append(positions[v * 3 + 2])
            }
        }

        var edges = [UInt64: EdgeInfo](minimumCapacity: triangleCount * 3)
        let creaseCosine: Float = 0.906   // 约 25°，超过就是折角

        for t in 0..<triangleCount {
            let ia = Int(indices[t * 3]), ib = Int(indices[t * 3 + 1]), ic = Int(indices[t * 3 + 2])
            guard ia < vertexCount, ib < vertexCount, ic < vertexCount else { continue }
            let a = ia * 3, b = ib * 3, c = ic * 3

            let ux = positions[b] - positions[a]
            let uy = positions[b + 1] - positions[a + 1]
            let uz = positions[b + 2] - positions[a + 2]
            let vx = positions[c] - positions[a]
            let vy = positions[c + 1] - positions[a + 1]
            let vz = positions[c + 2] - positions[a + 2]

            var nx = uy * vz - uz * vy
            var ny = uz * vx - ux * vz
            var nz = ux * vy - uy * vx
            let length = (nx * nx + ny * ny + nz * nz).squareRoot()
            guard length > 1e-12 else { continue }
            nx /= length; ny /= length; nz /= length

            let verts = [remap[ia], remap[ib], remap[ic]]
            for k in 0..<3 {
                let left = verts[k], right = verts[(k + 1) % 3]
                let lo = UInt32(min(left, right)), hi = UInt32(max(left, right))
                let key = (UInt64(lo) << 32) | UInt64(hi)

                if var info = edges[key] {
                    let dot = info.nx * nx + info.ny * ny + info.nz * nz
                    if dot < creaseCosine { info.crease = true }
                    info.count += 1
                    edges[key] = info
                } else {
                    edges[key] = EdgeInfo(nx: nx, ny: ny, nz: nz, count: 1, crease: false)
                }
            }
        }

        var linePositions = [Float]()
        var lineIndices = [Int32]()
        linePositions.reserveCapacity(edges.count * 3)
        lineIndices.reserveCapacity(edges.count * 2)

        var cursor: Int32 = 0
        for (key, info) in edges where info.count == 1 || info.crease {
            let lo = Int32(truncatingIfNeeded: key >> 32) * 3
            let hi = Int32(truncatingIfNeeded: key & 0xFFFF_FFFF) * 3
            guard Int(lo) + 2 < uniquePositions.count, Int(hi) + 2 < uniquePositions.count else { continue }

            linePositions.append(uniquePositions[Int(lo)])
            linePositions.append(uniquePositions[Int(lo + 1)])
            linePositions.append(uniquePositions[Int(lo + 2)])
            linePositions.append(uniquePositions[Int(hi)])
            linePositions.append(uniquePositions[Int(hi + 1)])
            linePositions.append(uniquePositions[Int(hi + 2)])

            lineIndices.append(cursor)
            lineIndices.append(cursor + 1)
            cursor += 2
        }

        guard lineIndices.count >= 2 else { return nil }

        let data = linePositions.withUnsafeBufferPointer { Data(buffer: $0) }
        let source = SCNGeometrySource(
            data: data,
            semantic: .vertex,
            vectorCount: linePositions.count / 3,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )
        let element = SCNGeometryElement(indices: lineIndices, primitiveType: .line)
        element.pointSize = 1
        element.minimumPointScreenSpaceRadius = 0.7
        element.maximumPointScreenSpaceRadius = 2

        return SCNGeometry(sources: [source], elements: [element])
    }
}
