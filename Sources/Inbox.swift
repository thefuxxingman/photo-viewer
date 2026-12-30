import Foundation
import Photos
import Observation

/// 정리함: 새로 들어온 항목.
/// - 레드닷(unread): 한 번이라도 선택하거나 열어 보면 꺼진다. '모두 읽음'으로 한 번에 끌 수 있다.
/// - 정리함(items): 앨범에 넣기 · 삭제 · 완료 처분을 해야만 빠진다.
@Observable
final class Inbox {
    static let shared = Inbox()

    private(set) var items: [String: Date] = [:]      // 항목 → 보관함에 들어온 날짜
    private(set) var unread: Set<String> = []
    private(set) var revision = 0                      // 정리함 목록이 바뀔 때마다 (화면 다시 계산용)

    @ObservationIgnored private var baseline: Date?
    @ObservationIgnored private var albumedAtEntry: Set<String> = []   // 들어올 때 이미 앨범에 있던 것
    @ObservationIgnored private var processed: Set<String> = []        // 처분한 것 (다시 들어오지 않게)
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var savePending = false

    private struct State: Codable {
        var baseline: Date?
        var items: [String: Date] = [:]
        var unread: [String] = []
        var albumedAtEntry: [String] = []
        var processed: [String] = []
    }

    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("inbox.json")
    }

    /// 처음 켤 때 기준 시각을 정한다. 그 전부터 있던 항목은 정리된 것으로 본다.
    func load() {
        guard !loaded else { return }
        loaded = true
        if let d = try? Data(contentsOf: Self.url), let s = try? JSONDecoder().decode(State.self, from: d) {
            baseline = s.baseline
            items = s.items
            unread = Set(s.unread)
            albumedAtEntry = Set(s.albumedAtEntry)
            processed = Set(s.processed)
        }
        if baseline == nil { baseline = Date(); save() }
    }

    var ids: Set<String> { Set(items.keys) }

    func isUnread(_ id: String) -> Bool { unread.contains(id) }

    // MARK: 새 항목 찾기

    /// 기준 시각 뒤에 보관함에 들어왔고, 아직 처분하지 않은 항목인지
    func isCandidate(_ a: PHAsset) -> Bool {
        guard let baseline else { return false }
        let id = a.localIdentifier
        guard items[id] == nil, !processed.contains(id) else { return false }
        return (a.addedDate ?? a.creationDate ?? .distantPast) > baseline
    }

    var baselineDate: Date? { baseline }
    var knownIDs: Set<String> { processed.union(items.keys) }

    func add(_ found: [(id: String, date: Date, albumed: Bool)]) {
        var changed = false
        let labels = NAILabels.all      // NAI 스튜디오 이름표는 정리할 사진이 아니다
        for f in found where items[f.id] == nil && !processed.contains(f.id) && labels[f.id] == nil {
            items[f.id] = f.date
            unread.insert(f.id)
            if f.albumed { albumedAtEntry.insert(f.id) }
            changed = true
        }
        if changed { revision += 1; save() }
    }

    /// 우리 앱이 만든 사진은 새 항목으로 치지 않는다
    func ignore(_ ids: [String]) {
        processed.formUnion(ids)
        removeDeleted(Set(ids))
        save()
    }

    /// 앨범 구성이 바뀌었을 때: 들어온 뒤에 앨범에 들어간 항목은 정리함에서 뺀다
    func albumsChanged(albumed: Set<String>) {
        let done = items.keys.filter { albumed.contains($0) && !albumedAtEntry.contains($0) }
        guard !done.isEmpty else { return }
        complete(done, markRead: false)
    }

    /// 지워진 항목 정리
    func removeDeleted(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        var changed = false
        for id in ids {
            if items.removeValue(forKey: id) != nil { changed = true }
            if unread.remove(id) != nil { changed = true }
            albumedAtEntry.remove(id)
        }
        if changed { revision += 1; save() }
    }

    /// 전체 확인 결과 지금 보관함에 없는 항목 정리
    func keepOnly(existing: Set<String>) {
        removeDeleted(Set(items.keys).union(unread).subtracting(existing))
    }

    // MARK: 처분

    /// 완료 · 앨범에 넣기: 정리함에서 뺀다
    func complete<S: Sequence>(_ ids: S, markRead: Bool = true) where S.Element == String {
        var changed = false
        for id in ids {
            if items.removeValue(forKey: id) != nil { changed = true; processed.insert(id) }
            albumedAtEntry.remove(id)
            if markRead { unread.remove(id) }
        }
        if changed { revision += 1; save() }
    }

    /// 되돌리기
    func restore(_ saved: [String: Date]) {
        guard !saved.isEmpty else { return }
        for (id, d) in saved {
            items[id] = d
            processed.remove(id)
        }
        revision += 1
        save()
    }

    func snapshot(_ ids: [String]) -> [String: Date] {
        var out: [String: Date] = [:]
        for id in ids { if let d = items[id] { out[id] = d } }
        return out
    }

    // MARK: 레드닷

    func markRead(_ id: String) {
        guard unread.contains(id) else { return }
        unread.remove(id)
        save()
    }

    func markRead<S: Sequence>(_ ids: S) where S.Element == String {
        guard !unread.isEmpty else { return }
        let before = unread.count
        let next = unread.subtracting(ids)
        guard next.count != before else { return }
        unread = next
        save()
    }

    // MARK: 저장

    private func save() {
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            savePending = false
            let s = State(baseline: baseline, items: items, unread: Array(unread),
                          albumedAtEntry: Array(albumedAtEntry), processed: Array(processed))
            let url = Self.url
            DispatchQueue.global(qos: .utility).async {
                if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) }
            }
        }
    }
}


/// 💎 (별점 5점 위) 항목. 사진 앱 'PhotoViewer 분류/💎' 앨범과 같다
@Observable
final class Diamonds {
    static let shared = Diamonds()
    var ids: Set<String> = []
    func level(_ a: PHAsset) -> Int { ids.contains(a.localIdentifier) ? 6 : a.rating.rawValue }
}
