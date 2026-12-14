// Cduo 菜单栏 App（SwiftUI 弹出面板）：多个 Claude 号的额度、一键切换、全部设置。
// 构建：build_app.sh
import Cocoa
import SwiftUI
import UserNotifications

let home = NSHomeDirectory()
let cduoDir = home + "/.cduo"
let cduoBin: String = {
    if let e = ProcessInfo.processInfo.environment["CDUO_BIN"] { return e }
    let installed = home + "/.cduo/app/cduo"
    if FileManager.default.fileExists(atPath: installed) { return installed }
    return (Bundle.main.resourcePath ?? "") + "/cduo"
}()
let procEnv = ProcessInfo.processInfo.environment
let dumpMode = procEnv["CDUO_MENUBAR_DUMP"] == "1"
let previewDir = procEnv["CDUO_PREVIEW_DIR"]
let panelWidth: CGFloat = 384

// MARK: - 工具

func hhmm(_ ts: Double?) -> String {
    guard let ts = ts else { return "--:--" }
    let d = Date(timeIntervalSince1970: ts)
    let f = DateFormatter()
    f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "明天 HH:mm"
    return f.string(from: d)
}

func runCduo(_ args: [String], completion: ((String, Int32) -> Void)? = nil) {
    DispatchQueue.global().async {
        let (out, code) = runCduoSync(args)
        DispatchQueue.main.async { completion?(out, code) }
    }
}

func runCduoSync(_ args: [String]) -> (String, Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = [cduoBin] + args
    var e = ProcessInfo.processInfo.environment
    e["NO_COLOR"] = "1"
    p.environment = e
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return ("", -1) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (String(data: data, encoding: .utf8) ?? "", p.terminationStatus)
}

/// 在「终端」App 里跑 cduo 子命令。用完整路径，不依赖 PATH 里有没有 ~/.local/bin。
func openInTerminal(_ sub: String) {
    let path = cduoDir + "/run.command"
    let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let script = "#!/bin/zsh -l\nclear\n/usr/bin/python3 \(q(cduoBin)) \(sub)\necho\nread -k1 \"?完成。按任意键关闭此窗口…\"\n"
    try? script.write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o755)
    NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                            configuration: NSWorkspace.OpenConfiguration())
}

/// 在「终端」里依次重新登录这几个号
func openLogin(_ names: [String]) {
    guard !names.isEmpty else { return }
    openInTerminal("login " + names.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " "))
}

func requestAccessibility() {
    let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    if !AXIsProcessTrustedWithOptions(opts) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

func postKey(_ code: CGKeyCode, command: Bool = false) {
    let src = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
    let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
    if command { down?.flags = .maskCommand; up?.flags = .maskCommand }
    down?.post(tap: .cghidEventTap)
    up?.post(tap: .cghidEventTap)
}

/// 距离你上一次碰键盘/鼠标过去了几秒
func userIdleSeconds() -> Double {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)
}

let claudeBundleID = "com.anthropic.claudefordesktop"

/// Claude 当前窗口的标题（要有辅助功能权限；拿不到就是 nil）
func claudeWindowTitle() -> String? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first else { return nil }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    var win: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &win) == .success,
          let w = win, CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
    var title: CFTypeRef?
    guard AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success else { return nil }
    return title as? String
}

/// 粘贴前的核对：窗口标题如果带着会话信息（不是空的，也不只是 "Claude"），就必须对得上要续上的会话。
/// 标题里没有会话信息时没法核对，返回 true，交给发送后的核对（cduo resume check）。
func windowMatchesSession(_ windowTitle: String?, sessionTitle: String) -> Bool {
    let generic: Set<String> = ["", "claude", "claude code", "claude desktop"]
    var core = (windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    for suffix in [" - Claude", " – Claude", " — Claude", " | Claude"] where core.hasSuffix(suffix) {
        core = String(core.dropLast(suffix.count))
    }
    core = core.trimmingCharacters(in: CharacterSet(charactersIn: " …."))
    let st = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if generic.contains(core.lowercased()) || st.isEmpty { return true }
    return st.contains(core) || core.contains(st)
}

/// 把剪贴板里的全部内容（文字、图片、文件……每种格式）存下来，用完原样放回去
func savePasteboard(_ pb: NSPasteboard) -> [NSPasteboardItem] {
    (pb.pasteboardItems ?? []).map { item in
        let copy = NSPasteboardItem()
        for t in item.types {
            if let d = item.data(forType: t) { copy.setData(d, forType: t) }
        }
        return copy
    }
}

func restorePasteboard(_ pb: NSPasteboard, _ items: [NSPasteboardItem]) {
    pb.clearContents()
    if !items.isEmpty { pb.writeObjects(items) }
}

// MARK: - 数据模型

struct Acct: Identifiable, Equatable {
    var id: String { name }
    var name = "", label = "", email = ""
    var util: Double? = nil, running = false, resetsAt: Double? = nil
    var error: String? = nil, hasProfile = false, current = false
    var errorKind: String? = nil          // login / network / denied / ratelimit / server / other
    var staleUtil: Double? = nil, okAt: Double? = nil   // 读不到时：上次读到的数、什么时候读到的
    var weekly: Double? = nil, eta: Double? = nil       // 本周已用、按现在的速度几点用完
    var weeklyResetsAt: Double? = nil
    var weeklyScope: String? = nil         // 这条周额度只限某个模型（比如 Fable），不是所有模型合计
    var prewarm = true
    var pingFailKind: String? = nil, pingRetryAt: Double? = nil
    var loginExpiresAt: Double? = nil      // 登录几点到期（学校、企业账号有最长期限，到期要重新登录）
    var desktopDead = false                // 切过去后桌面版没登上：它的桌面版登录过期了，要重新登录
    var display: String { label.isEmpty ? name : label }
    var canSwitch: Bool { hasProfile && !desktopDead }
}

/// 「12 分钟」「2 小时」：过去了多久
func ago(_ ts: Double?) -> String {
    guard let ts = ts else { return "" }
    let mins = max(Int((Date().timeIntervalSince1970 - ts) / 60), 1)
    return mins < 60 ? "\(mins) 分钟" : "\(mins / 60) 小时"
}

/// 出错类型给人看的说法
func errorText(_ kind: String?) -> String {
    switch kind {
    case "login": return "登录失效，需要重新登录"
    case "network": return "网络/代理连不上"
    case "denied": return "请求被拒（多半是代理）"
    case "ratelimit": return "接口限流，稍后自动再查"
    case "server": return "Anthropic 服务端出错"
    default: return "额度读取失败"
    }
}

/// 读不到额度的原因：登录的问题用命令行给的具体说法（到期、作废），其他按类型
func acctErrorText(_ a: Acct) -> String {
    if a.errorKind == "login", let e = a.error, e.hasPrefix("登录") { return e }
    return errorText(a.errorKind)
}

/// 「今天 04:37」「明天 04:37」「12月12日 04:37」
func whenText(_ ts: Double) -> String {
    let d = Date(timeIntervalSince1970: ts), cal = Calendar.current
    let f = DateFormatter(); f.dateFormat = cal.isDateInToday(d) || cal.isDateInTomorrow(d) ? "HH:mm" : "M月d日 HH:mm"
    return (cal.isDateInToday(d) ? "今天 " : cal.isDateInTomorrow(d) ? "明天 " : "") + f.string(from: d)
}

/// 登录 3 天内到期：提前提醒，免得哪天突然读不到额度
func loginSoon(_ a: Acct) -> Bool {
    guard a.util != nil, let x = a.loginExpiresAt else { return false }
    let left = x - Date().timeIntervalSince1970
    return left > 0 && left < 3 * 86400
}

struct Event: Identifiable {
    let id = UUID()
    let time: Double
    let icon: String
    let text: String
}

// MARK: 用量与记录（cduo usage --json）

func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }

struct UsageTotal { var tokens = 0.0, cost = 0.0 }
struct UsageAcct: Identifiable {
    var id: String { name }
    var name = "", label = ""
    var today = 0.0, d7 = 0.0, cost7 = 0.0, window = 0.0, week = 0.0
}
struct UsageModel: Identifiable {
    var id: String { model }
    var model = ""
    var tokens = 0.0, cost = 0.0
}

/// 本机 Claude Code 会话记录里的 token 用量（cduo 增量统计，花费按 API 价估算）
struct Usage {
    var today = UsageTotal(), d7 = UsageTotal(), d30 = UsageTotal(), all = UsageTotal()
    var since: String? = nil
    var parts30: [Double] = [0, 0, 0, 0]                       // 近 30 天：输入、输出、缓存写入、缓存读
    var daily: [String: (tokens: Double, cost: Double)] = [:]  // "2026-12-06" → 当天
    var last24: [Double] = []
    var models: [UsageModel] = []
    var accounts: [UsageAcct] = []
    var updated = 0.0

    func acct(_ name: String) -> UsageAcct? { accounts.first { $0.name == name } }

    init() {}
    init(_ j: [String: Any]) {
        func total(_ k: String) -> UsageTotal {
            let d = j[k] as? [String: Any] ?? [:]
            return UsageTotal(tokens: num(d["tokens"]), cost: num(d["cost"]))
        }
        today = total("today"); d7 = total("d7"); d30 = total("d30"); all = total("all")
        since = j["since"] as? String
        parts30 = (j["parts30"] as? [Any] ?? []).map { num($0) }
        for row in j["daily"] as? [[Any]] ?? [] where row.count >= 3 {
            if let d = row[0] as? String { daily[d] = (num(row[1]), num(row[2])) }
        }
        last24 = (j["last24"] as? [Any] ?? []).map { num($0) }
        models = (j["models"] as? [[String: Any]] ?? []).map {
            UsageModel(model: $0["model"] as? String ?? "?", tokens: num($0["tokens"]), cost: num($0["cost"]))
        }
        accounts = (j["accounts"] as? [[String: Any]] ?? []).map {
            UsageAcct(name: $0["name"] as? String ?? "", label: $0["label"] as? String ?? "",
                      today: num($0["today"]), d7: num($0["d7"]), cost7: num($0["cost7"]),
                      window: num($0["window"]), week: num($0["week"]))
        }
        updated = num(j["updated"])
    }
}

struct HistItem: Identifiable {
    let id = UUID()
    let t: Double
    let kind: String, text: String, detail: String
    let ok: Bool
    var name = ""
}

/// 12.6M、3.6B
func fmtTokens(_ n: Double) -> String {
    for (div, unit) in [(1e9, "B"), (1e6, "M"), (1e3, "K")] where n >= div {
        let v = n / div
        return String(format: v < 100 ? "%.1f%@" : "%.0f%@", v, unit)
    }
    return String(format: "%.0f", n)
}

/// $6,532（上千不要角分）、$10.18
func fmtMoney(_ v: Double) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.maximumFractionDigits = v >= 1000 ? 0 : 2
    f.minimumFractionDigits = v >= 1000 ? 0 : 2
    return "$" + (f.string(from: NSNumber(value: v)) ?? String(format: "%.2f", v))
}

/// claude-opus-5-5 → Opus 5.5
func modelName(_ id: String) -> String {
    let parts = (id.hasPrefix("claude-") ? String(id.dropFirst(7)) : id).split(separator: "-").map(String.init)
    guard let fam = parts.first, !fam.isEmpty else { return id }
    let ver = parts.dropFirst().filter { $0.count <= 2 && Int($0) != nil }
    return fam.prefix(1).uppercased() + fam.dropFirst() + (ver.isEmpty ? "" : " " + ver.joined(separator: "."))
}

final class Model: ObservableObject {
    @Published var accts: [Acct] = []
    @Published var configured = true
    @Published var loaded = false
    @Published var recAction = ""
    @Published var recTarget: String? = nil
    @Published var recReason = ""
    @Published var nextWhy = ""
    @Published var nextAt: Double? = nil
    @Published var nextName: String? = nil
    @Published var switchingTo: String? = nil
    @Published var switchPhase = ""
    @Published var switchBusy: [String] = []        // 换号前还在跑的任务
    @Published var switchUntil: Double? = nil       // 最晚这个时间打断它们（换号后续上）
    @Published var switchTool = false               // 有工具正执行到一半，多等一会儿
    @Published var switchResume = true              // 换号后能替你发「继续」（有辅助功能授权）；不能就要自己发
    @Published var mode = "notify"
    @Published var threshold = 95.0
    @Published var prewarm = true
    @Published var confirm = true
    @Published var loginItem = true
    @Published var pinOrg = true
    @Published var pinReady = true
    @Published var orgName = "主组织"
    @Published var workStart = "10:00"
    @Published var workEnd = "01:00"
    @Published var version = ""
    @Published var refreshing = false
    @Published var showSettings = false
    @Published var confirmFor: String? = nil
    @Published var autoResume = true
    @Published var axTrusted = AXIsProcessTrusted()
    @Published var interrupted: [String] = []
    @Published var waitUntil: Double? = nil
    @Published var waitCount = 0
    @Published var resuming: String? = nil
    @Published var recUrgent = false
    @Published var recKind = ""
    @Published var netDownSince: Double? = nil
    @Published var notifyExpiring = false
    @Published var autoOnLimit = true
    @Published var quietSwitch = true
    @Published var updated: Double? = nil
    @Published var usage: Usage? = nil
    @Published var history: [HistItem] = []
    @Published var usageLoading = false
    @Published var usageError: String? = nil
    var usageAt = 0.0
    /// 上次看的是哪一页（账号 / 用量 / 记录），下次打开还在这页
    @Published var tab: String = dumpMode ? "accounts" : (UserDefaults.standard.string(forKey: "panelTab") ?? "accounts") {
        didSet { if !dumpMode { UserDefaults.standard.set(tab, forKey: "panelTab") } }
    }
    /// 面板外观：dark 始终深色玻璃，system 跟随系统
    @Published var theme: String = UserDefaults.standard.string(forKey: "panelTheme") ?? "dark" {
        didSet { if !dumpMode { UserDefaults.standard.set(theme, forKey: "panelTheme") } }
    }
    /// 玻璃：clear 透明（几乎不模糊，背后的桌面看得清），frosted 磨砂，solid 实一些（字最清楚）
    /// 登录已经失效的号、3 天内到期的号（提示条和通知用）
    var deadLogins: [Acct] { accts.filter { $0.util == nil && $0.errorKind == "login" } }
    var soonLogins: [Acct] { accts.filter { loginSoon($0) } }
    @Published var glass: String = UserDefaults.standard.string(forKey: "panelGlass") ?? "clear" {
        didSet { if !dumpMode { UserDefaults.standard.set(glass, forKey: "panelGlass") } }
    }
    /// 「自动续上需要辅助功能授权」的提示条被关掉了：不再在面板顶上提醒，设置页里那一行还在
    @Published var hideAXBanner: Bool = UserDefaults.standard.bool(forKey: "hideAXBanner") {
        didSet { if !dumpMode { UserDefaults.standard.set(hideAXBanner, forKey: "hideAXBanner") } }
    }
    var onSwitchError: ((String) -> Void)?

