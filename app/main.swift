import SwiftUI
import AppKit
import Darwin
import UniformTypeIdentifiers

// MARK: - 模型

enum RowState { case pending, ok, warn, fail, skip }

struct CheckRow: Identifiable {
    let id = UUID()
    let name: String
    let icon: String
    var state: RowState = .pending
    var detail: String = ""
}

enum Phase { case checking, ready, failed, switching, done, fixing }

enum StatusBadgeKind: Equatable { case checking, safe, warning, skipped, failed, switching, fixing, done }

enum NoticePage: String, Identifiable {
    case officialRelease, security
    var id: String { rawValue }
}

enum OfficialReleaseReminder {
    static let seenKey = "officialReleaseReminderSeen.v1"

    static func shouldShow(in defaults: UserDefaults) -> Bool {
        !defaults.bool(forKey: seenKey)
    }

    static func markSeen(in defaults: UserDefaults) {
        defaults.set(true, forKey: seenKey)
    }
}

// MARK: - 空闲自动退出（Claude 桌面版）

enum IdleAutoQuitOption: Int, CaseIterable, Identifiable {
    case off = 0
    case minutes5 = 5
    case minutes10 = 10
    case minutes30 = 30

    var id: Int { rawValue }
    var isEnabled: Bool { self != .off }
    var timeoutSeconds: TimeInterval { TimeInterval(rawValue * 60) }

    var label: String {
        switch self {
        case .off: return "关闭"
        case .minutes5: return "5 分钟"
        case .minutes10: return "10 分钟"
        case .minutes30: return "30 分钟"
        }
    }
}

enum IdleAutoQuitSettings {
    static let minutesKey = "idleAutoQuitMinutes.v1"

    static func load(from defaults: UserDefaults) -> IdleAutoQuitOption {
        let raw = defaults.integer(forKey: minutesKey)
        return IdleAutoQuitOption(rawValue: raw) ?? .off
    }

    static func save(_ option: IdleAutoQuitOption, to defaults: UserDefaults) {
        defaults.set(option.rawValue, forKey: minutesKey)
    }
}

struct ClaudeProcessUsage: Equatable {
    /// 进程累计 CPU 时间（纳秒，user + system）
    let cpuTimeNs: UInt64
    /// 进程累计磁盘写入字节数
    let diskWriteBytes: UInt64
    /// 是否属于 Claude.app 外部衍生的工作子进程（非 Electron 本体与内置 Helper）
    let isExternalChild: Bool
}

struct ClaudeActivitySnapshot: Equatable {
    /// Claude 桌面版主进程 PID；nil 表示未运行
    let mainPID: pid_t?
    /// Claude 桌面版是否为当前前台应用
    let isFrontmost: Bool
    /// 距离上次系统键鼠交互（按键、鼠标点击、滚轮，不含纯鼠标移动）的最小秒数
    let secondsSinceLastHIDInput: TimeInterval?
    /// Claude 桌面版进程树各 PID 的资源占用快照
    let processTree: [pid_t: ClaudeProcessUsage]

    var isRunning: Bool { mainPID != nil }

    static let notRunning = ClaudeActivitySnapshot(
        mainPID: nil, isFrontmost: false, secondsSinceLastHIDInput: nil, processTree: [:]
    )
}

enum IdleAutoQuitState: Equatable {
    case disabled
    case waitingForClaude
    case activeSession
    case countingDown(remainingSeconds: Int)
    case quitting
    case deferred
    case quitTimedOut
}

protocol ClaudeActivityProbing: AnyObject {
    /// 启动 Claude 启停、窗口激活与系统唤醒监听（幂等）
    func startLifecycleMonitors(
        onInteraction: @escaping () -> Void,
        onClaudeLaunched: @escaping () -> Void,
        onClaudeTerminated: @escaping () -> Void,
        onSystemWake: @escaping () -> Void
    )
    /// 按需启停全局鼠标点击/滚轮监听（仅在 Claude 桌面版运行期间挂载，无需辅助功能权限）
    func setPointerMonitorActive(_ active: Bool)
    /// 卸载全部系统监听器
    func stopAllMonitors()
    /// 异步采样 Claude 桌面版运行态、前台态、键鼠空闲秒数及进程树资源
    func sample(completion: @escaping (ClaudeActivitySnapshot) -> Void)
    /// 向当前运行中的 Claude 桌面版发起温和退出（绝不强杀，不触碰 Claude Code CLI）
    func requestGracefulQuit() -> Bool
}

final class SystemClaudeActivityProbe: ClaudeActivityProbing {
    static let claudeBundleID = "com.anthropic.claudefordesktop"
    static let claudeExecutablePath = "/Applications/Claude.app/Contents/MacOS/Claude"

    private let sampleQueue = DispatchQueue(label: "claude-switcher.idle-monitor", qos: .utility)
    private var workspaceObservers: [NSObjectProtocol] = []
    private var pointerMonitor: Any?
    private var onInteractionCallback: (() -> Void)?

    private static let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    deinit {
        stopAllMonitors()
    }

    static func isClaudeDesktop(_ app: NSRunningApplication) -> Bool {
        if app.bundleIdentifier == claudeBundleID {
            return true
        }
        return app.executableURL?.path == claudeExecutablePath
    }

    static func runningClaudeDesktopApps() -> [NSRunningApplication] {
        var seen = Set<pid_t>()
        var result: [NSRunningApplication] = []
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID) {
            if !app.isTerminated, seen.insert(app.processIdentifier).inserted {
                result.append(app)
            }
        }
        for app in NSWorkspace.shared.runningApplications {
            if !app.isTerminated, isClaudeDesktop(app), seen.insert(app.processIdentifier).inserted {
                result.append(app)
            }
        }
        return result
    }

    func startLifecycleMonitors(
        onInteraction: @escaping () -> Void,
        onClaudeLaunched: @escaping () -> Void,
        onClaudeTerminated: @escaping () -> Void,
        onSystemWake: @escaping () -> Void
    ) {
        onInteractionCallback = onInteraction
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter

        let activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isClaudeDesktop(app) else { return }
            onInteraction()
        }

        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isClaudeDesktop(app) else { return }
            onClaudeLaunched()
        }

        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isClaudeDesktop(app) else { return }
            onClaudeTerminated()
        }

        let wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            onSystemWake()
        }

        workspaceObservers = [activateObserver, launchObserver, terminateObserver, wakeObserver]
    }

    func setPointerMonitorActive(_ active: Bool) {
        if !active {
            if let monitor = pointerMonitor {
                NSEvent.removeMonitor(monitor)
                pointerMonitor = nil
            }
            return
        }
        guard pointerMonitor == nil else { return }
        // 仅监听鼠标点击与滚轮，无需辅助功能/输入监控权限，避免 ad-hoc 重签名反复弹窗。
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        pointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            guard let self = self else { return }
            if self.isPointerEventTargetingClaude() {
                self.onInteractionCallback?()
            }
        }
    }

    func stopAllMonitors() {
        setPointerMonitorActive(false)
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        onInteractionCallback = nil
    }

    func sample(completion: @escaping (ClaudeActivitySnapshot) -> Void) {
        let apps = Self.runningClaudeDesktopApps()
        guard let primary = apps.first else {
            completion(.notRunning)
            return
        }
        let mainPID = primary.processIdentifier
        let rootPIDs = apps.map(\.processIdentifier)
        let bundlePrefix = Self.appBundlePrefix(for: primary)
        let isFrontmost = NSWorkspace.shared.frontmostApplication.map(Self.isClaudeDesktop) ?? false
        let hidIdle = isFrontmost ? Self.secondsSinceLastHIDInput() : nil

        sampleQueue.async {
            let tree = Self.sampleProcessTree(rootPIDs: rootPIDs, appBundlePrefix: bundlePrefix)
            let snapshot = ClaudeActivitySnapshot(
                mainPID: mainPID,
                isFrontmost: isFrontmost,
                secondsSinceLastHIDInput: hidIdle,
                processTree: tree
            )
            DispatchQueue.main.async {
                completion(snapshot)
            }
        }
    }

    func requestGracefulQuit() -> Bool {
        let apps = Self.runningClaudeDesktopApps()
        guard !apps.isEmpty else { return false }
        var requested = false
        for app in apps {
            if app.terminate() {
                requested = true
            }
        }
        return requested
    }

    private func isPointerEventTargetingClaude() -> Bool {
        let apps = Self.runningClaudeDesktopApps()
        guard !apps.isEmpty else { return false }
        if let front = NSWorkspace.shared.frontmostApplication, Self.isClaudeDesktop(front) {
            return true
        }
        let claudePIDs = Set(apps.map(\.processIdentifier))
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return false }
        let mouse = NSEvent.mouseLocation
        let cgPoint = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        // 按系统 Z-order 从顶到底找鼠标下方最顶层的普通应用窗口，避免穿透遮挡误判。
        for window in infoList {
            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { continue }
            guard let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(cgPoint) else { continue }
            let ownerPID = pid_t((window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1)
            return claudePIDs.contains(ownerPID)
        }
        return false
    }

    private static func appBundlePrefix(for app: NSRunningApplication) -> String? {
        if let path = app.bundleURL?.standardizedFileURL.path, !path.isEmpty {
            return path.hasSuffix("/") ? path : path + "/"
        }
        if let execPath = app.executableURL?.standardizedFileURL.path,
           let range = execPath.range(of: ".app/") {
            return String(execPath[..<range.upperBound])
        }
        return nil
    }

    static func secondsSinceLastHIDInput() -> TimeInterval? {
        let eventTypes: [CGEventType] = [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        var minimum: TimeInterval?
        for type in eventTypes {
            let value = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            guard value.isFinite, value >= 0 else { continue }
            minimum = minimum.map { min($0, value) } ?? value
        }
        return minimum
    }

    static func machTicksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(timebaseInfo.denom)
        guard denom > 0 else { return ticks }
        if numer == denom { return ticks }
        let (q, r) = ticks.quotientAndRemainder(dividingBy: denom)
        let (high, overflow) = q.multipliedReportingOverflow(by: numer)
        if overflow { return UInt64.max }
        let (total, addOverflow) = high.addingReportingOverflow((r * numer) / denom)
        return addOverflow ? UInt64.max : total
    }

    static func sampleProcessTree(rootPIDs: [pid_t], appBundlePrefix: String?) -> [pid_t: ClaudeProcessUsage] {
        guard !rootPIDs.isEmpty else { return [:] }
        let currentUID = getuid()
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [:] }
        let capacity = Int(estimated) + 64
        var allPIDs = [pid_t](repeating: 0, count: capacity)
        let byteSize = Int32(capacity * MemoryLayout<pid_t>.stride)
        let count = Int(proc_listallpids(&allPIDs, byteSize))
        guard count > 0 else { return [:] }

        var childrenByParent: [pid_t: [pid_t]] = [:]
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let actualCount = min(count, allPIDs.count)
        for i in 0..<actualCount {
            let pid = allPIDs[i]
            guard pid > 0 else { continue }
            let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
            guard ret == bsdSize, bsdInfo.pbi_uid == currentUID else { continue }
            let ppid = pid_t(bsdInfo.pbi_ppid)
            childrenByParent[ppid, default: []].append(pid)
        }

        // 从 Claude 主进程出发广度优先遍历整棵进程树（含 Helper 与衍生工具子进程）。
        var treePIDs = Set<pid_t>()
        var queue: [pid_t] = []
        for root in rootPIDs where root > 0 && treePIDs.insert(root).inserted {
            queue.append(root)
        }
        var cursor = 0
        while cursor < queue.count {
            let pid = queue[cursor]
            cursor += 1
            for child in childrenByParent[pid] ?? [] where treePIDs.insert(child).inserted {
                queue.append(child)
            }
        }

        let rootSet = Set(rootPIDs)
        var result: [pid_t: ClaudeProcessUsage] = [:]
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in treePIDs {
            var rusage = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &rusage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }
            let totalTicks = rusage.ri_user_time &+ rusage.ri_system_time
            let cpuNs = machTicksToNanoseconds(totalTicks)
            let diskWrite = rusage.ri_diskio_byteswritten
            let externalChild: Bool
            if rootSet.contains(pid) {
                externalChild = false
            } else {
                pathBuffer.withUnsafeMutableBytes { raw in
                    _ = raw.initializeMemory(as: UInt8.self, repeating: 0)
                }
                let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count - 1))
                let path = pathLen > 0 ? String(cString: pathBuffer) : ""
                externalChild = isExternalWorkingChild(path: path, appBundlePrefix: appBundlePrefix)
            }
            result[pid] = ClaudeProcessUsage(
                cpuTimeNs: cpuNs,
                diskWriteBytes: diskWrite,
                isExternalChild: externalChild
            )
        }
        return result
    }

    static func isExternalWorkingChild(path: String, appBundlePrefix: String?) -> Bool {
        guard !path.isEmpty else { return false }
        if let prefix = appBundlePrefix, path.hasPrefix(prefix) {
            return false
        }
        if path.contains("/Claude.app/Contents/") {
            return false
        }
        return true
    }
}

