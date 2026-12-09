import SwiftUI

/// 아래에서 올라오는 필터·정렬 패널. 칩을 누르면 바로 적용되고 닫히지 않는다.
struct FilterPanel: View {
    @Binding var prefs: ViewPrefs
    let resultCount: Int
    var showMedia = true
    var showRating = true
    var showUnalbumed = true
    var showFavorites = true
    var allowCustom = false
    @Environment(\.dismiss) private var dismiss

    static func color(for label: String) -> Color? {
        switch label {
        case "GIF": .red
        case "WEBP": Color(red: 1.0, green: 0.18, blue: 0.62)
        case "MOV", "MP4": .blue
        default: nil
        }
    }

    private var sorts: [SortMode] {
        [.newest, .oldest, .added, .sizeDesc, .sizeAsc, .rating, .custom]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    section("정렬") {
                        ForEach(sorts, id: \.self) { m in
                            chip(m.title, on: prefs.sort == m) { prefs.sort = m }
                        }
                    }
                    if prefs.sort.hasDateSections && !prefs.grouping {
                        section("날짜") {
                            chip("날짜별로 나누기", on: prefs.showsDates) {
                                prefs.dates = !prefs.showsDates
                            }
                        }
                    }
                    section("묶어 보기") {
                        chip("비슷한 것끼리 묶기", on: prefs.grouping) {
                            prefs.group = prefs.grouping ? nil : true
                        }
                    }
                    if prefs.grouping {
                        section(similarStatus) {
                            chip("거의 같음", on: prefs.loose != true) { prefs.loose = nil }
                            chip("비슷함", on: prefs.loose == true) { prefs.loose = true }
                            chip("묶음만 보기", on: prefs.groupsOnly == true) {
                                prefs.groupsOnly = prefs.groupsOnly == true ? nil : true
                            }
                            chip("줄 구분 없이 이어서", on: prefs.flow == true) {
                                prefs.flow = prefs.flow == true ? nil : true
                            }
                        }
                        if prefs.loose == true {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("비슷함 기준").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(String(format: "%.2f", simVision)).font(.footnote).monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Slider(value: $simVision, in: 0.25...0.9, step: 0.05)
                                HStack {
                                    Text("엄격").font(.caption2)
                                    Spacer()
                                    Text("느슨").font(.caption2)
                                }
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if showMedia {
                        section("미디어 유형") {
                            ForEach(MediaFilter.allCases, id: \.self) { m in
                                chip(m.title, on: prefs.filter.media.contains(m)) { toggle(&prefs.filter.media, m) }
                            }
                        }
                    }
                    section("확장자") {
                        ForEach(ExtFilter.all, id: \.self) { e in
                            chip(e, on: prefs.filter.exts.contains(e), dot: Self.color(for: e) ?? .gray) {
                                toggle(&prefs.filter.exts, e)
                            }
                        }
                    }
                    if showRating {
                        section("별점") {
                            ForEach([5, 4, 3, 2, 1], id: \.self) { r in
                                chip("★\(r)", on: prefs.filter.ratings.contains(r)) { toggle(&prefs.filter.ratings, r) }
                            }
                            chip("별점 없음", on: prefs.filter.ratings.contains(0)) { toggle(&prefs.filter.ratings, 0) }
                        }
                    }
                    if showFavorites || showUnalbumed {
                        section("기타") {
                            if showFavorites {
                                chip("즐겨찾기만", on: prefs.filter.favoritesOnly) { prefs.filter.favoritesOnly.toggle() }
                            }
                            if showUnalbumed {
                                chip("앨범에 포함되지 않음", on: prefs.filter.unalbumed) { prefs.filter.unalbumed.toggle() }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            .navigationTitle("결과 \(resultCount)개")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("모두 해제") { prefs = ViewPrefs() }
                        .disabled(!prefs.filter.isActive && prefs.sort == .newest && !prefs.grouping)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    }

    @EnvironmentObject private var library: PhotoLibrary
    @AppStorage(Similarity.visionKey) private var simVision = Similarity.defaultVision

    private var similarStatus: String {
        if let p = library.hashProgress { return "비슷한 것끼리 · 분석 중 \(Int(p * 100))%" }
        return "비슷한 것끼리 · 분석 완료 \(library.simPrints.count)개 (동영상·움직이는 항목 첫 화면)"
    }

    private func toggle<T: Hashable>(_ set: inout Set<T>, _ v: T) {
        if set.contains(v) { set.remove(v) } else { set.insert(v) }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            FlowLayout(spacing: 8) { content() }
        }
    }

    private func chip(_ title: String, on: Bool, dot: Color? = nil, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { action() }
        } label: {
            HStack(spacing: 6) {
                if let dot {
                    Circle().fill(on ? Color.white : dot).frame(width: 8, height: 8)
                }
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(on ? Color.white : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .glassEffect(on ? .regular.tint(dot ?? .accentColor).interactive() : .regular.interactive(), in: .capsule)
    }
}

/// 칩을 줄바꿈하며 배치
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            x += s.width + spacing
            rowH = max(rowH, s.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}
