//
//  SettingsDiagnostics.swift
//  JDLV
//
//  P12：设置页诊断与副作用接线（docs/_extract/11_settings.md §13/§4/§5/§10/§11）。
//
//  职责（只调用 JDLVCore 公开 API 与 Services 只读入口，不改它们内部）：
//  - 测试连接 testConnection（① 数据源 与 ② 代理共用）：两库各建连一次
//    （SELECT VERSION() 的 Db.check 语义 —— 生产走 MySQLPool.ping）；connLock 串行
//    （actor，测试期间并发查询不会串代理）；结果文案逐字 + 5 层异常链 " ← " 拼接
//    + 提示表直接追加。
//  - demo 模式（-JDLV_DEMO 1）：全部诊断按钮返回假结果（"演示模式"标注）。
//  - 图床自检四条结果行格式化（CdnSelfTest.run 逐字模板）。
//  - 查询缓存清理 / 过期图片清扫（ImagePipeline 磁盘目录 Caches/jdlv_img 同路径实现，
//    ImagePipeline 内部不可改）。
//  - SettingsEffects：autoSave 副作用执行器（MainVm autoSave 锁外单消费者对位）——
//    dbChanged → Db.reset()（内含 invalidateSchema）+ bumpData；
//    cdnChanged → CdnRewrite.invalidate() + applyHostOnly() + bumpData；
//    imgChanged → TestImages.clearCache()（rebuildImageLoader 对位：下次加载按新设置）；
//    proxyChanged → SocksTunnel 重建留注释（本阶段不建隧道，测试连接直连）。
//  - SettingsSnapshotBox：线程安全 AppSettings 快照（CdnRewrite.settingsProvider 注入 ——
//    provider 会被图片管线在任意线程读取，不能直接走 @MainActor SettingsStore）。
//  - SettingsIndexHub：懒建 IdxDb + SyncCoordinator + EmbStore（Application Support），
//    供离线索引卡与语义卡只读调用（P13 页面接线会复用同一目录布局）。
//

import Foundation
import JDLVCore

/// R5 P3 §2A：设置页主线程卡顿实测埋点（文件落盘；CI 导出步骤经
/// simctl get_app_container 拷出 —— os_log/log stream 在 CI 侧不可靠）。
/// 只记时间线与耗时，不记任何设置值/口令。
enum PerfFileLog {
    private static let queue = DispatchQueue(label: "jdlv.perffilelog")
    static var fileURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("jdlv-perf.log")
    }
    static func append(_ line: String) {
        queue.sync {
            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss.SSS"
            let out = df.string(from: Date()) + " " + line + "\n"
            let data = out.data(using: .utf8) ?? Data()
            if let fh = FileHandle(forWritingAtPath: fileURL.path) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: fileURL)
            }
        }
    }
}

/// 埋点统一入口（时间线/耗时；无值输出）
func perfNote(_ line: String) {
    PerfFileLog.append(line)
}

// MARK: - 测试连接 / 图床自检 / 缓存清理

enum SettingsDiagnostics {


    // MARK: demo 模式

