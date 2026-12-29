import Foundation
import SwiftUI
import JDLVCore

//
//  AppServices.swift —— App 壳全局状态（07 A5：横幅与 Toast；MainVm.showToast 对位）。
//
//  - toast：全局单一 Toast 通道（showSnackbar Short ≈ 2s 后 clearToast）。
//  - networkOffline：仅网络不可达提示（T08 已移除 Core 离线软标记）。
//  - restored：恢复横幅（离线→在线后只提示不自动重拉），showRestored() 里 6 秒
//    Task.sleep 自消（07 A5 / 10 §0.1：显示 6000ms，不触发列表自动重拉）。
//
//  P8 只建状态与驱动；离线提示仅依据网络连通状态，不驱动本地缓存数据源。
//

@MainActor
final class AppServices: ObservableObject {
    static let shared = AppServices()

    /// 全局 Toast（VM 侧 showToast 写入，页面无需订阅）
    @Published var toast: String?
    /// 网络离线标记（T08：只反映网络可达性；不再区分本地缓存/影子库数据源）
    @Published var networkOffline = false
    /// 离线→在线恢复横幅可见（6 秒自消）
    @Published var restored = false

    private var toastTask: Task<Void, Never>?
    private var restoredTask: Task<Void, Never>?

    private init() {}

    // MARK: 离线提示（仅网络状态；不再有本地数据源回退）

    /// 更新网络不可达横幅；离线→在线切换时调用 showRestored()（恢复横幅 6s 自消）
    func setNetworkOnline(_ online: Bool) {
        let wasOffline = networkOffline
        networkOffline = !online
        if wasOffline && online { showRestored() }
    }

    // MARK: Toast

    /// 全局 Toast（Short ≈ 2s 自动清位）
    func showToast(_ msg: String) {
        toastTask?.cancel()
        toast = msg
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.clearToast()
        }
    }

    /// 页面消费后清位（对齐 Android clearToast）
    func clearToast() {
        toastTask?.cancel()
        toastTask = nil
        if toast != nil { toast = nil }
    }

    // MARK: 恢复横幅（6 秒自消）

    /// 离线→在线后调用：只更新横幅，绝不自动重拉列表
    func showRestored() {
        restoredTask?.cancel()
        restored = true
        restoredTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ComponentMetrics.restoredBannerMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            self?.restored = false
        }
    }
}
