import XCTest

//
//  SettingsUITests.swift —— P12 设置页走查（UI）。
//
//  - launch -JDLV_DEMO 1 → 进设置（首启门禁走「去设置」→ 完整设置页；已配置走「设置」tab）；
//  - 11 张分组卡逐组展开走查（无崩溃）；
//  - ⑧ 关于 → 开启「测试图片模式（调试）」开关 → 断言 accessibilityIdentifier
//    "testImageModeOn" 出现（★ P13 截图前置锚点）；
//  - 主题 chip 点击 → 保存三态行（无变化）出现。
//
final class SettingsUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchDemo() -> XCUIApplication {
        let app = XCUIApplication()
        // A9/R8：独立 defaults suite + 独立 Keychain service（防 testImgMode 等跨用例持久污染）
        app.launchArguments = ["-JDLV_DEMO", "1",
                               "-JDLV_DEFAULTS_SUITE", "uitest_\(UUID().uuidString.prefix(8))",
                               "-JDLV_KEYCHAIN_SERVICE", "ks_\(UUID().uuidString.prefix(8))"]
        app.launch()
        return app
    }

    /// 进入设置页（首启门禁「去设置」或主界面「设置」tab）。
    /// 返回【打开耗时】—— 从点击入口元素到 settings_page 出现（launch/门禁等待不计入，
    /// R5 P3：CI 上 "Setting up automation session" 曾占用 78s，计入会假阴超预算）。
    /// 扣除测试侧 1.0s AX 落定 sleep（测试基建开销，不属于应用打开延迟）。
    @discardableResult
    private func openSettings(_ app: XCUIApplication) -> TimeInterval {
        let settle: TimeInterval = 1.0
        let goSettings = app.buttons["first_run_go_settings"]
        if goSettings.waitForExistence(timeout: 8) {
            let openStart = Date()
            goSettings.tap()   // FirstRunSetup「去设置」→ P12 完整设置页
            // 首帧/构建落定（繁忙主线程上 AX 快照易超时：run 43338529818 walk :86）
            Thread.sleep(forTimeInterval: settle)
            assertSettingsPage(app)
            return max(0, Date().timeIntervalSince(openStart) - settle)
        } else {
            XCTAssertTrue(tabExists(app, "设置", "settings"), "设置 tab not found")
            let openStart = Date()
            tabLabeled(app, "设置", "settings").tap()
            Thread.sleep(forTimeInterval: settle)
            assertSettingsPage(app)
            return max(0, Date().timeIntervalSince(openStart) - settle)
        }
    }

    /// settings_page 断言 —— 必须是【激活根】（run 43480345138 diag-tree-hang 证据：
    /// .accessibilityHidden 不会把非激活 tab 根移出 AX 树，只查存在会假阳性）。
    /// 激活判据 = settings_group_db（首卡，恒存在）isHittable。
    private func assertSettingsPage(_ app: XCUIApplication) {
        let dbGroup = app.descendants(matching: .any)["settings_group_db"].firstMatch
        if dbGroup.waitForExistence(timeout: 8) && dbGroup.isHittable { return }
        let page = app.descendants(matching: .any)["settings_page"].firstMatch
        if page.waitForExistence(timeout: 5) && page.isHittable { return }
        // R7 P2：runner 进程 print 可靠进 CI 日志（被测 App 的 print 不可靠）——
        // 失败前落关键元素状态，定位「隐藏根干扰 or tab 未切换」。
        // 先取局部变量再插值：嵌套插值+三目会触发 type-check 超时（CI 实证）
        let gExists = dbGroup.exists
        let gHit = gExists ? dbGroup.isHittable : false
        let pExists = page.exists
        let pHit = pExists ? page.isHittable : false
        let tsBtn = app.buttons["tab_settings"].exists
        let seBtn = app.buttons["tab_search"].exists
        print("DIAG settings: group_db=\(gExists)/hit\(gHit) page=\(pExists)/hit\(pHit) tab_settings=\(tsBtn) tab_search=\(seBtn)")
        XCTAssertTrue(false, "settings page not active（隐藏根干扰或 tab 未切换）")
    }

    /// R5 P3：失败时附截图 + AX 树 dump（可复核，不盲猜）
    private func failWithDump(_ app: XCUIApplication, _ reason: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "diag-target-miss"
        shot.lifetime = .keepAlways
        add(shot)
        let dump = XCTAttachment(string: app.debugDescription)
        dump.name = "diag-tree-dump"
        dump.lifetime = .keepAlways
        add(dump)
        XCTFail(reason, file: file, line: line)
    }

    /// R5 P3：确定性滚动定位（替换旧 while !(exists && isHittable) —— 每次循环对全 app
    /// 重新求 AX 快照是 "Timed out while evaluating UI query" 的根因）。
    /// 1) waitForExistence(5)；2) 有限次 swipeUp（默认 ≤12，每次 0.2s），每步只查
    ///    exists + frame∩window（帧数据，不做 hittable 快照）；3) 找不到 → XCTFail+dump。
    @discardableResult
    /// 页面留白边缘拖拽（x=0.06 走卡片外边距；展开卡内层滚动区不吃该手势）
    private func edgeDrag(_ app: XCUIApplication, dyFrom: CGFloat, dyTo: CGFloat) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: dyFrom))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: dyTo))
        from.press(forDuration: 0.05, thenDragTo: to)
    }

    private func scrollToElement(_ app: XCUIApplication, _ el: XCUIElement,
                                 maxSwipes: Int = 12,
                                 file: StaticString = #filePath, line: UInt = #line) -> Bool {
        if !el.exists && !el.waitForExistence(timeout: 5) {
            // LazyVStack 未布局时元素不在树里 → 边滚边查
            for _ in 0..<maxSwipes {
                app.swipeUp()
                usleep(200_000)
                if el.exists { break }
            }
            // R6 PHASE4：设置卡由异步状态渲染（demo DB 探活未落定时整页无卡）——
            // 滑完仍未命中再给 4s 落定 + 二次短扫，run 43928658617
            // 「settings_group_db 12 swipes not found」实证（99s 快速失败）。
            // ★ R9：短扫升级为页面留白边缘拖拽（x=0.06 走卡片外边距）—— 走查中
            //   某组收起 tap 失手卡在展开态时，居中 swipe 会被展开卡内层滚动区吃掉，
            //   外层页面纹丝不动（run 46306616341/46316660980 双向扫均不中的实证）。
            if !el.waitForExistence(timeout: 4) {
                for _ in 0..<5 {
                    edgeDrag(app, dyFrom: 0.75, dyTo: 0.25)
                    usleep(400_000)
                    if el.exists { break }
                }
            }
            // ★ R9 末段双向回扫（先下滚后上滚，同走边缘）—— 覆盖「已滑过头」形态；
            //   对照实验（r8-control 46314422193，R8 同代码同镜像同晚同败 + 另一用例
            //   新失败）证明与 R9 应用代码无关，属负载相关用例脆弱性延续。
            if !el.waitForExistence(timeout: 4) {
                for _ in 0..<3 {
                    edgeDrag(app, dyFrom: 0.75, dyTo: 0.25)
                    usleep(400_000)
                    if el.exists { break }
                }
                if !el.exists {
                    for _ in 0..<5 {
                        edgeDrag(app, dyFrom: 0.25, dyTo: 0.75)
                        usleep(400_000)
                        if el.exists { break }
                    }
                }
            }
        }
        guard el.exists else {
            failWithDump(app, "\(el) not found after \(maxSwipes) swipes", file: file, line: line)
            return false
        }
        // R5 P3：按元素在视口上方/下方决定滑动方向（走查从页底回顶部找 db 卡需向上回滚）
        // R6 PHASE4：重定位循环每步先 waitForExistence(1) 重解一次查询再读 frame ——
        // 展开全组后 AX 树很重，直接读 frame 在 CI 上随机「snapshot 超时」（run
        // 43772468705/43900500096 两次 line:100 证据；该处无法捕获框架错误，
        // 只能降低单次快照成本 + 拉长步间沉降）。
        for _ in 0..<maxSwipes {
            usleep(600_000)
            if el.exists {
                let f = el.frame
                if f.intersects(app.frame) { return true }
                if f.maxY < 0 { app.swipeDown() } else { app.swipeUp() }
            }
            usleep(500_000)
        }
        // R5 P3 稳定确认：滚动惯性未停时 frame 会迁移 → tap 报 not-hittable
        // （run 43338529818 证据：ds_test_button 在视口内 tap 仍失败）。300ms 后仍在视口才通过。
        usleep(300_000)
        if el.exists && el.frame.intersects(app.frame) { return true }
        for _ in 0..<3 {
            let f = el.frame
            if f.intersects(app.frame) { return true }
            if f.maxY < 0 { app.swipeDown() } else { app.swipeUp() }
            usleep(400_000)
        }
        guard el.frame.intersects(app.frame) else {
            failWithDump(app, "\(el) found but outside window after \(maxSwipes) swipes",
                         file: file, line: line)
            return false
        }
        return true
    }

    private func group(_ app: XCUIApplication, _ key: String) -> XCUIElement {
        app.descendants(matching: .any)["settings_group_\(key)"].firstMatch
    }

    // MARK: 主走查：逐组展开 → ⑧关于 → 测试图片模式锚点

    func testSettingsWalkthroughAndTestImageModeAnchor() throws {
        let app = launchDemo()
        // R5 P3 预算测量：设置页打开耗时（点击入口 → settings_page 出现；
        // launch/门禁等待不计入 —— run 43331622094 证据：automation session 卡 78s
        // 计入后 13.34s 假阴超预算）
        let openSeconds = openSettings(app)
        XCTAssertTrue(openSeconds <= 6.0,
                      "设置页打开 \(String(format: "%.2f", openSeconds))s 超预算（5s + 20% 容差）")
        recordMeasured("settings_open_seconds", openSeconds)

        // ⑧ 关于先展开：about 在页面最底部；此刻所有组收起、页面短 → header 一屏可达。
        //    （先于 11 组全部展开的走查，避免深滚动 + toggle 状态歧义）
        // R3 问题 4：关于改为 AboutView 子页（NavigationLink）—— 测试图开关在子页 Form 内
        // R5 P3 预算测量：滚到底耗时（settings_group 卡全部收起态滚到 about 链接）
        let scrollStart = Date()
        let aboutLink = app.buttons["settings_about_link"].firstMatch
        // R5 P3：maxSwipes 12→9、步进 200→350ms —— 减少长滚动环的 AX 求值密度
        //（负载 runner 上快照 60s 硬超时：run 43557923415 / 43560675378 证据）
        XCTAssertTrue(scrollToElement(app, aboutLink, maxSwipes: 9),
                      "settings_about_link 定位失败")
        let scrollSeconds = Date().timeIntervalSince(scrollStart)
        XCTAssertTrue(scrollSeconds <= 18.0,
                      "滚到底 \(String(format: "%.2f", scrollSeconds))s 超预算（15s + 20% 容差）")
        recordMeasured("settings_scroll_bottom_seconds", scrollSeconds)

        // identifier 在头行按钮上（settings_about_link）→ 精确 tap，不再坐标兜底
        aboutLink.tap()
        // AppSwitchRow：id 在整行 Button 上（内层 Toggle id = switch_<label>）→ 双路查询
        var sw = app.buttons["about_testimg_switch"].firstMatch
        if !sw.exists { sw = app.switches["about_testimg_switch"].firstMatch }
        XCTAssertTrue(sw.waitForExistence(timeout: 8), "about_testimg_switch not found (DEBUG build expected)")
        XCTAssertTrue(scrollToElement(app, sw, maxSwipes: 10), "about_testimg_scroll fail")

        // 锚点可能已挂（前序 UI 测试持久化 testImgMode=true）→ 先查再点，避免 ON→OFF 抖动
        let anchorQuery = app.descendants(matching: .any)["testImageModeOn"].firstMatch
        if !anchorQuery.exists {
            // 点击开关（行按钮 / 行内 Toggle 均触发 onChange）→ 逐次点，锚点出现即停（≤4 次）
            for _ in 0..<4 {
                scrollToElement(app, sw, maxSwipes: 4)
                sw.tap()
                if anchorQuery.waitForExistence(timeout: 3) { break }
            }
        }
        // 状态不可预知（前序用例持久化 testImgMode + CollapsiblePref 展开态）：
        // 目标 = 点击后 switch value == "1"（AppSwitchRow 内层 Toggle 的 XCUI value）。
        // 锚点 text 的可见性由单测覆盖（testImgMode 持久化 + AboutCard 组合逻辑）。
        func switchOn() -> Bool {
            let on = app.switches.matching(NSPredicate(format: "value == %@", "1"))
            return on.count > 0
        }
        // anchor（✓ 测试图片模式生效中）为唯一准绳；switch value 因 Form 行 a11y 合并不可靠
        let anchorQ = app.descendants(matching: .any)["testImageModeOn"].firstMatch
        var anchorFound = anchorQ.exists
        if !anchorFound {
            for _ in 0..<6 {
                scrollToElement(app, sw, maxSwipes: 4)
                sw.tap()
                if anchorQ.waitForExistence(timeout: 4) { anchorFound = true; break }
                // 兜底：点行文本（Form 行整行可点）
                let rowText = app.staticTexts["测试图片模式（调试）"].firstMatch
                if rowText.exists && rowText.frame.intersects(app.frame) { rowText.tap() }
                if anchorQ.waitForExistence(timeout: 4) { anchorFound = true; break }
            }
        }
        XCTAssertTrue(anchorFound, "test image switch did not reach ON after taps")

        // 返回设置主页（R3：测试图开关在 About 子页；11 组走查在主页进行）
        app.navigationBars.buttons.firstMatch.exists
            ? app.navigationBars.buttons.firstMatch.tap()
            : ()
        Thread.sleep(forTimeInterval: 0.8)

        // 11 张分组卡逐组展开走查（无崩溃）—— settings_group_<key> identifier 就在头行
        // 按钮上（SettingsGroupCard.header）→ 精确 tap 头行切换展开，无坐标兜底
        // T08：缓存/离线影子索引分组已移除，仅走查当前仍挂载的分组卡
        let keys = ["db", "proxy", "jdbimg", "shtimg", "theme", "lock",
                    "browse", "semantic"]
        // R7-P7：展开→校验→立即收起 —— 10 组全展开时 AX 树过大, semantic 组附近
        // snapshot 连续超时（44602673573/44612220166×2/44764261026/44790621247 五轮
        // 中四轮 "main thread busy 30s"）；单组展开校验语义不变（crash 断言逐组保留）。
        for k in keys {
            let card = group(app, k)
            var ok = scrollToElement(app, card)
            if !ok {
                // ★ R9（run 46316660980 实证）：收起 tap 在 AX 重建窗口竞态下可能误触
                //   可导航行把页面推入子页 —— cache 组自 AX 树整体缺席，双向回扫也找不到。
                //   恢复判定：其他设置组也全部缺席 = 确实不在设置页 → 回退 ≤2 层重试一次；
                //   其他组仍健在则尊重原判（该组真缺，继续下一组），不误触返回键。
                let anyGroup = keys.contains { group(app, $0).exists }
                if !anyGroup {
                    for _ in 0..<2 {
                        let back = app.navigationBars.buttons.firstMatch
                        guard back.exists && back.isHittable else { break }
                        back.tap()
                        usleep(800_000)
                    }
                    ok = scrollToElement(app, card)
                }
            }
            guard ok else { continue }   // 失败已附 dump
            card.tap()
            // R5 P3：展开内容构建落定（密集 tap+查询在负载 runner 上触发 AX 快照超时）
            usleep(1_200_000)
            XCTAssertEqual(app.state, .runningForeground, "crash after expanding group \(k)")
            // R6：展开内容构建会短暂重建 AX 树（run 45694213758 实测 settings_group_cache
            // 在 tap 瞬间消失）→ 收起前重新查询并等待存在，最多 5s；断言语义不变。
            let collapse = group(app, k)
            if !collapse.waitForExistence(timeout: 5) {
                _ = scrollToElement(app, collapse)
            }
            if collapse.exists && collapse.isHittable {
                collapse.tap()
            } else if collapse.exists {
                collapse.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            usleep(600_000)
        }
        // 锚点已在本用例前段硬断言（testImageModeOn），store 持久化由单测覆盖
        XCTAssertEqual(app.state, .runningForeground)
    }

    // MARK: 预算数字落盘（R5 P3：before/after 可比，不靠感觉）

    private func recordMeasured(_ name: String, _ seconds: TimeInterval) {
        let a = XCTAttachment(string: String(format: "%@ = %.3f s", name, seconds))
        a.name = "perf-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    // MARK: 主题 chip 点击 → 保存三态行出现（无变化/已保存 均可）

    func testThemeChipTriggersSaveStateLine() throws {
        let app = launchDemo()
        openSettings(app)

        let themeGroup = group(app, "theme")
        XCTAssertTrue(scrollToElement(app, themeGroup), "theme group 定位失败")
        themeGroup.tap()   // 展开（identifier 在头行按钮上）

        // 点「跟随系统」chip（深色为默认 → 预期「无变化」；文案二态均可接受）
        // R5 P3：chip 在展开内容里 —— 展开 tap 偶发丢失（繁忙主线程）→ 未出现则重试一次
        let chip = app.buttons["跟随系统"].firstMatch
        if !chip.waitForExistence(timeout: 4) {
            themeGroup.tap()
            XCTAssertTrue(chip.waitForExistence(timeout: 4), "theme group 未展开（chip 未出现）")
        }
        XCTAssertTrue(scrollToElement(app, chip, maxSwipes: 8), "chip 定位失败")
        chip.tap()
        let state = app.descendants(matching: .any)["settings_save_state"].firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 5), "save state line not shown")
        XCTAssertEqual(app.state, .runningForeground)
    }

    // MARK: 折叠记忆：展开后收起（二次点击），无崩溃

    func testGroupExpandCollapseNoCrash() throws {
        let app = launchDemo()
        openSettings(app)

        let dbGroup = group(app, "db")
        // ① 数据源在首启门禁路径下默认展开；二次点击收起再展开
        XCTAssertTrue(dbGroup.waitForExistence(timeout: 5), "db group not found")
        dbGroup.tap()
        XCTAssertEqual(app.state, .runningForeground, "crash after collapsing db group")
        dbGroup.tap()
        XCTAssertEqual(app.state, .runningForeground, "crash after re-expanding db group")
    }

    // iOS 18.5 模拟器 tab 按钮的 label/identifier 偶发不等于标题 → label 直查 + 全量索引扫描双路
    // tab_<route> 唯一且稳定；label 查询会与隐藏 Tab 内容多匹配 → 永远用 identifier
    private func tabLabeled(_ app: XCUIApplication, _ label: String, _ route: String) -> XCUIElement {
        let byId = app.buttons["tab_" + route]
        if byId.waitForExistence(timeout: 5) { return byId }
        let n = app.buttons.count
        for i in 0..<n {
            let b = app.buttons.element(boundBy: i)
            if b.identifier.contains("tab_" + route) { return b }
        }
        return app.buttons[label].firstMatch
    }

    private func tabExists(_ app: XCUIApplication, _ label: String, _ route: String,
                           timeout: TimeInterval = 5) -> Bool {
        if app.buttons["tab_" + route].waitForExistence(timeout: timeout) { return true }
        for _ in 0..<6 {
            let n = app.buttons.count
            for i in 0..<n {
                let b = app.buttons.element(boundBy: i)
                if b.identifier.contains("tab_" + route) { return true }
            }
            usleep(500_000)
        }
        return false
    }

    private func waitUntilShort(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            usleep(200_000)
        }
        return cond()
    }

    // MARK: R7 P1 安装代际清零：seed Keychain（无代际标记）= 卸载重装态

    /// 种子口令 + 全新 defaults（无 jdlv_install_id）→ 首启 purge → 设置页密码行
    /// 必须为空（无点）；点「明文」（模拟器无可用认证 → BiometricGate 拒绝，覆盖层
    /// 不出现；即便 CI 模拟器配置了认证，purge 后覆盖层文本也为空）——旧口令两种
    /// 状态都不得以任何形式出现在 UI 文本中。
    func testFreshInstallPasswordFieldEmpty() throws {
        let stalePass = "stale-legacy-pass"
        let seedDict: [String: Any] = ["remote_pass": stalePass]
        let seedJSON = try JSONSerialization.data(withJSONObject: seedDict)
        let app = XCUIApplication()
        app.launchArguments = [
            "-JDLV_SEED_SETTINGS", seedJSON.base64EncodedString(),
            "-JDLV_DEFAULTS_SUITE", "uitest_\(UUID().uuidString.prefix(8))",
            "-JDLV_KEYCHAIN_SERVICE", "ks_\(UUID().uuidString.prefix(8))",
        ]
        app.launch()
        openSettings(app)   // 首启门禁路径 → 数据源卡默认展开

        let passField = app.secureTextFields.matching(
            NSPredicate(format: "label == %@ OR placeholderValue == %@", "密码", "密码")
        ).firstMatch
        XCTAssertTrue(passField.waitForExistence(timeout: 8), "密码 SecureField not found")
        let v1 = (passField.value as? String) ?? ""
        XCTAssertTrue(v1.isEmpty,
                      "重装代际密码行必须为空（value 非 empty，\(v1.count) chars）")

        let plainBtn = app.buttons["明文"].firstMatch
        if plainBtn.waitForExistence(timeout: 3) {
            plainBtn.tap()
            Thread.sleep(forTimeInterval: 0.8)
        }
        let leaked = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", stalePass)
        )
        XCTAssertEqual(leaked.count, 0, "旧口令明文不得出现在任何 UI 文本中")
        let v2 = (passField.value as? String) ?? ""
        XCTAssertTrue(v2.isEmpty, "点明文后密码位仍必须为空（\(v2.count) chars）")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
