import Foundation
import JDLVCore

//
//  ShtImgRecipes.swift —— 98t 图片下载配方加载器 + host 冷却（★ R9 引擎移植）。
//
//  引擎对位：RecipeSnapshotCache（10min TTL 指纹刷新）+ RecipeRuntime（per-host 冷却/
//  并发）+ host_health 分类。app 侧简化：
//   - 快照从远程 sehuatang.img_download_recipe 直读（只读账号；v1 生效 / v0 终结标记），
//     失败保留 last-good，TTL 10min；
//   - 并发限额不移植（管线已有全局 fetchGate(4)，per-host ≤4 的精细限额收益低）；
//   - 冷却分类简化：403 → 30min / 429 → 5min / 传输失败 → 10min；成功清冷却；
//   - cf 挑战不解（challenge="cf" 照常尝试，失败进冷却）。
//

/// 98t 图片线程上下文（Referer 模板渲染用；列表行与详情页都有 tid + thread.url）
struct ImgThreadCtx: Equatable {
    let tid: Int64
    let threadUrl: String

    var isValid: Bool { tid > 0 && !threadUrl.isEmpty }
}

final class ShtImgRecipes {

    static let shared = ShtImgRecipes()

    static let TTL_MS: Int64 = 10 * 60_000
    static let COOLDOWN_403_MS: Int64 = 30 * 60_000
    static let COOLDOWN_429_MS: Int64 = 5 * 60_000
    static let COOLDOWN_TRANSPORT_MS: Int64 = 10 * 60_000

    private let lock = NSLock()
    private var snapshot: ShtRecipeSnapshot = .empty
    private var loadedAtMs: Int64 = 0
    private var loadingTask: Task<Void, Never>?
    private var cooling: [String: Int64] = [:]   // host → 冷却截止 (Perf.nowMs)

    #if DEBUG
    /// 测试/诊断用快照读取
    var snapshotForTesting: ShtRecipeSnapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }
    #endif

    /// Db.reset / 数据源变更时调用（快照与连接代次对齐）
    func invalidate() {
        lock.lock()
        loadedAtMs = 0
        cooling.removeAll()
        lock.unlock()
    }

    /// 惰性加载（单飞；失败保留 last-good 并推后一个 TTL）
    func ensureLoaded() async {
        lock.lock()
        if Perf.nowMs() - loadedAtMs < Self.TTL_MS {
            lock.unlock()
            return
        }
        if let t = loadingTask {
            lock.unlock()
            await t.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let rows = try await Db.query(
                    "sht",
                    "SELECT host, recipe_version, recipe_json FROM img_download_recipe",
                    lane: .background)
                let snap = ShtRecipeSnapshotBuilder.build(from: rows)
                self.lock.lock()
                self.snapshot = snap
                self.loadedAtMs = Perf.nowMs()
                self.lock.unlock()
                Perf.mark("img.sht.recipes",
                          "ok=\(snap.recipes.count) disabled=\(snap.disabled.count)")
            } catch {
                self.lock.lock()
                self.loadedAtMs = Perf.nowMs()   // 失败推后一个 TTL，保留 last-good
                self.lock.unlock()
                Perf.mark("img.sht.recipes", String(ErrText.of(error).prefix(60)))
            }
        }
        loadingTask = task
        lock.unlock()
        await task.value
        lock.lock()
        loadingTask = nil
        lock.unlock()
    }

    // MARK: 查询（同步，快照缓存内）

    func recipe(forHost host: String) -> ShtImgRecipe? {
        lock.lock(); defer { lock.unlock() }
        return snapshot.recipe(forHost: host)
    }

    func isDisabled(_ host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return snapshot.isDisabled(host)
    }

    func isCooling(_ host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let until = cooling[host.lowercased()] else { return false }
        return Perf.nowMs() < until
    }

    // MARK: 冷却（FailurePlan 简化版）

    func markFailure(host: String, code: Int?, transport: Bool = false) {
        let ms: Int64
        if code == 403 {
            ms = Self.COOLDOWN_403_MS
        } else if code == 429 {
            ms = Self.COOLDOWN_429_MS
        } else if transport {
            ms = Self.COOLDOWN_TRANSPORT_MS
        } else {
            return   // 404/5xx 等 URL 级失败不动 host 冷却（负缓存已覆盖）
        }
        lock.lock()
        cooling[host.lowercased()] = Perf.nowMs() + ms
        lock.unlock()
    }

    func markSuccess(host: String) {
        lock.lock()
        cooling.removeValue(forKey: host.lowercased())
        lock.unlock()
    }

    // MARK: 请求头合成（client.rs recipe_headers 语义）

    /// 默认头（UA/Accept-Language/站点 Referer）→ 配方 headers 覆盖 → Referer 模板渲染覆盖。
    /// 返回 nil = 无配方（调用方走默认头）。
    func requestHeaders(for recipe: ShtImgRecipe, ctx: ImgThreadCtx?,
                        fallbackReferer: String) -> [String: String] {
        var out: [String: String] = [
            "User-Agent": CdnRewrite.DESKTOP_UA,
            "Accept-Language": "zh-CN,zh;q=0.9",
            "Referer": fallbackReferer,
        ]
        for (name, value) in recipe.headers {
            out[name] = value
        }
        let threadUrl = (ctx?.isValid == true) ? ctx?.threadUrl : nil
        if let rendered = recipe.renderReferer(
            threadUrl: threadUrl, tid: ctx?.tid, imageUrl: nil) {
            out["Referer"] = rendered
        }
        return out
    }
}

extension ImgThreadCtx {
    /// 列表行 → 上下文（tid + threads.url；url 空/tid 无效 → nil，走默认 Referer）
    static func rowCtx(_ t: Row) -> ImgThreadCtx? {
        let tid = t.l("tid")
        let url = t.s("url").trimmingCharacters(in: .whitespaces)
        guard tid > 0, !url.isEmpty else { return nil }
        return ImgThreadCtx(tid: tid, threadUrl: url)
    }
}
