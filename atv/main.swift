import AppKit
import CoreGraphics
import ApplicationServices
import Foundation

let projDir = "/Users/ncic-admin/Doubao/chats/2026-12-14/new-chat"
// 自带后端优先（打包后换台机器也能跑）
let resDir = Bundle.main.resourcePath ?? projDir
let hasBundledBackend = FileManager.default.fileExists(atPath: resDir + "/ppt-remote-test")
let runDir = hasBundledBackend ? resDir : projDir
let backendCmd = hasBundledBackend ? "./ppt-remote-test" : "./ppt-remote/bin/ppt-remote-test"
let capLog = "/tmp/apple_cap.log"
let keysFile = "/tmp/apple_keys.json"
let cfgDir = NSHomeDirectory() + "/Library/Application Support/SlideClickATV"
let cfgFile = cfgDir + "/config.json"
let bdLog = NSHomeDirectory() + "/Library/Application Support/RemoteHub/logs/ble-direct.log"

enum Phase {
    case idle      // 未开始
    case wait      // 已开始采集，等第一个按键（此时不倒计时）
    case press     // 已检测到按键，倒计时开始，按顺序记键
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var textView: NSTextView!
    var statusLabel: NSTextField!
    var startBtn: NSButton!
    var stopBtn: NSButton!
    var clearBtn: NSButton!
    var keyButtons: [NSButton] = []
    var armed: String? = nil
    var pageSwitch: NSButton!
    var pagingOn = true
    var targetPid: pid_t = 0
    var targetName = "（未记录）"
    var targetLabel: NSTextField!
    var timer: Timer?
    var capOffset = 0
    var bdOffset = 0
    var running = false
    var keyCount = 0

    var phase: Phase = .idle
    var phaseEnd = Date()
    var lastKeyAt = Date()
    var pressIdx = 0
    let keyWindow = 5.0        // 每个键的倒计时长度（秒）
    let idleTimeout = 20.0     // 这么久没报文就算连接断了，退回等待
    var captured: [String: String] = [:]
    var connected = false
    var dongleLabel: NSTextField!
    var countLabel: NSTextField!
    var timerEnd: Date? = nil
    var dongleOk: Bool? = nil
    var dongleTicks = 0
    var dongleTimer: Timer?

    let keyNames = ["上", "下", "确定", "返回", "放映键"]