final class IdleAutoQuitMonitor {
    private let defaults: UserDefaults
    private let probe: ClaudeActivityProbing
    private let nowProvider: () -> Date
    private let canAutoQuit: () -> Bool
    private let pollInterval: TimeInterval
    private let cpuActiveRatioThreshold: Double
    private let diskWriteActiveBytesThreshold: UInt64
    private let wakeGraceSeconds: TimeInterval
    private let quitVerifyTimeout: TimeInterval

    private(set) var option: IdleAutoQuitOption
    private(set) var state: IdleAutoQuitState = .disabled
    private(set) var lastAutoQuitSummary = ""

    private var timer: Timer?
    private var running = false
    private var sampleGeneration: UInt64 = 0
    private var trackedMainPID: pid_t?
    private var lastProcessTree: [pid_t: ClaudeProcessUsage] = [:]
    private var lastSampleAt: Date?
    private var lastActivityAt: Date?
    private var quitStartedAt: Date?

    var onChange: (() -> Void)?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    init(
        defaults: UserDefaults = .standard,
        probe: ClaudeActivityProbing = SystemClaudeActivityProbe(),
        nowProvider: @escaping () -> Date = Date.init,
        canAutoQuit: @escaping () -> Bool,
        pollInterval: TimeInterval = 5.0,
        cpuActiveRatioThreshold: Double = 0.06,
        diskWriteActiveBytesThreshold: UInt64 = 64 * 1024,
        wakeGraceSeconds: TimeInterval = 30.0,
        quitVerifyTimeout: TimeInterval = 15.0
    ) {
        self.defaults = defaults
        self.probe = probe
        self.nowProvider = nowProvider
        self.canAutoQuit = canAutoQuit
        self.pollInterval = pollInterval
        self.cpuActiveRatioThreshold = cpuActiveRatioThreshold
        self.diskWriteActiveBytesThreshold = diskWriteActiveBytesThreshold
        self.wakeGraceSeconds = wakeGraceSeconds
        self.quitVerifyTimeout = quitVerifyTimeout
        self.option = IdleAutoQuitSettings.load(from: defaults)
        self.state = self.option.isEnabled ? .waitingForClaude : .disabled
    }

    deinit {
        stop()
    }

    var statusLine: String {
        guard option.isEnabled else { return "" }
        switch state {
        case .disabled:
            return ""
        case .waitingForClaude:
            return "空闲自动退出：\(option.label)（等待 Claude 启动）"
        case .activeSession:
            return "空闲自动退出：\(option.label)（检测到活动）"
        case .countingDown(let remaining):
            return "空闲自动退出：\(option.label)（剩余 \(Self.formatRemaining(remaining))）"
        case .quitting:
            return "空闲自动退出：正在温和退出 Claude…"
        case .deferred:
            return "空闲自动退出：\(option.label)（切换器忙碌，暂缓退出）"
        case .quitTimedOut:
            return "空闲自动退出：Claude 未响应退出，下个周期重试"
        }
    }

    static func formatRemaining(_ seconds: Int) -> String {
        let clamped = max(1, seconds)
        if clamped < 60 {
            return "\(clamped) 秒"
        }
        let minutes = clamped / 60
        let secs = clamped % 60
        if secs == 0 {
            return "\(minutes) 分钟"
        }
        return "\(minutes) 分 \(secs) 秒"
    }

    func startIfEnabled() {
        guard option.isEnabled else { return }
        startMonitoring()
    }

    func setOption(_ newOption: IdleAutoQuitOption) {
        IdleAutoQuitSettings.save(newOption, to: defaults)
        option = newOption
        if !newOption.isEnabled {
            lastAutoQuitSummary = ""
            stop()
            state = .disabled
            notifyChange()
            return
        }
        // 启用或切换档位时从当前时刻重新计时，避免将旧空闲时间直接套用更短阈值导致误退。
        let now = nowProvider()
        quitStartedAt = nil
        if trackedMainPID != nil {
            lastActivityAt = now
            state = .countingDown(remainingSeconds: Int(newOption.timeoutSeconds))
        } else {
            state = .waitingForClaude
        }
        startMonitoring()
        notifyChange()
    }

    func stop() {
        running = false
        sampleGeneration &+= 1
        timer?.invalidate()
        timer = nil
        probe.stopAllMonitors()
        resetTracking()
    }

    func recordInteraction(at time: Date? = nil) {
        guard option.isEnabled else { return }
        let now = time ?? nowProvider()
        lastActivityAt = lastActivityAt.map { max($0, now) } ?? now
        if state == .quitting {
            // 用户在温和退出等待期间重新点击或激活 Claude，立即取消本次等待并恢复计时。
            quitStartedAt = nil
        }
        if trackedMainPID != nil {
            state = .activeSession
            notifyChange()
        }
    }

    func handleSystemWake(at time: Date? = nil) {
        guard option.isEnabled, trackedMainPID != nil else { return }
        let now = time ?? nowProvider()
        // 系统唤醒后至少预留一段缓冲，避免合盖唤醒瞬间误关闭桌面端。
        let minActivityForGrace = now.addingTimeInterval(-(option.timeoutSeconds - min(wakeGraceSeconds, option.timeoutSeconds)))
        if let last = lastActivityAt {
            if last < minActivityForGrace {
                lastActivityAt = minActivityForGrace
            }
        } else {
            lastActivityAt = now
        }
        lastSampleAt = now
        let remaining = max(1, Int(ceil(option.timeoutSeconds - max(0, now.timeIntervalSince(lastActivityAt ?? now)))))
        if state != .quitting {
            state = .countingDown(remainingSeconds: remaining)
            notifyChange()
        }
    }

    func handleClaudeTerminated(at time: Date? = nil) {
        guard option.isEnabled else { return }
        let now = time ?? nowProvider()
        if state == .quitting {
            recordAutoQuitCompleted(at: now)
        }
        probe.setPointerMonitorActive(false)
        resetTracking()
        state = .waitingForClaude
        notifyChange()
    }

    func pollNow() {
        guard running, option.isEnabled else { return }
        sampleGeneration &+= 1
        let expectedGeneration = sampleGeneration
        probe.sample { [weak self] snapshot in
            guard let self = self, self.running, self.option.isEnabled,
                  self.sampleGeneration == expectedGeneration else { return }
            self.evaluate(snapshot: snapshot, now: self.nowProvider())
        }
    }