    /// `-JDLV_DEMO 1` 启用（与 DemoDataSource 同判定）
    static var isDemo: Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-JDLV_DEMO"), i + 1 < args.count else { return false }
        return args[i + 1] == "1"
    }

    // MARK: 诊断日志正文（AboutView「导出诊断日志」共用；R4 抽出为可单测纯函数）

    /// R4 P14/V47：host 脱敏 —— IPv4 保留前两段（如 192.168.*.*）；域名保留首尾段
    /// （mysql.example.com → mysql.*.com）；两段 → 首段.*；端口由调用方原样保留。
    static func maskHost(_ host: String) -> String {
        let parts = host.split(separator: ".").map(String.init)
        if parts.count == 4, parts.allSatisfy({ !$0.isEmpty && Int($0) != nil }) {
            return "\(parts[0]).\(parts[1]).*.*"
        }
        if parts.count >= 3 {
            return "\(parts[0]).*.\(parts[parts.count - 1])"
        }
        if parts.count == 2 {
            return "\(parts[0]).*"
        }
        return host.isEmpty ? host : "***"
    }

    /// R4 门禁：诊断文本不得包含任何口令值（remotePass/localPass/lockSecret），
    /// host 一律脱敏（V47：不含完整内网 IP）。metaLines 由调用方给（时间/版本/设备等）。
    static func diagnosticLines(s: AppSettings, metaLines: [String]) -> [String] {
        var lines = metaLines
        // 数据源摘要（不含口令）：本地 jdb/sht 库名 · 远程 脱敏host:port
        let local = [s.localJdb, s.localSht].filter { !$0.isEmpty }.joined(separator: "/")
        let remote = s.remoteHost.isEmpty ? "" : "\(maskHost(s.remoteHost)):\(s.remotePort)"
        var parts: [String] = []
        if !local.isEmpty { parts.append("本地 \(local)") }
        if !remote.isEmpty { parts.append("远程 \(remote)") }
        lines.append("数据源: " + (parts.isEmpty ? "未配置" : parts.joined(separator: " · ")))
        lines.append("dbSrc: \(s.dbSrc) · queryTimeout: \(s.queryTimeout)s · connectTimeout: \(s.connectTimeout)s")
        let proxy = s.proxyHost.isEmpty
            ? "未配置"
            : "\(maskHost(s.proxyHost)):\(s.proxyPort)"
        lines.append("代理: \(proxy)")
        lines.append("输入法: \(KeyboardDiagnostics.activeModesDescription)")
        #if DEBUG
        lines.append("testImgMode: \(s.testImgMode)")
        #endif
        return lines
    }

    // MARK: 测试连接（§13；① 与 ② 共用）

    /// 测试期间并发查询不串代理的串行门（Android connLock 对位）
    private static let connGate = ConnTestGate()

    /// 测试连接入口。生产环境 Db 未配置时 ping 失败 → "远程库不可达：…" 原样展示。
    /// A4/R4：`s` 是【显式草稿】（卡片 @State + 未落盘 chain 合并后的 AppSettings 快照），
    /// 直接按它建连 —— 不读全局 provider（测试 B 不受全局 A 影响）。
    static func testConnection(_ s: AppSettings) async -> String {
        if isDemo {
            // demo：不触碰 Db（不发任何网络/数据库调用），明示未发起连接
            return "演示模式：未发起数据库连接"
        }
        // R5 P3：外层看门狗 30s —— 单步超时（connect 5s / query 2s）理论 ≤15s，超过即视为
        // 链路挂起并显式失败（真实连接挂起曾致 UI 90s+ 无任何结果呈现）。
        return await withTaskGroup(of: String.self) { group in
            group.addTask { await SettingsDiagnostics.connGate.run(s) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                perfNote("conn: watchdog-fired")
                return "✗ 测试连接超时（30s 无响应 —— 连接链路挂起）"
            }
            let first = await group.next() ?? "连接失败"
            group.cancelAll()
            perfNote("conn: resolved")
            return first
        }
    }

    /// 两卡（① 数据源 / ② 代理）共用的成功/失败后续（A4：处理口径一致）：
    /// ✓ → 清离线标记 + Db.reset + bumpData + Toast；✗ → 仅展示（文案由卡自持）。
    @MainActor
    static func applyConnTestOutcome(_ result: String, store: SettingsStore) {
        guard result.hasPrefix("✓") else { return }
        Db.reset()
        store.bumpData()
        AppServices.shared.showToast(SettingsCopy.dsTestSuccessToast)
    }

    /// 成功文案（逐字模板）：`✓ 两库均连接成功 · ${耗时 ms} ms · ${versions.firstOrNull() ?: "?"}`
    static func formatSuccess(elapsedMs: Int64, versions: [String]) -> String {
        "✓ 两库均连接成功 · \(elapsedMs) ms · \(versions.first ?? "?")"
    }

    /// 单层异常文案（逐字模板）：`${simpleName}: ${message?.take(140) ?: ""}`
    static func layerOf(_ error: Error) -> String {
        let name = String(describing: type(of: error))
        let msg = (error as? CustomStringConvertible)?.description ?? String(describing: error)
        return "\(name): \(String(msg.prefix(140)))"
    }

    /// 异常链拼接：最多 5 层、以 " ← " 连接、截 500 字、空则 "连接失败"
    static func chainText(_ layers: [String]) -> String {
        let joined = layers.prefix(5).joined(separator: " ← ")
        if joined.isEmpty { return "连接失败" }
        return String(joined.prefix(500))
    }

    /// 失败文案：`✗ ${chain}` + (命中提示时直接追加, 无换行分隔) `提示: $hint`
    static func formatFailure(layers: [String], hint: String?) -> String {
        var text = "✗ \(chainText(layers))"
        if let h = hint { text += "提示: \(h)" }
        return text
    }

    /// 提示表（逐字 5 条）
    static func hintFor(_ message: String) -> String? {
        if message.contains("Communications link failure") {
            return "手机与服务器需在同一局域网 (或在上方开启数据库代理), 并确认服务器防火墙放行该端口"
        }
        if message.contains("Access denied") {
            return "用户名或密码错误"
        }
        if message.contains("Unknown database") {
            // ★ R8: 服务器现仅 *_test 库（javdb_test / sehuatang_test），旧库已删
            return "库名不存在 (检查库名；当前服务器测试库为 javdb_test / sehuatang_test)"
        }
        if message.contains("caching_sha2") {
            return "账号认证插件不兼容, 在服务器上为账号改用 mysql_native_password"
        }
        if message.contains("Unable to resolve host") {
            return "主机名无法解析 (检查 IP/端口)"
        }
        return nil
    }

    // MARK: 图床自检（§4.1 四条结果行）

    struct SelfTestLine: Equatable {
        var text: String
        var ok: Bool        // primary 绿
        var failed: Bool    // error 红（有 err）；否则 tertiary
    }

    /// 单条结果行格式化（逐字模板；kind: app/web/sht/ext）
    static func selfTestLine(kind: String, code: Int, bytes: Int,
                             decoded: Bool, ms: Int64, err: String) -> SelfTestLine {
        if err == "库内暂无样例" {
            return SelfTestLine(text: "\(kind) · 库内暂无样例", ok: false, failed: true)
        }
        let isJdb = kind == "app" || kind == "web"
        let label = isJdb ? "解码" : "图片"
        let ok = err.isEmpty && (isJdb ? decoded : decoded && code == 200)
        if err.isEmpty {
            let kb = bytes >= 1024 ? "\(bytes / 1024)KB" : "\(bytes)B"
            return SelfTestLine(text: "\(kind) \(code) · \(kb) · \(label)\(ok ? "OK" : "✗") · \(ms)ms",
                                ok: ok, failed: false)
        }
        let codeText = code == 0 ? "ERR" : "\(code)"
        return SelfTestLine(text: "\(kind) code=\(codeText) · \(err)", ok: false, failed: true)
    }

    /// 运行自检（IO 内 CdnSelfTest.run 四类各 1 条, 单条失败不拖垮其它类）；
    /// demo 模式返回四条假结果（"演示模式"标注）。
    static func runSelfTest() async -> [SelfTestLine] {
        if isDemo {
            let demo = { (kind: String, label: String) -> SelfTestLine in
                SelfTestLine(text: "\(kind) 200 · 45KB · \(label)OK · 88ms（演示模式）",
                             ok: true, failed: false)
            }
            return [demo("app", "解码"), demo("web", "解码"), demo("sht", "图片"), demo("ext", "图片"),
                    SelfTestLine(text: "avatar/cover 6/6 OK（演示模式）", ok: true, failed: false)]
        }
        let results = await CdnSelfTest.run()
        var lines = results.map {
            selfTestLine(kind: $0.kind, code: $0.code, bytes: $0.bytes,
                         decoded: $0.decoded, ms: $0.ms, err: $0.err)
        }
        // R7-P5: 头像/封面连通性 6 条（host 维度 + 是否走备用图床; 任务 06 步骤 4）
        for r in await CdnSelfTest.runAvatarCheck() {
            lines.append(SelfTestLine(text: r.line, ok: r.ok, failed: false))
        }
        return lines
    }

    // MARK: 缓存清理（§10 两按钮）

    /// `清理查询缓存`：QCache.clearDisk 对位 —— PageCache 磁盘文件删除
    /// （Application Support/page_cache.db，与 PageCache.DB_NAME 同名同目录布局）
    @discardableResult
    static func clearQueryCache() -> Bool {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        guard let dir = base else { return false }
        var any = false
        for suffix in ["", "-wal", "-shm"] {
            let p = dir.appendingPathComponent("page_cache.db" + suffix)
            if fm.fileExists(atPath: p.path) {
                try? fm.removeItem(at: p)
                any = true
            }
        }
        return any
    }

    /// `清理过期图片`：JdlvApp.sweepImageCache 对位 —— 扫 ImagePipeline 磁盘目录
    /// （Caches/jdlv_img，与 cacheDir 同路径；内部 private 不可复用），按修改时间删除过期文件。
    static func sweepImageCache(days: Int) -> Int {
        guard days > 0 else { return 0 }   // 0 = 不过期
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = caches.appendingPathComponent("jdlv_img", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return 0
        }
        let deadline = Date().addingTimeInterval(-Double(days) * 86_400)
        var n = 0
        for item in items {
            guard let attrs = try? fm.attributesOfItem(atPath: item.path),
                  let mod = attrs[.modificationDate] as? Date, mod < deadline else { continue }
            if (try? fm.removeItem(at: item)) != nil { n += 1 }
        }
        return n
    }

    // MARK: 离线索引 Toast 文案（§11.7 / §11.9 逐字）

    /// 继续索引按钮 → sync.resume() 的 Toast
    static func resumeToast(_ r: StartResult) -> String {
        switch r {
        case .ALREADY_RUNNING: return "预热正在运行中"
        case .DISABLED: return "请先启用离线索引"
        default: return "✓ 继续索引已启动 (从断点续跑)"
        }
    }

    /// applyIndexLimit 的 Toast（五种分支：NO_CHANGE±running / STARTED±offline / 其它）
    static func applyLimitToast(result: StartResult, wasRunning: Bool, offline: Bool) -> String {
        switch result {
        case .STARTED:
            return offline ? "已保存；当前离线，联网后自动续跑" : "✓ 上限已更新，正在按新上限收敛"
        case .NO_CHANGE:
            return wasRunning ? "上限未变化" : "上限未变化，已继续索引"
        default:
            return "上限未变化"
        }
    }
}