    func applicationDidFinishLaunching(_ note: Notification) {
        let rect = NSRect(x: 0, y: 0, width: 760, height: 480)
        window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "SlideClick · Apple TV 遥控器版"
        window.center()
        let content = window.contentView!

        startBtn = NSButton(title: "开始采集", target: self, action: #selector(startCapture))
        stopBtn = NSButton(title: "结束采集", target: self, action: #selector(stopCapture))
        clearBtn = NSButton(title: "重来", target: self, action: #selector(clearLog))
        pageSwitch = NSButton(checkboxWithTitle: "直接翻页（上=上一页 下=下一页 确定=下一页 返回=退出放映）", target: self, action: #selector(togglePaging))
        pageSwitch.state = .on
        targetLabel = NSTextField(labelWithString: "按键发往：会自动记住上一个前台程序")
        targetLabel.font = .systemFont(ofSize: 11)
        targetLabel.textColor = .secondaryLabelColor
        for n in keyNames {
            let b = NSButton(title: n, target: self, action: #selector(armKey(_:)))
            b.bezelStyle = .rounded
            keyButtons.append(b)
        }
        stopBtn.isEnabled = false
        startBtn.bezelStyle = .rounded
        stopBtn.bezelStyle = .rounded
        clearBtn.bezelStyle = .rounded

        statusLabel = NSTextField(labelWithString: "未开始 · 插好蓝牙棒，点「开始采集」")
        statusLabel.font = NSFont.boldSystemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabelColor

        countLabel = NSTextField(labelWithString: "⏱ —")
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 26, weight: .bold)
        countLabel.textColor = .systemBlue
        countLabel.alignment = .right

        dongleLabel = NSTextField(labelWithString: "正在检测蓝牙棒…")
        dongleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        dongleLabel.textColor = .secondaryLabelColor

        let scroll = NSScrollView(frame: .zero)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 370))
        textView.isEditable = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        var views: [NSView] = [startBtn, stopBtn, clearBtn, pageSwitch, targetLabel, statusLabel, dongleLabel, countLabel, scroll]
        views.append(contentsOf: keyButtons)
        for v in views {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        var cons: [NSLayoutConstraint] = [
            startBtn.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            startBtn.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            startBtn.widthAnchor.constraint(equalToConstant: 100),
            stopBtn.leadingAnchor.constraint(equalTo: startBtn.trailingAnchor, constant: 8),
            stopBtn.topAnchor.constraint(equalTo: startBtn.topAnchor),
            stopBtn.widthAnchor.constraint(equalToConstant: 100),
            clearBtn.leadingAnchor.constraint(equalTo: stopBtn.trailingAnchor, constant: 8),
            clearBtn.topAnchor.constraint(equalTo: startBtn.topAnchor),
            clearBtn.widthAnchor.constraint(equalToConstant: 64),
            pageSwitch.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            pageSwitch.topAnchor.constraint(equalTo: startBtn.bottomAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: clearBtn.trailingAnchor, constant: 12),
            statusLabel.centerYAnchor.constraint(equalTo: startBtn.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14),
            dongleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            keyButtons[0].leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            targetLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            targetLabel.topAnchor.constraint(equalTo: pageSwitch.bottomAnchor, constant: 4),
            keyButtons[0].topAnchor.constraint(equalTo: targetLabel.bottomAnchor, constant: 6),
            dongleLabel.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -10),
            countLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            countLabel.centerYAnchor.constraint(equalTo: dongleLabel.centerYAnchor),
            countLabel.widthAnchor.constraint(equalToConstant: 120),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            dongleLabel.topAnchor.constraint(equalTo: keyButtons[0].bottomAnchor, constant: 8),
            scroll.topAnchor.constraint(equalTo: dongleLabel.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ]
        for (i, b) in keyButtons.enumerated() {
            cons.append(b.topAnchor.constraint(equalTo: keyButtons[0].topAnchor))
            cons.append(b.widthAnchor.constraint(equalToConstant: 72))
            if i > 0 { cons.append(b.leadingAnchor.constraint(equalTo: keyButtons[i-1].trailingAnchor, constant: 8)) }
        }
        NSLayoutConstraint.activate(cons)

        content.layoutSubtreeIfNeeded()
        textView.frame = NSRect(origin: .zero, size: scroll.contentSize)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        askAccessibility()
        observeFrontmost()
        loadConfig()
        if !captured.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, !self.running else { return }
                self.append("已配对过，自动开始连接：按一下遥控器任意键（上/下都行）即可。")
                self.startCapture()
            }
        }
        append("用法：点「开始采集」→ 按住 返回键+音量加 约 15 秒让它广播 → 点上面「上」「下」「确定」「返回」里要记的那个键 → 在遥控器上按这个键。右上角倒计时只是给你参考，不影响流程。")
        refreshDongle()
        dongleTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in self.refreshDongle() }
    }

    func append(_ s: String) {
        let stamp = DateFormatter()
        stamp.dateFormat = "HH:mm:ss"
        textView.string += "[\(stamp.string(from: Date()))] \(s)\n"
        textView.scrollToEndOfDocument(nil)
    }

    func refreshDongle() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        p.arguments = ["-p", "IOUSB", "-w0", "-l"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""

        var names: [String] = []
        let parts = out.components(separatedBy: "\"USB Product Name\" = \"")
        if parts.count > 1 {
            for seg in parts.dropFirst() {
                if let end = seg.firstIndex(of: "\"") {
                    names.append(String(seg[..<end]))
                }
            }
        }
        let patterns = ["csr", "bluetooth", "bcm", "realtek", "rtl8"]
        var hit: String? = nil
        for n in names {
            let low = n.lowercased()
            if patterns.contains(where: { low.contains($0) }) { hit = n; break }
        }
        if hit == nil {
            // 兜底：直接看 idVendor 0x0A12
            if out.lowercased().contains("\"idvendor\" = 2578") { hit = "CSR 蓝牙棒" }
        }

        if let n = hit {
            dongleLabel.stringValue = "蓝牙棒 ✅ 已检测到：\(n)"
            dongleLabel.textColor = .systemGreen
            if dongleOk != true {
                append("✔ 检测到蓝牙棒：\(n)（USB 设备：\(names.joined(separator: " / "))）")
            }
            dongleOk = true
        } else {
            dongleLabel.stringValue = "蓝牙棒 ⛔ 未检测到：请插上 USB 蓝牙棒再试"
            dongleLabel.textColor = .systemRed
            if dongleOk != false {
                append("✘ 没检测到蓝牙棒；当前 USB 设备只有：\(names.joined(separator: " / "))")
            }
            dongleOk = false
        }
    }

