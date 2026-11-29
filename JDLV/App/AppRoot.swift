import SwiftUI
import UIKit
import JDLVCore

// 门禁顺序（07 §A2，顺序即优先级）：lock → !ready → setup → AppRoot。
// 主题应用（13 §A.4）：theme_name/theme_accent → Theme.palette + accentOf → AppTheme 注入
// environment（替换 P1 的 fallback）。
// P8：AppRoot 接 Router（每 Tab 独立 NavigationStack）+ 离线/恢复横幅 + 全局 Toast；
//     二级页一律 .toolbar(.hidden, for: .tabBar)（底栏仅顶层 route 显示，07 A3）。

// MARK: - 门禁（lock → ready → setup → 主界面）

struct AppGate: View {
    // DEBUG 演示模式：自带合成数据源，首启门禁无意义 → 直接进主页（UI 测试/截图依赖）。
    // A8/R8：唯一判定 LaunchMode（严格 -JDLV_DEMO 1）；Release 恒生产。
    static var isDemoMode: Bool {
        #if DEBUG
        LaunchMode.current == .demo
        #else
        false
        #endif
    }

    @EnvironmentObject private var store: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    // R6 SEG-01：首启流程显式状态 —— loaded 后冻结初值；800ms 防抖 autoSave 改变
    // setupRequired 不再单独翻动门禁，仅「完成配置并进入」可结束首启流程。
    @State private var setupFlow: Bool? = nil

    var body: some View {
        let s = store.settings
        // lock 判定（A2）：lockEnabled && (lockType == "biometric" || lockSecret 非空)
        let lockNeeded = s.lockEnabled && (s.lockType == "biometric" || !s.lockSecret.isEmpty)
        let theme = AppTheme(
            pal: Theme.palette(themeName: s.themeName, systemDark: colorScheme == .dark),
            accentHex: Theme.accentOf(s.themeAccent))
        // nil = 尚未冻结（首帧）→ 回退实时值；loaded 后由 onAppear/onChange 冻结
        let inSetup = setupFlow ?? store.setupRequired

        Group {
            if lockNeeded && !store.unlocked {
                LockView(
                    type: s.lockType.isEmpty ? "pin" : s.lockType,
                    secret: s.lockSecret,
                    onUnlock: { store.markUnlocked() }
                )
            } else if !store.loaded {
                // A2 #2：!ready → 全屏居中转圈（iOS 同步载入，仅瞬态）
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.bg0.ignoresSafeArea())
            } else if !Self.isDemoMode && inSetup {
                FirstRunSetupView(onDone: { setupFlow = false })
            } else {
                AppRoot()
            }
        }
        .tint(theme.accent)
        .environment(\.appTheme, theme)
        .onAppear {
            // R6 SEG-01：冻结首启门禁初值，防抖落盘不再驱动门禁换页
            if setupFlow == nil && store.loaded { setupFlow = store.setupRequired }
        }
        .onChange(of: store.loaded) { loaded in
            if loaded && setupFlow == nil { setupFlow = store.setupRequired }
        }
    }
}

// MARK: - 首启引导（P12：「去设置」直接进完整设置页）

/// 顶部横幅逐字「首次使用 · 请配置数据源」+ 极简说明卡 + 「去设置」按钮；
/// P12 起「去设置」进入完整设置页（SettingsView firstRun 路径，① 数据源自动展开），
/// 保存后 setupRequired 转 false → 门禁直接进主页（≤3s，无需重启进程）。
struct FirstRunSetupView: View {
    @EnvironmentObject private var store: SettingsStore
    @Environment(\.appTheme) private var theme

    /// R6 SEG-01：完成回调 —— 仅「完成配置并进入」按钮经 flush+校验后触发
    var onDone: () -> Void = {}
    @State private var showSettings = false
    @State private var completing = false
    @State private var incompleteError = false