    func evaluate(snapshot: ClaudeActivitySnapshot, now: Date) {
        guard option.isEnabled else {
            state = .disabled
            notifyChange()
            return
        }

        guard let mainPID = snapshot.mainPID else {
            if state == .quitting {
                recordAutoQuitCompleted(at: now)
            }
            probe.setPointerMonitorActive(false)
            resetTracking()
            state = .waitingForClaude
            notifyChange()
            return
        }

        probe.setPointerMonitorActive(true)

        // 首次观测到运行实例，或 Claude 重启更换了主 PID：重新建立资源基线并从现在起计满周期。
        if trackedMainPID != mainPID {
            trackedMainPID = mainPID
            lastProcessTree = snapshot.processTree
            lastSampleAt = now
            lastActivityAt = now
            quitStartedAt = nil
            state = .countingDown(remainingSeconds: Int(option.timeoutSeconds))
            notifyChange()
            return
        }

        // 正在等待温和退出确认。
        if state == .quitting {
            if snapshot.isFrontmost, let hidIdle = snapshot.secondsSinceLastHIDInput,
               let started = quitStartedAt {
                let estimatedInputAt = now.addingTimeInterval(-hidIdle)
                if estimatedInputAt > started.addingTimeInterval(0.5) {
                    quitStartedAt = nil
                    lastProcessTree = snapshot.processTree
                    lastSampleAt = now
                    lastActivityAt = min(now, estimatedInputAt)
                    state = .activeSession
                    notifyChange()
                    return
                }
            }
            if let started = quitStartedAt, now.timeIntervalSince(started) >= quitVerifyTimeout {
                // 温和退出超时：绝不强杀，退回冷却并在下个完整空闲周期再尝试。
                quitStartedAt = nil
                lastProcessTree = snapshot.processTree
                lastSampleAt = now
                lastActivityAt = now
                state = .quitTimedOut
                notifyChange()
            }
            return
        }

        var activityDetected = false

        // 1) 前台窗口内的键鼠交互（利用系统事件时间戳差，无需输入监控权限）。
        if snapshot.isFrontmost, let hidIdle = snapshot.secondsSinceLastHIDInput {
            let estimatedInputAt = now.addingTimeInterval(-hidIdle)
            let baseline = lastActivityAt ?? now
            if estimatedInputAt > baseline.addingTimeInterval(0.5) {
                lastActivityAt = max(baseline, min(now, estimatedInputAt))
                activityDetected = true
            }
        }

        // 2) 进行中会话启发式检测：按单 PID 统计进程树 CPU / 磁盘写入增量及新增外部工作子进程。
        if let prevSampleAt = lastSampleAt {
            let deltaWall = now.timeIntervalSince(prevSampleAt)
            if deltaWall > 0.1 {
                var deltaCPUNs: UInt64 = 0
                var deltaDiskBytes: UInt64 = 0
                var spawnedExternalChild = false

                for (pid, usage) in snapshot.processTree {
                    if let prev = lastProcessTree[pid] {
                        if usage.cpuTimeNs > prev.cpuTimeNs {
                            deltaCPUNs &+= (usage.cpuTimeNs - prev.cpuTimeNs)
                        }
                        if usage.diskWriteBytes > prev.diskWriteBytes {
                            deltaDiskBytes &+= (usage.diskWriteBytes - prev.diskWriteBytes)
                        }
                    } else {
                        deltaCPUNs &+= usage.cpuTimeNs
                        deltaDiskBytes &+= usage.diskWriteBytes
                        if usage.isExternalChild {
                            spawnedExternalChild = true
                        }
                    }
                }

                let cpuRatio = (Double(deltaCPUNs) / 1_000_000_000.0) / deltaWall
                if spawnedExternalChild
                    || cpuRatio >= cpuActiveRatioThreshold
                    || deltaDiskBytes >= diskWriteActiveBytesThreshold {
                    lastActivityAt = now
                    activityDetected = true
                }
            }
        }

        lastProcessTree = snapshot.processTree
        lastSampleAt = now

        if activityDetected {
            state = .activeSession
            notifyChange()
            return
        }

        let anchor = lastActivityAt ?? now
        let elapsed = max(0, now.timeIntervalSince(anchor))
        let remaining = option.timeoutSeconds - elapsed
        if remaining > 0 {
            state = .countingDown(remainingSeconds: Int(ceil(remaining)))
            notifyChange()
            return
        }

        guard canAutoQuit() else {
            state = .deferred
            notifyChange()
            return
        }

        if probe.requestGracefulQuit() {
            quitStartedAt = now
            state = .quitting
            notifyChange()
        } else {
            // 未能发出退出请求，重置倒计时避免高频重试。
            lastActivityAt = now
            state = .quitTimedOut
            notifyChange()
        }
    }

    private func startMonitoring() {
        guard !running else {
            pollNow()
            return
        }
        running = true
        probe.startLifecycleMonitors(
            onInteraction: { [weak self] in self?.recordInteraction() },
            onClaudeLaunched: { [weak self] in self?.pollNow() },
            onClaudeTerminated: { [weak self] in self?.handleClaudeTerminated() },
            onSystemWake: { [weak self] in self?.handleSystemWake() }
        )
        let scheduled = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.pollNow()
        }
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
        pollNow()
    }

    private func recordAutoQuitCompleted(at now: Date) {
        let clock = Self.timeFormatter.string(from: now)
        lastAutoQuitSummary = "上次自动退出：\(clock)（空闲 \(option.label)）"
    }

    private func resetTracking() {
        trackedMainPID = nil
        lastProcessTree = [:]
        lastSampleAt = nil
        lastActivityAt = nil
        quitStartedAt = nil
    }

    private func notifyChange() {
        onChange?()
    }
}

struct CoreResult {
    let output: String
    let succeeded: Bool
}

struct AccountStamp: Equatable {
    let size: String
    let date: String
}

// 超时回调与 waitUntilExit 在不同队列上执行。
private final class ProcessDeadline {
    private let lock = NSLock()
    private var expired = false

    func expire(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        guard process.isRunning else { return }
        expired = true
        process.terminate()
    }

    var timedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired
    }
}

final class VM: ObservableObject {
    @Published var rows: [CheckRow] = [
        CheckRow(name: "代理内核", icon: "cpu"),
        CheckRow(name: "TUN 网卡", icon: "cable.connector"),
        CheckRow(name: "出口 IP", icon: "globe.americas"),
        CheckRow(name: "IP 与上次一致", icon: "checkmark.seal"),
        CheckRow(name: "时区", icon: "clock"),
        CheckRow(name: "地区", icon: "flag"),
        CheckRow(name: "IPv6 关闭", icon: "6.circle"),
        CheckRow(name: "DNS 走隧道", icon: "magnifyingglass"),
        CheckRow(name: "WebRTC", icon: "eye.slash"),
        CheckRow(name: "保镖在线", icon: "hand.raised"),
        CheckRow(name: "规则置顶", icon: "list.number"),
        CheckRow(name: "客户端语言", icon: "abc"),
        CheckRow(name: "ASN 属性", icon: "building.columns"),
        CheckRow(name: "生态可达性", icon: "antenna.radiowaves.left.and.right"),
    ]
    @Published var phase: Phase = .checking
    @Published var current = "?"
    @Published var archived: Set<String> = []
    @Published var stamps: [String: AccountStamp] = [:]
    @Published var banner = ""
    @Published var note = ""
    @Published var fingerprint = ""
    @Published private(set) var isBusy = false
    @Published private(set) var lastCheckSummary = "尚未检查"
    @Published var updateText = ""
    @Published var showUpdateSheet = false
    @Published private(set) var coreMissing = false
    @Published private(set) var currentClient = ""
    @Published private(set) var isSwitchingClient = false
    @Published private(set) var isQuittingWithClaude = false
    @Published var disabledChecks: Set<String> = []
    @Published var allowOptionalFailures = false
    @Published var loggingEnabled = true
    @Published var settingsMessage = ""
    @Published private(set) var settingsBusy = false
    @Published var showSettingsSheet = false
    @Published var activeNotice: NoticePage?
    @Published var showFingerprint = false
    @Published var showAIPrompt = false
    @Published private(set) var idleAutoQuitOption: IdleAutoQuitOption = .off
    @Published private(set) var idleAutoQuitState: IdleAutoQuitState = .disabled
    @Published private(set) var idleAutoQuitStatusLine = ""
    @Published private(set) var lastAutoQuitSummary = ""

    static let optionalChecks: [(key: String, label: String)] = [
        ("IP一致", "IP 与上次一致"),
        ("DNS", "DNS 走隧道"),
        ("WebRTC", "WebRTC"),
        ("客户端语言", "客户端语言"),
        ("ASN属性", "ASN 属性"),
        ("生态可达性", "生态可达性"),
    ]

    static let clientChoices: [(key: String, label: String)] = [
        ("clash-verge", "Clash Verge"),
        ("clash-party", "Clash Party"),
        ("flclash", "FlClash"),
        ("bettbox", "Bettbox"),
        ("shadowrocket", "Shadowrocket"),
        ("sing-box", "sing-box"),
        ("clashx", "ClashX"),
        ("surge", "Surge"),
    ]

    let core: String
    private let checkTimeout: TimeInterval
    private let operationTimeout: TimeInterval
    private let noticeDefaults: UserDefaults
    private var consideredStartupNotice = false
    private var started = false
    private var switchRequested = false
    private var checkingUpdate = false
    private var hideAfterSwitch: DispatchWorkItem?
    var onSwitchCompleted: (() -> Void)?
    private(set) var idleAutoQuitMonitor: IdleAutoQuitMonitor!

    init(core: String = NSHomeDirectory() + "/.local/bin/claude-switch.sh",
         checkTimeout: TimeInterval = 45, operationTimeout: TimeInterval = 180,
         noticeDefaults: UserDefaults = .standard,
         activityProbe: ClaudeActivityProbing? = nil,
         nowProvider: @escaping () -> Date = Date.init,
         idlePollInterval: TimeInterval = 5.0) {
        self.core = core
        self.checkTimeout = checkTimeout
        self.operationTimeout = operationTimeout
        self.noticeDefaults = noticeDefaults
        let probe = activityProbe ?? SystemClaudeActivityProbe()
        self.idleAutoQuitMonitor = IdleAutoQuitMonitor(
            defaults: noticeDefaults,
            probe: probe,
            nowProvider: nowProvider,
            canAutoQuit: { [weak self] in
                guard let self = self else { return false }
                return self.canQuit && !self.isBusy
            },
            pollInterval: idlePollInterval
        )
        self.idleAutoQuitMonitor.onChange = { [weak self] in
            self?.syncIdleAutoQuitState()
        }
        syncIdleAutoQuitState()
    }

    deinit {
        idleAutoQuitMonitor?.stop()
    }

    private func syncIdleAutoQuitState() {
        idleAutoQuitOption = idleAutoQuitMonitor.option
        idleAutoQuitState = idleAutoQuitMonitor.state
        idleAutoQuitStatusLine = idleAutoQuitMonitor.statusLine
        lastAutoQuitSummary = idleAutoQuitMonitor.lastAutoQuitSummary
    }

