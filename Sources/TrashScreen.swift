import SwiftUI
import Photos

/// 앱 전용 휴지통: 선택 복원·완전 삭제, 모두 복원, 비우기
struct TrashScreen: View {
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(ViewerController.self) private var viewer
    @State private var assets = AssetList.empty
    @State private var loaded = false
    @State private var sel = SelectionModel()
    @State private var confirmEmpty = false
    @State private var confirmDelete = false
    @State private var confirmRestoreAll = false
    @State private var width: CGFloat = 390

    private var cols: Int { max(3, Int(width / 100)) }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: cols), spacing: 2) {
                ForEach(assets.ids, id: \.self) { id in
                    if let i = assets.indexOf[id] {
                        Thumbnail(asset: assets[i], inGrid: true)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if sel.selecting {
                                    if sel.ids.contains(id) { sel.ids.remove(id) } else { sel.ids.insert(id) }
                                } else {
                                    viewer.open(assets, at: i)
                                }
                            }
                    }
                }
            }
        }
        .environment(sel)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .overlay {
            if loaded && assets.count == 0 {
                ContentUnavailableView("휴지통이 비어 있어요", systemImage: "trash")
            }
        }
        .navigationTitle("휴지통")
        .navigationSubtitle(sel.selecting ? "\(sel.ids.count)개 선택됨" : "\(assets.count)개")
        .toolbar(sel.selecting ? .hidden : .visible, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if sel.selecting {
                    Button("완료") { sel.selecting = false; sel.ids.removeAll() }
                } else if assets.count > 0 {
                    Menu {
                        Button("모두 복원", systemImage: "arrow.uturn.backward") { confirmRestoreAll = true }
                        Button("휴지통 비우기", systemImage: "trash", role: .destructive) { confirmEmpty = true }
                    } label: { Image(systemName: "ellipsis") }
                    Button("선택") { sel.selecting = true }
                }
            }
            if sel.selecting {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button(sel.ids.count == assets.count ? "전체 해제" : "전체 선택") {
                        sel.ids = sel.ids.count == assets.count ? [] : Set(assets.ids)
                    }
                    Spacer()
                    Button("복원") { restore(Array(sel.ids)) }.disabled(sel.ids.isEmpty)
                    Button("삭제", role: .destructive) { confirmDelete = true }.disabled(sel.ids.isEmpty)
                }
            }
        }
        .confirmationDialog("휴지통에 있는 \(assets.count)개 항목을 모두 복원할까요?", isPresented: $confirmRestoreAll, titleVisibility: .visible) {
            Button("모두 복원") { restore(assets.ids) }
        }
        .confirmationDialog("휴지통을 비울까요?", isPresented: $confirmEmpty, titleVisibility: .visible) {
            Button("\(assets.count)개 항목 삭제", role: .destructive) { delete(assets.ids) }
        } message: {
            Text("삭제한 항목은 사진 앱의 '최근 삭제된 항목'으로 옮겨지고 30일 뒤 완전히 사라져요.")
        }
        .confirmationDialog("선택한 \(sel.ids.count)개 항목을 삭제할까요?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("삭제", role: .destructive) { delete(Array(sel.ids)) }
        } message: {
            Text("사진 앱의 '최근 삭제된 항목'으로 옮겨지고 30일 뒤 완전히 사라져요.")
        }
        .task(id: library.version) {
            if viewer.session != nil && loaded { return }
            assets = await library.trashList()
            loaded = true
        }
        .onChange(of: library.trashCount) {
            Task { assets = await library.trashList() }
        }
    }

    private func restore(_ ids: [String]) {
        Task {
            await library.restore(ids: ids)
            sel.selecting = false
            sel.ids.removeAll()
            assets = await library.trashList()
        }
    }

    private func delete(_ ids: [String]) {
        Task {
            if await library.deletePermanently(ids: ids) {
                sel.selecting = false
                sel.ids.removeAll()
            }
            assets = await library.trashList()
        }
    }
}
