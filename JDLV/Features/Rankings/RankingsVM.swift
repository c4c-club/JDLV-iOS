import Foundation
import JDLVCore

//
//  RankingsVM.swift —— 榜单页 VM（★ R8 新库 ranking_lists / ranking_current 榜单族）。
//
//  数据源：Q.rankLists()（46 行小表，含 items 计数）+ Q.rankItems(listId:page:per:)。
//  结构：family（top250/hot/playback/actor）→ 榜单 chips（label 来自 ranking_lists，
//  空榜单标注「暂无」）→ 条目列表（movie 分支 LEFT JOIN movies 缺行用 r_number/r_title
//  兜底；actor 分支 JOIN actors）。测试库实际仅 top250 系 8 榜有数据 → 空态可自助切换。
//
//  契约（对齐 Top250VM 简化版）：
//  - 无 TTL 缓存（ranking_current 全表 ≤2000 行，查询 <10ms；缓存价值低）。
//  - setFamily / setList：page=1、items 清空（清空 → 首载骨架）。
//  - hasMore = 本页条数 >= per；append 按 (id,rank) 去重（缺行影片 id 空，rank 保序）。
//  - 竞态 rid；SWR（reload 保留旧 items；仅切榜单清空）。
//

// MARK: - 数据源协议（生产 Q 注入；测试可注入桩）

protocol RankingsDataSource {
    /// Q.rankLists：失败 → []（UI 显示「榜单目录不可用」）
    func rankLists() async -> [Row]
    /// Q.rankItems：返回 items/page/per/actor
    func rankItems(listId: String, page: Int, per: Int) async throws -> [String: Any]
}

/// 生产数据源（离线三级回落/探活全在 Q 层）
struct QRankingsDataSource: RankingsDataSource {
    func rankLists() async -> [Row] { await Q.rankLists() }

    func rankItems(listId: String, page: Int, per: Int) async throws -> [String: Any] {
        try await Q.rankItems(listId: listId, page: page, per: per)
    }
}

// MARK: - 逐字文案

enum RankingsCopy {
    /// 顶栏标题
    static let title = "🏅 榜单"
    /// 榜单目录空（rankLists 失败/空）
    static let listsUnavailable = "榜单目录不可用（需新库 ranking_lists 表）"
    /// 榜单条目空
    static let emptyText = "该榜单暂无数据"
    /// family → 中文标签
    static func familyLabel(_ family: String) -> String {
        switch family {
        case "top250": return "TOP250"
        case "hot": return "热榜"
        case "playback": return "热播"
        case "actor": return "演员"
        default: return family
        }
    }
    /// 榜单 chip 文案：有条目 "{label} ({n})"；空 "{label} · 暂无"
    static func listChip(_ label: String, _ items: Int64) -> String {
        items > 0 ? "\(label) (\(items))" : "\(label) · 暂无"
    }
}

// MARK: - RankingsVM

@MainActor
final class RankingsVM: ObservableObject {

    // MARK: 依赖（可注入）

    let source: RankingsDataSource
    weak var store: SettingsStore?
    var onToast: (String) -> Void

    init(source: RankingsDataSource? = nil, onToast: ((String) -> Void)? = nil) {
        self.source = source ?? QRankingsDataSource()
        self.onToast = onToast ?? { AppServices.shared.showToast($0) }
    }

    static func makeDefault() -> RankingsVM { RankingsVM() }

    // MARK: 状态

    @Published var loading = false
    @Published var refreshing = false
    @Published var loadingMore = false
    @Published var error: String? = nil
    /// 榜单目录（rankLists 全量，按 sort_order；含 items 计数）
    @Published var lists: [Row] = []
    /// 当前 family（lists 首现 family；bind 时初始化）
    @Published var family = ""
    /// 当前榜单 id（rankItems 的 listId）
    @Published var listId = ""
    /// 条目（nil = 未首载 → 骨架）
    @Published var items: [Row]? = nil
    /// 当前榜单是否女优榜（actor 分支）
    @Published var isActor = false
    @Published var page = 1
    @Published var per = 40
    @Published var hasMore = true

