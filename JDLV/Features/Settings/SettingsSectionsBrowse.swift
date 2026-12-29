//
//  SettingsSectionsBrowse.swift
//  JDLV
//
//  P12：设置页 ⑤ 浏览与搜索（§8）/ ⑥ 语义搜索模型（§9）/ ⑦ 缓存（§10）/ ⑧ 关于（§12）。
//
//  - ⑥ 三步竖排导入（.fileImporter → 拷贝到 Application Support/semantic/，FileManager）+
//    高级折叠（默认收起；sem_threshold 走 updateSettings 轻量通道）。
//    T12：本地向量缓存已移除；语义检索直接在 PG halfvec(384) HNSW 执行，设置页只保留阈值/模型导入。
//  - ⑧ 关于：版本 CFBundleShortVersionString + 测试图片模式（仅 DEBUG 显示）；
//    开关切换清 TestImages 缓存即时生效，Toast 文案逐字；开启时挂 "testImageModeOn"
//    accessibilityIdentifier（P13 截图前置锚点）。
//

import SwiftUI
import UniformTypeIdentifiers
import JDLVCore

// MARK: - ⑤ 浏览与搜索 — key `browse`（§8 + 任务键清单）

struct BrowseSearchCard: View {


    @EnvironmentObject private var store: SettingsStore

    var body: some View {
        let s = store.settings
        SettingsGroupCard(
            title: SettingsCopy.groupBrowse,
            rememberKey: "browse",
            summary: SettingsCopy.summaryBrowse(s)
        ) {
            SettingsDropdownRow(label: SettingsCopy.viewModeLabel,
                                options: [
                                        DropdownOption(label: SettingsCopy.viewMode0, value: "0"), DropdownOption(label: SettingsCopy.viewMode1, value: "1"), DropdownOption(label: SettingsCopy.viewMode2, value: "2")],
                                current: "\(s.viewMode)") { v in
                selectInt(v) { $0.viewMode = $1 }
            }
            SettingsDropdownRow(label: SettingsCopy.coverHalfLabel,
                                options: [
                                        DropdownOption(label: SettingsCopy.coverHalf0, value: "0"), DropdownOption(label: SettingsCopy.coverHalf1, value: "1"), DropdownOption(label: SettingsCopy.coverHalf2, value: "2")],
                                current: "\(s.coverHalf)") { v in
                selectInt(v) { $0.coverHalf = $1 }
            }
            SettingsDropdownRow(label: SettingsCopy.lookupScopeLabel,
                                options: [
                                        DropdownOption(label: SettingsCopy.lookupScope0, value: "0"), DropdownOption(label: SettingsCopy.lookupScope1, value: "1")],
                                current: "\(s.lookupScope)") { v in
                selectInt(v) { $0.lookupScope = $1 }
            }
            SettingsDropdownRow(label: SettingsCopy.searchModeLabel,
                                options: [
                                        DropdownOption(label: SettingsCopy.searchMode0, value: "0"), DropdownOption(label: SettingsCopy.searchMode1, value: "1")],
                                current: "\(s.searchMode)") { v in
                selectInt(v) { $0.searchMode = $1 }
            }
            // jdb_sort + jdb_sort_asc（S11-P2：asc 不纳入 dbChanged）
            SettingsDropdownRow(label: SettingsCopy.jdbSortLabel,
                                options: [
                                        DropdownOption(label: "发布日期", value: "release_date"), DropdownOption(label: "评分", value: "score"), DropdownOption(label: "年份", value: "year")],
                                current: s.jdbSort) { v in
                editNow { $0.jdbSort = v }
            }
            AppSwitchRow(label: SettingsCopy.jdbSortAscLabel,
                         checked: s.jdbSortAsc,
                         hint: SettingsCopy.jdbSortAscDesc) { v in
                editNow { $0.jdbSortAsc = v }
            }
            // actor_sort / actor_gender
            SettingsDropdownRow(label: SettingsCopy.actorSortLabel,
                                options: [
                                        DropdownOption(label: "出演数", value: "videos"), DropdownOption(label: "人气", value: "popularity"), DropdownOption(label: "均分", value: "avg_score_all")],
                                current: s.actorSort) { v in
                editNow { $0.actorSort = v }
            }
            SettingsDropdownRow(label: SettingsCopy.actorGenderLabel,
                                options: [
                                        DropdownOption(label: "女", value: "f"), DropdownOption(label: "男", value: "m"), DropdownOption(label: "全部", value: "a")],
                                current: s.actorGender) { v in
                editNow { $0.actorGender = v }
            }
            // sht_has_magnet
            AppSwitchRow(label: SettingsCopy.shtHasMagnetLabel,
                         checked: s.shtHasMagnet) { v in
                editNow { $0.shtHasMagnet = v }
            }
            SettingsDropdownRow(label: SettingsCopy.perPageLabel,
                                options: intOptions([20, 40, 60, 80, 100]),
                                current: "\(s.perPage)") { v in
                selectInt(v) { $0.perPage = $1 }
            }
            SettingsDropdownRow(label: SettingsCopy.homePerLabel,
                                options: intOptions([12, 18, 24, 36]),
                                current: "\(s.homePer)") { v in
                selectInt(v) { $0.homePer = $1 }
            }
            SettingsDropdownRow(label: SettingsCopy.shtPerLabel,
                                options: intOptions([20, 40, 60, 80, 100]),
                                current: "\(s.shtPer)") { v in
                selectInt(v) { $0.shtPer = $1 }
            }
            SettingsDropdownRow(label: SettingsCopy.semCandLabel,
                                options: intOptions([3000, 10000, 50000]),
                                current: "\(s.semCand)") { v in
                selectInt(v) { $0.semCand = $1 }
            }

            SettingsNote(text: SettingsCopy.semCandNote(s.semCand), topPad: 2)
        }
    }

