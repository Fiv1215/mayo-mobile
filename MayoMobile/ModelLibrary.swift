import SwiftUI
import UniformTypeIdentifiers

/// 用户设置：默认按 iOS 的最佳实践给，不暴露过多工程参数。
final class AppSettings: ObservableObject {
    @AppStorage("aa4x") var antialias4x: Bool = true
    @AppStorage("showEdges") var showEdges: Bool = true
    @AppStorage("showGrid") var showGrid: Bool = true
    @AppStorage("adaptiveRefresh") var adaptiveRefresh: Bool = true
}

struct ModelItem: Identifiable, Hashable {
    let url: URL
    var id: URL { url }

    var name: String { url.deletingPathExtension().lastPathComponent }
    var ext: String { url.pathExtension.uppercased() }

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

    static let supported: [String] = ["stl", "obj", "usdz", "usd", "dae", "scn", "ply"]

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
            if ["step", "stp"].contains(ext) {
                lastError = "iOS 端没有 B-rep 内核，无法直接解析 STEP。请用桌面版 Mayo 打开该文件，选择「文件 → 导出三维模型」导出为 STL 或 USDZ，再在这里导入。"
            } else {
                lastError = "暂不支持 .\(ext) 格式。支持 STL / OBJ / PLY / USDZ / DAE。"
            }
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
        try? FileManager.default.removeItem(at: item.url)
        reload()
    }
}