    private var reqId = 0

    // MARK: 纯函数（测试共用）

    /// family 分组（保持 sort_order 首现序；空目录 → []）
    static func familyGroups(_ lists: [Row]) -> [(family: String, lists: [Row])] {
        var order: [String] = []
        var groups: [String: [Row]] = [:]
        for r in lists {
            let f = r.s("family")
            if groups[f] == nil { order.append(f) }
            groups[f, default: []].append(r)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    /// 行显示归一：number/title 空时回退 denormalized r_number/r_title（LEFT JOIN 缺行影片）
    static func displayRow(_ r: Row) -> Row {
        var out = r
        if out.s("number").isEmpty { out["number"] = .string(out.s("r_number")) }
        if out.s("title").isEmpty { out["title"] = .string(out.s("r_title")) }
        return out
    }

    /// 当前 family 的榜单 chips 行（label + items 计数）
    static func chipEntries(_ lists: [Row], family: String) -> [(id: String, label: String, items: Int64)] {
        lists.filter { $0.s("family") == family }
            .map { ($0.s("id"), $0.s("label"), $0.i("items")) }
    }

    // MARK: 生命周期

    /// bind：目录空 → loadLists；listId 空 → 首个榜单；条目空 → reload
    func bind() async {
        if lists.isEmpty { await loadLists() }
        if listId.isEmpty, let first = lists.first {
            family = first.s("family")
            listId = first.s("id")
        }
        if (items ?? []).isEmpty {
            await reload()
        }
    }

    /// 榜单目录：失败 → [] + error 文案（可重试）
    func loadLists() async {
        let ls = await source.rankLists()
        lists = ls
        if ls.isEmpty && error == nil {
            error = RankingsCopy.listsUnavailable
        }
    }

    // MARK: 查询与刷新

    func reload(force: Bool = false) async {
        loading = items == nil
        refreshing = force
        error = nil
        page = 1
        loadingMore = false
        await fetch(append: false)
    }

    /// 下拉刷新入口
    func refresh() async {
        await reload(force: true)
    }

    private func fetch(append: Bool) async {
        reqId += 1
        let rid = reqId
        let target = append ? page + 1 : page
        do {
            let d = try await source.rankItems(listId: listId, page: target, per: per)
            guard rid == reqId else { return }
            let fresh = (d["items"] as? [Row] ?? []).map(Self.displayRow)
            let prev = items ?? []
            var seen = Set(prev.map { Self.itemKey($0) })
            let merged = append
                ? prev + fresh.filter { seen.insert(Self.itemKey($0)).inserted }
                : fresh
            items = merged
            isActor = (d["actor"] as? Bool) ?? listId.hasPrefix("actor:")
            page = target
            hasMore = fresh.count >= max(1, per)
            loading = false
            refreshing = false
            loadingMore = false
        } catch {
            guard rid == reqId else { return }
            loading = false
            refreshing = false
            loadingMore = false
            if !append { items = [] }
            self.error = ErrText.of(error)
        }
    }

    /// 去重键：movie/actor 用 id；缺行影片 id 空 → 用 "#rank" 区分
    private static func itemKey(_ r: Row) -> String {
        let id = r.s("id")
        return id.isEmpty ? "#\(r.i("rank"))" : id
    }

    // MARK: 翻页

    func loadNext() async {
        if loading || refreshing || loadingMore { return }
        guard let it = items, !it.isEmpty else { return }
        guard hasMore else { return }
        loadingMore = true
        await fetch(append: true)
    }

    // MARK: 切换

    /// 切 family → 该 family 首个榜单 → reload（同 family 幂等）
    func setFamily(_ f: String) async {
        guard f != family, let l = lists.first(where: { $0.s("family") == f }) else { return }
        family = f
        await setList(l.s("id"))
    }

    /// 切榜单：page=1、items 清空（清空 → 首载骨架）、reload
    func setList(_ id: String) async {
        guard id != listId else { return }
        listId = id
        page = 1
        items = nil
        hasMore = true
        await reload()
    }
}