    /// 当前号按现在的速度 1 小时内会用完（而且在刷新之前）：返回预计时间
    var etaSoon: Double? {
        guard let e = current?.eta, e - Date().timeIntervalSince1970 <= 3600 else { return nil }
        return e
    }

    /// 需要你动手的时候，菜单栏图标后面才亮橙点：快用完、被打断、要登录、预计很快用完。
    /// 「另一个号快到期，可以先用它」不算，只在面板里显示
    var actionable: Bool {
        (recAction == "switch" && recUrgent) || recAction == "need_login" || !interrupted.isEmpty || etaSoon != nil
    }

    /// 当前号快用完、正在等刷新、有被打断的任务、或预计很快用完：查得勤一点
    var hot: Bool { (current?.util ?? 0) >= 85 || waitUntil != nil || !interrupted.isEmpty || etaSoon != nil }

    func display(_ n: String?) -> String {
        guard let n = n else { return "?" }
        return accts.first(where: { $0.name == n })?.display ?? n
    }

    var current: Acct? { accts.first(where: { $0.current }) }

    /// 说"全部账号"时用：两个号就说"两个号"，更多就说"3 个号"
    var allText: String { accts.count == 2 || accts.isEmpty ? "两个号" : "\(accts.count) 个号" }

    /// 5 小时按号数均分：2 个号错开 2.5 小时，3 个号错开 1 小时 40 分……
    var gapText: String {
        let mins = 300 / max(accts.count, 2)
        let h = mins / 60, mm = mins % 60
        if mm == 30 { return "\(h).5 小时" }
        if mm == 0 { return "\(h) 小时" }
        return h == 0 ? "\(mm) 分钟" : "\(h) 小时 \(mm) 分"
    }

    var events: [Event] {
        var ev: [Event] = []
        for a in accts where a.running {
            if let r = a.resetsAt { ev.append(Event(time: r, icon: "arrow.clockwise", text: "\(a.display) 额度刷新")) }
        }
        if prewarm, netDownSince == nil, let at = nextAt, let n = nextName {   // 断网时预热暂停，不列出来
            ev.append(Event(time: at, icon: "play.fill", text: "\(display(n)) 开始计时"))
        }
        return ev.sorted { $0.time < $1.time }.prefix(3).map { $0 }
    }

    func refresh(network: Bool) {
        refreshing = network
        runCduo(network ? ["status", "--json"] : ["status", "--json", "--cached"]) { [weak self] out, _ in
            self?.apply(out); self?.refreshing = false
        }
    }

    func refreshSync() { apply(runCduoSync(["status", "--json", "--cached"]).0) }

    func apply(_ out: String) {
        guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let data = line.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        loaded = true
        accts = (j["accounts"] as? [[String: Any]] ?? []).map {
            let pf = $0["ping_fail"] as? [String: Any]
            return Acct(name: $0["name"] as? String ?? "?", label: $0["label"] as? String ?? "",
                        email: $0["email"] as? String ?? "",
                        util: $0["util"] as? Double, running: $0["running"] as? Bool ?? false,
                        resetsAt: $0["resets_at"] as? Double, error: $0["error"] as? String,
                        hasProfile: $0["has_profile"] as? Bool ?? false, current: $0["desktop_current"] as? Bool ?? false,
                        errorKind: $0["error_kind"] as? String, staleUtil: $0["stale_util"] as? Double,
                        okAt: $0["ok_at"] as? Double, weekly: $0["weekly_util"] as? Double, eta: $0["eta"] as? Double,
                        weeklyResetsAt: $0["weekly_resets_at"] as? Double, weeklyScope: $0["weekly_scope"] as? String,
                        prewarm: $0["prewarm"] as? Bool ?? true,
                        pingFailKind: pf?["kind"] as? String, pingRetryAt: pf?["retry_at"] as? Double,
                        loginExpiresAt: $0["login_expires_at"] as? Double,
                        desktopDead: $0["desktop_dead"] as? Bool ?? false)
        }
        netDownSince = j["net_down_since"] as? Double
        updated = j["updated"] as? Double
        configured = !accts.isEmpty
        version = j["version"] as? String ?? ""
        let rec = j["recommend"] as? [String: Any] ?? [:]
        recAction = rec["action"] as? String ?? ""
        recTarget = rec["target"] as? String
        recReason = rec["reason"] as? String ?? ""
        recUrgent = rec["urgent"] as? Bool ?? false
        recKind = rec["kind"] as? String ?? ""
        let np = j["next_ping"] as? [String: Any] ?? [:]
        nextWhy = np["why"] as? String ?? ""
        nextAt = np["at"] as? Double
        nextName = np["name"] as? String
        let sw = j["switching"] as? [String: Any]
        switchingTo = sw?["to"] as? String
        switchPhase = sw?["phase"] as? String ?? ""
        switchBusy = sw?["busy"] as? [String] ?? []
        switchUntil = sw?["until"] as? Double
        switchTool = sw?["tool"] as? Bool ?? false
        switchResume = sw?["resume"] as? Bool ?? true
        interrupted = (j["interrupted"] as? [[String: Any]] ?? []).map { $0["title"] as? String ?? "" }
        let rw = j["resume_wait"] as? [String: Any]
        waitUntil = rw == nil ? nil : (rw?["until"] as? Double ?? 0)
        waitCount = rw?["count"] as? Int ?? 0
        resuming = (j["resume_active"] as? [[String: Any]])?.first.map { $0["title"] as? String ?? "" }
        axTrusted = AXIsProcessTrusted()
        if let s = j["settings"] as? [String: Any] {
            mode = s["auto_switch"] as? String ?? "notify"
            threshold = s["switch_threshold"] as? Double ?? 95
            prewarm = s["prewarm_enabled"] as? Bool ?? true
            confirm = s["confirm_switch"] as? Bool ?? true
            loginItem = s["login_item"] as? Bool ?? true
            pinOrg = s["pin_org"] as? Bool ?? true
            autoResume = s["auto_resume"] as? Bool ?? true
            notifyExpiring = s["notify_expiring"] as? Bool ?? false
            autoOnLimit = s["auto_switch_on_limit"] as? Bool ?? true
            quietSwitch = s["quiet_switch"] as? Bool ?? true
            pinReady = s["pin_org_ready"] as? Bool ?? true
            if let o = (s["org_names"] as? [String])?.first { orgName = o.components(separatedBy: " - ").first ?? o }
            if let w = s["work_hours"] as? [String: Any] {
                workStart = w["start"] as? String ?? workStart
                workEnd = w["end"] as? String ?? workEnd
            } else if let a = s["active_hours"] as? [String: Any], let st = a["start"] as? String {
                let h = (Int(st.prefix(2)) ?? 6) + 4
                workStart = String(format: "%02d:%@", h % 24, String(st.suffix(2)))
                workEnd = a["end"] as? String ?? workEnd
            }
        }
    }

    /// 统计 token 用量、读换号记录。增量统计很快，但第一次要把全部会话记录读一遍（几秒）
    func refreshUsage(force: Bool = false) {
        if usageLoading || (!force && Date().timeIntervalSince1970 - usageAt < 60) { return }
        usageLoading = true
        runCduo(["usage", "--json"]) { [weak self] out, code in
            guard let self = self else { return }
            self.usageLoading = false
            if !self.applyUsage(out) {
                self.usageError = "没能读到用量：" + (out.split(separator: "\n").last.map(String.init) ?? "cduo 没有输出")
                    + (code == 2 ? "（cduo 版本太旧，重新运行 install.sh 升级）" : "")
            }
        }
    }

    @discardableResult
    func applyUsage(_ out: String) -> Bool {
        guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let data = line.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let u = j["usage"] as? [String: Any] else { return false }
        usage = Usage(u)
        history = (j["history"] as? [[String: Any]] ?? []).map {
            HistItem(t: num($0["t"]), kind: $0["kind"] as? String ?? "", text: $0["text"] as? String ?? "",
                     detail: $0["detail"] as? String ?? "", ok: $0["ok"] as? Bool ?? true, name: $0["name"] as? String ?? "")
        }
        usageError = nil
        usageAt = Date().timeIntervalSince1970
        return true
    }

    func set(_ key: String, _ value: String) {
        runCduo(["config", key, value]) { [weak self] _, _ in self?.refresh(network: false) }
    }

    func requestSwitch(_ name: String) {
        if confirm && confirmFor != name { confirmFor = name; return }
        confirmFor = nil
        startSwitch(name)
    }

    /// 换号进度条上的话：等哪些任务、最晚几点打断它们（换号后自动续上）
    func switchText(_ to: String) -> String {
        guard switchPhase == "waiting" else { return "正在重启 Claude，切到 \(display(to))…" }
        guard let first = switchBusy.first else { return "等 Claude 这一轮回复结束，就切到 \(display(to))" }
        let what = switchBusy.count == 1 ? "「\(first)」还在跑" : "「\(first)」等 \(switchBusy.count) 个任务还在跑"
        guard let u = switchUntil else { return "\(what)，等它们停下就切到 \(display(to))" }
        let t = DateFormatter(); t.dateFormat = "HH:mm:ss"
        let when = t.string(from: Date(timeIntervalSince1970: u))
        let after = switchResume ? "并自动续上" : "被打断的任务切过去后发一句「继续」"
        return switchTool ? "\(what)，有命令正执行到一半，最多等到 \(when)，之后切到 \(display(to))，\(after)"
                          : "\(what)，最多等到 \(when)，之后切到 \(display(to))，\(after)"
    }

    /// 「立即切换」：不再等，cduo 看到这个标记就马上打断还在跑的任务、换号
    func switchNow() {
        FileManager.default.createFile(atPath: cduoDir + "/.switch-now", contents: Data())
    }

    func startSwitch(_ name: String) {
        switchingTo = name; switchPhase = "waiting"
        runCduo(["switch", name, "--after-turn"]) { [weak self] out, code in
            if code != 0 { self?.onSwitchError?(out.split(separator: "\n").last.map(String.init) ?? "切换没有完成") }
            self?.refresh(network: true)
            self?.refreshUsage(force: true)
        }
    }
}

// MARK: - 视觉组件

/// macOS 26 起用系统的液态玻璃；更早的系统、以及自检截图（离屏渲染画不出玻璃）用半透明底代替。
/// 液态玻璃的接口只在 macOS 26 的开发工具（Swift 6.2 起）里有：用旧 Xcode 编译时这部分整个跳过，照样能装能用
let useGlass: Bool = {
#if compiler(>=6.2)
    if #available(macOS 26.0, *) { return !dumpMode }
#endif
    return false
}()

/// 剩余额度的颜色：还多是绿色，剩不到 30% 琥珀色，不到 10% 红色，读不到是灰色
func quotaColors(_ used: Double?) -> [Color] {
    guard let u = used else { return [Color.gray.opacity(0.7), Color.gray.opacity(0.45)] }
    if u < 70 { return [Color(red: 0.19, green: 0.84, blue: 0.40), Color(red: 0.22, green: 0.86, blue: 0.70)] }
    if u < 90 { return [Color(red: 1.0, green: 0.80, blue: 0.26), Color(red: 1.0, green: 0.56, blue: 0.22)] }
    return [Color(red: 1.0, green: 0.45, blue: 0.40), Color(red: 0.93, green: 0.22, blue: 0.36)]
}

func remainingText(_ used: Double) -> String { "\(Int(max(0, 100 - used).rounded()))" }

extension View {
    /// 卡片：叠在玻璃面板上的一块薄玻璃。底很淡（背后的桌面还透得过来），左上角一道高光边
    func card(_ radius: CGFloat = 16, glow: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(shape.fill(LinearGradient(colors: [Color.primary.opacity(0.075), Color.primary.opacity(0.025)],
                                                  startPoint: .top, endPoint: .bottom)))
            .background(glow.map { c in
                shape.fill(RadialGradient(colors: [c.opacity(0.20), c.opacity(0)], center: .topLeading, startRadius: 0, endRadius: 280))
            })
            .overlay(shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.30), Color.white.opacity(0.04), Color.white.opacity(0.12)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8))
    }
}