// MARK: - 测试连接串行门（actor；A4/R4 显式草稿直连）

private actor ConnTestGate {

    func run(_ s: AppSettings) async -> String {
        // R5 P3 §2A：conn 全程埋点（不含任何口令/主机值）
        perfNote("conn: begin")
        let t0 = Date()
        defer {
            perfNote("conn: end \(Date().timeIntervalSince(t0))s")
        }
        // ① 草稿 → 连接参数（端口非法/host/user/pass 空 → 显式「数据源未配置」）
        guard var ps = AppBootstrap.mysqlSettings(s) else {
            let layer = "数据源未配置：主机/端口/账号/口令不完整（\(s.host):\(s.port)）"
            return SettingsDiagnostics.formatFailure(layers: [layer],
                                                     hint: SettingsDiagnostics.hintFor(layer))
        }
        // ② 代理意图随草稿：draft.proxyDb 且运行中隧道目标与草稿一致 → 走隧道（SNI 保留）；
        //    否则直连（草稿尚未保存，隧道仍指旧目标）
        ps = ProxyTunnelManager.effectiveSettings(ps, tunnel: s.proxyDb) ?? ps

        let t0p = Perf.nowMs()
        var versions: [String] = []
        perfNote("conn: ping-begin")
        for which in ["jdb", "sht"] {
            switch await MySQLPool.shared.ping(which: which, settings: ps) {
            case .success(let info):
                versions.append(info.version ?? "?")
            case .failure(let e):
                let layer = SettingsDiagnostics.layerOf(e)
                let host = s.host
                let port = s.port
                let context = "无法连接 \(host):\(port)（\(which == "jdb" ? s.jdbDb : s.shtDb)）"
                return SettingsDiagnostics.formatFailure(
                    layers: [context, layer],
                    hint: SettingsDiagnostics.hintFor(layer))
            }
        }
        perfNote("conn: ping-ok \(Perf.nowMs() - t0p)ms")
        return SettingsDiagnostics.formatSuccess(elapsedMs: Perf.nowMs() - t0p, versions: versions)
    }
}

