import SwiftUI
import UniformTypeIdentifiers

struct LibraryScreen: View {
    @EnvironmentObject private var library: ModelLibrary
    @State private var isImporterPresented = false
    @State private var selected: ModelItem?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if library.items.isEmpty {
                        EmptyLibraryCard { isImporterPresented = true }
                            .padding(.top, 40)
                    } else {
                        ForEach(library.items) { item in
                            Button {
                                selected = item
                            } label: {
                                ModelRow(item: item)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    library.delete(item)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
            .background(Theme.grouped)
            .navigationTitle("模型")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isImporterPresented = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .semibold))
                    }
                }
            }
            .navigationDestination(item: $selected) { item in
                ViewerScreen(item: item)
            }
            .fileImporter(
                isPresented: $isImporterPresented,
                allowedContentTypes: supportedTypes,
                allowsMultipleSelection: false
            ) { result in
                if case let .success(urls) = result, let url = urls.first {
                    if let item = library.importFile(url) {
                        selected = item
                    }
                }
            }
            .alert("无法导入", isPresented: Binding(
                get: { library.lastError != nil },
                set: { if !$0 { library.lastError = nil } }
            )) {
                Button("好", role: .cancel) { library.lastError = nil }
            } message: {
                Text(library.lastError ?? "")
            }
        }
    }

    private var supportedTypes: [UTType] {
        ModelLibrary.supported.compactMap { UTType(filenameExtension: $0) } + [.item]
    }
}

private struct ModelRow: View {
    let item: ModelItem

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.grouped)
                Image(systemName: "cube.transparent")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(Theme.secondary)
            }
            .frame(width: 54, height: 54)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(Theme.title(16))
                    .foregroundStyle(Theme.label)
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.tertiary)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(hex: 0xC4C4C9))
        }
        .padding(14)
        .card()
    }
}

private struct EmptyLibraryCard: View {
    let onPick: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 44, weight: .ultraLight))
                .foregroundStyle(Theme.tertiary)

            VStack(spacing: 6) {
                Text("还没有模型")
                    .font(Theme.title(17))
                    .foregroundStyle(Theme.label)
                Text("支持 STEP、STL、OBJ、USDZ、DAE")
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.tertiary)
            }

            Button(action: onPick) {
                Text("选择文件…")
                    .font(Theme.title(15))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .background(
                        Capsule().fill(Theme.accent.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 20)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                .strokeBorder(
                    Theme.separator,
                    style: StrokeStyle(lineWidth: 1, dash: [6, 5])
                )
        )
    }
}
