//
//  SettingsSectionsData.swift
//  JDLV
//
//  P12：设置页 ① 数据源（§2）与 ② 网络与代理（§3）两张分组卡。
//
//  - 文本输入走 store.edit（800ms 防抖变换链）；开关/选择走 store.editNow（立即落盘）。
//  - editingOther：编辑另一数据源时 ConnFields 显示另一侧字段，不影响当前连接。
//  - 测试连接（① 与 ② 共用）：SettingsDiagnostics.testConnection —— connLock 串行、
//    两库各建连一次；成功（✓ 开头）时 clearOffline + Db.reset + bumpData + Toast。
//

import SwiftUI
import JDLVCore

// MARK: - ① 数据源 (改完自动保存) — key `db`（§2 逐字）

struct DataSourceCard: View {

    var firstRun: Bool = false

    @EnvironmentObject private var store: SettingsStore
    @Environment(\.appTheme) private var theme

    @State private var loaded = false

    // 两侧字段草稿（输入即时回显；落盘走 store.edit 变换链）
    @State private var remoteHost = ""
    @State private var remotePort = ""
    @State private var remoteUser = ""
    @State private var remotePass = ""
    @State private var remoteJdb = ""
    @State private var remoteSht = ""

    @State private var showPlain = false
    // R4：明文 10 秒自动收回；onDisappear 强制收回
    @State private var revealTask: Task<Void, Never>? = nil
    @State private var testing = false
    @State private var testResult = ""