/// 细分隔线：没有卡片的地方用它分段
struct Hairline: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 0.5) }
}

/// 玻璃胶囊：macOS 26 起是可交互的液态玻璃（悬停、按下有反馈），之前是半透明胶囊
struct GlassCapsule: ViewModifier {
    var tint: Color? = nil
    func body(content: Content) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if useGlass {
                content.glassEffect(tint.map { Glass.regular.tint($0).interactive() } ?? Glass.regular.interactive(), in: Capsule())
            } else { fallback(content) }
        } else { fallback(content) }
#else
        fallback(content)
#endif
    }
    @ViewBuilder func fallback(_ content: Content) -> some View {
        content
            .background(Capsule().fill(tint ?? Color.primary.opacity(0.09)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(tint == nil ? 0.12 : 0.28), lineWidth: 0.6))
    }
}

struct GlassButtonStyle: ButtonStyle {
    var tint: Color? = nil
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundColor(tint == nil ? .primary : .white)
            .padding(.horizontal, 11).padding(.vertical, 5)
            .contentShape(Capsule())
            .modifier(GlassCapsule(tint: tint))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct IconButton: View {
    let icon: String, help: String, action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28).contentShape(Circle())
        }
        .buttonStyle(.plain).modifier(GlassCapsule()).help(help)
    }
}

/// 进度条：渐变填充，额度条带一点同色的光晕
struct Meter: View {
    let frac: Double
    let colors: [Color]
    var height: CGFloat = 6
    var glow = true
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                if frac > 0.001 {
                    Capsule()
                        .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(height, g.size.width * CGFloat(min(frac, 1))))
                        .shadow(color: (colors.last ?? .green).opacity(glow ? 0.55 : 0), radius: 6)
                }
            }
        }
        .frame(height: height)
    }
}

/// 小圆环：弧长是剩余额度，中间写剩余百分比
struct MiniGauge: View {
    let used: Double?
    var size: CGFloat = 40
    var body: some View {
        let cols = quotaColors(used)
        let rem = used.map { max(0, 100 - $0) / 100 } ?? 0
        ZStack {
            Circle().stroke(Color.primary.opacity(0.10), lineWidth: 4)
            Circle()
                .trim(from: 0, to: CGFloat(rem))
                .stroke(AngularGradient(colors: cols + [cols[0]], center: .center), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if let u = used {
                Text(remainingText(u)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
            } else {
                Image(systemName: "exclamationmark").font(.system(size: 13, weight: .bold)).foregroundColor(.orange)
            }
        }
        .frame(width: size, height: size)
    }
}

struct Pill: View {
    let text: String
    var color: Color = .accentColor
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.18)))
            .overlay(Capsule().strokeBorder(color.opacity(0.30), lineWidth: 0.5))
            .foregroundColor(color)
    }
}

struct Banner: View {
    let icon: String, text: String, color: Color
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).foregroundColor(color).font(.system(size: 13, weight: .semibold))
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let t = actionTitle, let act = action {
                Button(t, action: act).buttonStyle(GlassButtonStyle())
            }
            if let close = onClose {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("不再提醒（设置里还能找到）")
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(color.opacity(0.13)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(color.opacity(0.28), lineWidth: 0.6))
    }
}

/// Cduo 标志：和 App 图标一致（橙色圆角方块 + 两个交错圆环）
struct Logo: View {
    let size: CGFloat
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.92, green: 0.53, blue: 0.38), Color(red: 0.62, green: 0.30, blue: 0.22)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6)
            Circle().stroke(Color.white.opacity(0.95), lineWidth: size * 0.075)
                .frame(width: size * 0.38, height: size * 0.38).offset(x: -size * 0.11)
            Circle().stroke(Color.white.opacity(0.6), lineWidth: size * 0.075)
                .frame(width: size * 0.38, height: size * 0.38).offset(x: size * 0.11)
        }
        .frame(width: size, height: size)
        .shadow(color: Color(red: 0.85, green: 0.45, blue: 0.3).opacity(0.35), radius: 6, y: 2)
    }
}

struct SectionTitle: View {
    let text: String
    var trailing: String? = nil
    var body: some View {
        HStack {
            Text(text).font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
            Spacer()
            if let t = trailing { Text(t).font(.system(size: 10.5)).foregroundColor(.secondary) }
        }
    }
}

struct Stat: View {
    let label: String, value: String
    var sub: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
            Text(value).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
            if let s = sub { Text(s).font(.system(size: 9.5)).foregroundColor(.secondary).lineLimit(1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 内容不超过 maxHeight 时和内容一样高；超过了就固定高度、可以滚动
struct CappedScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var h: CGFloat = 0
    var body: some View {
        ScrollView(.vertical, showsIndicators: h > maxHeight + 1) {
            content().background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
        }
        .scrollDisabled(h <= maxHeight + 1)
        .frame(height: min(max(h, 1), maxHeight))
        .onPreferenceChange(HeightKey.self) { h = $0 }
    }
}

struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 面板内容区最多多高：屏幕可用高度减去标题、标签栏和提示条的位置
func contentMaxHeight() -> CGFloat {
    dumpMode ? 4000 : max(320, (NSScreen.main?.visibleFrame.height ?? 820) - 200)
}

// MARK: - 标签栏

struct TabItem: Identifiable { let id: String, title: String, icon: String }
let panelTabs = [TabItem(id: "accounts", title: "账号", icon: "person.2.fill"),
                 TabItem(id: "usage", title: "用量", icon: "chart.bar.fill"),
                 TabItem(id: "history", title: "记录", icon: "clock.arrow.circlepath")]

struct TabBar: View {
    @Binding var selection: String
    @Namespace private var ns
    var body: some View {
        HStack(spacing: 2) {
            ForEach(panelTabs) { t in
                Button { withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { selection = t.id } } label: {
                    HStack(spacing: 5) {
                        Image(systemName: t.icon).font(.system(size: 10.5, weight: .semibold))
                        Text(t.title).font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(selection == t.id ? .primary : .secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                    .background {
                        if selection == t.id { SelectedPill().matchedGeometryEffect(id: "tab", in: ns) }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
    }
}

struct SelectedPill: View {
    var body: some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if useGlass { Capsule().fill(Color.white.opacity(0.06)).glassEffect(.regular.interactive(), in: Capsule()) }
            else { plain }
        } else { plain }
#else
        plain
#endif
    }
    var plain: some View {
        Capsule().fill(Color.primary.opacity(0.14))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
            .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
    }
}

/// 面板底色上的一点光：颜色跟着当前号的额度走（绿 / 琥珀 / 红）
struct PanelGlow: View {
    @ObservedObject var m: Model
    @Environment(\.colorScheme) var scheme
    var body: some View {
        let c = quotaColors(m.current?.util)[0]
        ZStack {
            // 深色时上半部压暗一点（标题和大数字更清楚），往下越来越透，能看到背后的桌面
            if scheme == .dark {
                LinearGradient(colors: [Color.black.opacity(m.glass == "solid" ? 0.12 : 0.32), Color.black.opacity(0)],
                               startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.6))
            }
            RadialGradient(colors: [c.opacity(0.16), c.opacity(0)], center: UnitPoint(x: 0.12, y: 0), startRadius: 0, endRadius: 320)
            LinearGradient(colors: [Color.white.opacity(0.05), Color.white.opacity(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.35))
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 账号页

/// 第二行小字：按重要程度只显示一条
func acctDetail(_ a: Acct) -> (String, Color, String)? {
    if let e = a.eta { return ("按现在的速度约 \(hhmm(e)) 用完", .orange, "speedometer") }
    if loginSoon(a), let x = a.loginExpiresAt { return ("登录 \(whenText(x)) 到期，提前重新登录就不会断", .orange, "key") }
    if let k = a.pingFailKind, a.util != nil {
        let why = ["network": "网络", "denied": "请求被拒", "ratelimit": "限流", "login": "要登录"][k] ?? "出错"
        return ("预热失败（\(why)），" + (a.pingRetryAt.map { "\(hhmm($0)) 再试" } ?? "稍后再试"), .orange, "exclamationmark.triangle")
    }
    if a.util == nil, a.staleUtil != nil, let t = a.okAt { return ("显示的是 \(ago(t))前的数据", .secondary, "clock") }
    return nil
}

/// 正在用的号：大字剩余额度 + 额度条 + 这个号的 token 用量
struct HeroCard: View {
    @ObservedObject var m: Model
    let a: Acct
    var used: Double? { a.util ?? a.staleUtil }

    var resetText: String {
        guard a.util != nil || a.staleUtil != nil else { return "" }
        return a.running ? "\(hhmm(a.resetsAt)) 刷新" : "满额 · 未开始计时"
    }

    var body: some View {
        let cols = quotaColors(used)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(a.display).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Pill(text: "使用中", color: cols[0])
                Spacer(minLength: 4)
                Text(resetText).font(.system(size: 11)).foregroundColor(.secondary).monospacedDigit()
            }
            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("5 小时额度").font(.system(size: 11, weight: .medium)).foregroundColor(.secondary)
                    if let u = used {
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text(remainingText(u)).font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                            Text("%").font(.system(size: 18, weight: .semibold, design: .rounded))
                            Text("剩余").font(.system(size: 11)).foregroundColor(.secondary).padding(.leading, 5)
                        }
                    } else {
                        Text(acctErrorText(a)).font(.system(size: 15, weight: .semibold)).foregroundColor(.orange)
                            .padding(.vertical, 6)
                    }
                }
                Spacer()
                if let u = used { Text("已用 \(Int(u.rounded()))%").font(.system(size: 11)).foregroundColor(.secondary).monospacedDigit() }
            }
            Meter(frac: used.map { max(0, 100 - $0) / 100 } ?? 0, colors: cols, height: 7)
                .opacity(a.util == nil ? 0.45 : 1)
            if let w = a.weekly {
                VStack(spacing: 6) {
                    HStack {
                        Text(a.weeklyScope.map { "本周额度（\($0)）" } ?? "本周额度").font(.system(size: 11)).foregroundColor(.secondary)
                        Spacer()
                        Text("剩余 \(remainingText(w))%" + (a.weeklyResetsAt.map { " · \(weekday($0)) 重置" } ?? ""))
                            .font(.system(size: 11)).foregroundColor(.secondary).monospacedDigit()
                    }
                    Meter(frac: max(0, 100 - w) / 100, colors: quotaColors(w), height: 4, glow: false)
                }
            }
            if let d = acctDetail(a) {
                Label(d.0, systemImage: d.2).font(.system(size: 11)).foregroundColor(d.1)
            }
            if let u = m.usage?.acct(a.name) {
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
                HStack(alignment: .top, spacing: 8) {
                    Stat(label: "本窗口 tokens", value: fmtTokens(u.window))
                    Stat(label: "今天", value: fmtTokens(u.today))
                    Stat(label: "近 7 天", value: fmtTokens(u.d7), sub: u.cost7 > 0 ? "约 \(fmtMoney(u.cost7))" : nil)
                }
            }
            if loginSoon(a) {
                HStack {
                    Spacer()
                    Button("提前重新登录") { openInTerminal("login \(a.name)") }.buttonStyle(GlassButtonStyle(tint: .orange))
                }
            }
            if a.util == nil {
                HStack {
                    Spacer()
                    if a.errorKind == "login" {
                        Button("重新登录") { openInTerminal("login \(a.name)") }.buttonStyle(GlassButtonStyle(tint: .orange))
                    } else {
                        Button { m.refresh(network: true) } label: { Label("重试", systemImage: "arrow.clockwise") }
                            .buttonStyle(GlassButtonStyle()).disabled(m.refreshing)
                    }
                }
            }
        }
        .padding(.horizontal, 4).padding(.top, 2)
    }
}

/// 其他号：小圆环 + 刷新时间 + 切换按钮
struct AccountRow: View {
    @ObservedObject var m: Model
    let a: Acct
    var recommended: Bool { (m.recAction == "switch" || m.recAction == "need_login") && m.recTarget == a.name }
    /// 需要你动手的推荐（快用完、要登录）用橙色强调；「快到期，可以先用」只轻轻提示一下
    var urgent: Bool { recommended && (m.recUrgent || m.recAction == "need_login") }
    var used: Double? { a.util ?? a.staleUtil }
    var warn: Bool { a.util == nil || !a.canSwitch }

    var subtitle: String {
        var parts: [String] = []
        if a.util == nil { parts.append(acctErrorText(a)) }
        else if !a.hasProfile { parts.append("还没在桌面版登录") }
        else if a.desktopDead { parts.append("桌面版登录过期了") }
        else { parts.append(a.running ? "\(hhmm(a.resetsAt)) 刷新" : "满额 · 未开始计时") }
        if let w = a.weekly, w >= 1 { parts.append("本周剩 \(remainingText(w))%") }
        if let u = m.usage?.acct(a.name), u.d7 > 0 { parts.append("近 7 天 \(fmtTokens(u.d7))") }
        if !a.prewarm { parts.append("不预热") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                MiniGauge(used: used).opacity(a.util == nil && a.staleUtil != nil ? 0.45 : 1)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(a.display).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if urgent { Pill(text: "推荐", color: .orange) }
                        else if recommended { Pill(text: "可先用", color: .secondary) }
                    }
                    Text(subtitle).font(.system(size: 10.5)).foregroundColor(warn ? .orange : .secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                    if let d = acctDetail(a) {
                        Text(d.0).font(.system(size: 10.5)).foregroundColor(d.1).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                Spacer(minLength: 4)
                trailing
            }
            if m.confirmFor == a.name {
                HStack(spacing: 8) {
                    Text("切到 \(a.display)？Claude 会重启一下").font(.system(size: 11)).foregroundColor(.secondary)
                    Spacer(minLength: 4)
                    Button("取消") { m.confirmFor = nil }.buttonStyle(GlassButtonStyle())
                    Button("确认切换") { m.requestSwitch(a.name) }.buttonStyle(GlassButtonStyle(tint: .accentColor))
                }
            }
        }
        .padding(12)
        .background(urgent ? Color.orange.opacity(0.10) : Color.clear)
    }

    @ViewBuilder var trailing: some View {
        if a.util == nil {
            if a.errorKind == "login" {          // 只有登录真失效了才让你去重新登录
                Button("重新登录") { openInTerminal("login \(a.name)") }.buttonStyle(GlassButtonStyle(tint: .orange))
            } else {                             // 网络、代理、限流：重新登录解决不了，重试就好
                IconButton(icon: "arrow.clockwise", help: "重试") { m.refresh(network: true) }
            }
        } else if m.switchingTo == a.name {
            ProgressView().controlSize(.small)
        } else if m.switchingTo != nil || m.confirmFor == a.name {
            EmptyView()
        } else if !a.hasProfile {
            Button { openInTerminal("login-desktop \(a.name)") } label: { Label("登录桌面版", systemImage: "person.crop.circle.badge.plus") }
                .buttonStyle(GlassButtonStyle(tint: urgent ? .orange : nil))
                .help("在 Claude 桌面版里登录这个号一次，之后就能一键切换")
        } else if a.desktopDead {
            Button { openInTerminal("login-desktop \(a.name)") } label: { Label("重新登录桌面版", systemImage: "person.crop.circle.badge.exclamationmark") }
                .buttonStyle(GlassButtonStyle(tint: .orange))
                .help("上次切过去时 Claude 要求重新登录。会开一个全新的空白浏览器窗口来登录，不会被浏览器里已登录的其他学校账号带跑")
        } else {
            Button { m.requestSwitch(a.name) } label: { Label("切换", systemImage: "arrow.left.arrow.right") }
                .buttonStyle(GlassButtonStyle(tint: urgent ? .orange : nil))
        }
    }
}

struct AccountsTab: View {
    @ObservedObject var m: Model
    var body: some View {
        let others = m.accts.filter { !$0.current }
        return VStack(spacing: 16) {
            if let c = m.current { HeroCard(m: m, a: c) }
            if !others.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(others.enumerated()), id: \.element.id) { i, a in
                        AccountRow(m: m, a: a)
                        if i < others.count - 1 { Hairline().padding(.leading, 64) }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .card(16)
            }
            if !m.events.isEmpty { upcoming }
        }
    }

    var upcoming: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionTitle(text: "接下来")
            VStack(spacing: 0) {
                ForEach(Array(m.events.enumerated()), id: \.element.id) { i, e in
                    HStack(spacing: 10) {
                        Image(systemName: e.icon).font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white).frame(width: 20, height: 20)
                            .background(Circle().fill(e.icon == "play.fill" ? Color.accentColor.gradient : Color.green.gradient))
                        Text(e.text).font(.system(size: 12))
                        Spacer()
                        Text(e.time <= Date().timeIntervalSince1970 + 60 ? "现在" : hhmm(e.time))
                            .font(.system(size: 12, weight: .medium, design: .rounded)).monospacedDigit().foregroundColor(.secondary)
                    }
                    .padding(.vertical, 7)
                    if i < m.events.count - 1 { Hairline().padding(.leading, 30) }
                }
            }
        }
        .padding(.horizontal, 4)
    }
}