// MARK: - 线程安全设置快照（CdnRewrite.settingsProvider 注入）

/// provider 会被图片管线/熔断器在任意线程读取；SettingsStore 是 @MainActor 不能直接暴露，
/// 这里以锁保护的最小快照盒中转（设置页 onAppear/每次变更时刷新）。
final class SettingsSnapshotBox: @unchecked Sendable {

    private let lock = NSLock()
    private var _settings = AppSettings()

    func update(_ s: AppSettings) {
        lock.lock()
        _settings = s
        lock.unlock()
    }

    var settings: AppSettings {
        lock.lock(); defer { lock.unlock() }
        return _settings
    }

    /// CdnSettings 快照（字段一一对应）
    var cdnSettings: CdnSettings {
        let s = settings
        return CdnSettings(
            jdbImgHost: s.jdbImgHost,
            shtMirror: s.shtMirror,
            shtMirrorHost: s.shtMirrorHost,
            proxyHost: s.proxyHost,
            proxyPort: s.proxyPort,
            proxyCdnJdb: s.proxyCdnJdb,
            proxyCdnSht: s.proxyCdnSht,
            imageCacheMb: s.imageCacheMb,
            imageCacheDays: s.imageCacheDays,
            coverHalf: s.coverHalf,
            testImgMode: s.testImgMode,
            allowInsecureHTTP: s.allowInsecureHTTP)
    }
}

