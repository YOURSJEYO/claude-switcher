import Foundation
import AppKit

private let auditKeys = ["代理内核", "TUN网卡", "出口IP", "IP一致", "时区", "地区", "IPv6", "DNS", "WebRTC", "保镖", "规则置顶", "客户端语言", "ASN属性", "生态可达性"]

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(description: message) }
}

private func spin(until condition: () -> Bool, timeout: TimeInterval = 6) throws {
    let limit = Date().addingTimeInterval(timeout)
    while !condition(), Date() < limit {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    try expect(condition(), "等待异步结果超时")
}

private func pump(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

private final class FakeClock {
    var now: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
        self.now = start
    }
    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

private final class FakeClaudeActivityProbe: ClaudeActivityProbing {
    var snapshot: ClaudeActivitySnapshot = .notRunning
    var quitResult = true
    private(set) var lifecycleStartedCount = 0
    private(set) var stopAllCount = 0
    private(set) var pointerMonitorActive = false
    private(set) var quitRequestCount = 0

    private var onInteraction: (() -> Void)?
    private var onClaudeLaunched: (() -> Void)?
    private var onClaudeTerminated: (() -> Void)?
    private var onSystemWake: (() -> Void)?

    func startLifecycleMonitors(
        onInteraction: @escaping () -> Void,
        onClaudeLaunched: @escaping () -> Void,
        onClaudeTerminated: @escaping () -> Void,
        onSystemWake: @escaping () -> Void
    ) {
        lifecycleStartedCount += 1
        self.onInteraction = onInteraction
        self.onClaudeLaunched = onClaudeLaunched
        self.onClaudeTerminated = onClaudeTerminated
        self.onSystemWake = onSystemWake
    }

    func setPointerMonitorActive(_ active: Bool) {
        pointerMonitorActive = active
    }

    func stopAllMonitors() {
        stopAllCount += 1
        pointerMonitorActive = false
        onInteraction = nil
        onClaudeLaunched = nil
        onClaudeTerminated = nil
        onSystemWake = nil
    }

    func sample(completion: @escaping (ClaudeActivitySnapshot) -> Void) {
        completion(snapshot)
    }

    func requestGracefulQuit() -> Bool {
        quitRequestCount += 1
        return quitResult
    }

    func emitInteraction() { onInteraction?() }
    func emitLaunch() { onClaudeLaunched?() }
    func emitTerminate() { onClaudeTerminated?() }
    func emitWake() { onSystemWake?() }
}

private final class Fixture {
    let root: URL
    let core: URL
    let suiteName = "claude-switcher-tests.\(UUID().uuidString)"
    let noticeDefaults: UserDefaults

    init() throws {
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw TestFailure(description: "无法创建隔离偏好存储")
        }
        noticeDefaults = defaults
        noticeDefaults.removePersistentDomain(forName: suiteName)
        let trash = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("_trash")
        root = trash.appendingPathComponent("menu-bar-model-\(UUID().uuidString)")
        core = root.appendingPathComponent("fake-core.sh")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try write("audit", auditKeys.map { "\($0)=ok" }.joined(separator: "\n") + "\n")
        try write("status", "current=A hasA=1 hasB=0\n")
        try write("switch-output", "OK:已切换到账号 B\n")
        try write("core-script", """
        #!/bin/bash
        root="$(cd "$(dirname "$0")" && pwd)"
        printf '%s\\n' "$*" >> "$root/calls"
        delay() { if [ -f "$root/$1-delay" ]; then /bin/sleep "$(cat "$root/$1-delay")"; fi; }
        result() { if [ -f "$root/$1-exit" ]; then exit "$(cat "$root/$1-exit")"; fi; }
        case "$1" in
          checkdetail) delay check; cat "$root/audit"; result check ;;
          status) cat "$root/status"; result status ;;
          get-client) echo 'client=clash-verge' ;;
          get-check-config) cat "$root/check-config"; result get-config ;;
          set-check-config) printf '%s\n' "$2" > "$root/saved-config"; result set-config ;;
          switch) delay switch; cat "$root/switch-output"; result switch ;;
          fix) delay fix; echo 'FIX:演示修复完成'; result fix ;;
          fingerprint) delay fingerprint; echo 'GPU=ok:演示设备' ;;
          quit-claude) delay quit-claude; if [ -f "$root/quit-claude-output" ]; then cat "$root/quit-claude-output"; else echo 'OK:已退出 Claude 桌面版与 Claude Code CLI'; fi; result quit-claude ;;
          *) exit 2 ;;
        esac
        """)
        try FileManager.default.moveItem(at: root.appendingPathComponent("core-script"), to: core)
    }

    deinit {
        noticeDefaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ name: String, _ value: String) throws {
        try value.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func audit(_ changes: [String: String] = [:]) throws {
        try write("audit", auditKeys.map { "\($0)=\(changes[$0] ?? "ok")" }.joined(separator: "\n") + "\n")
    }

    func vm(checkTimeout: TimeInterval = 2, operationTimeout: TimeInterval = 2,
            activityProbe: ClaudeActivityProbing? = nil,
            nowProvider: @escaping () -> Date = Date.init,
            idlePollInterval: TimeInterval = 60) -> VM {
        VM(core: core.path, checkTimeout: checkTimeout, operationTimeout: operationTimeout,
           noticeDefaults: noticeDefaults, activityProbe: activityProbe,
           nowProvider: nowProvider, idlePollInterval: idlePollInterval)
    }

    var calls: [String] {
        ((try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    func idle(_ vm: VM) throws { try spin { !vm.isBusy } }

    func deniedSwitch(_ vm: VM) throws {
        vm.switchTo("B")
        try idle(vm)
        try expect(vm.phase == .failed, "审计异常应阻断切换")
        try expect(!calls.contains { $0.hasPrefix("switch ") }, "审计异常仍执行了 switch")
        try expect(vm.canQuit, "失败后应该可以退出")
    }
}

@main
struct MenuBarModelTests {
    static func main() {
        do {
            guard CommandLine.arguments.count == 2 else { throw TestFailure(description: "缺少测试场景") }
            let name = CommandLine.arguments[1]
            let f = try Fixture()
            switch name {
            case "startup_once":
                let vm = f.vm()
                vm.start(); vm.start()
                try f.idle(vm)
                try expect(f.calls == ["checkdetail", "get-client", "status"], "启动不应重复检查")
                try expect(vm.phase == .ready && vm.lastCheckSummary == "通过" && vm.current == "A", "初始状态不一致")
            case "official_release_acknowledgement":
                let vm = f.vm()
                vm.prepareOfficialReleaseNotice()
                try expect(vm.activeNotice == .officialRelease, "首次应展示免费提醒")
                try expect(OfficialReleaseReminder.shouldShow(in: f.noticeDefaults), "显示不等于已读")
                vm.activeNotice = nil // 关闭按钮或系统关闭，不等于点击「知道了」。
                vm.prepareOfficialReleaseNotice()
                try expect(vm.activeNotice == nil, "同次运行不应重复自动提醒")

                let restarted = f.vm()
                restarted.prepareOfficialReleaseNotice()
                try expect(restarted.activeNotice == .officialRelease, "未确认时下次启动仍应提醒")
                restarted.acknowledgeOfficialReleaseNotice()
                try expect(restarted.activeNotice == nil, "确认应关闭提醒")

                guard let freshDefaults = UserDefaults(suiteName: f.suiteName) else {
                    throw TestFailure(description: "无法重新打开隔离偏好存储")
                }
                let acknowledged = VM(core: f.core.path, noticeDefaults: freshDefaults)
                acknowledged.prepareOfficialReleaseNotice()
                try expect(acknowledged.activeNotice == nil, "新模型和偏好实例应保留确认状态")
                acknowledged.presentNotice(.officialRelease)
                try expect(acknowledged.activeNotice == .officialRelease, "已读后仍可手动复看")
                acknowledged.activeNotice = nil
                acknowledged.presentNotice(.security)
                try expect(acknowledged.activeNotice == .security, "安全公告仍应可访问")
                try expect(f.calls.isEmpty, "查看提醒不应调用核心脚本")
            case "official_release_modal_guard":
                let vm = f.vm()
                vm.showSettingsSheet = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "设置未关闭时不能叠加公告")
                vm.showSettingsSheet = false
                vm.showUpdateSheet = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "更新未关闭时不能叠加公告")
                vm.showUpdateSheet = false
                vm.showFingerprint = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "指纹未关闭时不能叠加公告")
                vm.showFingerprint = false
                vm.showAIPrompt = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "提示词未关闭时不能叠加公告")
                vm.showAIPrompt = false
                vm.presentNotice(.security)
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == .security, "不能覆盖已打开的安全公告")
                vm.activeNotice = nil
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == .officialRelease, "其他面板关闭后可查看提醒")
                try expect(OfficialReleaseReminder.shouldShow(in: f.noticeDefaults), "手动查看不应自动标记已读")
            case "official_release_window_lifecycle":
                let vm = f.vm()
                let delegate = AppDelegate(vm: vm)
                delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
                try spin { vm.activeNotice == .officialRelease }
                try spin { delegate.mainWindow?.attachedSheet != nil }
                try f.idle(vm)
                try expect(delegate.mainWindow?.isVisible == true, "首次提醒需要可见窗口")
                try expect(f.calls == ["checkdetail", "get-client", "status"], "提醒不得中断或重复启动检查")
                vm.acknowledgeOfficialReleaseNotice()
                try spin { delegate.mainWindow?.attachedSheet == nil }
                let first = delegate.mainWindow
                first?.performClose(nil)
                delegate.showMainWindow()
                _ = delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false)
                try expect(delegate.mainWindow === first && first?.isVisible == true, "重开仍应复用窗口")
                try expect(vm.activeNotice == nil, "确认后重开不自动提醒")
                first?.orderOut(nil)
                delegate.showMainWindow()
                vm.presentNotice(.officialRelease)
                try spin { first?.attachedSheet != nil }
                try expect(first?.isVisible == true && vm.activeNotice == .officialRelease, "隐藏窗口后可手动复看")
                try expect(f.calls == ["checkdetail", "get-client", "status"], "手动查看不得重复审计")
                vm.activeNotice = nil
                try spin { first?.attachedSheet == nil }
                first?.orderOut(nil)
            case "multi_account_status":
                try f.write("status", "current=A hasA=1 hasB=1 hasC=1 hasD=0 accounts=A,B,C accA=1.2G@2026-10-20 accB=900M@2026-10-19 accC=2.0G@2026-10-18\n")
                try f.write("switch-output", "OK:已切换到账号 C\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.archived == Set(["A", "B", "C"]), "应解析三个已建档账号")
                try expect(vm.stamps["A"] == AccountStamp(size: "1.2G", date: "2026-10-20"), "应解析账号大小与日期")
                let card = ContentView(vm: vm)
                try expect(card.accountSubtitle("A") == "当前", "当前账号副标题不正确")
                try expect(card.accountSubtitle("B") == "已建档 · 900M · 10-19", "已建档副标题应带大小与日期")
                try expect(card.accountSubtitle("D") == "未初始化", "空槽位副标题不正确")
                vm.switchTo("C"); try f.idle(vm)
                try expect(vm.current == "C" && vm.note.isEmpty, "已建档的 C 不应提示首次登录")
                try expect(f.calls.contains("switch C"), "C 应被允许切换")
            case "first_use_cd_note":
                try f.write("status", "current=A hasA=1 hasB=1 hasC=1 hasD=0 accounts=A,B,C\n")
                try f.write("switch-output", "OK:已切换到账号 D\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                vm.switchTo("D"); try f.idle(vm)
                try expect(vm.current == "D", "D 应被允许切换")
                try expect(vm.note.contains("D 号首次使用") && vm.note.contains("登录"), "D 首次使用应提示登录")
            case "legacy_status_fallback":
                try f.write("status", "current=B hasA=1 hasB=1\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.current == "B" && vm.archived == Set(["A", "B"]), "旧版 status 应回退为 A/B")
            case "invalid_multi_account_status":
                try f.write("status", "current=A hasA=1 hasB=0 hasC=0 hasD=0 accounts=A,E\n")
                let vm = f.vm()
                try f.deniedSwitch(vm)
                try expect(vm.current == "未知", "非法账号列表不可进入界面")
            case "warnings_allowed":
                try f.audit(["ASN属性": "warn:演示机房"])
                let vm = f.vm()
                vm.switchTo("B")
                try f.idle(vm)
                try expect(vm.lastCheckSummary == "有警告" && vm.current == "B", "警告应展示并允许切换")
                try expect(f.calls == ["checkdetail", "get-client", "status", "switch B"], "切换前必须先完整审计")
            case "skipped_optional_allowed":
                try f.audit(["DNS": "skip:用户已禁用", "WebRTC": "skip:用户已禁用"])
                let vm = f.vm()
                vm.switchTo("B")
                try f.idle(vm)
                try expect(vm.phase == .done && vm.current == "B", "显式跳过的非关键项不应阻断切换")
                try expect(vm.rows.first { $0.name == "DNS 走隧道" }?.state == .skip, "跳过项必须显示 skip")
            case "settings_round_trip":
                try f.write("check-config", #"{"disabled":["DNS"],"allowOptionalFailures":true,"logging":false}"#)
                let vm = f.vm()
                vm.loadCheckConfig()
                try spin { !vm.settingsBusy }
                try expect(vm.disabledChecks == Set(["DNS"]), "应读取已禁用的 DNS 检查")
                try expect(vm.allowOptionalFailures && !vm.loggingEnabled, "应读取非关键失败与日志设置")
                vm.disabledChecks.insert("WebRTC")
                vm.saveCheckConfig()
                try spin { !vm.settingsBusy }
                try f.idle(vm)
                let saved = try String(contentsOf: f.root.appendingPathComponent("saved-config"), encoding: .utf8)
                guard let data = saved.data(using: .utf8) else { throw TestFailure(description: "配置不是有效 UTF-8") }
                let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let disabled = config?["disabled"] as? [String]
                try expect(Set(disabled ?? []) == Set(["DNS", "WebRTC"]), "保存必须保留已有禁用项并加入 WebRTC")
                try expect(config?["allowOptionalFailures"] as? Bool == true, "保存必须保留非关键失败设置")
                try expect(config?["logging"] as? Bool == false, "保存必须保留日志开关")
                try expect(f.calls.contains("checkdetail"), "保存成功后必须重新检查")
            case "local_status_refresh":
                let vm = f.vm()
                vm.refreshAccountStatus()
                try expect(f.calls.isEmpty, "菜单提前出现时不可抢占启动审计")
                vm.start(); try f.idle(vm)
                try f.write("status", "current=B hasA=1 hasB=1\n")
                vm.refreshAccountStatus(); try f.idle(vm)
                try expect(f.calls == ["checkdetail", "get-client", "status", "status"], "展开菜单只应读取本地状态")
                try expect(vm.current == "B" && vm.lastCheckSummary == "通过", "账号更新不应改变上次审计结果")
            case "fresh_audit":
                let vm = f.vm()
                vm.refresh(); try f.idle(vm)
                try f.audit(["TUN网卡": "fail:已断开"])
                try f.deniedSwitch(vm)
                try expect(f.calls.filter { $0 == "checkdetail" }.count == 2, "不可复用上次通过结果")
            case "failed_check":
                try f.audit(["WebRTC": "fail:演示失败"])
                try f.deniedSwitch(f.vm())
            case "incomplete_check":
                try f.write("audit", auditKeys.dropLast().map { "\($0)=ok" }.joined(separator: "\n"))
                try f.deniedSwitch(f.vm())
            case "duplicate_check":
                try f.write("audit", auditKeys.dropLast().map { "\($0)=ok" }.joined(separator: "\n") + "\n代理内核=ok\n")
                try f.deniedSwitch(f.vm())
            case "duplicate_overwrite":
                try f.audit(["TUN网卡": "fail:断开"])
                let s = try String(contentsOf: f.root.appendingPathComponent("audit"), encoding: .utf8)
                try f.write("audit", s + "TUN网卡=ok\n")
                try f.deniedSwitch(f.vm())
            case "empty_check":
                try f.write("audit", "")
                try f.deniedSwitch(f.vm())
            case "unknown_check_code":
                try f.audit(["TUN网卡": "unknown"])
                try f.deniedSwitch(f.vm())
            case "empty_check_code":
                try f.audit(["TUN网卡": ""])
                try f.deniedSwitch(f.vm())
            case "nonzero_check":
                try f.write("check-exit", "7")
                try f.deniedSwitch(f.vm())
            case "timeout_check":
                try f.write("check-delay", "3")
                let vm = f.vm(checkTimeout: 0.1)
                try f.deniedSwitch(vm)
                try expect(vm.lastCheckSummary == "失败" && vm.banner.contains("超时"), "超时不可展示通过")
            case "invalid_status":
                try f.write("status", "current=B hasB=1")
                let vm = f.vm()
                try f.deniedSwitch(vm)
                try expect(vm.current == "未知", "账号读取失败不可沿用旧状态")
                try expect(vm.lastCheckSummary == "失败", "账号读取失败时菜单不可显示通过")
            case "nonzero_status":
                try f.write("status-exit", "1")
                try f.deniedSwitch(f.vm())
            case "switch_note_then_failure":
                try f.write("switch-output", "NOTE:开始切换\nFAIL:模拟归档失败\n")
                let vm = f.vm()
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A", "NOTE 后的 FAIL 不可当作成功")
            case "empty_switch":
                try f.write("switch-output", "")
                let vm = f.vm()
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A", "空切换结果不可当作成功")
            case "nonzero_switch":
                try f.write("switch-exit", "4")
                let vm = f.vm()
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A", "非零退出即使打印 OK 也不可当作成功")
            case "timeout_switch":
                try f.write("switch-delay", "3")
                let vm = f.vm(operationTimeout: 0.1)
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A" && vm.canQuit, "切换超时应恢复可操作状态")
            case "busy_guard":
                try f.write("switch-delay", "0.2")
                let vm = f.vm()
                vm.switchTo("B")
                try expect(!vm.canQuit, "切换请求开始后不可退出")
                vm.switchTo("A"); vm.refresh(); vm.fixAll(); vm.inspectFingerprint()
                try f.idle(vm)
                try expect(f.calls == ["checkdetail", "get-client", "status", "switch B"], "忙碌时应忽略重复操作")
                try expect(vm.canQuit && vm.current == "B", "切换完成后应允许退出")
            case "fix_guard":
                try f.write("fix-delay", "0.2")
                let vm = f.vm()
                vm.fixAll()
                try expect(!vm.canQuit, "修复期间不可退出")
                vm.refresh(); vm.switchTo("B"); vm.fixAll()
                try f.idle(vm)
                try expect(f.calls == ["fix", "checkdetail", "get-client", "status"], "修复结束必须重新检查，不能并行执行")
                try expect(vm.canQuit && vm.phase == .ready, "修复后应该可以退出")
            case "failed_fix":
                try f.write("fix-exit", "1")
                let vm = f.vm()
                vm.fixAll(); try f.idle(vm)
                try expect(vm.phase == .failed && vm.canQuit && f.calls == ["fix"], "修复失败不可被后续状态覆盖")
            case "checking_allows_quit":
                try f.write("check-delay", "0.2")
                let vm = f.vm()
                vm.refresh()
                try expect(vm.canQuit, "普通检查期间应允许退出")
                try f.idle(vm)
            case "hide_after_success":
                let vm = f.vm()
                var hidden = false
                vm.onSwitchCompleted = { hidden = true }
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .done && !hidden, "成功提示应该短暂保留")
                try spin(until: { hidden })
                try expect(vm.phase == .ready && vm.current == "B", "成功后应恢复就绪，不应退出进程")
            case "reopen_cancels_hide":
                let vm = f.vm()
                var hidden = false
                vm.onSwitchCompleted = { hidden = true }
                vm.switchTo("B"); try f.idle(vm)
                vm.prepareToShow()
                pump(2.4)
                try expect(!hidden && vm.phase == .ready, "主动重开窗口后不能被旧回调隐藏")
            case "window_lifecycle":
                let vm = f.vm()
                let app = NSApplication.shared
                let delegate = AppDelegate(vm: vm)
                app.setActivationPolicy(.accessory)
                delegate.showMainWindow()
                let first = delegate.mainWindow
                try expect(first?.isVisible == true, "首次启动应该显示窗口")
                first?.performClose(nil)
                try expect(first?.isVisible == false, "关窗应该隐藏")
                try expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(app), "关窗不应退出")
                delegate.showMainWindow()
                try expect(delegate.mainWindow === first && first?.isVisible == true, "重开应该复用同一窗口")
                delegate.mainWindow?.miniaturize(nil)
                delegate.showMainWindow()
                try expect(first?.isMiniaturized == false, "重开应该恢复最小化窗口")
                first?.orderOut(nil)
            case "termination_guard":
                let vm = f.vm()
                let delegate = AppDelegate(vm: vm)
                let app = NSApplication.shared
                try expect(delegate.applicationShouldTerminate(app) == .terminateNow, "空闲时应该允许退出")
                try f.write("fix-delay", "0.2")
                vm.fixAll()
                try expect(delegate.applicationShouldTerminate(app) == .terminateCancel, "系统退出也必须保护修复操作")
                try f.idle(vm)
                try expect(delegate.applicationShouldTerminate(app) == .terminateNow, "修复结束应该解除退出保护")
            case "status_badge_states":
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.statusBadge.title == "环境安全" && vm.statusBadge.kind == .safe, "全部通过时应显示环境安全")
                try f.audit(["ASN属性": "warn:未获取(ipinfo:HTTP 429)"])
                vm.refresh(); try f.idle(vm)
                try expect(vm.phase == .ready && vm.statusBadge.title == "有警告" && vm.statusBadge.kind == .warning, "存在警告项时总评不应显示环境安全")
                try f.audit(["DNS": "skip:用户已禁用"])
                vm.refresh(); try f.idle(vm)
                try expect(vm.phase == .ready && vm.statusBadge.title == "通过（含跳过）" && vm.statusBadge.kind == .skipped, "存在跳过项时总评应标明含跳过")
                try f.audit(["出口IP": "fail:CN"])
                vm.refresh(); try f.idle(vm)
                try expect(vm.phase == .failed && vm.statusBadge.title == "检查未过" && vm.statusBadge.kind == .failed, "硬性失败应显示检查未过")
            case "quit_with_claude_success":
                try f.write("quit-claude-delay", "0.15")
                let vm = f.vm()
                var terminated = false
                var failedMessage = ""
                vm.quitWithClaude(onTerminated: { terminated = true }, onFailure: { failedMessage = $0 })
                try expect(!vm.canQuit && vm.isQuittingWithClaude, "联动关闭期间不可重复退出")
                try spin { terminated }
                try expect(failedMessage.isEmpty && f.calls == ["quit-claude"], "成功后应调用 quit-claude 并退出")
                try expect(vm.canQuit && !vm.isQuittingWithClaude, "结束后应恢复状态")
            case "quit_with_claude_failure":
                try f.write("quit-claude-exit", "1")
                try f.write("quit-claude-output", "FAIL:Claude Code CLI 未能退出，请手动退出后重试\n")
                let vm = f.vm()
                var terminated = false
                var failedMessage = ""
                vm.quitWithClaude(onTerminated: { terminated = true }, onFailure: { failedMessage = $0 })
                try spin { !failedMessage.isEmpty }
                try expect(!terminated && failedMessage.contains("FAIL:"), "关闭失败时绝不能静默退出")
                try expect(vm.canQuit && !vm.isBusy, "失败后应恢复可操作状态")
                try f.write("quit-claude-exit", "2")
                try f.write("quit-claude-output", "用法: claude-switch.sh check|status\n")
                failedMessage = ""
                vm.quitWithClaude(onTerminated: { terminated = true }, onFailure: { failedMessage = $0 })
                try spin { !failedMessage.isEmpty }
                try expect(!terminated && failedMessage.contains("不支持联动关闭"), "旧版核心应明确提示不支持")
            case "idle_auto_quit_settings_persistence":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                try expect(vm.idleAutoQuitOption == .off && vm.idleAutoQuitState == .disabled, "默认应关闭空闲自动退出")
                try expect(vm.idleAutoQuitStatusLine.isEmpty && probe.lifecycleStartedCount == 0, "关闭时不应启动监听或显示状态")

                f.noticeDefaults.set(-5, forKey: IdleAutoQuitSettings.minutesKey)
                try expect(IdleAutoQuitSettings.load(from: f.noticeDefaults) == .off, "负数配置应安全回退关闭")
                f.noticeDefaults.set(99, forKey: IdleAutoQuitSettings.minutesKey)
                try expect(IdleAutoQuitSettings.load(from: f.noticeDefaults) == .off, "非白名单分钟数应安全回退关闭")

                vm.setIdleAutoQuit(.minutes10)
                try expect(vm.idleAutoQuitOption == .minutes10 && vm.idleAutoQuitState == .waitingForClaude, "启用后应立即进入等待 Claude 状态")
                try expect(probe.lifecycleStartedCount == 1 && !probe.pointerMonitorActive, "未运行 Claude 时不应挂载指针监听")
                try expect(f.calls.isEmpty, "调整空闲自动退出不应触发核心脚本检查")

                guard let freshDefaults = UserDefaults(suiteName: f.suiteName) else {
                    throw TestFailure(description: "无法重新打开隔离偏好存储")
                }
                let restoredProbe = FakeClaudeActivityProbe()
                let restored = VM(core: f.core.path, noticeDefaults: freshDefaults,
                                  activityProbe: restoredProbe, nowProvider: { clock.now }, idlePollInterval: 60)
                try expect(restored.idleAutoQuitOption == .minutes10, "新实例应保留持久化档位")
                restored.setIdleAutoQuit(.off)
                try expect(restored.idleAutoQuitState == .disabled && restoredProbe.stopAllCount >= 1, "关闭时必须停止监听")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_triggers_after_timeout_and_records_summary":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)

                // Claude 启动：建立基线并挂载指针监听
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 1_000_000_000, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()
                try expect(probe.pointerMonitorActive, "Claude 运行时应挂载全局鼠标监听")
                try expect(vm.idleAutoQuitState == .countingDown(remainingSeconds: 300), "启动首帧应开始 5 分钟倒计时")

                // 经过 295 秒，期间仅有极低 Electron 空闲 CPU (~1%) 与微量写入 (2 KiB)
                clock.advance(by: 295)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 3_950_000_000, diskWriteBytes: 2048, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0, "未满 5 分钟绝不能提前退出")
                try expect(vm.idleAutoQuitState == .countingDown(remainingSeconds: 5), "应准确显示剩余 5 秒")

                // 满 300 秒无活动，触发温和退出
                clock.advance(by: 5)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "满 5 分钟应发起一次温和退出")

                // Claude 退出后记录上次自动退出摘要并卸载指针监听
                probe.snapshot = .notRunning
                probe.emitTerminate()
                try expect(vm.idleAutoQuitState == .waitingForClaude && !probe.pointerMonitorActive, "退出后应回到等待状态并卸载指针监听")
                try expect(vm.lastAutoQuitSummary.contains("上次自动退出") && vm.lastAutoQuitSummary.contains("5 分钟"), "应记录自动退出时间与档位")

                // 验证 30 分钟档位需要完整 1800 秒
                vm.setIdleAutoQuit(.minutes30)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 2002, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [2002: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()
                clock.advance(by: 1790)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1, "30 分钟档位在 1790 秒时不应退出")
                clock.advance(by: 10)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2 && vm.idleAutoQuitState == .quitting, "满 30 分钟应发起温和退出")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_resets_on_ui_interaction_and_frontmost_input":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)

                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: true, secondsSinceLastHIDInput: 0,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()

                // 200 秒后收到点击/激活 Claude 界面事件
                clock.advance(by: 200)
                probe.emitInteraction()
                try expect(vm.idleAutoQuitState == .activeSession, "点击 Claude 窗口应标记活跃")

                // 再过 110 秒（距启动 310 秒，但距点击仅 110 秒），不可退出
                clock.advance(by: 110)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: true, secondsSinceLastHIDInput: 110,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .countingDown(remainingSeconds: 190), "交互后应重新计满 5 分钟")

                // 前台窗口内用户打字（hidIdle 变为 2 秒），应重置计时
                clock.advance(by: 185)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: true, secondsSinceLastHIDInput: 2,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "Claude 在前台时新的键盘输入应重置计时")

                // 切到后台后，即使系统键鼠空闲秒数为 0.1（用户在其他 App 操作），绝不能算作 Claude 活动
                clock.advance(by: 299)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: 0.1,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "后台时其他应用的键鼠输入不应阻止 Claude 自动退出")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_pauses_during_active_session_signals":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)

                // 首帧已包含一个常驻 MCP 外部子进程 (PID 1002)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_000_000_000, diskWriteBytes: 0, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                probe.emitLaunch()

                // 1) CPU 活跃（5 秒内增长 0.6s CPU = 12% > 6%）：模拟流式回复
                clock.advance(by: 295)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_000_000_000, diskWriteBytes: 0, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                clock.advance(by: 5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 0, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "流式回复期间高 CPU 活跃必须暂停倒计时")

                // 2) 磁盘写入活跃（增量 >= 64 KiB）
                clock.advance(by: 295)
                vm.idleAutoQuitMonitor.pollNow()
                clock.advance(by: 5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 128 * 1024, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "显著磁盘写入应视为进行中会话")

                // 3) 新增外部工作子进程（PID 1003）：模拟工具或命令执行
                clock.advance(by: 295)
                vm.idleAutoQuitMonitor.pollNow()
                clock.advance(by: 5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 128 * 1024, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                        1003: ClaudeProcessUsage(cpuTimeNs: 10_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "新拉起外部工作子进程应视为进行中会话")

                // 4) 临时子进程退出后，常驻空闲 MCP 子进程 (1002) 不应永久阻断自动退出
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 128 * 1024, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                clock.advance(by: 300)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "仅剩空闲常驻 MCP 子进程时满 5 分钟应正常退出")

                // 5) 缩短档位时重新计时，避免瞬间误退
                vm.setIdleAutoQuit(.minutes30)
                clock.advance(by: 480) // 空闲 8 分钟
                vm.idleAutoQuitMonitor.pollNow()
                vm.setIdleAutoQuit(.minutes5)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .countingDown(remainingSeconds: 300), "从 30 分钟缩短到 5 分钟时必须重新计时")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_guards_busy_timeout_cancel_and_wake":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                try f.write("fix-delay", "0.3")
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()

                // 切换器正在修复时必须暂缓退出
                vm.fixAll()
                clock.advance(by: 310)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .deferred, "切换器忙碌期间不可自动退出 Claude")
                try f.idle(vm)

                // 空闲后允许触发温和退出，进入 quitting
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "忙碌结束后可正常触发温和退出")

                // 等待退出期间用户点击取消，恢复活跃
                clock.advance(by: 3)
                probe.emitInteraction()
                try expect(vm.idleAutoQuitState == .activeSession, "退出等待期间发生交互应取消等待")

                // 再次满 5 分钟触发退出，但 Claude 阻塞拒退超过 15 秒：绝不强杀，退回冷却
                clock.advance(by: 300)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2 && vm.idleAutoQuitState == .quitting, "再次到期应发起温和退出")
                clock.advance(by: 16)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(vm.idleAutoQuitState == .quitTimedOut && probe.quitRequestCount == 2, "超时后应标记未响应并冷却，不可高频重试")
                clock.advance(by: 60)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2, "冷却期内不可重复发送退出请求")

                // 系统休眠唤醒：距上次活动已超过 5 分钟，唤醒后至少宽限 30 秒
                clock.advance(by: 400)
                probe.emitWake()
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2, "系统唤醒瞬间应给予宽限期，不可立刻关闭")
                clock.advance(by: 31)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 3 && vm.idleAutoQuitState == .quitting, "宽限期过后仍无活动应自动退出")
                vm.stopIdleAutoQuitMonitoring()

                // 真实 Darwin libproc 进程树采样冒烟与外部子进程路径分类验证
                let selfPID = getpid()
                let tree = SystemClaudeActivityProbe.sampleProcessTree(rootPIDs: [selfPID], appBundlePrefix: nil)
                try expect(tree[selfPID] != nil, "libproc 进程树采样应包含当前进程自身")
                try expect(!SystemClaudeActivityProbe.isExternalWorkingChild(
                    path: "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)",
                    appBundlePrefix: "/Applications/Claude.app/"
                ), "Electron Helper 不应被判为外部子进程")
                try expect(SystemClaudeActivityProbe.isExternalWorkingChild(
                    path: "/bin/zsh",
                    appBundlePrefix: "/Applications/Claude.app/"
                ), "外部 Shell 工具进程应被判为外部工作子进程")
            default:
                throw TestFailure(description: "未知测试场景：\(name)")
            }
            print("PASS \(name)")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