/// 「周四」：周额度重置是星期几
func weekday(_ ts: Double) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "EEE HH:mm"
    return f.string(from: Date(timeIntervalSince1970: ts))
}

// MARK: - 用量页

let dayKey: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()

func dayLabel(_ d: Date) -> String {
    let f = DateFormatter(); f.dateFormat = "M月d日"; return f.string(from: d)
}

/// 近 30 天每天的花费：一天一根柱子，今天亮一点
struct CostBars: View {
    let u: Usage
    let days = 30
    var body: some View {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let dates = (0..<days).reversed().compactMap { cal.date(byAdding: .day, value: -$0, to: today) }
        let vals = dates.map { u.daily[dayKey.string(from: $0)]?.cost ?? 0 }
        let top = max(vals.max() ?? 0, 0.01)
        GeometryReader { g in
            let gap: CGFloat = 3
            let w = max(2, (g.size.width - gap * CGFloat(days - 1)) / CGFloat(days))
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(dates.indices, id: \.self) { i in
                    let v = vals[i]
                    let isToday = i == dates.count - 1
                    Capsule()
                        .fill(isToday ? AnyShapeStyle(LinearGradient(colors: quotaColors(0), startPoint: .bottom, endPoint: .top))
                                      : AnyShapeStyle(Color.primary.opacity(v > 0 ? 0.42 : 0.10)))
                        .frame(width: w, height: v > 0 ? max(3, g.size.height * CGFloat(v / top)) : 2)
                        .help("\(dayLabel(dates[i]))  \(fmtMoney(v))  ·  \(fmtTokens(u.daily[dayKey.string(from: dates[i])]?.tokens ?? 0)) tokens")
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .bottomLeading)
        }
    }
}

/// Token 活动热力图：一列一周（周一在上），颜色越亮当天用得越多
struct Heatmap: View {
    let u: Usage
    let weeks: Int
    var body: some View {
        let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.firstWeekday = 2; return c }()
        let today = cal.startOfDay(for: Date())
        let wd = (cal.component(.weekday, from: today) + 5) % 7          // 周一 = 0
        let start = cal.date(byAdding: .day, value: -(wd + 7 * (weeks - 1)), to: today)!
        let vals = u.daily.values.map { $0.tokens }.filter { $0 > 0 }.sorted()
        let q: (Double) -> Double = { p in vals.isEmpty ? 0 : vals[min(vals.count - 1, Int(Double(vals.count) * p))] }
        let cuts = [q(0.25), q(0.5), q(0.75)]
        GeometryReader { g in
            let gap: CGFloat = 3
            let cell = (g.size.width - gap * CGFloat(weeks - 1)) / CGFloat(weeks)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top, spacing: gap) {
                    ForEach(0..<weeks, id: \.self) { w in
                        VStack(spacing: gap) {
                            ForEach(0..<7, id: \.self) { d in
                                let date = cal.date(byAdding: .day, value: w * 7 + d, to: start)!
                                let v = u.daily[dayKey.string(from: date)]?.tokens ?? 0
                                RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                                    .fill(heatColor(v, cuts))
                                    .frame(width: cell, height: cell)
                                    .opacity(date > today ? 0 : 1)
                                    .help(date > today ? "" : "\(dayLabel(date))  \(fmtTokens(v)) tokens")
                            }
                        }
                    }
                }
                HStack(spacing: gap) {
                    ForEach(0..<weeks, id: \.self) { w in
                        let first = cal.date(byAdding: .day, value: w * 7, to: start)!
                        let prev = cal.date(byAdding: .day, value: -7, to: first)!
                        let showMonth = w == 0 || cal.component(.month, from: first) != cal.component(.month, from: prev)
                        Text(showMonth ? "\(cal.component(.month, from: first))月" : "")
                            .font(.system(size: 9)).foregroundColor(.secondary)
                            .fixedSize().frame(width: cell, alignment: .leading)
                    }
                }
            }
        }
        .frame(height: heatHeight)
    }

    // 7 行格子（9pt）+ 6 道间距（3pt）+ 月份行。先在 Int 里算好再转：一串字面量直接推成 CGFloat，Xcode 16 会类型检查超时
    var heatHeight: CGFloat {
        let h: Int = 7 * 9 + 6 * 3 + 5 + 11
        return CGFloat(h)
    }

    func heatColor(_ v: Double, _ cuts: [Double]) -> Color {
        let g = quotaColors(0)[0]
        if v <= 0 { return Color.primary.opacity(0.07) }
        if v <= cuts[0] { return g.opacity(0.28) }
        if v <= cuts[1] { return g.opacity(0.48) }
        if v <= cuts[2] { return g.opacity(0.72) }
        return g
    }
}

struct UsageTab: View {
    @ObservedObject var m: Model
    var body: some View {
        if let u = m.usage { content(u) }
        else if m.usageLoading {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在统计本机的 Claude Code 会话记录，第一次要几秒钟…").font(.system(size: 12)).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 40).card(16)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "chart.bar.xaxis").font(.system(size: 26)).foregroundColor(.secondary)
                Text(m.usageError ?? "还没有用量数据").font(.system(size: 12)).foregroundColor(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Button("重新统计") { m.refreshUsage(force: true) }.buttonStyle(GlassButtonStyle())
            }
            .frame(maxWidth: .infinity).padding(.vertical, 30).padding(.horizontal, 16).card(16)
        }
    }