    func setIdleAutoQuit(_ option: IdleAutoQuitOption) {
        idleAutoQuitMonitor.setOption(option)
    }

    func stopIdleAutoQuitMonitoring() {
        idleAutoQuitMonitor.stop()
    }

    var canQuit: Bool { !switchRequested && !isQuittingWithClaude && phase != .fixing && phase != .switching }

    var statusBadge: (title: String, kind: StatusBadgeKind) {
        switch phase {
        case .checking: return ("检查中", .checking)
        case .ready:
            if rows.contains(where: { $0.state == .warn }) { return ("有警告", .warning) }
            if rows.contains(where: { $0.state == .skip }) { return ("通过（含跳过）", .skipped) }
            return ("环境安全", .safe)
        case .failed: return ("检查未过", .failed)
        case .switching: return ("切换中", .switching)
        case .fixing: return ("修复中", .fixing)
        case .done: return ("完成", .done)
        }
    }

    func quitWithClaude(
        onTerminated: @escaping () -> Void = { NSApplication.shared.terminate(nil) },
        onFailure: ((String) -> Void)? = nil
    ) {
        guard canQuit, !isBusy else { return }
        guard coreAvailable() else {
            markCoreMissing()
            onFailure?("未安装核心脚本，请手动退出 Claude")
            return
        }
        isBusy = true
        isQuittingWithClaude = true
        banner = "正在温和退出 Claude 桌面版与 Claude Code CLI…"
        run(["quit-claude"], timeout: operationTimeout) { result in
            self.isQuittingWithClaude = false
            self.isBusy = false
            let ok = result.succeeded && result.output.split(separator: "\n").contains { $0.hasPrefix("OK:") }
            if ok {
                onTerminated()
                return
            }
            let message: String
            if result.output.contains("用法:") {
                message = "当前核心脚本版本不支持联动关闭，请先更新核心脚本或手动退出 Claude"
            } else {
                let failLine = result.output.split(separator: "\n").first { $0.hasPrefix("FAIL:") }.map(String.init)
                message = failLine ?? (result.output.isEmpty ? "未能退出 Claude，已取消退出切换器" : result.output)
            }
            self.banner = message
            if let onFailure {
                onFailure(message)
            } else {
                let alert = NSAlert()
                alert.messageText = "未能关闭 Claude"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        idleAutoQuitMonitor.startIfEnabled()
        refresh()
    }

    func prepareToShow() {
        hideAfterSwitch?.cancel()
        if phase == .done { phase = .ready }
    }

    var hasPresentedSheet: Bool {
        activeNotice != nil || showSettingsSheet || showUpdateSheet || showFingerprint || showAIPrompt
    }

    func prepareOfficialReleaseNotice() {
        guard !consideredStartupNotice else { return }
        consideredStartupNotice = true
        if OfficialReleaseReminder.shouldShow(in: noticeDefaults) {
            presentNotice(.officialRelease)
        }
    }

    func presentNotice(_ page: NoticePage) {
        guard !hasPresentedSheet else { return }
        activeNotice = page
    }

    func acknowledgeOfficialReleaseNotice() {
        guard activeNotice == .officialRelease else { return }
        OfficialReleaseReminder.markSeen(in: noticeDefaults)
        activeNotice = nil
    }

    private func run(_ args: [String], timeout: TimeInterval = 45, done: @escaping (CoreResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-out-\(UUID().uuidString).txt")
            guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let fh = try? FileHandle(forWritingTo: tmp) else {
                DispatchQueue.main.async { done(CoreResult(output: "无法创建检查输出文件", succeeded: false)) }
                return
            }
            defer {
                try? fh.close()
                try? FileManager.default.removeItem(at: tmp)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [self.core] + args
            p.standardOutput = fh
            p.standardError = fh
            do { try p.run() } catch {
                DispatchQueue.main.async { done(CoreResult(output: "无法启动脚本：\(error.localizedDescription)", succeeded: false)) }
                return
            }
            let deadline = ProcessDeadline()
            let watchdog = DispatchWorkItem { deadline.expire(p) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            p.waitUntilExit()
            watchdog.cancel()
            let data = (try? Data(contentsOf: tmp)) ?? Data()
            let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let result: CoreResult
            if deadline.timedOut {
                result = CoreResult(output: "操作超时，请重试", succeeded: false)
            } else if p.terminationStatus != 0 {
                result = CoreResult(output: "脚本执行失败（退出码 \(p.terminationStatus)）\n\(out)", succeeded: false)
            } else {
                result = CoreResult(output: out, succeeded: true)
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    func refresh() {
        guard !isBusy else { return }
        hideAfterSwitch?.cancel()
        if !coreAvailable() { markCoreMissing(); return }
        isBusy = true
        checkEnvironment { _ in self.isBusy = false }
    }

    private func coreAvailable() -> Bool {
        FileManager.default.isReadableFile(atPath: core)
    }

    private func markCoreMissing() {
        coreMissing = true
        phase = .failed
        lastCheckSummary = "未安装核心脚本"
        banner = "未安装核心脚本：请下载 installer-kit 安装包并双击 installer/安装.command，或运行源码安装"
        for i in rows.indices {
            rows[i].state = .fail
            rows[i].detail = "未安装核心脚本"
        }
    }

    func refreshAccountStatus() {
        // 菜单展开时只读取本地账号状态，不触发网络审计；启动审计优先。
        guard started, !isBusy else { return }
        isBusy = true
        run(["status"], timeout: checkTimeout) { result in
            self.updateStatus(result)
            self.isBusy = false
        }
    }

    private func checkEnvironment(done: @escaping (Bool) -> Void) {
        if !coreAvailable() {
            markCoreMissing()
            done(false)
            return
        }
        coreMissing = false
        phase = .checking
        lastCheckSummary = "检查中"
        banner = ""
        note = ""
        for i in rows.indices { rows[i].state = .pending; rows[i].detail = "" }
        run(["checkdetail"], timeout: checkTimeout) { result in
            var allOk = result.succeeded
            var matched = Set<Int>()
            var duplicated = false
            let keyMap: [String: String] = [
                "代理内核": "代理内核", "TUN网卡": "TUN 网卡", "出口IP": "出口 IP",
                "IP一致": "IP 与上次一致", "时区": "时区", "地区": "地区",
                "IPv6": "IPv6 关闭", "DNS": "DNS 走隧道", "WebRTC": "WebRTC",
                "保镖": "保镖在线", "规则置顶": "规则置顶",
                "客户端语言": "客户端语言", "ASN属性": "ASN 属性", "生态可达性": "生态可达性",
            ]
            for line in result.output.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2, let rowName = keyMap[parts[0]],
                      let idx = self.rows.firstIndex(where: { $0.name == rowName }) else { continue }
                // 重复行不能补齐缺失项，也不能用后来的 ok 覆盖先前的 fail。
                guard matched.insert(idx).inserted else { allOk = false; duplicated = true; continue }
                let status = parts[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                switch status.first ?? "" {
                case "ok": self.rows[idx].state = .ok
                case "warn": self.rows[idx].state = .warn
                case "skip": self.rows[idx].state = .skip
                default: self.rows[idx].state = .fail; allOk = false
                }
                self.rows[idx].detail = status.count > 1 ? status[1] : ""
            }
            if !result.succeeded {
                self.banner = result.output.isEmpty ? "核心脚本执行失败" : result.output
                for i in self.rows.indices where self.rows[i].state == .pending {
                    self.rows[i].state = .fail
                    self.rows[i].detail = "核心脚本执行失败"
                }
            } else if duplicated {
                self.banner = "检测输出存在重复项，请重新检查"
            } else if matched.count != self.rows.count {
                self.banner = "检测输出不完整(\(matched.count)/\(self.rows.count))，请点重新检查"
            }
            let passed = allOk && matched.count == self.rows.count
            self.lastCheckSummary = passed
                ? (self.rows.contains { $0.state == .warn }
                    ? "有警告"
                    : (self.rows.contains { $0.state == .skip } ? "通过（含跳过）" : "通过"))
                : "失败"
            self.run(["get-client"], timeout: self.checkTimeout) { clientResult in
                self.updateClient(clientResult)
                self.run(["status"], timeout: self.checkTimeout) { status in
                    let statusOK = self.updateStatus(status)
                    if !statusOK {
                        if !passed || self.banner.isEmpty {
                            self.banner = "无法读取账号状态，请重新检查"
                        }
                        self.lastCheckSummary = "失败"
                    }
                    self.phase = passed && statusOK ? .ready : .failed
                    done(passed && statusOK)
                }
            }
        }
    }

    @discardableResult
    private func updateStatus(_ result: CoreResult) -> Bool {
        let fields = result.output.split(whereSeparator: { $0.isWhitespace }).reduce(into: [String: String]()) { values, field in
            let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { values[pair[0]] = pair[1] }
        }
        func reset() -> Bool {
            current = "未知"; archived = []; stamps = [:]
            return false
        }
        guard result.succeeded, let account = fields["current"],
              ["A", "B", "C", "D", "none"].contains(account) else {
            return reset()
        }
        var known = Set<String>()
        if let list = fields["accounts"] {
            if list != "none" {
                for piece in list.split(separator: ",", omittingEmptySubsequences: true) {
                    let letter = String(piece)
                    guard Self.accountLetters.contains(letter) else { return reset() }
                    known.insert(letter)
                }
            }
        } else {
            // 旧版核心只输出 current/hasA/hasB,继续兼容已安装的旧脚本。
            for letter in ["A", "B"] {
                guard let flag = fields["has\(letter)"], ["0", "1"].contains(flag) else { return reset() }
                if flag == "1" { known.insert(letter) }
            }
        }
        var parsed: [String: AccountStamp] = [:]
        for letter in Self.accountLetters {
            guard let raw = fields["acc\(letter)"] else { continue }
            let parts = raw.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return reset() }
            parsed[letter] = AccountStamp(size: String(parts[0]), date: String(parts[1]))
        }
        current = account == "none" ? "未初始化" : account
        stamps = parsed
        archived = known
        return true
    }

    static let accountLetters = ["A", "B", "C", "D"]

    private func updateClient(_ result: CoreResult) {
        guard result.succeeded else { return }
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 && parts[0] == "client" {
                currentClient = parts[1]
            }
        }
    }

    func loadCheckConfig() {
        guard !settingsBusy, coreAvailable() else { return }
        settingsBusy = true
        settingsMessage = "正在读取设置…"
        run(["get-check-config"]) { result in
            self.settingsBusy = false
            guard result.succeeded,
                  let data = result.output.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let config = object as? [String: Any],
                  let disabled = config["disabled"] as? [String],
                  let allow = config["allowOptionalFailures"] as? Bool,
                  let logging = config["logging"] as? Bool,
                  Set(disabled).count == disabled.count,
                  disabled.allSatisfy({ name in Self.optionalChecks.contains { $0.key == name } }) else {
                self.settingsMessage = "读取检查设置失败，请恢复默认后重试"
                return
            }
            self.disabledChecks = Set(disabled)
            self.allowOptionalFailures = allow
            self.loggingEnabled = logging
            self.settingsMessage = ""
        }
    }

    func saveCheckConfig() {
        guard !isBusy, !settingsBusy, coreAvailable() else { return }
        let allowed = Set(Self.optionalChecks.map { $0.key })
        guard disabledChecks.isSubset(of: allowed) else {
            settingsMessage = "包含不允许关闭的安全检查"
            return
        }
        let config: [String: Any] = [
            "disabled": Self.optionalChecks.map { $0.key }.filter { disabledChecks.contains($0) },
            "allowOptionalFailures": allowOptionalFailures,
            "logging": loggingEnabled,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        settingsBusy = true
        settingsMessage = "正在保存…"
        run(["set-check-config", json]) { result in
            self.settingsBusy = false
            self.settingsMessage = result.succeeded ? "设置已保存，正在重新检查" : result.output
            if result.succeeded { self.refresh() }
        }
    }

    func restoreCheckDefaults() {
        disabledChecks = []
        allowOptionalFailures = false
        loggingEnabled = true
        settingsMessage = "已恢复默认选项，点击保存后生效"
    }

    func exportDiagnostics() {
        guard !settingsBusy, coreAvailable() else { return }
        let panel = NSSavePanel()
        panel.title = "导出脱敏诊断日志"
        panel.message = "仅包含检查状态、设置和脱敏操作日志，不含 IP、凭据、账号或代理配置。"
        panel.nameFieldStringValue = "claude-switcher-diagnostics.zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        settingsBusy = true
        settingsMessage = "正在导出诊断日志…"
        run(["export-diagnostics", destination.path], timeout: operationTimeout) { result in
            self.settingsBusy = false
            let message = result.succeeded ? result.output : "导出失败：\(result.output)"
            self.settingsMessage = message
            let alert = NSAlert()
            alert.messageText = result.succeeded ? "诊断日志已导出" : "诊断日志导出失败"
            alert.informativeText = message
            alert.alertStyle = result.succeeded ? .informational : .warning
            alert.runModal()
        }
    }

    func setClient(_ key: String) {
        guard !isBusy, !isSwitchingClient else { return }
        guard Self.clientChoices.contains(where: { $0.key == key }) else { return }
        guard key != currentClient else { return }
        guard coreAvailable() else { markCoreMissing(); return }
        isBusy = true
        isSwitchingClient = true
        banner = "正在切换代理客户端…"
        run(["set-client", key], timeout: operationTimeout) { result in
            self.isSwitchingClient = false
            guard result.succeeded else {
                self.banner = result.output
                self.isBusy = false
                return
            }
            // 切换后重新完成环境审计,刷新「代理内核」等检查项
            self.currentClient = key
            self.checkEnvironment { _ in self.isBusy = false }
        }
    }

    func fixAll() {
        guard !isBusy else { return }
        guard coreAvailable() else { markCoreMissing(); return }
        hideAfterSwitch?.cancel()
        isBusy = true
        phase = .fixing
        banner = "正在修复…（若弹出密码框请输入开机密码）"
        run(["fix"], timeout: operationTimeout) { result in
            guard result.succeeded else {
                self.banner = result.output; self.phase = .failed; self.isBusy = false
                return
            }
            self.checkEnvironment { _ in self.isBusy = false }
        }
    }

    func inspectFingerprint() {
        guard !isBusy else { return }
        isBusy = true
        fingerprint = "正在体检…"
        run(["fingerprint"], timeout: 90) { result in
            self.fingerprint = result.output
            self.isBusy = false
        }
    }

    func checkUpdate() {
        guard !checkingUpdate else { return }
        checkingUpdate = true
        updateText = "正在检查更新…"
        run(["update-check"], timeout: 120) { result in
            self.updateText = result.output.isEmpty
                ? (result.succeeded ? "检查完成，核心脚本没有返回结果" : "检查失败，请重试")
                : result.output
            self.checkingUpdate = false
        }
    }

    var aiPrompt: String {
        let home = NSHomeDirectory()
        let agents = home + "/.claude-switcher/AGENTS.md"
        let agentsLine = FileManager.default.fileExists(atPath: agents)
            ? "本机交接文档：\(agents)"
            : "本机交接文档：\(agents)（~/.claude-switcher 不存在或其中没有 AGENTS.md，请从仓库根目录读取 AGENTS.md）"
        return """
        这是「Claude 切换器」的 AI 交接提示词。请先完整阅读交接文档，再开始安装、配置或排障。

        仓库地址：https://github.com/YOURSJEYO/claude-switcher
        \(agentsLine)

        执行要求：
        1. 先读 AGENTS.md，按其中的安装步骤、验收标准与安全红线执行，不要只凭本段提示词猜测。
        2. 安装或排障时先跑环境审计：硬性安全项必须通过；只有显式配置的非关键项可跳过或降为警告，skip 不表示检查通过。
        3. 账号切换前先完全退出 Claude；账号快照按 AGENTS.md 的规则保留，不要改动 ~/.claude-switcher/accounts/ 的结构。
        4. 保镖等常驻脚本只放在 root 所有的系统目录，不要改回用户可写路径；需要变更时引导我重跑安装器。
        5. 不要未经我明确同意更新、覆盖或重装已安装版本（~/.local/bin、桌面 App、launchd 与系统目录），也不要执行 update 或安装器；先说明影响并征得同意。
        6. 检查新版本只运行 `~/.local/bin/claude-switch.sh update-check`，看到结果后先问我是否执行更新。
        7. 不要在日志、文档或回复里暴露我的出口 IP、代理地址或任何凭据。
        """
    }

    func switchTo(_ target: String) {
        guard !isBusy, Self.accountLetters.contains(target) else { return }
        hideAfterSwitch?.cancel()
        isBusy = true
        switchRequested = true
        // 常驻后旧检查可能已经过期。每次切换都重新审计，不使用落盘的旧结果放行。
        checkEnvironment { passed in
            guard passed else {
                self.switchRequested = false; self.isBusy = false
                return
            }
            self.performSwitch(target)
        }
    }

    private func performSwitch(_ target: String) {
        phase = .switching
        banner = "正在切换到账号 \(target)…"
        run(["switch", target], timeout: operationTimeout) { [self] result in
            let lines = result.output.split(separator: "\n").map(String.init)
            let failure = lines.first { $0.hasPrefix("FAIL:") }
            let success = lines.contains { $0.hasPrefix("OK:") || $0.hasPrefix("INFO:") }
            guard result.succeeded, failure == nil, success else {
                self.phase = .failed
                self.banner = failure.map { String($0.dropFirst(5)) } ?? (result.output.isEmpty ? "切换未返回成功结果，请重新检查" : result.output)
                self.switchRequested = false; self.isBusy = false
                return
            }
            var extra = ""
            if target != "A" && !self.archived.contains(target) {
                extra = "\(target) 号首次使用：请在打开的 Claude 里登录 \(target) 账号，登录一次即可。"
            }
            let unchanged = lines.contains { $0.hasPrefix("INFO:") }
            if unchanged { extra = "" }
            self.current = target
            self.phase = .done
            self.banner = unchanged ? "当前已是账号 \(target)" : "已切换到账号 \(target)"
            self.note = extra
            self.switchRequested = false; self.isBusy = false
            let hide = DispatchWorkItem { [weak self] in
                guard let self = self, self.phase == .done, !self.isBusy else { return }
                self.onSwitchCompleted?()
                self.phase = .ready
            }
            self.hideAfterSwitch = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: hide)
        }
    }
}

// MARK: - Claude 风格外观

enum ClaudeTheme {
    // 纸感暖色基底 (Warm Parchment / Alabaster)
    static let bgTop = Color(red: 0.984, green: 0.976, blue: 0.961)         // #FAF9F5
    static let bgBottom = Color(red: 0.957, green: 0.945, blue: 0.925)      // #F4F1EC
    static let card = Color.white                                           // #FFFFFF
    static let cardBorder = Color(red: 0.898, green: 0.882, blue: 0.855)   // #E5E1DA
    static let divider = Color(red: 0.941, green: 0.929, blue: 0.910)      // #F0ECE8
    static let iconWell = Color(red: 0.965, green: 0.953, blue: 0.937)     // #F6F3EF

    // 字体色阶 (Editorial Ink & Warm Stone)
    static let ink = Color(red: 0.165, green: 0.153, blue: 0.141)          // #2A2724
    static let muted = Color(red: 0.455, green: 0.435, blue: 0.412)        // #746F69

    // Claude 标志性陶土橙 (Anthropic Claude Terracotta)
    static let terracotta = Color(red: 0.847, green: 0.447, blue: 0.329)   // #D87254
    static let terracottaDeep = Color(red: 0.761, green: 0.369, blue: 0.259) // #C25E42
    static let terracottaTint = Color(red: 0.847, green: 0.447, blue: 0.329).opacity(0.09)

    // 自然柔和状态色
    static let success = Color(red: 0.180, green: 0.490, blue: 0.322)       // #2E7D52 (Sage Green)

    static let warning = Color(red: 0.722, green: 0.431, blue: 0.094)       // #B86E18 (Warm Amber)
    static let warningBorder = Color(red: 0.961, green: 0.863, blue: 0.718) // #F5DCB7

    static let error = Color(red: 0.761, green: 0.282, blue: 0.212)         // #C24836 (Claude Terracotta Red)
}

// MARK: - Claude 优雅背景

struct ClaudeBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [ClaudeTheme.bgTop, ClaudeTheme.bgBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [ClaudeTheme.terracotta.opacity(0.04), Color.clear],
                center: .top,
                startRadius: 0,
                endRadius: 400
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 辅助样式组件

struct ClaudeIconButton: View {
    let systemName: String
    let help: String
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(isHovered ? ClaudeTheme.ink : ClaudeTheme.muted)
                .frame(width: 28, height: 28)
                .background(isHovered ? ClaudeTheme.iconWell : ClaudeTheme.card.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 7.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5)
                        .stroke(isHovered ? ClaudeTheme.cardBorder : ClaudeTheme.divider, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(help)
        .help(help)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 视图

struct ContentView: View {
    @ObservedObject var vm: VM
    var height: CGFloat = 900

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(spacing: 12) {
                header
                HStack {
                    Text("环境检查").font(.caption.weight(.semibold)).foregroundColor(ClaudeTheme.muted)
                    Spacer()
                    statusPill
                }
                // 小屏上窗口高度会被系统可见区域压缩,让卡片区可滚动而不是被裁切
                ScrollView {
                    VStack(spacing: 16) {
                        checksCard
                        clientCard
                        if vm.phase == .ready || vm.phase == .switching || vm.phase == .done {
                            accountCard
                        } else if vm.coreMissing {
                            setupCard
                        } else if vm.phase == .failed || vm.phase == .fixing {
                            retryCard
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                footer
            }
            .padding(16)
        }
        .sheet(isPresented: $vm.showAIPrompt) { AIPromptSheet(text: vm.aiPrompt) }
        .sheet(isPresented: $vm.showSettingsSheet) { CheckSettingsView(vm: vm) }
        .sheet(item: $vm.activeNotice) { page in
            switch page {
            case .officialRelease:
                OfficialReleaseNoticeView(onAcknowledge: vm.acknowledgeOfficialReleaseNotice)
            case .security:
                NoticeView()
            }
        }
        .frame(width: 440, height: height)
        .preferredColorScheme(.light)
    }

    var header: some View {
        HStack(spacing: 11) {
            // Claude 风格陶土盾牌徽标
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(
                        LinearGradient(
                            colors: [ClaudeTheme.terracotta, ClaudeTheme.terracottaDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 40, height: 40)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.22), lineWidth: 1)
                    )
                    .shadow(color: ClaudeTheme.terracotta.opacity(0.24), radius: 3.5, x: 0, y: 1.5)

                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Claude 账号切换器")
                    .font(.system(size: 16, weight: .bold, design: .serif))
                    .foregroundColor(ClaudeTheme.ink)
                Text("安全检查 · 切换 · 启动")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(ClaudeTheme.muted)
            }

            Spacer()

            ClaudeIconButton(
                systemName: "waveform.path.ecg",
                help: "设备指纹体检(字体/GPU/虚拟机)",
                disabled: vm.isBusy
            ) {
                vm.showFingerprint = true
                vm.inspectFingerprint()
            }

            ClaudeIconButton(
                systemName: "gearshape",
                help: "检查设置与诊断日志"
            ) {
                vm.showSettingsSheet = true
            }

            Menu {
                Button("官方版本免费与举报") { vm.presentNotice(.officialRelease) }
                Button("安全防护体系公告") { vm.presentNotice(.security) }
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(ClaudeTheme.muted)
                    .frame(width: 28, height: 28)
                    .background(ClaudeTheme.card.opacity(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 7.5))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(vm.hasPresentedSheet)
            .accessibilityLabel("官方版本免费与举报、安全防护体系公告")
            .help("官方版本免费与举报 · 安全防护体系公告")

        }
        .sheet(isPresented: $vm.showFingerprint) { FingerprintView(text: vm.fingerprint) }
    }

    var statusPill: some View {
        let badge = vm.statusBadge
        let color: Color = {
            switch badge.kind {
            case .checking, .switching, .fixing: return ClaudeTheme.terracottaDeep
            case .safe, .done: return ClaudeTheme.success
            case .warning: return ClaudeTheme.warning
            case .skipped: return ClaudeTheme.muted
            case .failed: return ClaudeTheme.error
            }
        }()
        return Text(badge.title)
            .font(.caption.bold())
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(0.18))
            .foregroundColor(color)
            .clipShape(Capsule())
    }

    var checksCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(vm.rows.enumerated()), id: \.element.id) { idx, row in
                HStack(spacing: 10) {
                    // 左侧图标容器
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(ClaudeTheme.iconWell)
                            .frame(width: 24, height: 24)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(ClaudeTheme.divider, lineWidth: 0.5)
                            )
                        Image(systemName: row.icon)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(ClaudeTheme.muted)
                    }

                    Text(row.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(ClaudeTheme.ink)

                    Spacer(minLength: 8)

                    if !row.detail.isEmpty {
                        Text(row.detail)
                            .font(.system(size: 11.5, weight: .regular, design: isMonospace(row.detail) ? .monospaced : .default))
                            .foregroundColor(row.state == .warn ? ClaudeTheme.warning : ClaudeTheme.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.detail)
                    }

                    stateIcon(row.state)
                }
                .padding(.vertical, 5.5)
                .padding(.horizontal, 12)

                if idx < vm.rows.count - 1 {
                    Divider()
                        .overlay(ClaudeTheme.divider)
                        .padding(.leading, 46)
                }
            }
        }
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(ClaudeTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: Color(red: 0.2, green: 0.16, blue: 0.12).opacity(0.035), radius: 6, x: 0, y: 2)
    }

    private func isMonospace(_ str: String) -> Bool {
        str.contains(".") || str.contains(":") || str.contains("/")
    }

    var clientCard: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(ClaudeTheme.iconWell)
                    .frame(width: 24, height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ClaudeTheme.divider, lineWidth: 0.5))
                Image(systemName: "network")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(ClaudeTheme.muted)
            }
            Text("代理客户端").font(.system(size: 13, weight: .medium)).foregroundColor(ClaudeTheme.ink)
            Spacer()
            if vm.isSwitchingClient {
                ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
            }
            Picker("", selection: Binding(
                get: { vm.currentClient },
                set: { vm.setClient($0) }
            )) {
                ForEach(VM.clientChoices, id: \.key) { choice in
                    Text(choice.label).tag(choice.key)
                }
            }
            .labelsHidden()
            .frame(width: 150)
            .disabled(vm.isBusy || vm.isSwitchingClient)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 12)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(ClaudeTheme.cardBorder, lineWidth: 1))
        .shadow(color: Color(red: 0.2, green: 0.16, blue: 0.12).opacity(0.035), radius: 6, x: 0, y: 2)
    }

    func stateIcon(_ s: RowState) -> some View {
        Group {
            switch s {
            case .pending: ProgressView().scaleEffect(0.55).frame(width: 16, height: 16)
            case .ok: Image(systemName: "checkmark.circle.fill").foregroundColor(ClaudeTheme.success)
            case .warn: Image(systemName: "exclamationmark.triangle.fill").foregroundColor(ClaudeTheme.warning)
            case .fail: Image(systemName: "xmark.octagon.fill").foregroundColor(ClaudeTheme.error)
            case .skip: Image(systemName: "minus.circle").foregroundColor(ClaudeTheme.muted)
            }
        }
        .font(.callout)
    }

    var accountCard: some View {
        VStack(spacing: 12) {
            if vm.phase == .switching {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text(vm.banner).font(.callout).foregroundColor(ClaudeTheme.ink)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 10)
            } else if vm.phase == .done {
                VStack(spacing: 4) {
                    Label(vm.banner, systemImage: "checkmark.circle.fill").foregroundColor(ClaudeTheme.success).font(.callout.bold())
                    if !vm.note.isEmpty { Text(vm.note).font(.caption).foregroundColor(ClaudeTheme.warning).multilineTextAlignment(.center) }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 10)
            } else {
                HStack(spacing: 6) {
                    Text("当前账号").font(.caption).foregroundColor(ClaudeTheme.muted)
                    Text(vm.current).font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(ClaudeTheme.terracottaTint).foregroundColor(ClaudeTheme.terracottaDeep)
                        .clipShape(Capsule())
                    Spacer()
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(VM.accountLetters, id: \.self) { t in
                        accountButton(t, subtitle: accountSubtitle(t))
                    }
                }
            }
        }
        .padding(12)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.cardBorder))
    }

    func accountSubtitle(_ t: String) -> String {
        if vm.current == t { return "当前" }
        guard vm.archived.contains(t) else { return "未初始化" }
        guard let stamp = vm.stamps[t] else { return "已建档" }
        return "已建档 · \(stamp.size) · \(shortDate(stamp.date))"
    }

    func shortDate(_ value: String) -> String {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4 else { return value }
        return "\(parts[1])-\(parts[2])"
    }

    func accountButton(_ t: String, subtitle: String) -> some View {
        Button { vm.switchTo(t) } label: {
            VStack(spacing: 4) {
                Text("账号 \(t)").font(.headline).foregroundColor(vm.current == t ? .white : ClaudeTheme.ink)
                Text(subtitle).font(.caption2).foregroundColor(vm.current == t ? .white.opacity(0.9) : ClaudeTheme.muted)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 14)
            .background(
                vm.current == t
                ? LinearGradient(colors: [ClaudeTheme.terracotta, ClaudeTheme.terracottaDeep], startPoint: .top, endPoint: .bottom)
                : LinearGradient(colors: [ClaudeTheme.iconWell, ClaudeTheme.iconWell], startPoint: .top, endPoint: .bottom)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(vm.current == t ? ClaudeTheme.terracotta : ClaudeTheme.cardBorder, lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .disabled(vm.isBusy)
    }

    var setupCard: some View {
        VStack(spacing: 10) {
            Text("还差一步：安装核心脚本").font(.callout.bold()).foregroundColor(ClaudeTheme.ink)
            Text(vm.banner).font(.caption).foregroundColor(ClaudeTheme.muted).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button { openURL("https://github.com/YOURSJEYO/claude-switcher/releases/latest") } label: {
                    Label("打开下载页", systemImage: "arrow.down.circle")
                        .font(.callout.bold())
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .background(LinearGradient(colors: [ClaudeTheme.terracotta, ClaudeTheme.terracottaDeep], startPoint: .leading, endPoint: .trailing))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                Button { openURL("https://github.com/YOURSJEYO/claude-switcher#安装") } label: {
                    Label("安装说明", systemImage: "book")
                        .font(.callout.bold())
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .background(ClaudeTheme.iconWell)
                        .foregroundColor(ClaudeTheme.ink)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(ClaudeTheme.error.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.error.opacity(0.25)))
    }

    private func openURL(_ text: String) {
        if let url = URL(string: text) { NSWorkspace.shared.open(url) }
    }

    var retryCard: some View {
        VStack(spacing: 10) {
            if vm.phase == .fixing {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text(vm.banner).font(.callout).foregroundColor(ClaudeTheme.ink)
                }
            } else {
                if !vm.banner.isEmpty {
                    Text(vm.banner).font(.callout).foregroundColor(ClaudeTheme.error).multilineTextAlignment(.center)
                }
                Text("存在未通过项，可一键修复或手动处理后重试").font(.caption).foregroundColor(ClaudeTheme.muted)
                HStack(spacing: 10) {
                    Button { vm.fixAll() } label: {
                        Label("一键修复", systemImage: "wand.and.stars")
                            .font(.callout.bold())
                            .padding(.horizontal, 18).padding(.vertical, 8)
                            .background(LinearGradient(colors: [ClaudeTheme.terracotta, ClaudeTheme.terracottaDeep], startPoint: .leading, endPoint: .trailing))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isBusy)
                    Button { vm.refresh() } label: {
                        Label("重新检查", systemImage: "arrow.clockwise")
                            .font(.callout.bold())
                            .padding(.horizontal, 18).padding(.vertical, 8)
                            .background(ClaudeTheme.iconWell)
                            .foregroundColor(ClaudeTheme.ink)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isBusy)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.warningBorder))
    }

    var footer: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield").font(.caption2)
            Text("硬性安全项必须通过；灰色跳过不表示检查通过").font(.caption2)
            Spacer()
            Button {
                vm.checkUpdate()
                vm.showUpdateSheet = true
            } label: {
                Text("检查更新").font(.caption2).foregroundColor(ClaudeTheme.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("检查更新")
            Button { vm.showAIPrompt = true } label: {
                Text("AI 配置").font(.caption2).foregroundColor(ClaudeTheme.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("AI 配置")
        }
        .foregroundColor(ClaudeTheme.muted)
        .sheet(isPresented: $vm.showUpdateSheet) { UpdateSheet(vm: vm) }
    }
}

// MARK: - 检查设置与诊断

struct CheckSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("检查设置").font(.title3.bold()).foregroundColor(ClaudeTheme.ink)
                        Text("安全项始终强制执行；跳过不等于通过").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        GroupBox("可自定义的非关键检查") {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(VM.optionalChecks, id: \.key) { item in
                                    Toggle(item.label, isOn: Binding(
                                        get: { !vm.disabledChecks.contains(item.key) },
                                        set: { enabled in
                                            if enabled { vm.disabledChecks.remove(item.key) }
                                            else { vm.disabledChecks.insert(item.key) }
                                        }
                                    ))
                                }
                                Text("关闭后会真正跳过对应探测，并以灰色“已跳过”显示。出口国家、代理/TUN、Kill-Switch、保镖、账号归档和更新校验不可关闭。")
                                    .font(.caption2).foregroundColor(ClaudeTheme.muted)
                            }
                            .padding(.vertical, 6)
                        }

                        GroupBox("失败处理与日志") {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle("将上述非关键项的失败降为警告", isOn: $vm.allowOptionalFailures)
                                Text("只影响这 6 项；不会放宽任何硬性安全项，也不会自动关闭检测。")
                                    .font(.caption2).foregroundColor(ClaudeTheme.muted)
                                Toggle("记录脱敏客户端日志", isOn: $vm.loggingEnabled)
                                Text("仅记录版本、命令、退出码、耗时和检查状态，不记录 IP、凭据或账号内容。")
                                    .font(.caption2).foregroundColor(ClaudeTheme.muted)
                            }
                            .padding(.vertical, 6)
                        }

                        GroupBox("空闲自动退出（Claude 桌面版）") {
                            VStack(alignment: .leading, spacing: 10) {
                                Picker("无活动自动退出", selection: Binding(
                                    get: { vm.idleAutoQuitOption },
                                    set: { vm.setIdleAutoQuit($0) }
                                )) {
                                    ForEach(IdleAutoQuitOption.allCases) { option in
                                        Text(option.label).tag(option)
                                    }
                                }
                                .pickerStyle(.segmented)
                                if !vm.idleAutoQuitStatusLine.isEmpty {
                                    Text(vm.idleAutoQuitStatusLine)
                                        .font(.caption)
                                        .foregroundColor(ClaudeTheme.ink)
                                }
                                if !vm.lastAutoQuitSummary.isEmpty {
                                    Text(vm.lastAutoQuitSummary)
                                        .font(.caption2)
                                        .foregroundColor(ClaudeTheme.muted)
                                }
                                Text("立即生效，仅在切换器常驻菜单栏运行期间监控 Claude 桌面版（不影响终端 Claude Code CLI）。连续无界面交互且未检测到会话进程活跃达到设定时长后温和退出；若常有超过 5 分钟的服务端静默等待任务，建议选择 10 或 30 分钟。")
                                    .font(.caption2)
                                    .foregroundColor(ClaudeTheme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 6)
                        }

                        GroupBox("问题排查") {
                            VStack(alignment: .leading, spacing: 9) {
                                Button("导出脱敏诊断日志…") { vm.exportDiagnostics() }
                                    .disabled(vm.settingsBusy)
                                Text("日志：~/Library/Logs/claude-switcher/client.log")
                                    .font(.caption2).foregroundColor(ClaudeTheme.muted).textSelection(.enabled)
                            }
                            .padding(.vertical, 6)
                        }
                    }
                }

                if !vm.settingsMessage.isEmpty {
                    Text(vm.settingsMessage).font(.caption).foregroundColor(ClaudeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("恢复默认") { vm.restoreCheckDefaults() }.disabled(vm.settingsBusy)
                    Spacer()
                    if vm.settingsBusy { ProgressView().scaleEffect(0.65) }
                    Button("保存并重新检查") { vm.saveCheckConfig() }
                        .buttonStyle(.borderedProminent).tint(ClaudeTheme.terracottaDeep)
                        .disabled(vm.settingsBusy || vm.isBusy)
                }
            }
            .padding(20)
        }
        .frame(width: 520, height: 610)
        .preferredColorScheme(.light)
        .onAppear { vm.loadCheckConfig() }
    }
}

