import SwiftUI
import UniformTypeIdentifiers

/// 用户设置：默认按 iOS 的最佳实践给，不暴露过多工程参数。
final class AppSettings: ObservableObject {
    @AppStorage("aaLevel") var aaLevel: Int = 4
    @AppStorage("hideBackFaces") var hideBackFaces: Bool = false
    @AppStorage("showEdges") var showEdges: Bool = true
    @AppStorage("showGrid") var showGrid: Bool = true
    @AppStorage("adaptiveRefresh") var adaptiveRefresh: Bool = true
}

struct ModelItem: Identifiable, Hashable {
    let url: URL
    var id: URL { url }

    var name: String { url.deletingPathExtension().lastPathComponent }
    var ext: String { url.pathExtension.uppercased() }

    /// STEP 需要先用内置内核转成三角网格
    var needsConversion: Bool { ModelLibrary.convertFormats.contains(url.pathExtension.lowercased()) }

    var subtitle: String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let kb = Double(size) / 1024
        let sizeText = kb > 1024 ? String(format: "%.1f MB", kb / 1024) : String(format: "%.0f KB", kb)
        return "\(ext) · \(sizeText)"
    }
}

final class ModelLibrary: ObservableObject {
    @Published var items: [ModelItem] = []
    @Published var lastError: String?

    static let directFormats: [String] = ["stl", "obj", "usdz", "usd", "dae", "scn", "ply"]
    /// 内置 B-rep 内核（OpenCASCADE 编成 WebAssembly）现场三角化
    static let convertFormats: [String] = ["step", "stp"]
    static let supported: [String] = directFormats + convertFormats

    private var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func reload() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: documents,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []

        items = urls
            .filter { Self.supported.contains($0.pathExtension.lowercased()) }
            .sorted {
                let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l > r
            }
            .map { ModelItem(url: $0) }
    }

    /// 从“文件”App 选进来的模型复制进沙盒，之后随 App 一起长期可见。
    @discardableResult
    func importFile(_ source: URL) -> ModelItem? {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let ext = source.pathExtension.lowercased()
        guard Self.supported.contains(ext) else {
            lastError = "暂不支持 .\(ext) 格式。支持 STEP / STL / OBJ / PLY / USDZ / DAE。"
            return nil
        }

        let dest = documents.appendingPathComponent(source.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: source, to: dest)
            reload()
            return ModelItem(url: dest)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func delete(_ item: ModelItem) {
        MeshCache.remove(for: item.url)
        try? FileManager.default.removeItem(at: item.url)
        reload()
    }
}