    func content(_ u: Usage) -> some View {
        VStack(spacing: 16) {
            costCard(u)
            Hairline()
            heatCard(u)
            if !u.accounts.isEmpty { Hairline(); acctCard(u) }
            if !u.models.isEmpty { Hairline(); modelCard(u) }
            HStack(spacing: 6) {
                Text("统计本机 Claude Code 的会话记录 · 花费按 API 价估算 · 更新于 \(hhmm(u.updated))")
                    .font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if m.usageLoading { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 4)
        }
    }

    func costCard(_ u: Usage) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("成本估算").font(.system(size: 11, weight: .medium)).foregroundColor(.secondary)
                    Text(fmtMoney(u.d30.cost)).font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("近 30 天").font(.system(size: 10)).foregroundColor(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("今天").font(.system(size: 10.5)).foregroundColor(.secondary)
                    Text(fmtMoney(u.today.cost)).font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("\(fmtTokens(u.today.tokens)) tokens").font(.system(size: 10)).foregroundColor(.secondary)
                }
            }
            CostBars(u: u).frame(height: 54)
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
            HStack(alignment: .top, spacing: 8) {
                Stat(label: "今天", value: fmtTokens(u.today.tokens))
                Stat(label: "近 7 天", value: fmtTokens(u.d7.tokens))
                Stat(label: "近 30 天", value: fmtTokens(u.d30.tokens))
                Stat(label: "累计 Tokens", value: fmtTokens(u.all.tokens),
                     sub: u.since.flatMap { dayKey.date(from: $0) }.map { "自 " + dayLabel($0) })
            }
        }
        .padding(.horizontal, 4)
    }

    func heatCard(_ u: Usage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Text("Token 活动").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("少").font(.system(size: 9.5)).foregroundColor(.secondary)
                ForEach([0.07, 0.28, 0.48, 0.72, 1.0], id: \.self) { o in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(o < 0.1 ? Color.primary.opacity(o) : quotaColors(0)[0].opacity(o)).frame(width: 8, height: 8)
                }
                Text("多").font(.system(size: 9.5)).foregroundColor(.secondary)
            }
            Heatmap(u: u, weeks: 26)
        }
        .padding(.horizontal, 4)
    }

    func acctCard(_ u: Usage) -> some View {
        let top = max(u.accounts.map { $0.d7 }.max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 10) {
            SectionTitle(text: "各号近 7 天", trailing: "按换号记录算")
            ForEach(u.accounts) { a in
                let cur = m.current?.name == a.name
                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        Text(a.label).font(.system(size: 12, weight: cur ? .semibold : .regular)).lineLimit(1)
                        if cur { Circle().fill(quotaColors(m.current?.util)[0]).frame(width: 5, height: 5) }
                        Spacer()
                        Text(fmtTokens(a.d7)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                        Text(fmtMoney(a.cost7)).font(.system(size: 10.5)).foregroundColor(.secondary).monospacedDigit()
                            .frame(minWidth: 54, alignment: .trailing)
                    }
                    Meter(frac: a.d7 / top, colors: a.name.isEmpty ? [Color.gray.opacity(0.6), Color.gray.opacity(0.4)]
                                                                     : [Color.primary.opacity(0.55), Color.primary.opacity(0.35)],
                          height: 4, glow: false)
                }
            }
        }
        .padding(.horizontal, 4)
    }

    func modelCard(_ u: Usage) -> some View {
        let parts = u.parts30.count == 4 ? u.parts30 : [0, 0, 0, 0]
        let sum = max(parts.reduce(0, +), 1)
        let names = ["输入", "输出", "缓存写入", "缓存读"]
        let colors: [Color] = [Color(red: 0.36, green: 0.62, blue: 1.0), Color(red: 0.75, green: 0.48, blue: 1.0),
                               Color(red: 1.0, green: 0.62, blue: 0.30), Color(red: 0.24, green: 0.84, blue: 0.62)]
        return VStack(alignment: .leading, spacing: 10) {
            SectionTitle(text: "模型 · 近 30 天")
            ForEach(u.models) { md in
                HStack {
                    Text(modelName(md.model)).font(.system(size: 12))
                    Spacer()
                    Text(fmtTokens(md.tokens)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text(fmtMoney(md.cost)).font(.system(size: 10.5)).foregroundColor(.secondary).monospacedDigit()
                        .frame(minWidth: 54, alignment: .trailing)
                }
            }
            GeometryReader { g in
                HStack(spacing: 1.5) {
                    ForEach(0..<4, id: \.self) { i in
                        if parts[i] > 0 {
                            Rectangle().fill(colors[i]).frame(width: max(2, (g.size.width - 4.5) * CGFloat(parts[i] / sum)))
                        }
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 6)
            HStack(spacing: 10) {
                ForEach(0..<4, id: \.self) { i in
                    HStack(spacing: 4) {
                        Circle().fill(colors[i]).frame(width: 6, height: 6)
                        Text("\(names[i]) \(pct(parts[i] / sum))").font(.system(size: 9.5)).foregroundColor(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
    }

    func pct(_ f: Double) -> String { f >= 0.995 ? "100%" : (f < 0.01 && f > 0 ? "<1%" : "\(Int((f * 100).rounded()))%") }
}

// MARK: - 记录页

struct HistoryTab: View {
    @ObservedObject var m: Model
    @State private var showAll = false            // 默认只看最近 7 天
    // 展开了预热明细的日子（自检截图里展开昨天，好看到展开的样子）
    @State private var open: Set<String> = dumpMode ? [dayKey.string(from: Date().addingTimeInterval(-86400))] : []
    @State private var flipped: Set<String> = []  // 点过标题的日子：今天、昨天默认展开，更早的默认收起

    func expanded(_ d: Day) -> Bool {
        let recent = d.id >= dayKey.string(from: Date().addingTimeInterval(-86400))
        return recent != flipped.contains(d.id)
    }

    struct Day: Identifiable { let id: String; let title: String; var items: [HistItem] }
    enum Row: Identifiable {
        case item(HistItem)                        // 换号、续上、预热失败：一条一行
        case pings(String, [HistItem])             // 一天里成功的预热合成一行
        case sub(HistItem)                         // 展开后的单次预热
        var id: String {
            switch self {
            case .item(let e): return e.id.uuidString
            case .pings(let d, _): return "pings-" + d
            case .sub(let e): return "sub-" + e.id.uuidString
            }
        }
    }

    var cutoff: Double { Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 - 6 * 86400 }
    var recent: [HistItem] { m.history.filter { $0.t >= cutoff } }
    var shown: [HistItem] { showAll ? m.history : recent }

    var days: [Day] {
        let cal = Calendar.current
        var out: [Day] = []
        for e in shown {
            let d = Date(timeIntervalSince1970: e.t)
            let key = dayKey.string(from: d)
            let title = cal.isDateInToday(d) ? "今天" : (cal.isDateInYesterday(d) ? "昨天" : dayLabel(d))
            if out.last?.id == key { out[out.count - 1].items.append(e) } else { out.append(Day(id: key, title: title, items: [e])) }
        }
        return out
    }

    func rows(_ d: Day) -> [Row] {
        let pings = d.items.filter { $0.kind == "ping" && $0.ok }
        var out: [Row] = [], placed = false
        for e in d.items {
            if e.kind == "ping" && e.ok && pings.count > 1 {
                if placed { continue }
                placed = true
                out.append(.pings(d.id, pings))
                if open.contains(d.id) { out += pings.map { Row.sub($0) } }
            } else {
                out.append(.item(e))
            }
        }
        return out
    }

    var body: some View {
        if m.history.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 26)).foregroundColor(.secondary)
                Text(m.usageLoading ? "正在读取记录…" : "还没有记录。换号、预热、续上任务以后会出现在这里。")
                    .font(.system(size: 12)).foregroundColor(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 34).padding(.horizontal, 16).card(16)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                summary
                if shown.isEmpty {
                    Text("最近 7 天没有换号、预热或续上的记录").font(.system(size: 12)).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                VStack(spacing: 0) {
                    ForEach(days) { d in
                        let rs = rows(d)
                        let ex = expanded(d)
                        dayHeader(d, ex)
                        if ex {
                            VStack(spacing: 0) {
                                ForEach(Array(rs.enumerated()), id: \.element.id) { i, r in
                                    rowView(r, d.id)
                                    if needsLine(rs, i) { Hairline().padding(.leading, 32) }
                                }
                            }
                            .padding(.bottom, 8)
                        }
                        if d.id != days.last?.id { Hairline() }
                    }
                }
                if m.history.count > recent.count {
                    Button(showAll ? "只看最近 7 天" : "显示更早的记录") { withAnimation(.easeInOut(duration: 0.18)) { showAll.toggle() } }
                        .buttonStyle(GlassButtonStyle())
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    /// 日子的标题行：点一下展开或收起；右边是这天的汇总
    func dayHeader(_ d: Day, _ ex: Bool) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { if flipped.contains(d.id) { flipped.remove(d.id) } else { flipped.insert(d.id) } }
        } label: {
            HStack(spacing: 6) {
                Text(d.title).font(.system(size: 12, weight: .semibold)).foregroundColor(ex ? .primary : .secondary)
                Spacer()
                Text(daySummary(d.items)).font(.system(size: 10.5)).foregroundColor(.secondary).monospacedDigit()
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundColor(.secondary)
                    .rotationEffect(.degrees(ex ? 90 : 0))
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func daySummary(_ items: [HistItem]) -> String {
        let sw = items.filter { $0.kind == "switch" }.count
        let pg = items.filter { $0.kind == "ping" && $0.ok }.count
        let rs = items.filter { $0.kind == "resume" }.count
        let bad = items.filter { $0.kind == "ping" && !$0.ok }.count
        return [sw > 0 ? "换号 \(sw)" : nil, pg > 0 ? "预热 \(pg)" : nil, rs > 0 ? "续上 \(rs)" : nil, bad > 0 ? "失败 \(bad)" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// 最近 7 天：换了几次号、预热了几次、续上了几个任务
    var summary: some View {
        let r = recent
        return HStack(alignment: .top, spacing: 8) {
            Stat(label: "近 7 天换号", value: "\(r.filter { $0.kind == "switch" }.count) 次")
            Stat(label: "预热", value: "\(r.filter { $0.kind == "ping" && $0.ok }.count) 次")
            Stat(label: "续上任务", value: "\(r.filter { $0.kind == "resume" && $0.ok }.count) 次")
        }
    }

    func style(_ e: HistItem) -> (String, Color) {
        switch (e.kind, e.ok) {
        case ("switch", _): return ("arrow.left.arrow.right", Color(red: 0.36, green: 0.58, blue: 1.0))
        case ("ping", true): return ("play.fill", Color(red: 0.19, green: 0.78, blue: 0.42))
        case ("resume", true): return ("arrow.uturn.forward", Color(red: 0.70, green: 0.46, blue: 1.0))
        default: return ("exclamationmark", .orange)
        }
    }

    static let hm: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    func time(_ t: Double) -> some View {
        Text(Self.hm.string(from: Date(timeIntervalSince1970: t))).font(.system(size: 11, design: .rounded)).monospacedDigit().foregroundColor(.secondary)
    }

    func icon(_ name: String, _ c: Color) -> some View {
        Image(systemName: name).font(.system(size: 8, weight: .bold)).foregroundColor(.white)
            .frame(width: 20, height: 20).background(Circle().fill(c.gradient))
    }

    @ViewBuilder func rowView(_ r: Row, _ day: String) -> some View {
        switch r {
        case .item(let e):
            let s = style(e)
            HStack(spacing: 8) {
                icon(s.0, s.1)
                Text(e.text).font(.system(size: 12, weight: .medium)).lineLimit(1).layoutPriority(1)
                Text(e.detail).font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1)
                Spacer(minLength: 6)
                time(e.t)
            }
            .padding(.vertical, 5)
            .help(e.detail)
        case .pings(let d, let ps):
            let isOpen = open.contains(d)
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { if isOpen { open.remove(d) } else { open.insert(d) } }
            } label: {
                HStack(spacing: 8) {
                    icon("play.fill", Color(red: 0.19, green: 0.78, blue: 0.42))
                    Text("预热 \(ps.count) 次").font(.system(size: 12, weight: .medium)).layoutPriority(1)
                    Text(byName(ps)).font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isOpen ? "收起" : "看每次预热的时间")
        case .sub(let e):
            HStack(spacing: 8) {
                Text(e.name.isEmpty ? e.text : e.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Text(e.detail).font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 6)
                time(e.t)
            }
            .padding(.leading, 30).padding(.vertical, 3)
        }
    }

    /// 行间细线：展开的单次预热之间、之前不画
    func needsLine(_ rs: [Row], _ i: Int) -> Bool {
        guard i < rs.count - 1 else { return false }
        if case .sub = rs[i + 1] { return false }
        return true
    }

    /// 「A 3 次 · B 2 次」
    func byName(_ ps: [HistItem]) -> String {
        var order: [String] = [], n: [String: Int] = [:]
        for p in ps.reversed() {
            let k = p.name.isEmpty ? "?" : p.name
            if n[k] == nil { order.append(k) }
            n[k, default: 0] += 1
        }
        return order.map { "\($0) \(n[$0]!) 次" }.joined(separator: " · ")
    }
}

// MARK: - 主面板

struct MainView: View {
    @ObservedObject var m: Model
    var modeName: String { ["off": "只显示", "notify": "快用完提醒", "idle": "自动换号"][m.mode] ?? "快用完提醒" }

    var body: some View {
        VStack(spacing: 12) {
            header
            if !m.configured && m.loaded { welcome }
            else {
                TabBar(selection: $m.tab)
                status
                CappedScroll(maxHeight: contentMaxHeight()) { tabContent }
            }
        }
        .padding(16)
        .frame(width: panelWidth)
        .onChange(of: m.tab) { t in if t != "accounts" { m.refreshUsage() } }
    }

    @ViewBuilder var tabContent: some View {
        switch m.tab {
        case "usage": UsageTab(m: m)
        case "history": HistoryTab(m: m)
        default: AccountsTab(m: m)
        }
    }

    var header: some View {
        HStack(spacing: 10) {
            Logo(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Cduo").font(.system(size: 15, weight: .bold))
                Text(m.configured ? "\(modeName) · \(m.allText)错峰使用" : "多个 Claude 号，额度不浪费")
                    .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            IconButton(icon: "arrow.clockwise", help: m.tab == "accounts" ? "刷新额度" : "刷新额度和用量") {
                m.refresh(network: true)
                if m.tab != "accounts" { m.refreshUsage(force: true) }
            }
            .rotationEffect(.degrees(m.refreshing ? 180 : 0))
            .animation(.easeInOut(duration: 0.5), value: m.refreshing)
            IconButton(icon: "gearshape", help: "设置") { withAnimation(.easeInOut(duration: 0.18)) { m.showSettings = true } }
        }
    }

    @ViewBuilder var status: some View {
        if let to = m.switchingTo {
            Banner(icon: "arrow.triangle.2.circlepath", text: m.switchText(to), color: .accentColor,
                   actionTitle: m.switchPhase == "waiting" ? "立即切换" : nil, action: { m.switchNow() })
        } else if let t = m.resuming {
            Banner(icon: "play.circle.fill", text: "正在续上被额度打断的任务「\(t.isEmpty ? "会话" : t)」…", color: .accentColor)
        } else if let since = m.netDownSince {
            Banner(icon: "wifi.exclamationmark",
                   text: "代理/网络连不上（\(hhmm(since)) 起），额度是之前读到的。自动计时先暂停，恢复后自动继续。",
                   color: .orange, actionTitle: "重试", action: { m.refresh(network: true) })
        } else if !m.deadLogins.isEmpty {
            Banner(icon: "person.crop.circle.badge.exclamationmark",
                   text: "\(m.deadLogins.map { $0.display }.joined(separator: "、")) 的登录失效了，读不到额度。重新登录一次就好，每个号大约一分钟。",
                   color: .orange, actionTitle: "重新登录", action: { openLogin(m.deadLogins.map { $0.name }) })
        } else if let w = m.waitUntil {
            Banner(icon: "hourglass",
                   text: "\(m.allText)都用完了。" + (w > 0 ? "\(hhmm(w)) 有号刷新后自动换过去" : "等额度刷新后自动换过去")
                       + (m.waitCount > 0 && m.autoResume ? "，并续上 \(m.waitCount) 个被打断的任务" : ""),
                   color: .red)
        } else if !m.interrupted.isEmpty && m.mode != "idle" && m.recAction == "switch" {
            Banner(icon: "exclamationmark.circle.fill",
                   text: "任务「\(m.interrupted[0])」被额度打断了。切到 \(m.display(m.recTarget)) 后" + (m.autoResume ? "会自动续上" : "发一句「继续」即可"),
                   color: .orange)
        } else if m.recAction == "need_login" {
            Banner(icon: "person.crop.circle.badge.exclamationmark", text: m.recReason, color: .orange)
        } else if m.recAction == "switch" && m.recUrgent {
            Banner(icon: "lightbulb.fill", text: "建议切到 \(m.display(m.recTarget))：\(m.recReason)", color: .orange)
        } else if let e = m.etaSoon {
            Banner(icon: "speedometer",
                   text: "按现在的速度，\(m.current?.display ?? "当前号")约 \(hhmm(e)) 用完（\(hhmm(m.current?.resetsAt)) 才刷新）。"
                       + "到时可以换个号，或者先 /compact 一下长对话。", color: .orange)
        } else if !m.soonLogins.isEmpty, let x = m.soonLogins.compactMap({ $0.loginExpiresAt }).min() {
            Banner(icon: "key", text: "\(m.soonLogins.map { $0.display }.joined(separator: "、")) 的登录 \(whenText(x)) 到期，到期后就读不到额度。",
                   color: .orange, actionTitle: "提前登录", action: { openLogin(m.soonLogins.map { $0.name }) })
        } else if m.recAction == "wait" {
            Banner(icon: "hourglass", text: m.recReason, color: .red)
        } else if m.autoResume && !m.axTrusted && !m.hideAXBanner {
            Banner(icon: "hand.raised.fill",
                   text: "「自动续上」需要「辅助功能」授权。Cduo 重装后旧授权会失效，只关掉再打开不管用：到「辅助功能」里选中 Cduo 点「−」删掉，再点「去授权」加回来。",
                   color: .gray, actionTitle: "去授权",
                   action: { requestAccessibility(); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { m.axTrusted = AXIsProcessTrusted() } },
                   onClose: { m.hideAXBanner = true })
        } else if m.recAction == "switch" && m.tab == "accounts" {
            // 「另一个号快到期，可以先用它」：只是提示，不抢眼，也只在账号页显示
            Banner(icon: "lightbulb", text: "可以先用 \(m.display(m.recTarget))：\(m.recReason)", color: .gray)
        } else if !m.prewarm && m.tab == "accounts" {
            Banner(icon: "pause.circle", text: "自动提前计时已关闭，\(m.allText)的刷新时间不会自动错开", color: .gray)
        }
    }

    var welcome: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.2.circle").font(.system(size: 40)).foregroundColor(.accentColor)
            Text("还没有添加账号").font(.system(size: 14, weight: .semibold))
            Text("设置向导会带你登录你的号（两个或更多），每个号大约两三分钟。过程中 Claude 会重启几次。")
                .font(.system(size: 12)).foregroundColor(.secondary).multilineTextAlignment(.center)
            Button { openInTerminal("setup") } label: { Text("开始设置").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(.vertical, 10)
    }
}

// MARK: - 设置面板

struct SettingsView: View {
    @ObservedObject var m: Model
    @State private var names: [String: String] = [:]
    @State private var removing: String? = nil     // 正在确认要移除的号
    @State private var purge = false               // 移除时是否同时清除本机的登录和备份

    /// removing / purge 只给自检截图用（直接画出「移除确认」打开的样子）
    init(m: Model, removing: String? = nil, purge: Bool = false) {
        self.m = m
        _removing = State(initialValue: removing)
        _purge = State(initialValue: purge)
    }

    func binding<T>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> { Binding(get: get, set: set) }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("设置").font(.system(size: 14, weight: .bold))
                HStack {
                    Button { withAnimation(.easeInOut(duration: 0.18)) { m.showSettings = false } } label: {
                        Label("返回", systemImage: "chevron.left")
                    }.buttonStyle(GlassButtonStyle())
                    Spacer()
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
            ScrollView {
                VStack(spacing: 16) {
                    group("切换") {
                        Picker("", selection: binding({ m.mode }, { m.mode = $0; m.set("auto_switch", $0) })) {
                            // 分段控件每段一样宽（按最长那段算），名字太长会把整页撑出面板，所以要短
                            Text("只显示").tag("off"); Text("快用完提醒").tag("notify"); Text("自动换号").tag("idle")
                        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                        Text(["off": "只显示额度，不发任何通知。",
                              "notify": "快用完、或按现在的速度会在刷新前用完时提醒你，通知上直接点「切换」。其他时候不打扰。",
                              "idle": "用完才换号，一点不浪费。\(m.allText)都用完时，等先刷新的那个。"][m.mode] ?? "")
                            .font(.system(size: 11)).foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if m.mode == "notify" {
                            row("提醒我先用快到期的额度", note: "另一个号快刷新、额度还剩很多时，发一条不响铃的提醒。默认只在面板里显示") {
                                toggle({ m.notifyExpiring }, { m.notifyExpiring = $0; m.set("notify_expiring", $0 ? "on" : "off") })
                            }
                        }
                        if m.mode != "idle" {
                            row("用到多少算「快用完」") {
                                Picker("", selection: binding({ Int(m.threshold) }, { m.threshold = Double($0); m.set("switch_threshold", "\($0)") })) {
                                    Text("80%").tag(80); Text("90%").tag(90); Text("95%").tag(95)
                                }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
                            }
                        }
                        if m.mode == "notify" {
                            row("额度用完时自动换号", note: "真用完、任务停下时直接换到还有额度的号，不用等你点「切换」") {
                                toggle({ m.autoOnLimit }, { m.autoOnLimit = $0; m.set("auto_switch_on_limit", $0 ? "on" : "off") })
                            }
                        }
                        if m.mode != "off" {
                            row("没人用时提前换号", note: "当前号剩不到 45%、你离开电脑 5 分钟以上、Claude 也没在跑时，换到额度多的号，干活时少被打断") {
                                toggle({ m.quietSwitch }, { m.quietSwitch = $0; m.set("quiet_switch", $0 ? "on" : "off") })
                            }
                        }
                        row("自动续上被打断的任务", note: "任务因为额度用完、或者换号时还在跑被打断，换号后替你发一句「继续」") {
                            toggle({ m.autoResume }, { m.autoResume = $0; m.set("auto_resume", $0 ? "on" : "off") })
                        }
                        if m.autoResume && !m.axTrusted {
                            HStack(spacing: 8) {
                                Image(systemName: "hand.raised.fill").foregroundColor(.orange).font(.system(size: 12))
                                Text("需要「辅助功能」权限才能替你按发送").font(.system(size: 11)).foregroundColor(.secondary)
                                Spacer(minLength: 4)
                                Button("去授权") { requestAccessibility(); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { m.axTrusted = AXIsProcessTrusted() } }
                                    .buttonStyle(GlassButtonStyle())
                            }
                        }
                        row("切换前先确认") { toggle({ m.confirm }, { m.confirm = $0; m.set("confirm_switch", $0 ? "on" : "off") }) }
                    }
                    group("自动提前计时") {
                        row("开启", note: "\(m.allText)依次错开 \(m.gapText) 刷新额度") {
                            toggle({ m.prewarm }, { m.prewarm = $0; m.set("prewarm_enabled", $0 ? "on" : "off") })
                        }
                        if m.prewarm {
                            row("一般几点开始用") { timePicker(m.workStart, Array(5...13)) { v in m.workStart = v; m.set("work_hours", "\(v)-\(m.workEnd)") } }
                            row("一般几点收工") { timePicker(m.workEnd, [21, 22, 23, 0, 1, 2, 3, 4]) { v in m.workEnd = v; m.set("work_hours", "\(m.workStart)-\(v)") } }
                            Text("开始用之前约 4 小时，第一个号就开始计时；开工 1 小时后就会刷新一次额度。")
                                .font(.system(size: 11)).foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    group("组织") {
                        row("始终使用 \(m.orgName)", note: m.pinOrg && !m.pinReady ? "下次在该组织里用 Claude 时生效" : "换号后自动进入这个组织") {
                            toggle({ m.pinOrg }, { m.pinOrg = $0; m.set("pin_org", $0 ? "on" : "off") })
                        }
                    }
                    group("账号") {
                        ForEach(m.accts) { a in
                            HStack(spacing: 8) {
                                TextField(a.name, text: binding({ names[a.name] ?? a.display }, { names[a.name] = $0 }))
                                    .textFieldStyle(.roundedBorder).frame(width: 110)
                                    .onSubmit { if let n = names[a.name], !n.isEmpty { runCduo(["rename", a.name, n]) { _, _ in m.refresh(network: false) } } }
                                Text(a.email).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Button { runCduo(["ping", a.name]) { _, _ in m.refresh(network: false) } } label: { Image(systemName: "play.circle") }
                                    .buttonStyle(.borderless).help("让这个号立刻开始计时")
                                Menu {
                                    Toggle("参与自动预热", isOn: binding({ a.prewarm }, { v in
                                        runCduo(["prewarm", a.name, v ? "on" : "off"]) { _, _ in m.refresh(network: false) }
                                    }))
                                    Button("重新登录…") { openInTerminal("login \(a.name)") }
                                    Divider()
                                    Button(a.current ? "移除…（先切到别的号）" : "移除…") { purge = false; removing = a.name }
                                        .disabled(a.current)
                                } label: { Image(systemName: "ellipsis.circle") }
                                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                    .help("预热、重新登录、移除")
                            }
                            if removing == a.name {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("移除「\(a.display)」？").font(.system(size: 12, weight: .semibold))
                                    Toggle(isOn: $purge) {      // 标题用可换行的 Text：AppKit 勾选框的文字默认不换行，会把整页撑宽
                                        Text("同时清除它在本机的登录和备份（借来的号用完建议勾上）")
                                            .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                                    }
                                    .toggleStyle(.checkbox)
                                    Text(purge ? "会删除它的命令行登录（含钥匙串）、桌面版登录快照和含它登录的旧备份。"
                                               : "保留它的登录，以后加回来不用重新授权。")
                                        .font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                                    HStack {
                                        Spacer()
                                        Button("取消") { removing = nil }.buttonStyle(GlassButtonStyle())
                                        Button("移除") {
                                            runCduo(["remove", a.name] + (purge ? ["--purge"] : [])) { _, _ in
                                                removing = nil; m.refresh(network: false)
                                            }
                                        }.buttonStyle(GlassButtonStyle(tint: .red))
                                    }
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red.opacity(0.08)))
                            }
                        }
                        Button { openInTerminal("setup --add") } label: { Label("添加账号", systemImage: "plus.circle") }
                            .buttonStyle(.borderless).frame(maxWidth: .infinity, alignment: .leading)
                            .help("在「终端」里登录一个新号，加进来一起错峰")
                        Text("改完名字按回车保存；▶︎ 让这个号立刻开始计时；⋯ 里可以暂停预热、重新登录、移除。")
                            .font(.system(size: 11)).foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    group("外观") {
                        row("面板颜色", note: "跟随系统时随 macOS 切换浅色、深色") {
                            Picker("", selection: binding({ m.theme }, { m.theme = $0 })) {
                                Text("深色").tag("dark"); Text("跟随系统").tag("system")
                            }.pickerStyle(.segmented).labelsHidden().frame(width: 170, alignment: .trailing)
                        }
                        row("玻璃", note: "透明能看清背后的桌面；磨砂带模糊；实一些字最清楚") {
                            Picker("", selection: binding({ m.glass }, { m.glass = $0 })) {
                                Text("透明").tag("clear"); Text("磨砂").tag("frosted"); Text("实一些").tag("solid")
                            }.pickerStyle(.segmented).labelsHidden().frame(width: 170, alignment: .trailing)
                        }
                    }
                    group("通用") {
                        row("开机自动启动") {
                            toggle({ m.loginItem }, { v in m.loginItem = v; runCduo(["agents", v ? "login-on" : "login-off"]) { _, _ in m.refresh(network: false) } })
                        }
                        HStack(spacing: 8) {
                            tool("同步会话", "arrow.triangle.2.circlepath") { runCduo(["sync"]) }
                            tool("自检", "stethoscope") { openInTerminal("doctor") }
                            tool("设置向导", "wand.and.stars") { openInTerminal("setup") }
                            tool("日志", "doc.text") { NSWorkspace.shared.open(URL(fileURLWithPath: cduoDir + "/logs/cduo.log")) }
                        }
                    }
                    HStack {
                        Text("Cduo \(m.version)").font(.system(size: 11)).foregroundColor(.secondary)
                        Spacer()
                        Button("退出 Cduo") { try? FileManager.default.removeItem(atPath: cduoDir + "/.menubar_alive"); exit(0) }
                            .buttonStyle(GlassButtonStyle())
                    }
                }
                .padding(16)
            }
            .frame(maxHeight: dumpMode ? .infinity : min(560, contentMaxHeight() + 60))
        }
        .frame(width: panelWidth)
    }

    func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 8) {
            SectionTitle(text: title)
            VStack(spacing: 10) { content() }
                .padding(12)
                .card(14)
        }
    }

    func row<C: View>(_ title: String, note: String? = nil, @ViewBuilder _ control: () -> C) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12))
                if let n = note { Text(n).font(.system(size: 10)).foregroundColor(.secondary) }
            }
            Spacer(minLength: 4)
            control()
        }
    }

    func toggle(_ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle("", isOn: binding(get, set)).toggleStyle(.switch).labelsHidden().controlSize(.small)
    }

    func timePicker(_ value: String, _ hours: [Int], _ set: @escaping (String) -> Void) -> some View {
        Picker("", selection: binding({ value }, set)) {
            ForEach(hours, id: \.self) { h in Text(String(format: "%02d:00", h)).tag(String(format: "%02d:00", h)) }
        }.labelsHidden().frame(width: 86)
    }

    func tool(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 14))
                Text(title).font(.system(size: 10))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            .contentShape(Rectangle())
            .card(11)
        }.buttonStyle(.plain)
    }
}

struct RootView: View {
    @ObservedObject var m: Model
    var body: some View {
        Group {
            if m.showSettings { SettingsView(m: m).transition(.move(edge: .trailing).combined(with: .opacity)) }
            else { MainView(m: m).transition(.move(edge: .leading).combined(with: .opacity)) }
        }
        .background(PanelGlow(m: m))
    }
}

// MARK: - 菜单栏图标：每个号一个圆环（最多 5 个），弧长=已用额度，正在用的号中间有实心点

/// 号太多时菜单栏放不下：最多画 5 个圆环，正在用的号一定在里面
func iconAccounts(_ accts: [Acct], max n: Int = 5) -> [Acct] {
    if accts.isEmpty { return [Acct(), Acct()] }
    guard accts.count > n else { return accts }
    var list = Array(accts.prefix(n))
    if let cur = accts.first(where: { $0.current }), !list.contains(where: { $0.current }) { list[n - 1] = cur }
    return list
}

/// 自检用：把菜单栏图标放大画到白底上存成 PNG
func dumpStatusIcon(_ accts: [Acct], _ path: String) {
    let icon = statusIcon(accts)
    let k: CGFloat = 4
    let img = NSImage(size: NSSize(width: icon.size.width * k + 16, height: icon.size.height * k + 16), flipped: false) { r in
        NSColor.white.setFill(); r.fill()
        icon.draw(in: NSRect(x: 8, y: 8, width: icon.size.width * k, height: icon.size.height * k))
        return true
    }
    guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: path))
}