    var body: some View {
        VStack(spacing: 0) {
            Text("首次使用 · 请配置数据源")
                .font(.system(size: 13))
                .foregroundColor(theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(theme.accent.opacity(0.20))
            if showSettings {
                SettingsView(firstRun: true)
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        explanationCard
                    }
                    .padding(16)
                }
            }
            doneBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg0.ignoresSafeArea())
    }

    // MARK: R6 SEG-01：底部固定完成条（flush 防抖链 → 按权威值校验 → 通过才 onDone）

    private var doneBar: some View {
        VStack(spacing: 8) {
            if incompleteError {
                AppText("配置不完整：请检查主机 / 端口 / 账号 / 密码 / 库名",
                        lvl: .bodyS, color: theme.red, maxLines: 2)
                    .padding(.horizontal, 16)
                    .accessibilityIdentifier("first_run_done_error")
            }
            SettingsActionButton(title: "完成配置并进入",
                                 busyTitle: "保存中…",
                                 busy: completing,
                                 filled: true,
                                 id: "first_run_done") {
                completeSetup()
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
        .background(theme.bg0.ignoresSafeArea(edges: .bottom))
    }

    private func completeSetup() {
        guard !completing else { return }
        incompleteError = false
        completing = true
        Task { @MainActor in
            await store.flushPendingEdits()
            completing = false
            if store.setupRequired {
                incompleteError = true
            } else {
                onDone()
            }
        }
    }

    // MARK: 说明卡 + 去设置

    private var explanationCard: some View {
        VStack(spacing: 12) {
            Text("JDLV Mobile · 远程库只读浏览客户端")
                .font(.system(size: Tx.titleM.size, weight: .semibold))
                .foregroundColor(theme.text)
            Text("与桌面端共用远程 MySQL; 数据源配置仅保存在本机")
                .font(.system(size: Tx.meta.size))
                .foregroundColor(theme.text2)
                .multilineTextAlignment(.center)
            Button {
                showSettings = true
            } label: {
                Text("去设置")
                    .font(.system(size: Tx.body.size, weight: .medium))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(RoundedRectangle(cornerRadius: 12).fill(theme.accent))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("first_run_go_settings")
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.bg1))
    }
}

// MARK: - 主界面（6 Tab + 每 Tab 独立 NavigationStack + 横幅/Toast）

struct AppRoot: View {
    @Environment(\.appTheme) private var theme
    @StateObject private var router = Router()
    @StateObject private var services = AppServices.shared

    // R7 P2：Tab 容器只渲染当前 route（隐藏页不再参与布局/跑图片/滚动监听）；
    // 各 Tab 根页 VM 上提到此 —— 切 Tab 不重建 VM、列表/筛选/导航状态全部保留；
    // 每 Tab 的 path 仍在 Router（返回时二级栈不丢）。
    @StateObject private var searchVM = SearchVM.makeDefault(
        isOnline: { !AppServices.shared.offlineJdb })
    @StateObject private var browseVM = BrowseVM()
    @StateObject private var actorsVM = ActorsVM.makeDefault()
    @StateObject private var shtVM = ShtVM()
    @StateObject private var favsVM = FavsVM.makeDefault()

    private struct TabDef {
        let route: String
        let label: String
        let icon: String
    }

    // 图标与 Android outlined/filled 语义对应（SF Symbols）
    private static let tabs: [TabDef] = [
        TabDef(route: "search", label: "搜索", icon: "magnifyingglass"),
        TabDef(route: "browse", label: "浏览", icon: "square.grid.2x2"),
        TabDef(route: "actors", label: "女优", icon: "face.smiling"),
        TabDef(route: "sht", label: "98t", icon: "bubble.left.and.bubble.right"),
        TabDef(route: "favs", label: "收藏", icon: "star"),
        TabDef(route: "settings", label: "设置", icon: "gearshape"),
    ]

    var body: some View {
        // 自定义底栏（对齐 Android TOP_DESTS）：UITabBarController 在 >5 个 tab 时
        // 折叠成「更多」，Android 6 Tab 1:1 需要自绘；二级页隐藏底栏（导航不变量）。
        ZStack(alignment: .bottom) {
            // 内容层：只渲染当前 Tab 的 NavigationStack（R7 P2，替换 opacity 常驻）。
            // path 数据驱动：切 Tab = path 绑定换到目标 Tab 的独立 path（二级栈保留），
            // 根页视图由 tabRoot(router.tab) 切换，VM 均为 AppRoot @StateObject（不重建）。
            NavigationStack(path: pathBinding(router.tab)) {
                tabRoot(router.tab, label: Self.tabLabel(router.tab))
                    // R7 P3：accessibilityHidden 已移除 —— 该标记与 SettingsUITests 的
                    // AX 快照超时强相关（run 44208464147/44377107733/44425348724 三次
                    // 复现）；其原本防的「Top250 降级源误收首页横滑卡」已由
                    // t250row_N contain 锚点 + 入口 scrollUntilVisible 根治
                    // （各审计页 collect 正源命中，降级源不再触发），hidden 无存在必要。
                    .navigationDestination(for: Route.self) { route in
                        RouteDestination(route: route)
                    }
            }
            // 顶部横幅（内容之上、Tab 内容顶部；离线按库粒度 + 恢复 6s 自消）
            VStack(spacing: 0) {
                OfflineBanner(offlineJdb: services.offlineJdb, offlineSht: services.offlineSht)
                if services.restored {
                    RestoredBanner()
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: services.restored)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .safeAreaInset(edge: .bottom) {
            if !anyPathActive {
                RootTabBar(theme: theme, tabs: Self.tabs,
                           selected: router.tab,
                           onSelect: { router.tab = $0 })
                    .transition(.move(edge: .bottom))
            }
        }
        .environmentObject(router)
        .environmentObject(services)
        // R4 P5：自绘 TabBar 避让（56 = 48 控件 + 8 余量；详情页 push 后 TabBar 隐藏，
        // 详情页 FAB 显式传 0）
        .environment(\.tabBarInset, 56)
        // A5/R5：进入主界面时把 Core 分库离线标记并入横幅（网络迁移路径之外的增量同步）
        .onAppear {
            services.syncOfflineFlags(networkOnline: NetworkMonitor.shared.online)
            // R4 P3：启动区间开始（HomeView 首屏数据到达时 end）
            PerfSignposts.beginLaunchOnce()
            // R7 P2：启动后 10s 主线程卡顿 watchdog（>100ms 停顿计数；到期输出 hitchCount）
            PerfSignposts.startHitchWatch(seconds: 10)
        }
        // 全局 Toast（SnackbarHost 对位）
        .overlay { ToastHost(services: services) }
        .tint(theme.accent)
        .animation(.easeInOut(duration: 0.15), value: anyPathActive)
    }

    /// 任一 Tab 的导航栈非空 = 二级页压栈中 → 隐藏底栏（导航不变量）
    private var anyPathActive: Bool {
        !router.searchPath.isEmpty || !router.browsePath.isEmpty ||
        !router.actorsPath.isEmpty || !router.shtPath.isEmpty ||
        !router.favsPath.isEmpty || !router.settingsPath.isEmpty
    }

    /// 自绘底栏（Android TopDest 对位；最小触控 48pt；选中 = accent）
    private struct RootTabBar: View {
        let theme: AppTheme
        let tabs: [TabDef]
        let selected: String
        let onSelect: (String) -> Void

        var body: some View {
            HStack(spacing: 0) {
                ForEach(tabs, id: \.route) { t in
                    Button {
                        onSelect(t.route)
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: t.icon)
                                .font(.system(size: 20, weight: selected == t.route ? .semibold : .regular))
                            Text(t.label)
                                .font(.system(size: 10, weight: selected == t.route ? .semibold : .regular))
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .foregroundColor(selected == t.route ? theme.accent : theme.text2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tab_\(t.route)")
                    .accessibilityLabel(t.label)
                }
            }
            .background(theme.bg1.ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Rectangle().fill(theme.line).frame(height: 0.5) }
        }
    }

    // MARK: 每 Tab 独立 path（Tab 切换保留状态；单实例栈）

    private func pathBinding(_ tabName: String) -> Binding<[Route]> {
        switch tabName {
        case "browse": return $router.browsePath
        case "actors": return $router.actorsPath
        case "sht": return $router.shtPath
        case "favs": return $router.favsPath
        case "settings": return $router.settingsPath
        default: return $router.searchPath
        }
    }

    /// 当前 Tab 的显示名（占位根用；正常 6 Tab 不走 default）
    static func tabLabel(_ route: String) -> String {
        tabs.first(where: { $0.route == route })?.label ?? route
    }

    @ViewBuilder
    private func tabRoot(_ tabName: String, label: String) -> some View {
        switch tabName {
        case "search":
            HomeView(vm: searchVM)   // P9a：首页三段态 + 搜索态（Features/Search/HomeView.swift）
        case "browse":
            BrowseView(vm: browseVM)   // P9b：浏览页（toolbar/筛选/网格/翻页）
        case "actors":
            ActorsView(vm: actorsVM)   // P9c：女优列表（3 列 1:1 / 搜索 / 排序）
        case "sht":
            ShtView(vm: shtVM)   // P9d：98t 列表（Features/Sht/ShtView.swift）
        case "favs":
            FavsView(vm: favsVM)   // P9e：收藏三 tab（Features/Favs/FavsView.swift）
        case "settings":
            SettingsView()   // P12：设置页全量（Features/Settings；11 分组卡 + 诊断）
        default:
            TabPlaceholderRoot(tab: tabName, label: label)
        }
    }
}

// MARK: - 影片/女优详情占位（P8）已由 Features/MovieDetail / Features/Actors 接管（P9c）

// MARK: - 其余 Tab 根占位（P9 各列表页接入）

private struct TabPlaceholderRoot: View {
    @Environment(\.appTheme) private var theme
    let tab: String
    let label: String

    var body: some View {
        ZStack {
            theme.bg0.ignoresSafeArea()
            VStack(spacing: 8) {
                AppText(label, lvl: .titleM)
                AppText(AppCopy.p9Placeholder, lvl: .meta)
            }
        }
        .accessibilityIdentifier("tab_root_\(tab)")
    }
}

// MARK: - 二级路由目的地（一律隐藏 TabBar）

private struct RouteDestination: View {
    let route: Route

    var body: some View {
        Group {
            switch route {
            case .movie(let mid):
                MovieDetailView(mid: mid)   // P9c：影片详情（Features/MovieDetail）
            case .actor(let aid):
                ActorDetailView(aid: aid)   // P9c：女优详情（Features/Actors）
            case .shtThread(let tid):
                ShtDetailView(tid: tid)   // P9d：帖子详情（Features/Sht；Reader/灯箱/复制收藏）
            case .articles:
                ArticlesView()   // P9e：资讯列表（Features/Articles；分类 chips + 搜索 + 行卡）
            case .article(let aid):
                ArticleDetailView(aid: aid)   // P9e：资讯详情（16:9 封面 + 分块正文 + 番号可点）
            case .hotreviews:
                HotReviewsView()   // P9e：热评（周期/批次 chips + 行卡 + 弹层）
            case .top250:
                Top250View()   // P9e：TOP250（自绘顶栏 + 年份 chips + MovieCard 网格）
            case .rankings:
                RankingsView()   // ★ R8：榜单（family/榜单 chips + Top250Row/ActorCard）
            case .lookup(let payload):
                LookupView(payload: payload)   // P9b：反查结果页（独立 VM + skipBind）
            }
        }
        // 二级页隐藏底栏：由 AppRoot.anyPathActive 控制（自绘底栏）
    }
}

// MARK: - 反查占位（payload 解码 LookupSpec；解码失败兜底空态，10 §6.2）

private struct LookupPlaceholder: View {
    @Environment(\.appTheme) private var theme
    let payload: String

    var body: some View {
        Group {
            if let spec = LookupCodec.decode(payload) {
                ZStack {
                    theme.bg0.ignoresSafeArea()
                    VStack(spacing: 8) {
                        AppText(spec.label, lvl: .titleM)
                        AppText(AppCopy.p9Placeholder, lvl: .meta)
                    }
                }
                .navigationTitle(spec.label)
            } else {
                EmptyBox(text: AppCopy.lookupInvalid, hint: AppCopy.lookupInvalidHint)
                    .navigationTitle(AppCopy.lookupDefaultLabel)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("secondary_page")
    }
}

// MARK: - 通用二级占位页

private struct SecondaryPlaceholder: View {
    @Environment(\.appTheme) private var theme
    let title: String
    let subtitle: String

    var body: some View {
        ZStack {
            theme.bg0.ignoresSafeArea()
            VStack(spacing: 8) {
                AppText(title, lvl: .titleM)
                AppText(subtitle, lvl: .meta)
                AppText(AppCopy.p9Placeholder, lvl: .meta)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("secondary_page")
    }
}