    func saveKeys() {
        let data = try? JSONSerialization.data(withJSONObject: captured, options: [.prettyPrinted, .sortedKeys])
        try? data?.write(to: URL(fileURLWithPath: keysFile))
    }

    @objc func startCapture() {
        guard !running else { return }
        running = true
        keyCount = 0
        capOffset = 0
        bdOffset = 0
        startBtn.isEnabled = false
        stopBtn.isEnabled = true
        beginTimer(15)   // 点下去就同步开始倒数

        try? FileManager.default.removeItem(atPath: "/tmp/apple_stop")
        FileManager.default.createFile(atPath: "/tmp/apple_cmds.txt", contents: Data())
        FileManager.default.createFile(atPath: capLog, contents: Data())
        bdOffset = (try? String(contentsOfFile: bdLog, encoding: .utf8).count) ?? 0

        let sh = """
        cd \(runDir)
        [ -f /tmp/apple_loop.py ] || cp "\(resDir)/apple_loop.py" /tmp/apple_loop.py 2>/dev/null
        for pp in $(ps -Ao pid=,comm= | awk '$2 ~ /ppt-remote-test/ {print $1}'); do kill -9 $pp 2>/dev/null; done
        for pp in $(ps -Ao pid=,command= | awk '$2 ~ /[Pp]ython/ && $0 ~ /apple_loop/ {print $1}'); do kill -9 $pp 2>/dev/null; done
        sleep 1
        (tail -f /tmp/apple_cmds.txt | \(backendCmd) serve > /tmp/apple_cap.log 2>&1 &)
        sleep 2
        (/usr/bin/python3 /tmp/apple_loop.py > /tmp/apple_loop.log 2>&1 &)
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", sh]
        try? p.run()
        p.waitUntilExit()

        phase = .wait
        connected = false
        lastKeyAt = Date()
        append("辅助功能授权：" + (AXIsProcessTrusted() ? "已授权" : "未授权 ⛔（请到 系统设置 → 隐私与安全性 → 辅助功能 勾选 SlideClickATV）"))
        append("按键发往：" + targetName)
        append("采集已开始：现在按住 返回键 + 音量加键，坚持约 15 秒让它出广播（右上角是参照倒计时）。")
        beginTimer(15)

        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in self.poll() }
    }

    @objc func stopCapture() {
        running = false
        timer?.invalidate()
        timer = nil
        phase = .idle
        FileManager.default.createFile(atPath: "/tmp/apple_stop", contents: Data())
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; for pp in $(ps -Ao pid=,comm= | awk '$2 ~ /ppt-remote-test/ {print $1}'); do kill -9 $pp 2>/dev/null; done; for pp in $(ps -Ao pid=,command= | awk '$2 ~ /[Pp]ython/ && $0 ~ /apple_loop/ {print $1}'); do kill -9 $pp 2>/dev/null; done"]
        try? p.run()
        armed = nil
        startBtn.isEnabled = true
        stopBtn.isEnabled = false
        statusLabel.stringValue = "已结束 · 共 \(keyCount) 条按键报文"
        saveConfig()
        if !captured.isEmpty { startBtn.title = "开始连接" }
        append("采集结束。已记录按键表：" + (captured.isEmpty ? "（空）" : keyNames.compactMap { k -> String? in captured[k].map { v in "\(k)=\(v)" } }.joined(separator: ", ")))
    }

    func beginTimer(_ sec: Double) {
        timerEnd = Date().addingTimeInterval(sec)
        countLabel.textColor = .systemBlue
        countLabel.stringValue = "⏱ \(Int(sec)) 秒"
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 退出时释放蓝牙棒，避免下次别的程序打不开（exclusive access）
        FileManager.default.createFile(atPath: "/tmp/apple_stop", contents: Data())
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "for pp in $(ps -Ao pid=,comm= | awk '$2 ~ /ppt-remote-test/ {print $1}'); do kill -9 $pp 2>/dev/null; done; for pp in $(ps -Ao pid=,command= | awk '$2 ~ /[Pp]ython/ && $0 ~ /apple_loop/ {print $1}'); do kill -9 $pp 2>/dev/null; done"]
        try? p.run()
        p.waitUntilExit()
    }

    func observeFrontmost() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            self.targetPid = app.processIdentifier
            self.targetName = app.localizedName ?? "未知"
            self.targetLabel.stringValue = "按键发往：" + self.targetName + "（切到 PPT 再回来即自动记住）"
            self.saveConfig()
        }
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() {
            targetPid = app.processIdentifier
            targetName = app.localizedName ?? "未知"
            targetLabel.stringValue = "按键发往：" + targetName
        }
    }

    func askAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let ok = AXIsProcessTrustedWithOptions(opts)
        if !ok {
            append("提示：首次使用请在 系统设置 → 隐私与安全性 → 辅助功能 里勾选「SlideClickATV」，否则按键发不出去。")
        }
    }

    func loadConfig() {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: cfgFile)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if let p = o["paging"] as? Bool {
            pagingOn = p; pageSwitch.state = p ? .on : .off
        }
        if let c = o["keys"] as? [String: String] {
            for (k, v) in c where !v.isEmpty { captured[k] = v }
        }
        if !captured.isEmpty {
            let list = keyNames.compactMap { k -> String? in captured[k].map { "\(k)=\($0)" } }.joined(separator: " ")
            append("已载入上次的按键表：" + list + "（不用重新抓包）")
            startBtn.title = "开始连接"
        }
    }

    func saveConfig() {
        try? FileManager.default.createDirectory(atPath: cfgDir, withIntermediateDirectories: true)
        var o: [String: Any] = ["paging": pagingOn, "keys": captured]
        if !targetName.isEmpty, targetName != "（未记录）" { o["target"] = targetName }
        if let d = try? JSONSerialization.data(withJSONObject: o) {
            try? d.write(to: URL(fileURLWithPath: cfgFile))
        }
    }

    @objc func togglePaging() {
        pagingOn = pageSwitch.state == .on
        saveConfig()
        append(pagingOn ? "翻页模式：开（收到的按键会直接发 PageUp/PageDown）" : "翻页模式：关（只记录不按键）")
    }

    func tapKey(_ vk: CGKeyCode) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let d = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true)
        let u = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false)
        if targetPid > 0 {
            d?.postToPid(targetPid)
            u?.postToPid(targetPid)
        } else {
            d?.post(tap: .cghidEventTap)
            u?.post(tap: .cghidEventTap)
        }
    }

    func pageAction(_ payload: String) -> (String, CGKeyCode)? {
        switch payload {
        case "0002": return ("上一页", 0x74)
        case "0008": return ("下一页", 0x79)
        case "0800": return ("下一页", 0x79)
        case "4000": return ("退出放映", 0x35)
        default: return nil
        }
    }

    func toggleShow() {
        let key = targetName.lowercased().contains("keynote")
        let script: String
        if key {
            script = "tell application \"Keynote\"\nif playing then\nstop\nelse\nstart slideshow\nend if\nend tell"
        } else {
            script = """
            tell application "Microsoft PowerPoint"
            if (count of slide show windows) > 0 then
            exit slide show slide show view of slide show window 1
            return "已退出放映"
            else
            run slide show slide show settings of active presentation
            return "已开始放映"
            end if
            end tell
            """
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let out = Pipe()
        p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { append("放映开关失败：\(error.localizedDescription)"); return }
        p.waitUntilExit()
        let text = (try? out.fileHandleForReading.readToEnd().flatMap { String(data: $0, encoding: .utf8) }) ?? ""
        append("▶ 放映开关：" + (text.isEmpty ? "已执行" : text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    @objc func armKey(_ sender: NSButton) {
        guard running else {
            append("请先点「开始采集」，再选键。")
            return
        }
        let name = sender.title
        armed = name
        beginTimer(5)
        statusLabel.stringValue = "已选定【\(name)】· 参考右上角倒计时，现在按它"
        append("→ 已选定【\(name)】：请在遥控器上按「\(name)」")
    }

    @objc func clearLog() {
        textView.string = ""
        captured = [:]
        saveKeys()
        armed = nil
        if running { statusLabel.stringValue = "采集中 · 点上面键按钮选定要记的键" }
        append("已清空按键表，重新开始记录。")
    }

    func tailFile(_ path: String, from offset: Int) -> (String, Int) {
        guard let data = FileManager.default.contents(atPath: path) else { return ("", offset) }
        if data.count <= offset { return ("", data.count) }
        let sub = data.subdata(in: offset..<data.count)
        return (String(data: sub, encoding: .utf8) ?? "", data.count)
    }

    func firstMissing() -> Int {
        for (i, n) in keyNames.enumerated() where captured[n] == nil { return i }
        return 0
    }

    func beginPress() {
        phase = .press
        lastKeyAt = Date()
        pressIdx = firstMissing()
        append("当前目标键：\(keyNames[pressIdx]) —— 请按它")
    }

    func tickPhases() {
        guard running else { return }
        if let a = armed {
            statusLabel.stringValue = "已选定【\(a)】· 按完再点下一个键的按钮"
        } else if !connected {
            statusLabel.stringValue = "采集中 · 等待遥控器（按住 返回+音量加 约 15 秒，Apple TV 要断电或远离）"
        } else {
            statusLabel.stringValue = "已连接 · 点上面 上/下/确定/返回 选定要记的键"
        }
    }

    func poll() {
        tickPhases()
        if let end = timerEnd {
            let left = Int(ceil(end.timeIntervalSinceNow))
            if left > 0 {
                countLabel.stringValue = "⏱ \(left) 秒"
            } else {
                countLabel.stringValue = "⏱ 0 秒"
                countLabel.textColor = .secondaryLabelColor
                timerEnd = nil
            }
        }

        dongleTicks += 1
        if dongleTicks % 8 == 0 { refreshDongle() }

        // 1) 后端事件
        let (capNew, capOff) = tailFile(capLog, from: capOffset)
        capOffset = capOff
        for line in capNew.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
                  let d = obj as? [String: Any] else { continue }
            if (d["ev"] as? String) == "msg", let t = d["text"] as? String {
                append("· " + t)
                if t.contains("配对成功") {
                    connected = true
                    append("★★ 遥控器连上了")
                    append("→ 现在点上面 上/下/确定/返回 里要记的那个键，再按遥控器")
                }
                if t.contains("disconnected") { connected = false }
            }
        }

        // 2) 按键报文
        let (bdNew, bdOff) = tailFile(bdLog, from: bdOffset)
        bdOffset = bdOff
        for line in bdNew.split(separator: "\n") {
            let s = String(line)
            guard s.contains("ntf"), let r = s.range(of: "len=") else { continue }
            let num = s[r.upperBound...].prefix(while: { $0.isNumber })
            guard let n = Int(num), n <= 4 else { continue }
            keyCount += 1
            lastKeyAt = Date()
            let payload = s.split(separator: " ").last.map(String.init) ?? ""
            let rid = s.components(separatedBy: "rid=").dropFirst().joined(separator: " ").prefix(while: { $0.isNumber })

            if let tv = captured["放映键"], tv == String(payload) {
                toggleShow()
            } else if pagingOn, let (label, vk) = pageAction(String(payload)) {
                tapKey(vk)
                append("▶ \(label)（已发送按键）")
            }
            if let name = armed {
                captured[name] = String(payload)
                saveKeys()
                armed = nil
                append("★ 记录【\(name)】= rid\(rid) \(payload)")
                let table = keyNames.compactMap { k -> String? in captured[k].map { v in "\(k)=\(v)" } }.joined(separator: "  ")
                if keyNames.prefix(4).allSatisfy({ captured[$0] != nil }) {
                    append("✔ 四个键都记下了：\(table)")
                    statusLabel.stringValue = "四个键都齐了 · " + table
                } else {
                    statusLabel.stringValue = "已记 \(captured.count)/4 · 点下一个键的按钮"
                }
            } else {
                append("  报文 rid\(rid) \(payload)（还没选键，未记录）")
            }
        }
    }
}

let app = NSApplication.shared
let del = AppDelegate()
app.delegate = del
app.setActivationPolicy(.regular)
app.run()
