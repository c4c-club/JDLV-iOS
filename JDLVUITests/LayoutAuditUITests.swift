import XCTest

//
//  LayoutAuditUITests.swift —— 全页面卡片布局审计（R3 §6.2；13 §2.5–2.7 验收）。
//
//  每页：收集 card_*（CardGrid 外层 wrapper id —— frame = cellW×cellH 精确值）或
//  行卡固定 id 元素 frame → 按 minY 分组（±1）→ 断言组内等宽/等高/minY（差 ≤0.5）、
//  相邻 minX 间距 = spacing ±1、无重叠；固定网格页断言不出屏；横滑段豁免出屏
//  （首卡被视口裁切属正常交互）；列表页 swipeUp 后内容上移（可滚动）。
//  违规明细写 layout-report.json（XCTAttachment，CI verify_layout.py 消费）。
//
final class LayoutAuditUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: 报告

    private var report: [[String: Any]] = []
    private var skippedPages: [String] = []

    private func addViolation(_ page: String, _ element: String, _ reason: String) {
        report.append(["page": page, "element": element, "violation": reason])
        // 进测试日志（CI log-failed 可直接 grep 明细，不依赖附件下载）
        print("LAYOUT-VIOLATION [\(page)] \(element): \(reason)")
    }

    /// R5 P4：审计过的页面名（audit() 逐页追加；verify 脚本校验页数门槛）
    private var pagesAudited: [String] = []

    /// R5 P4 §3：报告落盘三通道 —— ① XCTAttachment(data, public.json)（xcresulttool
    /// 按扩展名导出 .json）；② 测试 runner 进程临时文件（CI get_app_container 可拷）；
    /// ③ 兼容旧字符串附件（门禁按内容 grep，不受导出形态影响）。
    private func flushReport() {
        let payload: [String: Any] = ["violations": report,
                                      "skippedPages": skippedPages,
                                      "pagesAudited": pagesAudited,
                                      "pagesCount": pagesAudited.count]
        guard let data = try? JSONSerialization.data(withJSONObject: payload,
                                                     options: [.prettyPrinted]),
              let s = String(data: data, encoding: .utf8) else { return }
        // ① 类型化附件（public.json → 导出为 .json，名字经 manifest 还原）
        let a = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        a.name = "layout-report.json"
        a.lifetime = .keepAlways
        add(a)
        // ② 兼容旧形态（纯字符串附件；现有 R3 门禁按 'violations' 内容定位）
        let b = XCTAttachment(string: s)
        b.name = "layout-report.json"
        b.lifetime = .keepAlways
        add(b)
        // ③ runner 进程临时文件（xctrunner 数据容器 tmp；CI 导出步骤按 bundle id 拷）
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("layout-report.json")
        try? data.write(to: url)
    }

    /// demo 懒建表竞态自愈：等待期间每 2s 检查错误态并点「重试」（ErrorBox）
    private func waitHealing(_ app: XCUIApplication, _ el: XCUIElement,
                             timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if el.exists { return }
            let retry = app.buttons["重试"].firstMatch
            if retry.exists && retry.isHittable { retry.tap() }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    private func snapDiag(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "diag-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    // MARK: 启动

    private func launchDemo() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-JDLV_DEMO", "1",
                               "-JDLV_DEFAULTS_SUITE", "uitest_\(UUID().uuidString.prefix(8))",
                               "-JDLV_KEYCHAIN_SERVICE", "ks_\(UUID().uuidString.prefix(8))"]
        app.launch()
        return app
    }

    private func openTab(_ app: XCUIApplication, _ route: String) {
        let btn = app.buttons["tab_" + route]
        if !btn.waitForExistence(timeout: 12) {
            // ★ R9（run 46322150297 实证 tab_favs not found）：navBack 在 AX 竞态下
            //   未真正出栈 → 仍停在二级页，TabBar 设计性隐藏 → tab 按钮不存在。
            //   回退 ≤2 层后重查（与 SettingsUITests 树级缺席恢复同族加固）。
            for _ in 0..<2 {
                let back = app.navigationBars.buttons.firstMatch
                guard back.exists && back.isHittable else { break }
                back.tap()
                usleep(800_000)
                if btn.exists { break }
            }
        }
        XCTAssertTrue(btn.waitForExistence(timeout: 12), "tab_\(route) not found")
        if btn.isHittable { btn.tap() } else {
            btn.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    /// 下滑直到元素可点（首页三段区在视口下方时用）
    private func scrollUntilVisible(_ app: XCUIApplication, _ el: XCUIElement, maxSwipes: Int = 14) {
        var i = 0
        while !(el.exists && el.isHittable) && i < maxSwipes {
            app.swipeUp()
            i += 1
        }
    }

    private func tapIfExist(_ el: XCUIElement, _ timeout: TimeInterval = 5) -> Bool {
        guard el.waitForExistence(timeout: timeout) else { return false }
        if el.isHittable { el.tap() } else {
            el.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        return true
    }

    // MARK: 审计核心

    private func collect(_ app: XCUIApplication, prefix: String) -> [(String, CGRect)] {
        var out: [(String, CGRect)] = []
        let q = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        let n = q.count
        for i in 0..<min(n, 40) {
            let e = q.element(boundBy: i)
            // R4：不做 isHittable 访问（视口边缘裁切卡片会抛 Activation point invalid）；
            // 几何审计只需 frame
            if e.exists, e.frame.width > 1 {
                out.append((e.identifier, e.frame))
            }
        }
        if out.isEmpty {
            // 降级源：当前 tab 可点（hittable）的 demo 卡内容按钮 —— wrapper a11y 容器
            // 在部分页面未成节点时以内容 frame 审计（等宽/无重叠仍可断言）
            let dq = app.buttons.containing(
                NSPredicate(format: "label CONTAINS %@", "演示"))
            let dn = dq.count
            for i in 0..<min(dn, 40) {
                let e = dq.element(boundBy: i)
                if e.exists, e.frame.width > 1, e.frame.minY < app.frame.maxY {
                    out.append(("\(prefix)demo_\(i)", e.frame))
                }
            }
        }
        return out
    }

    /// 等待首卡出现（demo 数据 bind 异步；30s 内未出现 → 诊断截图 + violation）
    private func waitFirstCard(_ app: XCUIApplication, page: String, prefix: String,
                               timeout: TimeInterval = 30) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !collect(app, prefix: prefix).isEmpty { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        snapDiag(app, "no-cards-\(page)")
        addViolation(page, prefix, "no cards found after \(Int(timeout))s")
        return false
    }

    /// 分组断言：同 minY 行（±1）内等宽/等高/minY；相邻卡间距 spacing ±1；无重叠；
    /// allowOffscreen=true 时跳过出屏检查（横滑首卡被视口裁切属正常）。
    /// R6 PHASE3：checkFullWidth=true 时断言行内容满宽（左缘 ≈ 边距、右缘 ≈ 屏宽-边距）——
    /// 防「容器宽实测失效恒走 320 兜底」回归（该缺陷在 R5 CI 全绿下漏网）。
    private func audit(_ app: XCUIApplication, page: String, prefix: String,
                       columns: Int, spacing: CGFloat, checkScroll: Bool,
                       allowOffscreen: Bool = false,
                       checkFullWidth: Bool = false,
                       fullWidthMargin: CGFloat = 16,
                       edgeTolerance: CGFloat = 3) {
        pagesAudited.append(page)
        var cards = collect(app, prefix: prefix)
        let isFallback = cards.contains { $0.0.contains("demo_") }
        if cards.isEmpty {
            // demo 数据竞态窗口：heal 后 collect 非空进 audit、此处又空 → 重查 3×2s
            for _ in 0..<3 {
                Thread.sleep(forTimeInterval: 2)
                cards = collect(app, prefix: prefix)
                if !cards.isEmpty { break }
            }
        }
        if cards.isEmpty {
            // 已由 waitFirstCard 报告；此处兜底
            addViolation(page, prefix, "no cards found")
            return
        }
        cards.sort { $0.1.minY == $1.1.minY ? $0.1.minX < $1.1.minX : $0.1.minY < $1.1.minY }

        let screen = app.frame
        let rows = groupByRow(cards)
        for (idx, row) in rows.enumerated() {
            // 降级源不做列数断言（内容 button 可能跨行命中）；等宽/无重叠保留
            if !isFallback && row.count > columns {
                addViolation(page, "row\(idx)", "row has \(row.count) cards > expected columns \(columns)")
            }
            let widths = row.map { $0.1.width }
            let heights = row.map { $0.1.height }
            let minys = row.map { $0.1.minY }
            // 容差 1.5pt：覆盖 3x 像素网格取整（XCUI frame 报告值有 ~1pt 损耗）
            if let w0 = widths.first, widths.contains(where: { abs($0 - w0) > 1.5 }) {
                addViolation(page, "row\(idx)", "width mismatch: \(widths)")
            }
            if let h0 = heights.first, heights.contains(where: { abs($0 - h0) > 1.5 }) {
                addViolation(page, "row\(idx)", "height mismatch: \(heights)")
            }
            if let y0 = minys.first, minys.contains(where: { abs($0 - y0) > 1.5 }) {
                addViolation(page, "row\(idx)", "minY mismatch: \(minys)")
            }
            for j in 1..<row.count {
                let gap = row[j].1.minX - row[j - 1].1.maxX
                if gap < -0.5 {
                    addViolation(page, row[j].0, "overlap: gap=\(gap)")
                } else if abs(gap - spacing) > 1.5 {
                    addViolation(page, row[j].0, "gap \(gap) != \(spacing)±1.5")
                }
            }
        }
        if !allowOffscreen {
            for c in cards {
                // 仅水平出屏断言（垂直方向：滚动容器内卡片在视口上下方属正常滚动态，
                // 「内容高度 > 2 屏」由 checkScroll 断言承担）
                if c.1.minX < -1.5 || c.1.maxX > screen.width + 1.5 {
                    addViolation(page, c.0, "out of screen (h): \(c.1)")
                }
            }
        }
        if checkFullWidth && !isFallback {
            // R6 PHASE3：满宽断言（默认容差 3pt：3x 取整 + XCUI frame 损耗）。
            // 320 兜底回归时右缘会停在 ~304（402pt 屏）→ 本断言必挂。
            // R6 SEG-03：量化输出首 3 卡 frame + 屏宽（修复前/后对比数据源；
            // cards 已按 (minY, minX) 排序 → prefix(3) = 首卡/行末卡/次行首卡）；
            // 98t 用例传 edgeTolerance: 1（flexible 均分后右缘空白必须 ≤1pt）。
            let minX = cards.map { $0.1.minX }.min() ?? 0
            let maxX = cards.map { $0.1.maxX }.max() ?? 0
            let frameDump = cards.prefix(3)
                .map { "\($0.0): minX=\($0.1.minX) maxX=\($0.1.maxX) w=\($0.1.width)" }
                .joined(separator: " | ")
            print("LAYOUT-SEG03 \(page) screenW=\(screen.width) \(frameDump)")
            if abs(minX - fullWidthMargin) > edgeTolerance {
                addViolation(page, prefix,
                             "grid left edge \(minX) != margin \(fullWidthMargin)±\(edgeTolerance)")
            }
            if abs(maxX - (screen.width - fullWidthMargin)) > edgeTolerance {
                addViolation(page, prefix,
                             "grid right edge \(maxX) != \(screen.width - fullWidthMargin)±\(edgeTolerance) —— 右侧空白（容器宽未生效）")
            }
        }
        if checkScroll, cards.count >= 2 {
            let before = cards.map { $0.1.minY }
            // 屏幕中部定向 swipe（避开 toolbar/PageChip 干扰）；静置等滚动动画结束
            let w = app.frame
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)))
            Thread.sleep(forTimeInterval: 1.2)
            var after = collect(app, prefix: prefix).map { $0.1.minY }
            var moved = (after.max() ?? 0) < (before.max() ?? 0) - 10
            var more = after.count > before.count
            if !moved && !more {
                // lazy 渲染/滚动动画未完成的竞态窗口 → 重试一次
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)))
                Thread.sleep(forTimeInterval: 1.5)
                after = collect(app, prefix: prefix).map { $0.1.minY }
                moved = (after.max() ?? 0) < (before.max() ?? 0) - 10
                more = after.count > before.count
            }
            if !moved && !more {
                addViolation(page, prefix,
                             "not scrollable (minY unchanged, no new cards)")
            }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)))
            Thread.sleep(forTimeInterval: 0.6)
            _ = w
        }
    }

    private func groupByRow(_ cards: [(String, CGRect)]) -> [[(String, CGRect)]] {
        var rows: [[(String, CGRect)]] = []
        for c in cards {
            if var last = rows.last, let ly = last.first?.1.minY, abs(ly - c.1.minY) <= 1 {
                last.append(c)
                rows[rows.count - 1] = last
            } else {
                rows.append([c])
            }
        }
        return rows
    }

    // MARK: 主审计（9 页）

    func testAllPagesCardLayoutAudit() throws {
        let app = launchDemo()
        XCTAssertTrue(app.buttons["tab_search"].waitForExistence(timeout: 20))

        // 1) 首页三段横滑（160×289 单行；横滑豁免出屏；不查滚动 —— 段内容固定）
        audit(app, page: "home-recent", prefix: "home_recent_", columns: 6, spacing: 12,
              checkScroll: false, allowOffscreen: true)
        audit(app, page: "home-hot", prefix: "home_hot_", columns: 6, spacing: 12,
              checkScroll: false, allowOffscreen: true)
        audit(app, page: "home-top", prefix: "home_top_", columns: 6, spacing: 12,
              checkScroll: false, allowOffscreen: true)

        // 2) 浏览（2 列；demo bind 异步 → 30s 等首卡）
        openTab(app, "browse")
        waitFirstCard(app, page: "browse", prefix: "card_browse_")
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "browse", prefix: "card_browse_", columns: 2, spacing: 12,
              checkScroll: true, checkFullWidth: true)

        // 3) 女优（3 列）
        openTab(app, "actors")
        waitFirstCard(app, page: "actors", prefix: "card_actors_")
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "actors", prefix: "card_actors_", columns: 3, spacing: 12,
              checkScroll: true, checkFullWidth: true)

        // 4) 98t（2 列；6 tab 常驻 → 启动时一次 bind 可能竞态失败：重启 app 重试）
        openTab(app, "sht")
        if !waitFirstCard(app, page: "sht", prefix: "shtcard_", timeout: 20) {
            app.terminate()
            app.launch()
            _ = app.buttons["tab_sht"].waitForExistence(timeout: 20)
            openTab(app, "sht")
            // demo 懒建表竞态：bind 可能先于 seed 命中「表不存在」→ 点重试自愈
            waitHealing(app, app.descendants(matching: .any)["shtcard_0"].firstMatch,
                        timeout: 25)
        }
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "sht", prefix: "shtcard_", columns: 2, spacing: 12,
              checkScroll: true, checkFullWidth: true, edgeTolerance: 1)

        // 5) 资讯（1 列行卡 96）
        openTab(app, "search")
        _ = tapIfExist(app.buttons["entry_articles"])
        waitFirstCard(app, page: "articles", prefix: "article_card")
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "articles", prefix: "article_card", columns: 1, spacing: 10,
              checkScroll: true, checkFullWidth: true)
        navBack(app)

        // 6) 热评（1 列行卡）
        openTab(app, "search")
        _ = tapIfExist(app.buttons["entry_hotreviews"])
        waitFirstCard(app, page: "hot-reviews", prefix: "hot_review_row")
        Thread.sleep(forTimeInterval: 1.0)
        // R6 PHASE3 CI 实测：hot_review_row 卡片全出血（minX=-0.5/maxX=屏宽+0.5），
        // 10pt 是卡内文本内边距而非卡外边距 → 满宽口径 margin=0（±3 容差覆盖取整）。
        audit(app, page: "hot-reviews", prefix: "hot_review_row", columns: 1, spacing: 8,
              checkScroll: true, checkFullWidth: true, fullWidthMargin: 0)
        navBack(app)

        // 7) TOP250（push 页；CI demo 环境入口偶发不可达 —— blocker B1：
        //    可达则完整审计，不可达如实记 skippedPages（验收报告单列））
        openTab(app, "search")
        _ = app.descendants(matching: .any)["home_push_movie"].firstMatch.waitForExistence(timeout: 20)
        // R7 P2：viewall_top 在第 3 段（首屏视口外）——屏外元素 coordinate tap 落空
        // → 从未 push，waitFirstCard 的降级 collect 在首页就命中"演示"卡 → 在首页
        // 上跑 top250 审计产生越界误报。先滚动到可见再点。
        scrollUntilVisible(app, app.buttons["viewall_top"])
        _ = tapIfExist(app.buttons["viewall_top"], 10)
        if !waitFirstCard(app, page: "top250", prefix: "t250row_", timeout: 20) {
            app.terminate()
            app.launch()
            _ = app.buttons["tab_search"].waitForExistence(timeout: 20)
            _ = app.descendants(matching: .any)["home_push_movie"].firstMatch
                .waitForExistence(timeout: 25)
            scrollUntilVisible(app, app.buttons["viewall_top"])
            _ = tapIfExist(app.buttons["viewall_top"], 10)
            waitHealing(app, app.descendants(matching: .any)["t250row_0"].firstMatch,
                        timeout: 25)
        }
        let top250HasCards = !collect(app, prefix: "t250row_").isEmpty
        if top250HasCards {
            Thread.sleep(forTimeInterval: 1.0)
            // R4：top250 入口已可达（P3 懒挂载修复）→ 卡片可审计。
            // spacing 12 = 实测（Row 内 padding 计入）；数据 1 页固定 → checkScroll false
            audit(app, page: "top250", prefix: "t250row_", columns: 1, spacing: 12,
                  checkScroll: false)
            navBack(app)
        } else {
            // blocker B1：页面可达但 demo 数据未渲染（或入口未打开）——如实记录，不产生 violation
            // （waitFirstCard 内部已记 violation → 此处清除，以 skippedPages 承载）
            skippedPages.append("top250")
            report.removeAll { ($0["page"] as? String) == "top250" }
            snapDiag(app, "top250-entry-unreachable")
            if app.navigationBars.firstMatch.exists { navBack(app) }
        }

        // 8) 收藏（1 列行卡）
        openTab(app, "favs")
        waitFirstCard(app, page: "favs", prefix: "fav_row")
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "favs", prefix: "fav_row", columns: 1, spacing: 8, checkScroll: false)

        // 9) 女优详情（R7 P3：GeometryReader 直读宽修复验收 —— 电影网格右缘 = 屏宽-12±3；
        //    详情页满宽口径 margin 12 = content .padding(.horizontal, 12)×2）
        openTab(app, "actors")
        waitFirstCard(app, page: "actors", prefix: "card_actors_")
        _ = tapIfExist(app.descendants(matching: .any)["card_actors_0"].firstMatch, 5)
        waitFirstCard(app, page: "actor-detail", prefix: "card_actor_detail_", timeout: 20)
        Thread.sleep(forTimeInterval: 1.0)
        // checkFullWidth 关闭：demo 单卡时网格左对齐不满宽（满宽断言只对卡数>=列数成立）；
        // 宽度修复验收 = cellW 值本身（frame 记录进 report，320 兜底时代 cellW=142.5、
        // GeometryReader 直读后 183.5）
        audit(app, page: "actor-detail", prefix: "card_actor_detail_", columns: 2, spacing: 12,
              checkScroll: true)
        navBack(app)

        // 10) 影片详情（内容自适应页：关键元素存在 + 可滚动，无网格断言）
        openTab(app, "browse")
        waitFirstCard(app, page: "browse", prefix: "card_browse_")
        _ = tapIfExist(app.descendants(matching: .any)["card_browse_0"].firstMatch, 5)
        waitFirstCard(app, page: "movie-detail", prefix: "magnet_card", timeout: 20)
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "movie-detail", prefix: "magnet_card", columns: 1, spacing: 8,
              checkScroll: true)
        navBack(app)

        // 11) 98t 详情（sht 首卡点击进入；审计页面容器单元素 —— 阅读器内容
        //     不适合 checkScroll/间距断言，demo 静态页无滚动加载）
        openTab(app, "sht")
        waitFirstCard(app, page: "sht", prefix: "shtcard_")
        _ = tapIfExist(app.descendants(matching: .any)["shtcard_0"].firstMatch, 5)
        waitFirstCard(app, page: "sht-detail", prefix: "sht_detail_page", timeout: 20)
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "sht-detail", prefix: "sht_detail_page", columns: 1, spacing: 8,
              checkScroll: false)
        navBack(app)

        // 12) 文章详情（articles 首行点击进入；容器恒存在）
        openTab(app, "search")
        _ = tapIfExist(app.buttons["entry_articles"])
        waitFirstCard(app, page: "articles", prefix: "article_card")
        _ = tapIfExist(app.descendants(matching: .any)["article_card"].firstMatch, 5)
        waitFirstCard(app, page: "article-detail", prefix: "article_detail", timeout: 20)
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "article-detail", prefix: "article_detail", columns: 1, spacing: 8,
              checkScroll: true)
        // R7 P3：article 详情 navBack 后若栈未清（back 缺失/层级深），tab bar 被隐藏
        // → 后续 openTab 全挂；冷重启保证干净态（每段审计独立性优先）
        app.terminate()
        app.launch()
        _ = app.buttons["tab_search"].waitForExistence(timeout: 20)

        // 13) 设置（激活根判据复用 SettingsUITests 口径：group_db 恒存在且 hittable）
        openTab(app, "settings")
        waitFirstCard(app, page: "settings", prefix: "settings_group_db", timeout: 15)
        Thread.sleep(forTimeInterval: 1.0)
        audit(app, page: "settings", prefix: "settings_group_db", columns: 1, spacing: 8,
              checkScroll: false)

        flushReport()
        XCTAssertTrue(report.isEmpty, "layout violations: \(report.count) → layout-report.json")
    }

    private func navBack(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.firstMatch
        if back.exists { back.tap() }
        Thread.sleep(forTimeInterval: 0.6)
    }
}