    var body: some View {
        let s = store.settings
        SettingsGroupCard(
            title: SettingsCopy.groupDb,
            rememberKey: "db",
            defaultExpanded: firstRun || s.user.isEmpty,   // 唯一自动展开例外（§0.3）
            summary: SettingsCopy.summaryDb(s)
        ) {
            connFields()

            // A7/R7：口令读取失败显式提示（绝不静默当空口令连库）
            if store.secretReadFailed {
                SettingsNote(text: "口令读取失败：\(store.secretReadMessage) — 请重新输入口令",
                             topPad: 4, color: .red)
                    .accessibilityIdentifier("settings_secret_read_failed")
            }

            AppSwitchRow(label: SettingsCopy.dsTlsLabel,
                         checked: s.dbSsl,
                         hint: SettingsCopy.dsTlsDesc) { v in
                editNow { $0.dbSsl = v }
            }

            // connect_timeout 档位 chips 4/8/15/30（任务键清单；文档 §2 无此行）
            SettingsSegmented(label: SettingsCopy.dsConnTimeoutLabel,
                              options: [("4 秒", "4"), ("8 秒", "8"), ("15 秒", "15"), ("30 秒", "30")],
                              current: connectTimeoutCurrent,
                              showLabel: true) { v in
                if let n = Int(v) { editNow { $0.connectTimeout = n } }
            }

            SettingsDropdownRow(label: "查询超时",
                                options: queryTimeoutOptions,
                                current: "\(s.queryTimeout)") { v in
                if let n = Int(v) { editNow { $0.queryTimeout = n } }
            }

            SettingsNote(text: SettingsCopy.dsTestIsolationNote, topPad: 4)

            SettingsActionButton(title: SettingsCopy.dsTestButton,
                                 busyTitle: SettingsCopy.dsTestingText,
                                 busy: testing,
                                 id: "ds_test_button") {
                runTest()
            }

            if !testResult.isEmpty {
                SettingsNote(text: testResult, topPad: 6)
                    .accessibilityIdentifier("settings_test_result")
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            loadDraft(s)
        }
        .onDisappear {
            showPlain = false
            revealTask?.cancel()
        }
    }

    private var connectTimeoutCurrent: String {
        [4, 8, 15, 30].contains(store.settings.connectTimeout)
            ? "\(store.settings.connectTimeout)" : ""
    }

    private var queryTimeoutOptions: [DropdownOption] {
        [DropdownOption(label: "4 秒", value: "4"),
         DropdownOption(label: "8 秒 (推荐)", value: "8"),
         DropdownOption(label: "15 秒", value: "15"),
         DropdownOption(label: "30 秒", value: "30")]
    }

    // MARK: ConnFields（T08：仅远程连接字段；本地数据源已移除）

    @ViewBuilder
    private func connFields() -> some View {
        SettingsLabeledRow(label: SettingsCopy.dsLabelHost) {
            CompactField(text: $remoteHost,
                         placeholder: SettingsCopy.dsPhHost,
                         id: "dsfield_remote_host") { v in
                editDebounced { $0.remoteHost = v }
            }
        }
        SettingsLabeledRow(label: SettingsCopy.dsLabelPort) {
            CompactField(text: $remotePort,
                         placeholder: SettingsCopy.dsPhPortRemote,
                         keyboard: .numberPad,
                         id: "dsfield_remote_port") { v in
                editDebounced { $0.remotePort = v }
            }
        }
        SettingsLabeledRow(label: SettingsCopy.dsLabelUser) {
            CompactField(text: $remoteUser,
                         placeholder: SettingsCopy.dsPhUser,
                         id: "dsfield_remote_user") { v in
                editDebounced { $0.remoteUser = v }
            }
        }
        SettingsLabeledRow(label: SettingsCopy.dsLabelPass) {
            CompactField(text: $remotePass,
                         placeholder: SettingsCopy.dsPhPass,
                         secure: true,
                         showPlain: showPlain,
                         trailingTitle: showPlain ? SettingsCopy.dsHide : SettingsCopy.dsPlain,
                         onTrailing: {
                             Task {
                                 guard await BiometricGate.authenticate(reason: "查看数据库口令") else { return }
                                 showPlain = true
                                 revealTask?.cancel()
                                 revealTask = Task {
                                     try? await Task.sleep(nanoseconds: 10_000_000_000)
                                     if !Task.isCancelled { showPlain = false }
                                 }
                             }
                         },
                         id: "dsfield_remote_pass") { v in
                editDebounced { $0.remotePass = v }
            }
        }
        SettingsLabeledRow(label: SettingsCopy.dsLabelJdbDb) {
            CompactField(text: $remoteJdb,
                         placeholder: SettingsCopy.dsPhJdb,
                         id: "dsfield_remote_jdb") { v in
                editDebounced { $0.remoteJdb = v }
            }
        }
        SettingsLabeledRow(label: SettingsCopy.dsLabelShtDb) {
            CompactField(text: $remoteSht,
                         placeholder: SettingsCopy.dsPhSht,
                         id: "dsfield_remote_sht") { v in
                editDebounced { $0.remoteSht = v }
            }
        }
    }

    // MARK: 草稿与写通道

    private func loadDraft(_ s: AppSettings) {
        remoteHost = s.remoteHost
        remotePort = s.remotePort
        remoteUser = s.remoteUser
        remotePass = s.remotePass
        remoteJdb = s.remoteJdb
        remoteSht = s.remoteSht
    }

    private func editDebounced(_ t: @escaping SettingsTransform) {
        store.edit(t)
    }

    private func editNow(_ t: @escaping SettingsTransform) {
        Task { await store.editNow(t) }
    }

    // MARK: 测试连接（§13；成功 → clearOffline + Db.reset + bumpData + Toast）

    private func runTest() {
        testing = true
        testResult = SettingsCopy.dsTestingText
        Task {
            // A4/R4：先把 800ms 防抖链落盘，再用「卡片草稿 ∪ 落盘值」显式测试
            await store.flushPendingEdits()
            var draft = store.settings
            draft.remoteHost = remoteHost
            draft.remotePort = remotePort
            draft.remoteUser = remoteUser
            draft.remotePass = remotePass
            draft.remoteJdb = remoteJdb
            draft.remoteSht = remoteSht
            let r = await SettingsDiagnostics.testConnection(draft)
            testing = false
            testResult = r
            await SettingsDiagnostics.applyConnTestOutcome(r, store: store)
        }
    }
}

// MARK: - ② 网络与代理 — key `proxy`（§3 逐字）

struct ProxyCard: View {