// MARK: - 设备指纹体检

struct FingerprintView: View {
    @Environment(\.dismiss) private var dismiss
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("设备指纹体检").font(.headline).foregroundColor(ClaudeTheme.ink)
                Spacer()
                Button("关闭") { dismiss() }.buttonStyle(.borderedProminent).tint(ClaudeTheme.terracottaDeep)
            }
            Text("字体地区特征 + GPU/虚拟机特征；Canvas/WebGL 请用 Web 检测页")
                .font(.caption).foregroundColor(ClaudeTheme.muted)
            ScrollView {
                Text(text.isEmpty ? "正在体检…" : text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(ClaudeTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
        .preferredColorScheme(.light)
        .background(ClaudeTheme.bgTop)
    }
}

// MARK: - 版本更新

struct UpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM
    @State private var copied = false

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("版本更新").font(.title3.bold()).foregroundColor(ClaudeTheme.ink)
                        Text("只检查，不写入任何文件").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }

                ScrollView {
                    Text(vm.updateText.isEmpty ? "尚未检查" : vm.updateText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(ClaudeTheme.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .frame(height: 110)
                .background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))

                HStack(spacing: 10) {
                    Button { vm.checkUpdate() } label: {
                        Label("重新检查", systemImage: "arrow.clockwise")
                            .font(.callout.bold())
                            .padding(.horizontal, 16).padding(.vertical, 7)
                            .background(LinearGradient(colors: [ClaudeTheme.terracotta, ClaudeTheme.terracottaDeep], startPoint: .leading, endPoint: .trailing))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    Button { copyUpdateCommand() } label: {
                        Label(copied ? "已复制" : "复制更新命令", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.callout.bold())
                            .padding(.horizontal, 16).padding(.vertical, 7)
                            .background(ClaudeTheme.iconWell)
                            .foregroundColor(ClaudeTheme.ink)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }

                Text("复制后到终端执行即可更新；更新前会做 SHA256 校验，自检不通过会自动回滚。")
                    .font(.caption2).foregroundColor(ClaudeTheme.muted)
            }
            .padding(20)
        }
        .frame(width: 520, height: 300)
        .preferredColorScheme(.light)
    }

    private func copyUpdateCommand() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString("~/.local/bin/claude-switch.sh update", forType: .string)
        copied = true
    }
}

