import SwiftUI
import JDLVCore

//
//  RankingsView.swift —— 榜单页（★ R8 新库 ranking_lists / ranking_current 榜单族）。
//
//  v1：PageScaffold（单 ScrollView + 单 LazyVStack + .refreshable）；
//  navigationTitle("榜单")；family chips（TOP250/热榜/热播/演员，来自目录首现序）+
//  榜单 chips（label + items 计数，空榜标「暂无」）；行卡复用 Top250Row（rank 徽标 +
//  缩略图 + 番号/标题；缺行影片 id 空 → 不可点）与 ActorCard 网格（actor 榜）。
//  空态「该榜单暂无数据」；骨架 1 列。
//
//  调试纪律：本页图片位全部走 ImagePipeline（DEBUG + 测试图片模式 → TestImages 测试块）。
//

struct RankingsView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var store: SettingsStore
    @Environment(\.appTheme) private var theme

    @StateObject private var vm: RankingsVM

    init() {
        _vm = StateObject(wrappedValue: RankingsVM.makeDefault())
    }

    private var items: [Row] { vm.items ?? [] }
    private var families: [(family: String, lists: [Row])] {
        RankingsVM.familyGroups(vm.lists)
    }

    var body: some View {
        PageScaffold(
            onRefresh: { await vm.refresh() },
            firstLoading: vm.loading,
            empty: items.isEmpty && vm.error == nil,
            error: vm.error,
            onRetry: { Task { await vm.bind() } },
            emptyText: vm.lists.isEmpty ? RankingsCopy.listsUnavailable : RankingsCopy.emptyText,
            skeletonColumns: 1,
            loadMore: LoadMoreConfig(
                loaded: items.count, loadingMore: vm.loadingMore,
                hasMore: vm.hasMore,
                onLoadNext: { Task { await vm.loadNext() } }),
            showNavTools: true
        ) {
            familyChips
            listChips
            content
        }
        .navigationTitle(RankingsCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if vm.store == nil { vm.store = store }
            Task { await vm.bind() }
        }
    }

    // MARK: family chips（目录首现序；空目录不渲染）

    private var familyChips: some View {
        Group {
            if families.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(families, id: \.family) { g in
                            AppToggleChip(
                                label: RankingsCopy.familyLabel(g.family),
                                selected: vm.family == g.family) {
                                Task { await vm.setFamily(g.family) }
                            }
                            .accessibilityIdentifier("rank_family_\(g.family)")
                        }
                    }
                    .padding(.horizontal, ComponentMetrics.pageMargin)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: 榜单 chips（label + items 计数；空榜标「暂无」）

    private var listChips: some View {
        let entries = RankingsVM.chipEntries(vm.lists, family: vm.family)
        return Group {
            if !entries.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(entries, id: \.id) { e in
                            AppToggleChip(
                                label: RankingsCopy.listChip(e.label, e.items),
                                selected: vm.listId == e.id) {
                                Task { await vm.setList(e.id) }
                            }
                            .accessibilityIdentifier("rank_list_\(e.id)")
                        }
                    }
                    .padding(.horizontal, ComponentMetrics.pageMargin)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: 内容（movie → Top250Row 行卡；actor → ActorCard 网格）

    @ViewBuilder
    private var content: some View {
        if vm.isActor {
            actorGrid
        } else {
            VStack(spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { i, m in
                    Top250Row(m: m) {
                        // 缺行影片（LEFT JOIN 未命中）id 为空 → 不可点
                        let mid = m.s("id")
                        if !mid.isEmpty { router.push(.movie(mid)) }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("rankrow_\(i)")
                }
            }
            .padding(.horizontal, ComponentMetrics.pageMargin)
            .padding(.vertical, 6)
        }
    }

    /// actor 榜：ActorCard 3 列网格。★ 硬规则 7 单层懒 —— 外层 PageScaffold LazyVStack
    /// 是唯一懒容器，CardGrid 用非懒模式（全量 ≤250 卡，评测页同量级可行）。
    private var actorGrid: some View {
        ContainerWidthReader { w in
            let cellW = GridMath.cellWidth(pageWidth: w, columns: 3)
            CardGrid(items: items.indices.map { ($0, items[$0]) },
                     columns: 3, cellWidth: cellW,
                     cellHeight: CardLayout.actorH(cellW: cellW),
                     useLazyGrid: false,
                     idPrefix: "card_rankings") { pair in
                let (i, a) = pair
                ActorCard(a: a, axAvatarId: "rankactoravatar_\(i)") {
                    let aid = a.s("id")
                    if !aid.isEmpty { router.push(.actor(aid)) }
                }
            }
            .padding(.horizontal, ComponentMetrics.pageMargin)
            .padding(.vertical, 6)
        }
    }
}
