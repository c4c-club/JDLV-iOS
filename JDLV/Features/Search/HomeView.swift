import SwiftUI
import JDLVCore

//
//  HomeView.swift —— 搜索 Tab = 首页三段态 + 搜索态（07 C 节 SearchScreen 对位
//  + 13 §4.1 设计系统 v2 重写）。
//
//  v2 结构（问题 5/7 修复）：PageScaffold（单 ScrollView + 单 LazyVStack + 原生
//  .refreshable + overlay 页码）；三段 SectionHeader + 横滑 LazyHStack(.top, spacing 12)
//  卡片 160×289（CardLayout.homeCardW/H）+ ViewAllCard 同高；结果态 CardGrid
//  （等宽等高 + 最后一行占位）。搜索条/范围 chips/匹配+视图/引导卡/资讯热评入口/
//  搜索历史全部随列表滚出屏幕（勿固定 header，07 C0/C8 注 1）。
//
//  三态：setup（C1）；首页态（items==nil && home!=nil）；结果态（items!=nil && query 非空）。
//  交互：输入 300ms 防抖可取消；范围/模式切换立即重搜；历史 chips（UserDefaults
//  jdlv_search_history 上限 10）；下拉刷新/重试按 query 空否分流（C0）。
//

struct HomeView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var services: AppServices
    @Environment(\.appTheme) private var theme
    @Environment(\.horizontalSizeClass) private var hSize

    @StateObject private var vm: SearchVM
    // R4 P13：历史随 store.defaults suite 隔离（onAppear 首载，不用 .standard）
    @State private var history: [String] = []
    @State private var skipNextDebounce = false

    /// R7 P2：VM 由 AppRoot 上提持有；不传则自持。
    init(vm: SearchVM? = nil) {
        _vm = StateObject(wrappedValue: vm ?? SearchVM.makeDefault(
            isOnline: { !AppServices.shared.offlineJdb }))
    }

    // MARK: 派生状态

    private var queryTrim: String {
        vm.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 结果态：items != nil && query 非空（清空关键词回到首页三段）
    private var resultVisible: Bool {
        vm.items != nil && !queryTrim.isEmpty
    }

    private var emptyText: String {
        queryTrim.isEmpty ? SearchCopy.emptyTextIdle : SearchCopy.emptyResult(queryTrim)
    }

    /// 首次引导卡（C2.4：remoteUser 与 localUser 均空白 && items==null）
    private var welcomeVisible: Bool {
        vm.items == nil
            && store.settings.remoteUser.isEmpty
            && store.settings.localUser.isEmpty
    }

    /// 搜索历史（C7：仅首页态 query 空 && home != nil && history 非空）
    // R7 P2：firstCard AX 通道值（onChange 回填触发 body 重算，AX value 才会更新；
    // 直接在 body 求值时读 PerfSignposts 只会拿到 endLaunchOnce 前的 -1）
    @State private var firstCardAx: Int64 = -1

    private var historyVisible: Bool {
        queryTrim.isEmpty && vm.home != nil && !history.isEmpty
    }

    /// R7 P2：首屏打点 tick（普通函数体，非 ViewBuilder —— if 语句合法）。
    /// 每 0.5s 由 TimelineView 调用：首屏数据非空即幂等 endLaunchOnce，
    /// probe value 同帧取最新 firstCardMs（AX 更新不依赖 render/onChange 链）。
    private func firstCardProbe(_ vm: SearchVM) -> some View {
        if vm.home != nil || vm.items != nil {
            PerfSignposts.endLaunchOnce()
        }
        return Color.clear
            .frame(width: 1, height: 1)
            .accessibilityIdentifier("perf_firstcard")
            // 诊断格式 "ms|h:<home>|i:<items>" —— UI 测试取 | 前毫秒段；失败消息带全串
            .accessibilityValue("\(PerfSignposts.firstCardMs)|h:\(vm.home != nil)|i:\(vm.items != nil)")
    }

    // MARK: body

    var body: some View {
        Group {
            if vm.setup {
                setupGuide
            } else {
                list
            }
        }
        .background(theme.bg0.ignoresSafeArea())
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        // R7 P2：firstCard 毫秒 AX 通道（perf_firstcard；UI 测试跨进程读取）。
        // TimelineView 每 0.5s 的闭包同时充当【打点引擎】：首屏数据（三段态 vm.home
        // 或搜索态 vm.items）非空即调用幂等 endLaunchOnce —— 与 onChange/onAppear/
        // body 重算链完全解耦（CI 四轮实证那条链在 demo 时序下不可靠）。
        .overlay(alignment: .topTrailing) {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                firstCardProbe(vm)
            }
        }
        .onAppear {
            vm.bind(to: store, persistMode: persistMode)
            // R7 P2：保底打点 —— demo 数据快于首帧时 vm.home 在首次求值前已非 nil，
            // onChange（无 initial 语义，iOS16 API）不触发；onAppear 补一次幂等检查
            if vm.home != nil || vm.items != nil {
                PerfSignposts.endLaunchOnce()
                firstCardAx = PerfSignposts.firstCardMs
            }
            // R4 P13：suite 隔离的历史首载
            history = SearchHistory.load(defaults: store.defaults)
            // UI 测试注入：-JDLV_TEST_SEARCH <q> → 启动即搜（B2 修复；DEBUG+demo 恒 nil）
            if let q = LaunchMode.testSearchQuery, vm.items == nil, vm.query.isEmpty {
                vm.query = q
                vm.queryEdited()
                SearchHistory.add(q, defaults: store.defaults)
                history = SearchHistory.load(defaults: store.defaults)
                Task { await vm.search() }
            }
        }
        // R4 P3：首屏数据到达（vm.items 首次非空）→ 启动区间结束（幂等）
        // R7 P2：首屏数据 = 三段态(vm.home)或搜索态(vm.items)任一到达 —— 冷启动落在
        // 三段态，items 恒 nil，onChange 永不触发（run 44208464147 firstCard 恒 -1 实证）
        .onChange(of: vm.home != nil || vm.items != nil) { loaded in
            if loaded {
                PerfSignposts.endLaunchOnce()
                firstCardAx = PerfSignposts.firstCardMs
            }
        }
        .onChange(of: vm.query) { _ in
            if skipNextDebounce {
                skipNextDebounce = false
                return
            }
            vm.queryEdited()
        }
        .onChange(of: vm.toast) { consumeToast($0) }
        // 刷新结果通道（publisher 直订，与 BrowseView 同模式；nil 初值被 guard 吞掉）
        .onReceive(vm.refreshResult.$value) { consumeRefresh($0) }
        // R6 PHASE2：不再订阅 store.$dataEpoch 自动刷新。
    }

    // MARK: 列表壳（PageScaffold：单 ScrollView + 单 LazyVStack + .refreshable + overlay 工具）

    private var list: some View {
        PageScaffold(
            onRefresh: { vm.refreshFromPull() },
            firstLoading: vm.loading,
            empty: vm.home == nil && vm.items == nil,
            error: vm.error,
            onRetry: { vm.refreshFromPull() },
            emptyText: emptyText,
            emptyHint: queryTrim.isEmpty ? "" : SearchCopy.emptyResultHint,
            skeletonColumns: 2,
            loadMore: loadMoreConfig,
            // R7 P2：网格页外层普通 VStack —— CardGrid 内部 LazyVGrid 是唯一懒容器（单层懒）
            contentLazy: false,
            // R4 P5：三段态也要回顶（首页内容 >1 屏；PageChip 仍按 loaded/total 条件渲染）
            showNavTools: true,
            pageLoaded: vm.items?.count ?? 0,
            pageTotal: vm.total,
            pagePer: vm.per,
            goPage: { p in Task { await vm.goPage(p) } }
        ) {
            topBlocks
            if let note = vm.offlineNote {
                AppText(note, lvl: .meta, color: theme.accent2, textAlign: .center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            if resultVisible {
                ContainerWidthReader { w in
                    resultSection(pageWidth: w)
                }
            } else if vm.home != nil {
                ContainerWidthReader { w in
                    homeSections(pageWidth: w)
                }
            }
        }
        .accessibilityIdentifier("home_page")
    }

    // MARK: 顶部块（随列表滚动，C2）

    private var topBlocks: some View {
        VStack(alignment: .leading, spacing: 0) {
            SearchBarCompact(text: $vm.query, onSearch: { doSearch(vm.query) })
            ScopeChipsRow(current: vm.scope) { vm.setScope($0) }
                .padding(.top, 6)
            MatchViewRow(
                mode: vm.mode,
                viewMode: vm.viewMode,
                onMode: { vm.setMode($0) },
                onView: { m in
                    vm.viewMode = m
                    store.updateSettings { $0.viewMode = m }
                }
            )
            .padding(.top, 6)
            if welcomeVisible {
                welcomeCard
                    .padding(.horizontal, ComponentMetrics.pageMargin)
                    .padding(.top, 8)
            }
            if vm.items == nil {
                HomeEntriesRow(onArticles: { router.push(.articles) },
                               onHotReviews: { router.push(.hotreviews) },
                               onRankings: { router.push(.rankings) })
                    .padding(.top, 4)
            }
            if historyVisible {
                historyBlock
            }
        }
    }

    private var welcomeCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppText(SearchCopy.welcomeTitle, lvl: .bodyS, fontWeight: .bold)
            AppText(SearchCopy.welcomeHint, lvl: .meta)
                .padding(.top, 4)
            Button {
                router.tab = "settings"
            } label: {
                AppText(SearchCopy.welcomeAction, lvl: .bodyS, color: .white, fontWeight: .medium)
                    .frame(maxWidth: .infinity, minHeight: ComponentMetrics.buttonMin)
                    .background(RoundedRectangle(cornerRadius: Radius.card).fill(theme.accent))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.card).fill(theme.accent.opacity(0.15)))
    }

    private var historyBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer().frame(height: 6)
            AppText(SearchCopy.historyTitle, lvl: .meta, fontWeight: .bold)
                .padding(.horizontal, ComponentMetrics.pageMargin)
            HistoryChipsRow(items: history) { doSearch($0) }
                .padding(.top, 4)
            Spacer().frame(height: 16)
        }
    }

    // MARK: 首页三段（C4：SectionHeader + 横滑卡片流 160×289；大图模式平铺 CardGrid）

    /// R6 PHASE3：容器宽由 ContainerWidthReader 在 content 子树内实测后传入。
    private func homeSections(pageWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            homeSection(key: "recent", title: SearchCopy.sectionRecent,
                        rows: vm.home?.recent ?? [], pageWidth: pageWidth) {
                pushLookup(label: "最近更新", sort: "release_date")
            }
            homeSection(key: "hot", title: SearchCopy.sectionHot,
                        rows: vm.home?.hot ?? [], pageWidth: pageWidth) {
                pushLookup(label: "最多想看", sort: "want_watch_count")
            }
            homeSection(key: "top", title: SearchCopy.sectionTop,
                        rows: vm.home?.top ?? [], pageWidth: pageWidth) {
                router.push(.top250)
            }
            Spacer().frame(height: 8)   // home_tail
        }
    }

    @ViewBuilder
    private func homeSection(key: String, title: String, rows: [Row],
                             pageWidth: CGFloat,
                             onViewAll: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            SectionHeader(title: title, actionTitle: SearchCopy.viewAll,
                          onAction: onViewAll, actionId: "viewall_\(key)")
            .padding(.top, 6)
            .padding(.bottom, 2)

            if rows.isEmpty {
                AppText(SearchCopy.emptyHomeSection, lvl: .meta)
                    .padding(.horizontal, ComponentMetrics.pageMargin)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if vm.viewMode == 1 {
                sectionGrid(rows: rows, keyPrefix: key, pageWidth: pageWidth,
                            onViewAll: onViewAll)
            } else {
                sectionHScroll(rows: rows, keyPrefix: key, onViewAll: onViewAll)
            }
        }
    }

    /// 小图/列表模式：一行横滑，卡片 160×289 + 行尾 ViewAllCard 同高（C4 + 13 §4.1）
    private func sectionHScroll(rows: [Row], keyPrefix: String,
                                onViewAll: @escaping () -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(rows.indices, id: \.self) { i in
                    let m = rows[i]
                    MovieCard(m: m, viewMode: 0,
                              read: vm.readIds.contains(m.s("id")),
                              fav: vm.favIds.contains(m.s("id")),
                              onClick: { router.push(.movie(m.s("id"))) })
                        .frame(width: CardLayout.homeCardW, height: CardLayout.homeCardH)
                        .id("r_\(keyPrefix)_\(m.s("id"))")
                        .accessibilityIdentifier(cardIdentifier(key: keyPrefix, index: i))
                }
                ViewAllCard(onClick: onViewAll)
                    .frame(width: CardLayout.homeCardW, height: CardLayout.homeCardH)
                    .accessibilityIdentifier("viewall_card_\(keyPrefix)")
            }
            .padding(.horizontal, ComponentMetrics.pageMargin)
            .padding(.vertical, 4)
        }
    }

    /// 大图模式（viewMode==1）：每段影片 CardGrid 平铺（C4；1 列大图 16:9+86）。
    /// R6 PHASE3：容器宽由 ContainerWidthReader 在 content 子树内实测后传入。
    private func sectionGrid(rows: [Row], keyPrefix: String, pageWidth: CGFloat,
                             onViewAll: @escaping () -> Void) -> some View {
        let cellW = GridMath.cellWidth(pageWidth: pageWidth, columns: 1)
        // R4 P4：索引对一次性构造，不在 body 闭包里反复下标
        let items = rows.indices.map { ($0, rows[$0]) }
        return CardGrid(items: items,
                        columns: 1, cellWidth: cellW,
                        cellHeight: CardLayout.movieLargeH(cellW: cellW)) { pair in
            let (i, m) = pair
            return MovieCard(m: m, viewMode: 1,
                             read: vm.readIds.contains(m.s("id")),
                             fav: vm.favIds.contains(m.s("id")),
                             onClick: { router.push(.movie(m.s("id"))) })
                .id("r_\(keyPrefix)_\(m.s("id"))")
                .accessibilityIdentifier(cardIdentifier(key: keyPrefix, index: i))
        }
        .padding(.horizontal, ComponentMetrics.pageMargin)
        .padding(.vertical, 4)
    }

    /// Lazy item key 带段前缀（C4：三段间影片可能重复，裸 id 撞 key）——
    /// SwiftUI 侧以 accessibilityIdentifier 承载同一约定（UI 测试用）
    private func cardIdentifier(key: String, index: Int) -> String {
        index == 0 && key == "recent" ? "home_push_movie" : "home_\(key)_\(index)"
    }

    // MARK: 结果态（C5/C6：CardGrid 等宽等高）

    private var resultColumns: Int {
        (vm.viewMode == 1 || vm.viewMode == 2) ? 1 : (hSize == .regular ? 3 : 2)
    }

    /// R6 PHASE3：容器宽由 ContainerWidthReader 在 content 子树内实测后传入。
    @ViewBuilder
    private func resultSection(pageWidth: CGFloat) -> some View {
        let items = vm.items ?? []
        if items.isEmpty {
            // 结果空：Box(height 360) EmptyBox（弯引号原样 + 半角逗号 hint）
            EmptyBox(text: SearchCopy.emptyResult(queryTrim), hint: SearchCopy.emptyResultHint)
                .frame(height: 360)
                .frame(maxWidth: .infinity)
        } else {
            let cols = resultColumns
            let cellW = GridMath.cellWidth(pageWidth: pageWidth, columns: cols)
            let cardH = vm.viewMode == 1
                ? CardLayout.movieLargeH(cellW: cellW)
                : CardLayout.movieSmallH(cellW: cellW)
            // R4 P4：索引对一次性构造，不在 body 闭包里反复下标
            let pairs = items.indices.map { ($0, items[$0]) }
            CardGrid(items: pairs,
                     columns: cols, cellWidth: cellW, cellHeight: cardH,
                     idPrefix: "card_search") { pair in
                let (i, m) = pair
                return MovieCard(m: m, viewMode: vm.viewMode,
                                 read: vm.readIds.contains(m.s("id")),
                                 fav: vm.favIds.contains(m.s("id")),
                                 onClick: { router.push(.movie(m.s("id"))) })
                    .id("s_\(m.s("id"))_\(i)")
            }
            .padding(.horizontal, ComponentMetrics.pageMargin)
            .padding(.vertical, 6)
            exactScopeNote
            localSourceNote
        }
    }

    /// footer 1：精确模式范围标注（mode==exact && derived 空）
    @ViewBuilder
    private var exactScopeNote: some View {
        if vm.mode == "exact" && (vm.derived ?? "").isEmpty {
            AppText(SearchCopy.exactScopeNote, lvl: .meta, color: theme.accent2,
                    textAlign: .center)
                .frame(maxWidth: .infinity)
                .padding(.top, 2)
        }
    }

    /// footer 2：本地索引来源标注（served=="local" 结构化判定）→ 点击整行改用远程全库
    @ViewBuilder
    private var localSourceNote: some View {
        if vm.served == "local" {
            Button {
                vm.forceRemoteRetry()
            } label: {
                AppText(vm.localNoteText, lvl: .meta, color: theme.accent, textAlign: .center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("local_source_note")
        }
    }

    // MARK: LoadMoreFooter 配置（结果态且非空才挂）

    private var loadMoreConfig: LoadMoreConfig? {
        guard resultVisible, let items = vm.items, !items.isEmpty else { return nil }
        return LoadMoreConfig(
            loaded: items.count,
            total: vm.total,
            loadingMore: vm.loadingMore,
            approx: false,
            note: vm.derived ?? "",
            hasMore: vm.hasMore,
            onLoadNext: { Task { await vm.loadNext() } })
    }

    // MARK: 首启引导态（C1 逐字）

    private var setupGuide: some View {
        VStack(spacing: 0) {
            Text(SearchCopy.setupTitle)
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(theme.text)
            Spacer().frame(height: 10)
            Text(SearchCopy.setupHint)
                .font(.system(size: 13))
                .foregroundColor(theme.text2)
                .multilineTextAlignment(.center)
            Spacer().frame(height: 18)
            Button {
                router.tab = "settings"
            } label: {
                Text(SearchCopy.setupAction)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, minHeight: ComponentMetrics.buttonMin)
                    .background(RoundedRectangle(cornerRadius: Radius.card).fill(theme.accent))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 动作

    /// doSearch（C3）：trim、空忽略；写历史后立即搜（值有变才跳过下一次防抖，
    /// 防重复提交时残留 skip 标记吞掉下一次真实输入的防抖）
    private func doSearch(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if vm.query != q {
            skipNextDebounce = true
            vm.query = q
        }
        vm.resetDebounce()
        SearchHistory.add(q, defaults: store.defaults)
        history = SearchHistory.load(defaults: store.defaults)
        Task { await vm.search() }
    }

    /// 段头「查看全部」反查压栈（A4：LookupSpec → encode → lookup 路由压栈）
    private func pushLookup(label: String, sort: String) {
        let spec = LookupSpec(filters: Filters(), label: label, sort: sort)
        router.push(.lookup(LookupCodec.encode(spec)))
    }

    private func persistMode(_ m: String) {
        store.updateSettings { $0.searchMode = (m == "exact") ? 0 : 1 }
    }

    private func consumeToast(_ t: String?) {
        guard let t else { return }
        services.showToast(t)
        vm.consumeToast()
    }

    private func consumeRefresh(_ r: RefreshResult?) {
        guard let r else { return }
        services.showToast(r.toastText)
        vm.refreshResult.consume()
    }
}