// MARK: - AI 交接提示词

struct AIPromptSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    @State private var copied = false

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 交接提示词").font(.title3.bold()).foregroundColor(ClaudeTheme.ink)
                        Text("复制后粘贴给本地 AI，让它先读 AGENTS.md 再动手").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }

                ScrollView {
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(ClaudeTheme.ink)
                        .textSelection(.enabled)
                        .lineSpacing(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))

                HStack {
                    Button { copyPrompt() } label: {
                        Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.callout.bold())
                            .padding(.horizontal, 18).padding(.vertical, 7)
                            .background(LinearGradient(colors: [ClaudeTheme.terracotta, ClaudeTheme.terracottaDeep], startPoint: .leading, endPoint: .trailing))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }
            .padding(20)
        }
        .frame(width: 520, height: 480)
        .preferredColorScheme(.light)
    }

    private func copyPrompt() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString(text, forType: .string)
        copied = true
    }
}

// MARK: - 公告页

struct OfficialReleaseNoticeView: View {
    @Environment(\.dismiss) private var dismiss
    let onAcknowledge: () -> Void

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("官方版本免费与举报")
                        .font(.title3.bold())
                        .foregroundColor(ClaudeTheme.ink)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提醒")
                    .help("关闭不会标记已读")
                    .keyboardShortcut(.cancelAction)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("官方版本免费提供")
                            .font(.headline)
                            .foregroundColor(ClaudeTheme.terracottaDeep)
                        Text("维护者不会出售官方安装包或账号服务。请勿冒充官方、维护者或授权渠道收费销售。")
                        Text("发现冒充官方销售、删除版权或许可证声明、隐瞒修改，或未按许可证要求提供对应源码等疑似违规行为，欢迎举报。")
                        Text("本项目采用 AGPL-3.0-only。履行许可证义务后可以再分发和收费，单纯收费不自动等于违规。")
                        Text("举报时请附商品链接、页面截图和版本信息。请勿公开买家个人信息、订单信息或账号凭据。")
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    .font(.callout)
                    .foregroundColor(ClaudeTheme.ink)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("点击「知道了」后不再自动提醒，可从信息按钮或菜单栏再次查看。")
                    .font(.caption)
                    .foregroundColor(ClaudeTheme.muted)
                HStack {
                    Button("前往 Issues 举报") {
                        if let url = URL(string: "https://github.com/YOURSJEYO/claude-switcher/issues") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Spacer()
                    Button("知道了", action: onAcknowledge)
                        .buttonStyle(.borderedProminent)
                        .tint(ClaudeTheme.terracottaDeep)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
        .frame(width: 420, height: 460)
        .preferredColorScheme(.light)
    }
}

struct NoticeView: View {
    @Environment(\.dismiss) private var dismiss