// MARK: - autoSave 副作用执行器（A3/R3：Store 级单入口；MainVm 锁外单消费者对位）

enum SettingsEffects {

    /// 落盘成功后的副作用（由 SettingsStore.onPersistedEffects 调用；不再由
    /// SettingsView.onChange 触发 —— 首启门禁期间 SettingsView 不存在也必须生效）：
    /// - 快照盒同步：AppBootstrap.box（Db/CdnRewrite provider）+ SettingsIndexHub.box（warmSettings）
    /// - db   → Db.reset（内含 invalidateSchema + 清离线软标记）+ PageCache 清理（QCache.clearDisk 对位）
    /// - db/cdn → CdnRewrite.invalidate + applyHostOnly + bumpData
    /// - img  → TestImages.clearCache（rebuildImageLoader 对位）
    /// - proxy/隧道 → ProxyTunnelManager.reconcile（内部键比较：变化才 stop/start/原子替换+reset）
    @MainActor
    static func apply(old: AppSettings, new: AppSettings, store: SettingsStore) {
        let e = store.changesBetween(old, new)
        AppBootstrap.box.update(new)
        SettingsIndexHub.shared.box.update(new)
        CdnRewrite.applyHostOnly()
        if e.db {
            Db.reset()
            ShtImgRecipes.shared.invalidate()   // ★ R9: 连接目标/数据源变更 → 配方快照失效
            SettingsDiagnostics.clearQueryCache()
        }
        if e.db || e.cdn {
            CdnRewrite.invalidate()
            store.bumpData()
        }
        if e.img {
            TestImages.clearCache()
        }
        ProxyTunnelManager.shared.reconcile(new)
    }
}

// MARK: - 离线索引/向量库 hub（T07：Core 影子库/同步/索引已移除，仅保留空壳 API 供设置 UI 编译）

/// 设置页仅用于编译的启动结果占位（T07 移除 SyncCoordinator 后；不再驱动预热）
enum StartResult { case STARTED, NO_CHANGE, ALREADY_RUNNING, DISABLED, FAILED }

/// 设置页进度快照占位（T07 移除了 SyncCoordinator；恒零状态）
struct SyncState: Equatable {
    var running = false
    var movies: Int64 = 0
    var threads: Int64 = 0
    var actors: Int64 = 0
    var actorTotal: Int64 = 0
    var phase = ""
    var speedPerMin: Int64 = 0
    var etaSec: Int64 = 0
    var note = ""
    var lastRunAt: String? = nil
    var nextRunAt: String? = nil
    var lastError = ""
}

@MainActor
final class SettingsIndexHub {
    static let shared = SettingsIndexHub()
    let box = SettingsSnapshotBox()
    var syncIfReady: SyncState? { nil }
    func warmUpAsync() -> Task<Int64, Never> { Task { 0 } }
    func embStatsAsync() async -> (count: Int, bytes: Int64)? { nil }
    func applyEmbBudget(mb: Int) {}
    func clearEmbs() {}
}

extension StartResult { static let DISABLED_ = StartResult.DISABLED }

// MARK: - T07 临时兼容占位（Core 的 LimitMath/索引已移除；仅保证设置页代码可编译）
enum LimitMath {
    static func format(_ v: Int) -> String { NumberFormatter.localizedString(from: NSNumber(value: v), number: .decimal) }
    static func normalizeStored(_ v: Int) -> Int { max(0, v) }
    static func parseWan(_ s: String) -> Int64? { Int64((Double(s) ?? 0) * 10000) }
    static func parseCount(_ s: String) -> Int64? { Int64(s) }
    static func isValid(_ v: Int64?) -> Bool { (v ?? -1) >= 0 }
}