func statusIcon(_ accts: [Acct]) -> NSImage {
    let list = iconAccounts(accts)
    let w: CGFloat = 17 + CGFloat(max(list.count - 1, 0)) * 14
    let img = NSImage(size: NSSize(width: w, height: 18), flipped: false) { _ in
        for (i, a) in list.enumerated() {
            let c = NSPoint(x: 8.5 + CGFloat(i) * 14, y: 9)
            let r: CGFloat = 6.2
            let track = NSBezierPath()
            track.appendArc(withCenter: c, radius: r, startAngle: 0, endAngle: 360)
            track.lineWidth = 1.6
            NSColor.black.withAlphaComponent(0.32).setStroke(); track.stroke()
            let frac = CGFloat(min(max((a.util ?? 0) / 100, 0), 1))
            if frac > 0.005 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: c, radius: r, startAngle: 90, endAngle: 90 - 360 * frac, clockwise: true)
                arc.lineWidth = 2.2; arc.lineCapStyle = .round
                NSColor.black.setStroke(); arc.stroke()
            }
            if a.current {
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: c.x - 2.2, y: c.y - 2.2, width: 4.4, height: 4.4)).fill()
            }
        }
        return true
    }
    img.isTemplate = true
    return img
}

// MARK: - 预览渲染（自检用）