    private func intOptions(_ vs: [Int]) -> [DropdownOption] {
        vs.map { DropdownOption(label: "\($0)", value: "\($0)") }
    }

    private func selectInt(_ v: String, _ set: @escaping (inout AppSettings, Int) -> Void) {
        guard let n = Int(v) else { return }
        editNow { set(&$0, n) }
    }

    private func editNow(_ t: @escaping SettingsTransform) {
        Task { await store.editNow(t) }
    }
}

// MARK: - 语义模型文件（导入：拷贝到 Application Support/semantic/，FileManager）

enum SemanticImport {

    static let dirName = "semantic"
    static let modelFileName = "model.onnx"
    static let tokFileName = "tokenizer.json"

    static func directory(create: Bool = false) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(dirName, isDirectory: true)
        if create {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static var modelURL: URL { directory().appendingPathComponent(modelFileName) }
    static var tokURL: URL { directory().appendingPathComponent(tokFileName) }

    /// 两文件都存在且非空
    static func isInstalled() -> Bool {
        fileSize(modelURL) > 0 && fileSize(tokURL) > 0
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 覆盖式拷贝（security-scoped 读取；失败抛错给调用方拼 "导入失败: …"）
    static func install(model: URL, tokenizer: URL) throws {
        let fm = FileManager.default
        directory(create: true)
        for (src, dst) in [(model, modelURL), (tokenizer, tokURL)] {
            var scoped = false
            if src.startAccessingSecurityScopedResource() {
                scoped = true
            }
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            guard fm.fileExists(atPath: src.path) else {
                throw NSError(domain: "SemanticImport", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "无法读取所选文件"])
            }
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
        }
    }
}

// MARK: - ⑥ 语义搜索模型 — key `semantic`（§9 逐字）

struct SemanticModelCard: View {


    @EnvironmentObject private var store: SettingsStore
    @Environment(\.appTheme) private var theme