    let sections: [(String, String)] = [
        ("Full-Tunnel 全流量接管", "基于 TUN 虚拟网卡的内核级流量劫持，配合 Fake-IP DNS 解析机制，包括 UDP 在内的全部出站流量在网络栈底层被强制路由至加密隧道，应用层无法旁路。"),
        ("Environment Audit 环境一致性审计", "每次启动前执行 14 项环境指纹审计：Egress IP 归属地与 ASN 属性、时区与 Geo-location 一致性、Locale、IPv6 双栈旁路、DNS Leak、WebRTC/STUN 多节点交叉探测等。硬性安全项失败即 Block-on-Fail；仅显式配置的非关键项可跳过或降级，skip 不表示通过。"),
        ("Kill-Switch 断网急停", "常驻守护进程以 10 秒周期巡检隧道健康度，隧道中断即刻终止受保护进程，将裸连窗口压缩到秒级。进程级急停，非防火墙级保证，边界详见 SECURITY.md。"),
        ("Pinned Routing 域名置顶路由", "目标服务全家族域名及其生态依赖（Turnstile 人机验证、Telemetry 遥测、Payment 支付、Support 组件）置顶锁定代理路由，优先级高于任何第三方分流规则集，免疫规则库误判。"),
        ("Session Isolation 会话隔离快照", "多账号采用完整快照隔离：各账号持有独立的 Device Fingerprint、OAuth Credential 与本地状态，切换即物理交换数据卷，账号间零交叉污染。"),
        ("Drift Self-Healing 配置漂移自愈", "针对系统时区漂移、代理组件升级导致的配置重置等常见问题，内置 Watchdog 周期性校验并自动回滚至基线状态，全程留痕、可审计。"),
        ("Anti-Tracking 反追踪卫生", "验证链接（Magic Link）闭环于受保护环境内打开；邮件追踪像素（Tracking Pixel）经由邮箱服务商代理层屏蔽；全程固定单一住宅出口，不产生 Geo 跳变。"),
    ]

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("安全防护体系公告").font(.title3.bold()).foregroundColor(ClaudeTheme.ink)
                        Text("Security Architecture Bulletin").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)