/// 自检：有控件超出面板左右边界就报出来。真实面板里这样的内容会被裁掉，整页往一边歪
func reportOverflow(_ root: NSView, name: String) {
    let w = root.bounds.width
    func walk(_ v: NSView) {
        for s in v.subviews where !s.isHidden {
            let r = s.convert(s.bounds, to: root)
            if r.width > 0 && (r.minX < -0.5 || r.maxX > w + 0.5) {
                print("LAYOUT OVERFLOW in \(name): \(type(of: s)) x=\(Int(r.minX))…\(Int(r.maxX))，面板宽 \(Int(w))")
            }
            walk(s)
        }
    }
    walk(root)
}

/// 自检截图的底：近似玻璃后面的桌面（深色时偏蓝紫、下方有一团光），真实面板里是系统的液态玻璃
struct PreviewBackdrop: View {
    let dark: Bool
    var body: some View {
        ZStack {
            LinearGradient(colors: dark ? [Color(red: 0.09, green: 0.09, blue: 0.13), Color(red: 0.12, green: 0.11, blue: 0.20)]
                                        : [Color(white: 0.94), Color(red: 0.88, green: 0.89, blue: 0.96)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Color(red: 0.45, green: 0.38, blue: 0.98).opacity(dark ? 0.32 : 0.18), .clear],
                           center: UnitPoint(x: 0.1, y: 0.95), startRadius: 0, endRadius: 380)
            RadialGradient(colors: [Color(red: 0.30, green: 0.70, blue: 0.95).opacity(dark ? 0.16 : 0.10), .clear],
                           center: UnitPoint(x: 1.0, y: 0.6), startRadius: 0, endRadius: 280)
        }
    }
}

func renderPNG<V: View>(_ view: V, _ path: String, dark: Bool) {
    let ap = NSAppearance(named: dark ? .darkAqua : .aqua)!
    // 和真实面板一样：NSHostingController 放进固定宽度、真正显示出来的面板（摆在屏幕外，看不见）。
    // 只用 NSHostingView 量「自然大小」时，分段控件之类的排版和真实面板不一样，内容超宽也看不出来
    // 底色近似真实面板：深色是压暗的玻璃，浅色是浅灰（离屏渲染画不出玻璃本身）
    let hc = NSHostingController(rootView: AnyView(view
        .background(PreviewBackdrop(dark: dark))
        .environment(\.colorScheme, dark ? .dark : .light)))
    let win = NSPanel(contentRect: NSRect(x: -30000, y: -30000, width: panelWidth, height: 600),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    win.appearance = ap
    win.backgroundColor = dark ? NSColor(red: 0.075, green: 0.078, blue: 0.095, alpha: 1) : NSColor(white: 0.93, alpha: 1)
    win.contentView = hc.view
    let host = hc.view
    // 量两遍：可滚动区域要先排一次版、量出内容多高，第二遍才是最终高度
    for _ in 0..<2 {
        win.setFrame(NSRect(x: -30000, y: -30000, width: panelWidth, height: max(hc.view.fittingSize.height, 100)), display: false)
        win.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    }
    defer { win.orderOut(nil) }
    reportOverflow(host, name: (path as NSString).lastPathComponent)
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
    host.cacheDisplay(in: host.bounds, to: rep)
    // cacheDisplay 不画窗口背景，手动铺底色
    let out = NSImage(size: host.bounds.size)
    out.lockFocus()
    win.backgroundColor.setFill(); NSRect(origin: .zero, size: host.bounds.size).fill()
    rep.draw(in: NSRect(origin: .zero, size: host.bounds.size))
    out.unlockFocus()
    if let tiff = out.tiffRepresentation, let b = NSBitmapImageRep(data: tiff) {
        try? b.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

// MARK: - 弹出面板：菜单栏下方留出间距的浮动窗口（不带箭头，类似控制中心）

let panelGap: CGFloat = 10        // 面板顶部离菜单栏的距离
let panelRadius: CGFloat = 22

final class FloatingPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }
    override var canBecomeKey: Bool { true }     // 设置页里的输入框要能打字
}

final class PanelController: NSObject, NSWindowDelegate {
    let panel = FloatingPanel()
    let hosting: NSHostingController<RootView>
    weak var anchor: NSStatusBarButton?
    var monitors: [Any] = []
    var sizeObs: NSKeyValueObservation?
    var isShown: Bool { panel.isVisible }
    var glass: NSView?                    // macOS 26 起的液态玻璃底（NSGlassEffectView）
    var effect: NSVisualEffectView?       // 更早的系统用毛玻璃
    var theme = ""

    init(model: Model) {
        hosting = NSHostingController(rootView: RootView(m: model))
        super.init()
        if #available(macOS 13.0, *) { hosting.sizingOptions = [.preferredContentSize] }
        let host = hosting.view
        host.translatesAutoresizingMaskIntoConstraints = false
        var box: NSView? = nil
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let g = NSGlassEffectView()
            g.cornerRadius = panelRadius
            g.style = .regular
            g.contentView = host
            glass = g
            box = g
        }
#endif
        if box == nil {
            let bg = NSVisualEffectView()
            bg.material = .popover
            bg.blendingMode = .behindWindow
            bg.state = .active
            bg.wantsLayer = true
            bg.layer?.cornerRadius = panelRadius
            bg.layer?.cornerCurve = .continuous
            bg.layer?.masksToBounds = true
            bg.layer?.borderWidth = 0.5
            bg.layer?.borderColor = NSColor.separatorColor.cgColor
            bg.addSubview(host)
            effect = bg
            box = bg
        }
        let container = box!
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        panel.contentView = container
        panel.delegate = self
        applyTheme(model.theme, glass: model.glass)
        // 主页 ↔ 设置页高度不同：内容变了就跟着改大小，顶部位置不动
        sizeObs = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { if self?.isShown == true { self?.layout(animate: true) } }
        }
    }

    /// dark：始终深色；system：跟随系统。
    /// 玻璃 clear：系统的透明玻璃，几乎不模糊，只在边缘折射、反光，压一层淡淡的暗色保证字看得清；
    /// frosted：磨砂玻璃，压一点点；solid：磨砂再压暗很多（浅色时压白），字最清楚
    func applyTheme(_ t: String, glass mode: String) {
        guard t + mode != theme else { return }
        theme = t + mode
        let dark = t != "system"
        panel.appearance = dark ? NSAppearance(named: .darkAqua) : nil
#if compiler(>=6.2)
        if #available(macOS 26.0, *), let g = glass as? NSGlassEffectView {
            g.style = mode == "clear" ? .clear : .regular
            let dim: CGFloat = ["clear": 0.30, "frosted": 0.12, "solid": 0.55][mode] ?? 0.30
            if dark {
                g.tintColor = NSColor(red: 0.03, green: 0.03, blue: 0.06, alpha: dim)
            } else {
                g.tintColor = mode == "frosted" ? nil : NSColor.white.withAlphaComponent(mode == "clear" ? 0.30 : 0.50)
            }
        }
#endif
        effect?.material = dark && mode == "solid" ? .hudWindow : .popover
    }

    func contentSize() -> NSSize {
        let s = hosting.preferredContentSize
        return s.width > 10 && s.height > 10 ? s : hosting.view.fittingSize
    }

    func targetFrame() -> NSRect? {
        guard let b = anchor, let w = b.window else { return nil }
        let r = w.convertToScreen(b.convert(b.bounds, to: nil))
        let size = contentSize()
        let vis = (w.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let top = min(r.minY, vis.maxY) - panelGap
        var x = r.midX - size.width / 2
        x = max(vis.minX + 8, min(x, vis.maxX - size.width - 8))
        return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }

    func layout(animate: Bool) {
        guard let f = targetFrame() else { return }
        panel.setFrame(f, display: true, animate: animate && panel.frame.height > 0)
        panel.invalidateShadow()
    }

    func show(from button: NSStatusBarButton) {
        anchor = button
        hosting.view.layoutSubtreeIfNeeded()
        guard let f = targetFrame() else { return }
        panel.setFrame(f.offsetBy(dx: 0, dy: 6), display: false)
        panel.alphaValue = 0
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(f, display: true)
        }
        panel.invalidateShadow()
        // 点面板外面、按 Esc 就收起
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.close() } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            if e.keyCode == 53 { self?.close(); return nil }
            return e
        } as Any)
    }

    func close() {
        guard isShown else { return }
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.panel.orderOut(nil)
            self?.panel.alphaValue = 1
        })
    }

    func windowDidResignKey(_ notification: Notification) { close() }
}