    @EnvironmentObject private var store: SettingsStore
    @Environment(\.appTheme) private var theme
    // A2/R2：数据库隧道生命周期（错误横显 + 端口可见性）
    @ObservedObject private var tunnel = ProxyTunnelManager.shared

    @State private var loaded = false
    @State private var proxyHost = ""
    @State private var proxyPort = ""
    @State private var testing = false
    @State private var testResult = ""

    var body: some View {
        let s = store.settings
        SettingsGroupCard(
            title: SettingsCopy.groupProxy,
            rememberKey: "proxy",
            summary: SettingsCopy.summaryProxy(s)
        ) {
            SettingsLabeledRow(label: SettingsCopy.proxyHostLabel) {
                CompactField(text: $proxyHost,
                             placeholder: SettingsCopy.proxyHostPh) { v in
                    editDebounced(v, proxyPort)
                }
            }
            SettingsLabeledRow(label: SettingsCopy.proxyPortLabel) {
                CompactField(text: $proxyPort,
                             placeholder: SettingsCopy.proxyPortPh,
                             keyboard: .numberPad) { v in
                    // 输入过滤：只保留数字字符（§3 逐字规则）
                    let digits = String(v.filter { $0.isASCII && $0.isNumber })
                    if digits != v { proxyPort = digits }
                    editDebounced(proxyHost, digits)
                }
            }
            SettingsNote(text: SettingsCopy.proxyPortNote, topPad: 2)

            AppSwitchRow(label: SettingsCopy.proxyDbLabel,
                         checked: s.proxyDb,
                         hint: SettingsCopy.proxyDbDesc) { v in
                editNow { $0.proxyDb = v }
            }
            AppSwitchRow(label: SettingsCopy.proxyJdbLabel,
                         checked: s.proxyCdnJdb,
                         hint: SettingsCopy.proxyJdbDesc) { v in
                editNow { $0.proxyCdnJdb = v }
            }
            AppSwitchRow(label: SettingsCopy.proxyShtLabel,
                         checked: s.proxyCdnSht,
                         hint: SettingsCopy.proxyShtDesc) { v in
                editNow { $0.proxyCdnSht = v }
            }
            SettingsNote(text: SettingsCopy.proxyOverlayNote, topPad: 2)

            SettingsActionButton(title: SettingsCopy.proxyTestButton,
                                 busyTitle: SettingsCopy.dsTestingText,
                                 busy: testing,
                                 id: "proxy_test_button") {
                runTest()
            }
            if !testResult.isEmpty {
                SettingsNote(text: testResult, topPad: 6)
            }
            // A2/R2：隧道故障实时显示（保留旧配置语义由 Manager 保证）
            if let tunnelErr = tunnel.lastError {
                SettingsNote(text: tunnelErr, topPad: 6, color: .red)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            proxyHost = s.proxyHost
            proxyPort = s.proxyPort
        }
    }

    private func editDebounced(_ host: String, _ port: String) {
        store.edit { s in
            s.proxyHost = host
            s.proxyPort = port
        }
    }

    private func editNow(_ t: @escaping SettingsTransform) {
        Task { await store.editNow(t) }
    }

    private func runTest() {
        testing = true
        // R3 问题 2：代理测试 = 图床探测（ProxyProbe），与数据库测试（数据源卡）分离
        testResult = "正在经代理探测图床…"
        Task {
            await store.flushPendingEdits()
            var draft = store.settings
            draft.proxyHost = proxyHost
            draft.proxyPort = proxyPort
            let r = await ProxyProbe.test(draft)
            testing = false
            testResult = r.message
            AppServices.shared.showToast(r.ok ? "✓ 图床可达" : "✗ 图床不可达")
        }
    }
}