                ScrollView {
                    VStack(spacing: 10) {
                        Text("本产品面向对账号环境一致性有严格要求的专业用户，基于 Fail-Closed（故障即断）原则构建，针对目标平台的 Risk Control 体系提供全链路防护，确保本地真实出口在任何场景下零暴露。")
                            .font(.callout)
                            .foregroundColor(ClaudeTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 6)

                        ForEach(Array(sections.enumerated()), id: \.offset) { idx, s in
                            VStack(alignment: .leading, spacing: 5) {
                                Text("\(idx + 1). \(s.0)").font(.callout.bold()).foregroundColor(ClaudeTheme.terracottaDeep)
                                Text(s.1).font(.caption).foregroundColor(ClaudeTheme.muted).lineSpacing(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(ClaudeTheme.card)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }

                        Text("本防护体系基于对目标平台风控机制的持续逆向分析与实战经验迭代。")
                            .font(.caption2)
                            .foregroundColor(ClaudeTheme.muted)
                            .padding(.top, 8)
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                }
            }
        }
        .frame(width: 460, height: 620)
        .preferredColorScheme(.light)
    }
}

// MARK: - App

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let vm: VM
    private(set) var mainWindow: NSWindow?

    override init() {
        vm = VM()
        super.init()
    }

    // 隔离测试可注入假核心脚本，不需要修改 HOME 或接触真实账号。
    init(vm: VM) {
        self.vm = vm
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        vm.onSwitchCompleted = { [weak self] in self?.mainWindow?.orderOut(nil) }
        showMainWindow()
        vm.start()
        // 等窗口与 SwiftUI 宿主就绪后展示；重开隐藏窗口不走此启动路径。
        DispatchQueue.main.async { [weak self] in
            self?.vm.prepareOfficialReleaseNotice()
        }
    }

    func showMainWindow() {
        vm.prepareToShow()
        if mainWindow == nil {
            let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
            let titleHeight = NSWindow.frameRect(forContentRect: .zero, styleMask: style).height
            let height = min(CGFloat(900), (NSScreen.main?.visibleFrame.height ?? 900) - titleHeight)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: height),
                styleMask: style,
                backing: .buffered, defer: false
            )
            window.title = "Claude切换器"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.contentView = NSHostingView(rootView: ContentView(vm: vm, height: height))
            window.delegate = self
            window.center()
            mainWindow = window
        }
        if mainWindow?.isMiniaturized == true { mainWindow?.deminiaturize(nil) }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        vm.canQuit ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        vm.stopIdleAutoQuitMonitoring()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }
}

struct MenuBarContent: View {
    @ObservedObject var vm: VM
    let showWindow: () -> Void

    var body: some View {
        Text("Claude 切换器")
        Text("当前账号：\(vm.current)")
        Text("最近检查：\(vm.lastCheckSummary)")
        if !vm.idleAutoQuitStatusLine.isEmpty { Text(vm.idleAutoQuitStatusLine) }
        if !vm.lastAutoQuitSummary.isEmpty { Text(vm.lastAutoQuitSummary) }
        if vm.phase == .fixing { Text("正在修复…") }
        if vm.phase == .switching { Text("正在切换账号…") }
        if vm.isQuittingWithClaude { Text("正在关闭 Claude…") }
        Divider()
        Button("打开主窗口", action: showWindow)
            .keyboardShortcut("o")
        Button("重新检查") {
            showWindow()
            vm.refresh()
        }
        .disabled(vm.isBusy)
        Button("官方版本免费与举报") {
            showWindow()
            vm.presentNotice(.officialRelease)
        }
        .disabled(vm.hasPresentedSheet)
        Button("检查更新") {
            showWindow()
            vm.checkUpdate()
            vm.showUpdateSheet = true
        }
        .disabled(vm.hasPresentedSheet)
        Button("检查设置") {
            showWindow()
            vm.showSettingsSheet = true
        }
        .disabled(vm.hasPresentedSheet)
        Menu("空闲自动退出：\(vm.idleAutoQuitOption.label)") {
            ForEach(IdleAutoQuitOption.allCases) { option in
                Button {
                    vm.setIdleAutoQuit(option)
                } label: {
                    if vm.idleAutoQuitOption == option {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        }
        Button("导出诊断日志") { vm.exportDiagnostics() }
            .disabled(vm.settingsBusy || vm.hasPresentedSheet)
        Divider()
        Button("退出并关闭 Claude…") { confirmQuitWithClaude(vm: vm) }
            .disabled(!vm.canQuit || vm.isBusy)
        Button("退出 Claude 切换器") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
            .disabled(!vm.canQuit)
            .onAppear { vm.refreshAccountStatus() }
    }
}

private func confirmQuitWithClaude(vm: VM) {
    guard vm.canQuit, !vm.isBusy else { return }
    NSApplication.shared.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "退出并关闭 Claude？"
    alert.informativeText = "将依次温和退出 Claude 桌面版、当前用户的 Claude Code CLI 以及 Claude 切换器。未保存的对话或终端任务可能中断；后台保镖与时区看门狗服务不受影响。"
    alert.alertStyle = .warning
    alert.addButton(withTitle: "退出并关闭")
    alert.addButton(withTitle: "取消")
    if alert.runModal() == .alertFirstButtonReturn {
        vm.quitWithClaude()
    }
}

// 生产应用与 UI 测试共用完全相同的菜单和窗口管理。
struct SwitcherMenu: Scene {
    @ObservedObject var vm: VM
    let controller: AppDelegate

    private static let statusImage: NSImage = {
        let image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Claude 切换器")!
        image.isTemplate = true
        return image
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(vm: vm, showWindow: controller.showMainWindow)
        } label: {
            Image(nsImage: Self.statusImage)
                .accessibilityLabel("Claude 切换器")
        }
        .menuBarExtraStyle(.menu)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("退出并关闭 Claude…") { confirmQuitWithClaude(vm: vm) }
                    .disabled(!vm.canQuit || vm.isBusy)
                Button("退出 Claude 切换器") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
                    .disabled(!vm.canQuit)
            }
        }
    }
}

#if !CLAUDE_SWITCHER_TESTS
@main
struct SwitcherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        SwitcherMenu(vm: appDelegate.vm, controller: appDelegate)
    }
}
#endif