// MARK: - App

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var item: NSStatusItem!
    let model = Model()
    var panel: PanelController!
    var timer: Timer?, queueTimer: Timer?
    var notifAuthorized = false
    var bag: Any?
    var resumeBusy = false
    var askedAX = false
    var ticks = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        if dumpMode { dumpPreviews(); return }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = statusIcon([])
        item.button?.imagePosition = .imageLeft
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        panel = PanelController(model: model)
        // 让命令行也能打开面板（自检 / 截图用）
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.cduo.togglePanel"), object: nil, queue: .main) { [weak self] _ in
            self?.togglePopover()
        }
        model.onSwitchError = { [weak self] msg in self?.post(title: "切换没有完成", body: msg, kind: "info", target: nil) }
        bag = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.updateButton()
                self.panel.applyTheme(self.model.theme, glass: self.model.glass)
            }
        }
        setupNotifications()
        heartbeat()
        model.refresh(network: true)
        model.refreshUsage(force: true)
        // 刚唤醒时网络和代理要过一会儿才恢复：30 秒后跑一轮（查额度、该预热的预热），别等后台的 5 分钟
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                runCduo(["tick"]) { [weak self] _, _ in self?.model.refresh(network: false) }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.heartbeat(); self.ticks += 1
            if self.ticks % 10 == 0 { self.model.refreshUsage(force: true) }   // 用量每 5 分钟增量统计一次
            // 快用完 / 等刷新 / 有任务被打断时每分钟真查一次额度，平时交给后台每 5 分钟
            let due = self.model.waitUntil.map { $0 > 0 && $0 <= Date().timeIntervalSince1970 } ?? false
            if (self.model.hot && self.ticks % 2 == 0) || due {
                runCduo(["tick"]) { [weak self] _, _ in self?.model.refresh(network: false) }
            } else {
                self.model.refresh(network: false)
            }
        }
        queueTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.drainQueue(); self?.checkResume()
        }
    }

    @objc func togglePopover() {
        if panel.isShown { panel.close(); return }
        model.showSettings = false; model.confirmFor = nil
        model.refresh(network: false)
        model.refreshUsage()
        panel.show(from: item.button!)
    }

    func updateButton() {
        guard let b = item?.button else { return }
        b.image = statusIcon(model.accts)
        var t: String
        if let to = model.switchingTo {
            t = model.switchPhase == "waiting" ? " 等回复结束…" : " 切换到 \(model.display(to))…"
        } else if !model.configured {
            t = " Cduo"
        } else {
            t = " " + (model.current?.util.map { String(format: "%.0f%%", $0) } ?? "—")
            if let e = model.etaSoon { t += " · \(hhmm(e))" }     // 预计 1 小时内用完：标题上直接显示时间
        }
        let attr = NSMutableAttributedString(string: t, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
        if model.actionable && model.switchingTo == nil {     // 只在需要你动手时亮橙点
            attr.append(NSAttributedString(string: " ●", attributes: [.foregroundColor: NSColor.systemOrange, .font: NSFont.systemFont(ofSize: 8)]))
        }
        b.attributedTitle = attr
    }

    // 通知
    func setupNotifications() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let sw = UNNotificationAction(identifier: "SWITCH", title: "切换", options: [])
        let later = UNNotificationAction(identifier: "LATER", title: "稍后", options: [])
        let open = UNNotificationAction(identifier: "OPEN", title: "打开会话", options: [.foreground])
        c.setNotificationCategories([UNNotificationCategory(identifier: "SUGGEST", actions: [sw, later], intentIdentifiers: [], options: []),
                                     UNNotificationCategory(identifier: "RESUME", actions: [open], intentIdentifiers: [], options: [])])
        c.requestAuthorization(options: [.alert, .sound]) { ok, _ in DispatchQueue.main.async { self.notifAuthorized = ok } }
    }

    func heartbeat() {
        try? FileManager.default.createDirectory(atPath: cduoDir, withIntermediateDirectories: true)
        // 内容告诉 cduo 能不能替你续上任务：没有辅助功能授权时，换号就不打断还在跑的任务，照旧等它们停
        FileManager.default.createFile(atPath: cduoDir + "/.menubar_alive", contents: Data((AXIsProcessTrusted() ? "ax=1" : "ax=0").utf8))
    }

    func drainQueue() {
        let fm = FileManager.default
        var msgs: [[String: Any]] = []
        // 每条通知一个文件：cduo 先写临时文件（. 开头）再改名，这里只会读到写完整的文件，读一个删一个
        let dir = cduoDir + "/notify"
        if let names = try? fm.contentsOfDirectory(atPath: dir) {
            for n in names.sorted() where n.hasSuffix(".json") && !n.hasPrefix(".") {
                let p = dir + "/" + n
                if let d = fm.contents(atPath: p),
                   let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { msgs.append(j) }
                try? fm.removeItem(atPath: p)
            }
        }
        // 旧版 cduo 留下的队列文件：先改名再读，读的过程中就不会再有人往里追加
        let legacy = cduoDir + "/notify-queue.jsonl"
        if fm.fileExists(atPath: legacy) {
            let taken = legacy + ".draining"
            try? fm.removeItem(atPath: taken)
            if (try? fm.moveItem(atPath: legacy, toPath: taken)) != nil,
               let s = try? String(contentsOfFile: taken, encoding: .utf8) {
                for line in s.split(separator: "\n") {
                    if let d = line.data(using: .utf8),
                       let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { msgs.append(j) }
                }
            }
            try? fm.removeItem(atPath: taken)
        }
        guard !msgs.isEmpty else { return }
        for j in msgs {
            post(title: j["title"] as? String ?? "Cduo", body: j["msg"] as? String ?? "", kind: j["kind"] as? String ?? "info", target: j["target"] as? String)
        }
        model.refresh(network: false)
    }

    // MARK: 续上被额度打断的任务

    /// 队列文件里有到点的任务才去调 cduo（避免每 3 秒起一次 Python）
    func checkResume() {
        guard !resumeBusy else { return }
        let path = cduoDir + "/resume-queue.json"
        guard let d = FileManager.default.contents(atPath: path),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let items = j["items"] as? [[String: Any]] else { return }
        let nowT = Date().timeIntervalSince1970
        guard items.contains(where: { ($0["state"] as? String) == "pending" && ($0["not_before"] as? Double ?? 0) <= nowT }) else { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first?.isFinishedLaunching == true else { return }
        resumeBusy = true
        runCduo(["resume", "next"]) { [weak self] out, _ in
            guard let self = self else { return }
            guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
                  let data = line.data(using: .utf8),
                  let it = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sid = it["session"] as? String, let msg = it["message"] as? String else { self.resumeBusy = false; return }
            self.model.refresh(network: false)
            self.performResume(session: sid, message: msg, title: it["title"] as? String ?? "")
        }
    }

    func performResume(session sid: String, message: String, title: String) {
        // note：没走到粘贴这一步的原因，会写进兜底通知里
        let finish: (String, String?) -> Void = { [weak self] act, note in
            runCduo(["resume", act, sid]) { out, _ in
                let r = (out.split(separator: "\n").last(where: { $0.hasPrefix("{") }).flatMap { $0.data(using: .utf8) })
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                if (r["ok"] as? Bool) != true && (r["final"] as? Bool ?? true) {
                    self?.postResumeFallback(session: sid, message: message, title: title,
                                             sentTo: r["misdelivered_to"] as? String, note: note)
                }
                self?.resumeBusy = false
                self?.model.refresh(network: false)
            }
        }
        guard AXIsProcessTrusted() else {
            if !askedAX { askedAX = true; requestAccessibility() }   // 第一次需要时请你授权一次
            finish("manual", "Cduo 没有「辅助功能」授权，没法替你发送（升级后系统会作废旧授权）。在 Cduo 面板上点「去授权」就能恢复自动续上。")
            return
        }
        guard userIdleSeconds() >= 5 else { finish("defer", nil); return }   // 你正在用电脑，晚点再试
        NSWorkspace.shared.open(URL(string: "claude://code/continue?session=\(sid)")!)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != claudeBundleID {
                NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first?.activate()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == claudeBundleID,
                      userIdleSeconds() >= 3 else { finish("defer", nil); return }
                // 会话链接没跳过去时，前台开着的是别的会话：标题对不上就不粘贴
                let wt = claudeWindowTitle()
                guard windowMatchesSession(wt, sessionTitle: title) else {
                    NSLog("Cduo resume: window title %@ does not match session %@, not pasting", wt ?? "", title)
                    finish("manual", "没能确认 Claude 打开的就是这个会话，为免发错没有自动发送。")
                    return
                }
                let pb = NSPasteboard.general
                let saved = savePasteboard(pb)
                pb.clearContents(); pb.setString(message, forType: .string)
                let ours = pb.changeCount
                postKey(9, command: true)                     // ⌘V
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    postKey(36)                               // 回车发送
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        // 这期间你又复制了别的东西，就不去覆盖它
                        if pb.changeCount == ours { restorePasteboard(pb, saved) }
                    }
                    // 发送后核对一次；没对上就通知你手动处理，不再自动重试（免得重复发、发错地方）
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { finish("check", nil) }
                }
            }
        }
    }

    func postResumeFallback(session sid: String, message: String, title: String, sentTo: String? = nil, note: String? = nil) {
        let name = title.isEmpty ? "会话" : title
        let c = UNMutableNotificationContent()
        if let wrong = sentTo {
            c.title = "续上的话可能发错了会话"
            c.body = "它出现在了「\(wrong)」里，请去看一眼。「\(name)」还没续上：点这里打开它，续上的话已经复制好，粘贴发送即可。"
        } else {
            c.title = "续上被额度打断的任务"
            c.body = (note.map { $0 + "\n" } ?? "") + "点这里打开「\(name)」，续上的话已经复制好，粘贴发送即可。"
        }
        c.categoryIdentifier = "RESUME"
        c.userInfo = ["session": sid, "message": message]
        if notifAuthorized {
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        } else {
            post(title: c.title, body: sentTo == nil ? "打开「\(name)」发一句「继续」即可" : c.body, kind: "info", target: nil)
        }
    }

    func post(title: String, body: String, kind: String, target: String?) {
        let quiet = kind.hasSuffix("_quiet")
        if !notifAuthorized {
            if quiet { return }      // 系统通知没法做成不打扰的样子：安静的提醒就不发了
            let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\""]
            try? p.run(); return
        }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        if kind.hasPrefix("suggest"), let t = target { c.categoryIdentifier = "SUGGEST"; c.userInfo = ["target": t] }
        if kind == "login", let t = target { c.userInfo = ["login": t] }      // 点通知：打开「终端」依次重新登录
        if kind == "desktop_login", let t = target { c.userInfo = ["desktopLogin": t] }   // 点通知：打开「终端」重新登录桌面版
        if quiet { c.interruptionLevel = .passive }   // 不响铃、不弹横幅，只进通知中心
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // 安静的提醒只进通知中心，不弹横幅
        completionHandler(notification.request.content.interruptionLevel == .passive ? [.list] : [.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let sid = info["session"] as? String, response.actionIdentifier != UNNotificationDismissActionIdentifier {
            DispatchQueue.main.async {
                if let msg = info["message"] as? String {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(msg, forType: .string)
                }
                NSWorkspace.shared.open(URL(string: "claude://code/continue?session=\(sid)")!)
            }
        } else if let names = info["login"] as? String, response.actionIdentifier != UNNotificationDismissActionIdentifier {
            DispatchQueue.main.async { openLogin(names.split(separator: " ").map(String.init)) }
        } else if let n = info["desktopLogin"] as? String, response.actionIdentifier != UNNotificationDismissActionIdentifier {
            DispatchQueue.main.async { openInTerminal("login-desktop '" + n.replacingOccurrences(of: "'", with: "'\\''") + "'") }
        } else if let t = info["target"] as? String,
           response.actionIdentifier == "SWITCH" || response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            DispatchQueue.main.async { self.model.startSwitch(t) }
        }
        completionHandler()
    }

    // 自检：把面板渲染成 PNG
    func dumpPreviews() {
        model.refreshSync()
        let usageOK = model.applyUsage(runCduoSync(["usage", "--json"]).0)
        print("accounts:", model.accts.map { "\($0.display) \($0.util.map { String(format: "%.0f", $0) } ?? "?")%" })
        print("events:", model.events.map { "\(hhmm($0.time)) \($0.text)" })
        print("usage:", usageOK ? "30d \(fmtTokens(model.usage?.d30.tokens ?? 0)) \(fmtMoney(model.usage?.d30.cost ?? 0)), \(model.history.count) records" : "none")
        let page = { (m: Model) in MainView(m: m).background(PanelGlow(m: m)) }
        // 真实面板的容器（macOS 26 起是液态玻璃）：内容要铺满容器、尺寸跟着内容走
        let pc = PanelController(model: model)
        pc.panel.setFrame(NSRect(x: -30000, y: -30000, width: panelWidth, height: 700), display: false)
        pc.panel.orderFrontRegardless()
        pc.panel.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        if let c = pc.panel.contentView {
            print("panel container:", type(of: c), "content:", pc.hosting.view.frame.size, "preferred:", pc.hosting.preferredContentSize)
        }
        pc.panel.orderOut(nil)
        if let dir = previewDir {
            dumpStatusIcon(model.accts, "\(dir)/statusicon.png")
            for dark in [false, true] {
                let s = dark ? "dark" : "light"
                model.tab = "accounts"
                renderPNG(page(model), "\(dir)/main-\(s).png", dark: dark)
                model.tab = "usage"
                renderPNG(page(model), "\(dir)/usage-\(s).png", dark: dark)
                model.tab = "history"
                renderPNG(page(model), "\(dir)/history-\(s).png", dark: dark)
                model.tab = "accounts"
                renderPNG(SettingsView(m: model), "\(dir)/settings-\(s).png", dark: dark)
                if let r = model.accts.first(where: { !$0.current }) {      // 「移除」确认打开的样子
                    renderPNG(SettingsView(m: model, removing: r.name, purge: true), "\(dir)/settings-remove-\(s).png", dark: dark)
                }
                let sw = Model(); sw.apply(runCduoSync(["status", "--json", "--cached"]).0)
                sw.recAction = "switch"; sw.recTarget = sw.accts.first(where: { !$0.current })?.name; sw.recReason = "当前号已用 96%"
                if let i = sw.accts.firstIndex(where: { $0.current }) { sw.accts[i].util = 96; sw.accts[i].running = true }
                sw.usage = model.usage
                renderPNG(page(sw), "\(dir)/suggest-\(s).png", dark: dark)
                let nl = Model(); nl.apply(runCduoSync(["status", "--json", "--cached"]).0)
                if let c = nl.accts.firstIndex(where: { $0.current }), let o = nl.accts.firstIndex(where: { !$0.current }) {
                    nl.accts[c].util = 99; nl.accts[o].util = 21; nl.accts[o].hasProfile = false
                    nl.recAction = "need_login"; nl.recTarget = nl.accts[o].name
                    nl.recReason = "\(nl.accts[o].display) 还有额度，但还没在桌面版登录过。点它卡片上的「登录桌面版」，登录一次以后就能一键切换"
                }
                renderPNG(page(nl), "\(dir)/needlogin-\(s).png", dark: dark)
                let wt = Model(); wt.apply(runCduoSync(["status", "--json", "--cached"]).0)
                wt.mode = "idle"; wt.recAction = "wait"; wt.waitUntil = Date().timeIntervalSince1970 + 3000; wt.waitCount = 1
                for i in wt.accts.indices { wt.accts[i].util = 100; wt.accts[i].running = true }
                renderPNG(page(wt), "\(dir)/wait-\(s).png", dark: dark)
            }
            print("previews written")
        }
        exit(0)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