    @State private var installed = false
    @State private var modelPick: URL? = nil
    @State private var tokPick: URL? = nil
    @State private var showModelPicker = false
    @State private var showTokPicker = false
    @State private var busy = false
    @State private var resultText = ""
    @State private var advanced = false

    var body: some View {
        let s = store.settings
        SettingsGroupCard(
            title: SettingsCopy.groupSemantic,
            rememberKey: "semantic",
            summary: SettingsCopy.summarySemantic(installed: installed)
        ) {
            statusLine

            SettingsActionButton(title: modelPick == nil ? SettingsCopy.semStep1Idle
                                                         : SettingsCopy.semStep1Done) {
                showModelPicker = true
            }
            SettingsNote(text: SettingsCopy.semStep1Hint)

            SettingsActionButton(title: tokPick == nil ? SettingsCopy.semStep2Idle
                                                       : SettingsCopy.semStep2Done) {
                showTokPicker = true
            }
            SettingsNote(text: SettingsCopy.semStep2Hint)

            SettingsActionButton(title: busy ? SettingsCopy.semStep3Busy : SettingsCopy.semStep3Idle,
                                 busy: busy,
                                 enabled: modelPick != nil && tokPick != nil) {
                install()
            }
            SettingsNote(text: SettingsCopy.semStep3Hint)

            if !resultText.isEmpty {
                SettingsNote(text: resultText, topPad: 4)
            }

            advancedHeader
            if advanced {
                // sem_threshold：updateSettings 轻量通道（不触发副作用）
                SettingsDropdownRow(label: SettingsCopy.semThresholdLabel,
                                    options: [
                                        DropdownOption(label: SettingsCopy.semThreshold5, value: "5"), DropdownOption(label: SettingsCopy.semThreshold10, value: "10"), DropdownOption(label: SettingsCopy.semThreshold20, value: "20")],
                                    current: "\(s.semThreshold)") { v in
                    if let n = Int(v) {
                        store.updateSettings { $0.semThreshold = n }
                    }
                }
            }
        }
        .fileImporter(isPresented: $showModelPicker,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            modelPick = try? result.get().first
        }
        .fileImporter(isPresented: $showTokPicker,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            tokPick = try? result.get().first
        }
        .onAppear {
            installed = SemanticImport.isInstalled()
        }
    }

    // MARK: 状态行 / 高级折叠头

    @ViewBuilder
    private var statusLine: some View {
        if installed {
            AppText(SettingsCopy.semStatus(installed: true), lvl: .bodyS, color: theme.accent)
        } else {
            AppText(SettingsCopy.semStatus(installed: false), lvl: .bodyS, color: theme.text2)
        }
    }

    private var advancedHeader: some View {
        Button {
            withAnimation { advanced.toggle() }
        } label: {
            HStack {
                AppText(SettingsCopy.semAdvancedHeader, lvl: .bodyS)
                Spacer()
                Image(systemName: advanced ? "chevron.up" : "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(theme.text2)
            }
            .frame(minHeight: ComponentMetrics.buttonMin, alignment: .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 导入（③）

    private func install() {
        guard let m = modelPick, let t = tokPick, !busy else { return }
        busy = true
        resultText = ""
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try SemanticImport.install(model: m, tokenizer: t)
                }.value
                busy = false
                installed = SemanticImport.isInstalled()
                let mSize = SemanticImport.fileSize(SemanticImport.modelURL)
                let tSize = SemanticImport.fileSize(SemanticImport.tokURL)
                resultText = String(format: "model.onnx %.1f MB · tokenizer.json %.1f MB",
                                    Double(mSize) / 1_048_576.0, Double(tSize) / 1_048_576.0)
                AppServices.shared.showToast(SettingsCopy.semImportOkToast)
            } catch {
                busy = false
                let msg = (error as? CustomStringConvertible)?.description ?? "未知错误"
                resultText = SettingsCopy.semImportFailToast(msg)
                AppServices.shared.showToast(SettingsCopy.semImportFailToast(msg))
            }
        }
    }
}
