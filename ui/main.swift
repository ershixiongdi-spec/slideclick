// PPT 翻页笔 调试界面（AppKit，纯代码）
// 通过 stdin/stdout 的 JSON 行与 Rust 侧 ppt-remote serve 通信。
// 署名：师哥不是大师兄

import AppKit
import ApplicationServices
import Foundation

// MARK: - 与 Rust 桥通信

final class Bridge {
    private var process: Process?
    private var inPipe = Pipe()
    private var buf = ""
    var onEvent: (([String: Any]) -> Void)?

    func start(binary: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["serve"]
        let out = Pipe()
        p.standardOutput = out
        p.standardInput = inPipe
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in
            self?.onEvent?(["ev": "error", "text": "桥接进程已退出"])
        }
        do {
            try p.run()
        } catch {
            onEvent?(["ev": "error", "text": "启动桥接失败：\(error.localizedDescription)"])
            return
        }
        process = p
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
            self?.feed(s)
        }
    }

    private func feed(_ s: String) {
        buf += s
        while let r = buf.firstIndex(of: "\n") {
            let line = String(buf[buf.startIndex..<r])
            buf = String(buf[buf.index(after: r)...])
            guard !line.isEmpty, let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            else { continue }
            DispatchQueue.main.async { self.onEvent?(obj) }
        }
    }

    func send(_ cmd: [String: Any]) {
        guard let p = process, p.isRunning else { return }
        guard let d = try? JSONSerialization.data(withJSONObject: cmd) else { return }
        var line = d
        line.append(0x0A)
        inPipe.fileHandleForWriting.write(line)
    }

    func shutdown() {
        send(["cmd": "quit"])
        guard let p = process else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }
}

// MARK: - 主界面

final class AppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    var window: NSWindow!
    let bridge = Bridge()

    let statusLabel = NSTextField(labelWithString: "未连接")
    let dongleLabel = NSTextField(labelWithString: "蓝牙棒：检测中…")
    var dongleFound = false
    var dongleDesc = ""
    var dongleReady = false
    var bondsCount = 0
    var bondsDone = false
    var prompted = false
    let table = NSTableView()
    var logView = NSTextView()
    var rows: [[String: Any]] = []
    var runButton: NSButton!
    var stopButton: NSButton!
    var enableButton: NSButton!
    var disableButton: NSButton!
    var pairButton: NSButton!
    var removeButton: NSButton!
    var renameButton: NSButton!
    var aliases: [String: String] = [:]
    var binaryPath = ""
    var helpWindow: NSWindow?

    /// 正在翻页的遥控器地址
    var runningAddr: String?
    /// 被停用的遥控器地址（不参与翻页）
    var disabled: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "disabledAddrs") ?? [])

    private let version = "v1.4"

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)
        buildUI()
        NSApp.activate(ignoringOtherApps: true)

        binaryPath = resolveBinary()
        reapOrphanBackends()
        bridge.onEvent = { [weak self] ev in self?.handle(ev) }
        if CommandLine.arguments.contains("--help") {
            showHelp()
        }
        if FileManager.default.isExecutableFile(atPath: binaryPath) {
            bridge.start(binary: binaryPath)
        } else {
            append("找不到后端 \(binaryPath)")
        }
    }

    /// 清理上次异常退出留下的后端进程（父进程已被回收、变孤儿），否则它们会长期独占蓝牙棒
    func reapOrphanBackends() {
        let sh = """
        for pid in $(pgrep -f "Resources/ppt-remote serve" 2>/dev/null); do
          ppid=$(ps -o ppid= -p $pid 2>/dev/null | tr -d ' ')
          if [ "$ppid" = "1" ] || [ -z "$ppid" ]; then kill -9 $pid 2>/dev/null; fi
        done
        for pid in $(pgrep -f "ppt-remote-test" 2>/dev/null); do
          ppid=$(ps -o ppid= -p $pid 2>/dev/null | tr -d ' ')
          if [ "$ppid" = "1" ] || [ -z "$ppid" ]; then kill -9 $pid 2>/dev/null; fi
        done
        true
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", sh]
        try? p.run()
        p.waitUntilExit()
    }

    func applicationWillTerminate(_ n: Notification) {
        bridge.shutdown()
    }

    /// 关掉窗口就完全退出，避免「进程还在、窗口没了、再双击也没反应」
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    /// 已经在运行时再点图标/双击，把窗口重新拿出来
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if window == nil {
            buildUI()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationDidBecomeActive(_ n: Notification) {
        if let w = window, !w.isVisible { w.makeKeyAndOrderFront(nil) }
    }

    /// 优先用 App 包内自带的后端，这样整个 .app 可以单独拷贝到「应用程序」里用
    private func resolveBinary() -> String {
        let bundle = Bundle.main.bundlePath
        let inside = bundle + "/Contents/Resources/ppt-remote"
        if FileManager.default.isExecutableFile(atPath: inside) { return inside }
        let dir = (bundle as NSString).deletingLastPathComponent
        return dir + "/bin/ppt-remote"
    }

    // MARK: 布局

    private func buildUI() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 780, height: 620))
        window = NSWindow(
            contentRect: content.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SlideClick · PPT 翻页笔"
        window.contentView = content
        window.center()
        window.makeKeyAndOrderFront(nil)

        // 顶部左侧：小头像 + 署名
        let avatar = NSImageView(frame: NSRect(x: 16, y: 582, width: 28, height: 28))
        avatar.image = avatarImage(size: 28)
        avatar.imageScaling = .scaleProportionallyUpOrDown
        avatar.autoresizingMask = [.maxXMargin, .minYMargin]
        avatar.wantsLayer = true
        avatar.layer?.cornerRadius = 6
        avatar.layer?.masksToBounds = true
        content.addSubview(avatar)

        let sign = NSTextField(labelWithString: "师哥不是大师兄")
        sign.frame = NSRect(x: 52, y: 596, width: 110, height: 18)
        sign.font = .systemFont(ofSize: 12, weight: .semibold)
        sign.textColor = .secondaryLabelColor
        sign.autoresizingMask = [.maxXMargin, .minYMargin]
        content.addSubview(sign)

        let ver = NSTextField(labelWithString: version)
        ver.frame = NSRect(x: 52, y: 580, width: 60, height: 14)
        ver.font = .systemFont(ofSize: 10)
        ver.textColor = .tertiaryLabelColor
        ver.autoresizingMask = [.maxXMargin, .minYMargin]
        content.addSubview(ver)

        // 遥控器连接状态
        statusLabel.frame = NSRect(x: 172, y: 590, width: 290, height: 16)
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.autoresizingMask = [.maxXMargin, .minYMargin]
        content.addSubview(statusLabel)

        // 蓝牙棒检测状态
        dongleLabel.frame = NSRect(x: 172, y: 572, width: 290, height: 16)
        dongleLabel.font = .systemFont(ofSize: 11)
        dongleLabel.textColor = .secondaryLabelColor
        dongleLabel.autoresizingMask = [.maxXMargin, .minYMargin]
        dongleLabel.lineBreakMode = .byTruncatingTail
        content.addSubview(dongleLabel)

        // 右上：开始 / 停止 / 刷新
        runButton = button("开始翻页", action: #selector(startRun), x: 470, y: 584, w: 92)
        stopButton = button("停止", action: #selector(stopRun), x: 566, y: 584, w: 66)
        _ = button("刷新列表", action: #selector(refresh), x: 636, y: 584, w: 92)
        stopButton.isEnabled = false

        // 遥控器表格
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 288, width: 748, height: 282))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        table.addTableColumn(col("名称", 150))
        table.addTableColumn(col("地址", 180))
        table.addTableColumn(col("开关", 84))
        table.addTableColumn(col("说明", 300))
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.target = self
        table.doubleAction = #selector(tableDoubleClick)
        scroll.documentView = table
        content.addSubview(scroll)

        // 表格下方按钮
        _ = button("扫描周边", action: #selector(scan), x: 16, y: 252, w: 88)
        pairButton = button("添加选中（配对）", action: #selector(pairSelected), x: 110, y: 252, w: 140)
        enableButton = button("启用选中", action: #selector(enableSelected), x: 256, y: 252, w: 88)
        disableButton = button("停用选中", action: #selector(disableSelected), x: 350, y: 252, w: 88)
        removeButton = button("删除选中", action: #selector(removeSelected), x: 440, y: 252, w: 88)
        renameButton = button("改名选中", action: #selector(renameSelected), x: 534, y: 252, w: 88)
        _ = button("使用说明 ?", action: #selector(showHelp), x: 628, y: 252, w: 100)
        pairButton.isEnabled = false
        enableButton.isEnabled = false
        disableButton.isEnabled = false
        removeButton.isEnabled = false
        renameButton.isEnabled = false
        loadAliases()

        // 日志
        let logLabel = NSTextField(labelWithString: "按键调试")
        logLabel.frame = NSRect(x: 16, y: 224, width: 200, height: 18)
        logLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        content.addSubview(logLabel)

        logView = NSTextView(frame: NSRect(x: 0, y: 0, width: 748, height: 190))
        logView.isEditable = false
        logView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = NSColor.textBackgroundColor
        logView.textContainerInset = NSSize(width: 6, height: 6)
        let logScroll = NSScrollView(frame: NSRect(x: 16, y: 16, width: 748, height: 202))
        logScroll.autoresizingMask = [.width, .height]
        logScroll.hasVerticalScroller = true
        logScroll.borderType = .bezelBorder
        logScroll.documentView = logView
        content.addSubview(logScroll)
    }

    private func avatarImage(size: CGFloat) -> NSImage? {
        if let p = Bundle.main.path(forResource: "avatar", ofType: "png"),
           let img = NSImage(contentsOfFile: p) {
            return img
        }
        return NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil)
    }

    private func col(_ title: String, _ w: CGFloat) -> NSTableColumn {
        let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
        c.title = title
        c.width = w
        return c
    }

    private func button(_ title: String, action: Selector, x: CGFloat, y: CGFloat, w: CGFloat) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.frame = NSRect(x: x, y: y, width: w, height: 28)
        b.bezelStyle = .rounded
        b.autoresizingMask = [.minYMargin]
        window.contentView?.addSubview(b)
        return b
    }

    // MARK: 事件

    private func handle(_ ev: [String: Any]) {
        let kind = ev["ev"] as? String ?? ""
        switch kind {
        case "hello":
            append("· 桥接已连接（\(version)）")
        case "dongle":
            let found = ev["found"] as? Bool ?? false
            dongleFound = found
            dongleReady = true
            if found, let it = (ev["items"] as? [[String: Any]])?.first {
                let vid = it["vid"] as? String ?? ""
                let pid = it["pid"] as? String ?? ""
                let name = it["name"] as? String ?? ""
                dongleDesc = "\(vid):\(pid)" + (name.isEmpty ? "" : "  \(name)")
                dongleLabel.stringValue = "蓝牙棒：已检测到 · " + dongleDesc
                dongleLabel.textColor = .systemGreen
                append("· 蓝牙棒：\(dongleDesc)")
            } else {
                dongleDesc = ""
                dongleLabel.stringValue = "蓝牙棒：未检测到 —— 请插上 USB 蓝牙棒"
                dongleLabel.textColor = .systemRed
                append("· 未检测到 USB 蓝牙棒")
            }
            maybePrompt()
        case "bonds":
            let items = ev["items"] as? [[String: Any]] ?? []
            bondsCount = items.count
            bondsDone = true
            rows = items.map { d -> [String: Any] in
                var r = d
                r["kind"] = "bond"
                if let a = r["addr"] as? String, let n = aliases[a] {
                    r["name"] = n
                } else {
                    r["name"] = "电视遥控器"
                }
                return r
            }
            table.reloadData()
            updateButtons()
            append("· 已绑定 \(items.count) 只遥控器")
            maybePrompt()
        case "peers":
            let items = ev["items"] as? [[String: Any]] ?? []
            let peers = items.map { d -> [String: Any] in
                var r = d
                r["kind"] = "peer"
                if let a = r["addr"] as? String, let n = aliases[a] {
                    r["name"] = n
                }
                let old = (r["name"] as? String) ?? ""
                if old.isEmpty || old.contains("BLE 设备") { r["name"] = "电视遥控器（待配对）" }
                return r
            }
            let bonds = rows.filter { ($0["kind"] as? String) == "bond" }
            rows = bonds + peers
            table.reloadData()
            append("· 扫到 \(items.count) 个广播设备")
        case "running":
            let a = ev["addr"] as? String ?? ""
            runningAddr = a.isEmpty ? nil : a
            table.reloadData()
            updateButtons()
            if let r = runningAddr {
                let name = rows.first { ($0["addr"] as? String) == r }?["name"] as? String ?? r
                statusLabel.stringValue = "正在翻页：\(name)"
                append("· 翻页中 → \(name)")
            } else {
                statusLabel.stringValue = "未连接"
                append("· 已停止翻页")
            }
        case "key":
            let trig = ev["trigger"] as? String ?? ""
            let down = ev["down"] as? Bool ?? false
            let label = ev["label"] as? String ?? ""
            let mark = label.isEmpty ? "未映射" : label
            if down && label == "放映开关" { toggleSlideshow() }
            append(String(format: "  %@ %@  → %@", trig, down ? "按下" : "松开", mark))
        case "status":
            let keys = ev["keys"] as? String ?? "-"
            if runningAddr == nil { statusLabel.stringValue = "按键通道：\(keys)" }
        case "battery":
            if let l = ev["level"] as? Int { append("· 电量 \(l)%") }
        case "disconnected":
            if runningAddr != nil { statusLabel.stringValue = "已断开，按遥控器任意键唤醒" }
            append("· 遥控器断开")
        case "error":
            append("! " + (ev["text"] as? String ?? "未知错误"))
        case "msg":
            append("· " + (ev["text"] as? String ?? ""))
        default:
            break
        }
    }

    private func append(_ s: String) {
        logView.string += s + "\n"
        logView.scrollToEndOfDocument(nil)
    }

    private func updateButtons() {
        let kind = selectedKind()
        pairButton.isEnabled = (kind == "peer")
        enableButton.isEnabled = (kind == "bond")
        disableButton.isEnabled = (kind == "bond")
        removeButton.isEnabled = (kind == "bond")
        renameButton.isEnabled = (kind == "bond" || kind == "peer")
    }

    private func persistDisabled() {
        UserDefaults.standard.set(Array(disabled), forKey: "disabledAddrs")
    }

    // MARK: 遥控器自定义名字
    private var aliasFile: String {
        let dir = NSHomeDirectory() + "/Library/Application Support/SlideClick"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/aliases.json"
    }

    private func loadAliases() {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: aliasFile)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { return }
        aliases = o
        applyAliases()
    }

    private func saveAliases() {
        if let d = try? JSONSerialization.data(withJSONObject: aliases, options: [.prettyPrinted]) {
            try? d.write(to: URL(fileURLWithPath: aliasFile))
        }
    }

    private func applyAliases() {
        for i in rows.indices {
            if let a = rows[i]["addr"] as? String, let n = aliases[a], !n.isEmpty {
                rows[i]["name"] = n
            }
        }
        table.reloadData()
    }

    @objc private func renameSelected() {
        guard let row = selectedRow(), let addr = row["addr"] as? String else {
            append("· 先在上面的列表里选一只遥控器")
            return
        }
        let current = row["name"] as? String ?? ""
        let alert = NSAlert()
        alert.messageText = "给这只遥控器起个名字"
        alert.informativeText = "地址 \(addr)。改了只影响这台 Mac 的显示，不影响配对。留空则恢复默认。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = current
        field.placeholderString = "例如 TCL 电视遥控器 / 小米遥控器"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty {
                aliases.removeValue(forKey: addr)
            } else {
                aliases[addr] = name
            }
            saveAliases()
            loadAliases()
            append("· 已命名 \(addr) → \(name.isEmpty ? "（默认名称）" : name)")
        }
    }

    /// 确定键：按一下进全屏放映，再按一下退出（以播放时前台程序为准）
    private func toggleSlideshow() {
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let script: String
        if front.contains("Keynote") {
            script = """
        tell application "Keynote"
        if playing then
        stop
        else
        start slideshow
        end if
        end tell
        """
        } else {
            script = """
        tell application "Microsoft PowerPoint"
        if (count of slide show windows) > 0 then
        exit slide show slide show view of slide show window 1
        else
        run slide show slide show settings of active presentation
        end if
        end tell
        """
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { append("放映开关失败：\(error.localizedDescription)"); return }
        DispatchQueue.global().async {
            p.waitUntilExit()
            let text = (try? out.fileHandleForReading.readToEnd()).flatMap { $0.flatMap { String(data: $0, encoding: .utf8) } } ?? ""
            DispatchQueue.main.async {
                self.append("★ 放映开关：" + (text.isEmpty ? "已切换" : text.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
    }

    private func nameFor(_ addr: String) -> String {
        rows.first { ($0["addr"] as? String) == addr && ($0["kind"] as? String) == "bond" }?["name"] as? String ?? addr
    }

    /// 启动某只遥控器：若另一只在跑，先停再起
    private func runRemote(_ addr: String) {
        if let cur = runningAddr, cur != addr {
            bridge.send(["cmd": "stop"])
            append("· 切换：先停 \(nameFor(cur))")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.bridge.send(["cmd": "run", "addr": addr])
            }
        } else {
            bridge.send(["cmd": "run", "addr": addr])
        }
        runButton.isEnabled = false
        stopButton.isEnabled = true
    }

    // MARK: 启动体检（双击运行后先讲清三件事）

    private func maybePrompt() {
    if ProcessInfo.processInfo.environment["SLIDECLICK_NO_PROMPT"] != nil { return } // 截图/自动化时跳过体检弹窗（不影响正常双击启动）
        guard !prompted, dongleReady, bondsDone else { return }
        prompted = true
        let ax = AXIsProcessTrusted()
        if dongleFound && ax && bondsCount > 0 { return }
        if !ax { promptAccessibilityOnce() } // 未授权时先让系统登记本 App

        let name = ProcessInfo.processInfo.processName
        let ok = { (b: Bool) -> String in b ? "✅" : "⛔" }
        var lines: [String] = []
        lines.append(ok(dongleFound) + (dongleFound
            ? " 蓝牙棒：已检测到 \(dongleDesc)"
            : " 蓝牙棒：未检测到 —— 插上任意一支 USB 蓝牙棒（型号不限，CSR8510 这类都行）"))
        lines.append(ok(ax) + (ax
            ? " 辅助功能：已授权，可以发送翻页键"
            : " 辅助功能：未授权 —— 点下面「在 Finder 里显示本 App」，把 Finder 里高亮的「\(Bundle.main.bundleURL.deletingPathExtension().lastPathComponent)」直接拖进「辅助功能」列表（或点列表左下角「+」选中它）；勾上后回本窗口点「开始翻页」\n（本 App 现在就在：\(Bundle.main.bundlePath) —— 放哪都能用，不依赖这个目录）"))
        lines.append(ok(bondsCount > 0) + (bondsCount > 0
            ? " 遥控器：已配对 \(bondsCount) 只"
            : " 遥控器：还没配对 —— 点「扫描周边」→ 选中「待配对」行 →「添加选中（配对）」"))

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "开始前，先过这三关"
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "知道了")
        alert.addButton(withTitle: "打开辅助功能设置")
        alert.addButton(withTitle: "在 Finder 里显示本 App")
        if let w = window {
            alert.beginSheetModal(for: w) { resp in
                if resp == .alertSecondButtonReturn { self.openAccessibilitySettings() }
                if resp == .alertThirdButtonReturn { self.revealSelfInFinder() }
            }
        } else {
            alert.runModal()
        }
    }

    private func openAccessibilitySettings() {
        // 关键：先让系统弹一次授权框，App 才会被登记进「辅助功能」列表（否则列表里根本找不到它）
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(u)
        }
    }

    private func revealSelfInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    private func promptAccessibilityOnce() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    // MARK: 动作

    @objc private func startRun() {
        if let cur = runningAddr {
            append("· 已经在翻页：\(nameFor(cur))")
            return
        }
        let chosen = selectedBond() ?? enabledBonds().first?["addr"] as? String
        guard let addr = chosen else {
            append("! 没有可用的遥控器（都被停用了）")
            return
        }
        append("· 目标 \(nameFor(addr))")
        runRemote(addr)
    }

    @objc private func stopRun() {
        bridge.send(["cmd": "stop"])
        runButton.isEnabled = true
        stopButton.isEnabled = false
    }

    @objc private func refresh() {
        bridge.send(["cmd": "list"])
        bridge.send(["cmd": "probe"])
        prompted = false  // 允许重新体检：如果这次还是没插棒，会再提示一次
    }

    @objc private func scan() {
        if runningAddr != nil {
            bridge.send(["cmd": "stop"])
            runButton.isEnabled = true
            stopButton.isEnabled = false
        }
        append("· 开始扫描（约 10 秒）")
        bridge.send(["cmd": "scan"])
    }

    @objc private func enableSelected() {
        guard let row = selectedRow(), (row["kind"] as? String) == "bond",
              let addr = row["addr"] as? String else { return }
        disabled.remove(addr)
        persistDisabled()
        table.reloadData()
        if runningAddr == addr {
            append("· \(nameFor(addr)) 已是开启状态")
        } else {
            append("· 打开 \(nameFor(addr))")
            runRemote(addr)
        }
    }

    @objc private func disableSelected() {
        guard let row = selectedRow(), (row["kind"] as? String) == "bond",
              let addr = row["addr"] as? String else { return }
        disabled.insert(addr)
        persistDisabled()
        table.reloadData()
        if runningAddr == addr {
            bridge.send(["cmd": "stop"])
            runButton.isEnabled = true
            stopButton.isEnabled = false
            append("· 停止 \(nameFor(addr))")
        } else {
            append("· 停用 \(nameFor(addr))（不再参与翻页）")
        }
    }

    @objc private func tableDoubleClick() {
        let r = table.clickedRow
        guard r >= 0, r < rows.count else { return }
        let kind = rows[r]["kind"] as? String ?? ""
        if kind == "bond" {
            if disabled.contains(rows[r]["addr"] as? String ?? "") { enableSelected() } else { disableSelected() }
        }
    }

    @objc private func pairSelected() {
        guard let row = selectedRow(), (row["kind"] as? String) == "peer" else { return }
        bridge.send([
            "cmd": "pair",
            "addr": row["addr"] as? String ?? "",
            "addr_type": row["addr_type"] as? String ?? "public",
            "name": row["name"] as? String ?? "遥控器",
        ])
    }

    @objc private func removeSelected() {
        guard let row = selectedRow(), (row["kind"] as? String) == "bond" else { return }
        let name = row["name"] as? String ?? ""
        let addr = row["addr"] as? String ?? ""
        let alert = NSAlert()
        alert.messageText = "删除绑定 \(name)？"
        alert.informativeText = "\(addr)\n删除前会自动备份 ble-bonds.json。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            if runningAddr == addr { bridge.send(["cmd": "stop"]) }
            disabled.remove(addr)
            persistDisabled()
            bridge.send(["cmd": "remove", "addr": addr])
        }
    }

    private func selectedRow() -> [String: Any]? {
        let r = table.selectedRow
        guard r >= 0, r < rows.count else { return nil }
        return rows[r]
    }

    private func selectedKind() -> String {
        selectedRow()?["kind"] as? String ?? ""
    }

    private func selectedBond() -> String? {
        guard let r = selectedRow(), (r["kind"] as? String) == "bond" else { return nil }
        return r["addr"] as? String
    }

    private func enabledBonds() -> [[String: Any]] {
        rows.filter { ($0["kind"] as? String) == "bond" && !disabled.contains($0["addr"] as? String ?? "") }
    }

    // MARK: 使用说明

    @objc private func showHelp() {
        if let w = helpWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 660),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.title = "使用说明 · 翻页笔"
        w.isReleasedWhenClosed = false
        w.center()

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: 660))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 660))
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        tv.textContainerInset = NSSize(width: 18, height: 16)
        tv.textStorage?.setAttributedString(helpText())
        scroll.documentView = tv
        w.contentView?.addSubview(scroll)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        helpWindow = w
    }

    private func helpText() -> NSAttributedString {
        let raw = """
        ## SlideClick 是干什么的
        把电视 / 机顶盒的蓝牙遥控器当成 PowerPoint 翻页笔：插一支 USB 蓝牙棒，遥控器上的方向键、确定键就直接变成翻页键。不用装驱动，不接管系统蓝牙，也不依赖任何遥控器软件。

        ## 开始前：三个条件，缺一不可
        1. 蓝牙棒插上。插任意一支 USB 蓝牙棒都行（型号不限，常见的有 CSR8510 / 0A12:0001 这类）。界面左上角会实时显示「蓝牙棒：已检测到 · 型号」或「蓝牙棒：未检测到」，没有棒子就连不上遥控器。
        2. 辅助功能授权。先把 App 放到你最终要放的位置（推荐拖进「应用程序」文件夹），再授权：系统设置 → 隐私与安全性 → 辅助功能 → 点左下角「+」选中本 App，或者点本窗口里「在 Finder 里显示本 App」，把 Finder 里高亮的图标直接拖进那个列表。没开时日志里能看到「→ 下一页」，但 PowerPoint 不会动。
           App 放哪都能跑（不依赖某个固定目录），但授权之后不要再移动它 —— 系统按路径认 App，挪了位置要重新勾一次。
        3. 配对一次。绑定信息存在每台电脑本地，不随 App 拷贝。打开 App → 扫描周边（约 10 秒）→ 选中蓝色的「待配对」行 → 点「添加选中（配对）」。遥控器按任意键唤醒即可；扫不到就按它的说明书让它进入配对广播。

        ## 第一次打开
        自签名 App，苹果没有给它盖章：在 Finder 里右键点图标 → 选「打开」→ 弹窗里再点一次「打开」，之后双击就正常了。
        若提示「已损坏，应移到废纸篓」，不是文件坏了，是传输时加了隔离标记。在 App 所在目录打开终端执行：
            xattr -dr com.apple.quarantine "SlideClick.app"
        只清这一个 App 的标记，不改任何系统安全设置。

        ## 日常使用
        · 开始翻页：用选中（或第一只已启用）的遥控器接管按键。
        · 停止：松开蓝牙棒，按键不再投递。
        · 启用选中 / 停用选中：单独开关某一只遥控器。正在翻页时点另一只「启用选中」，会先停旧的那只、约 1.2 秒后连新的。
        · 双击表格里的一行 = 快速开 / 停。
        · 关窗口即退出程序并释放蓝牙棒；点 Dock 图标会重新打开窗口。
        · 本程序与 10RemoteHub 不能同时运行——蓝牙棒同一时间只能被一个程序占用。

        ## 键位
        上 / 左 → PageUp（上一页）
        下 / 右 → PageDown（下一页）
        确定 → PageDown（下一页）
        菜单 → Esc（退出放映）
        语音 → B（黑屏开 / 关）

        ## 遇到问题
        · 日志有「→ 下一页」但 PPT 不动 → 辅助功能没授权（见上面第 2 条）。
        · 扫不到遥控器 → 先按任意键唤醒，靠近电脑，必要时让它进入配对广播。
        · 状态显示「已断开」→ 遥控器睡了，按任意键唤醒，程序会自动重连。
        · 显示的名字不对 → 选中后「改名选中」自己起名，名字存在本机 aliases.json，不影响配对。
        · 绑错了想删 → 选中后「删除选中」，删前会自动备份成 ble-bonds.json.bak-<时间戳>。
        · 想改键位 → 改源码 src/ppt_remote.rs 里的 map_key()，重新编译。

        ## 隐私
        不录音、不联网、不上传任何数据，只读遥控器按键。绑定信息在：
            ~/Library/Application Support/RemoteHub/ble-bonds.json
        权限 0600，只有当前用户可读。
        """
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3.5
        para.paragraphSpacing = 4
        let body = NSFont.systemFont(ofSize: 13)
        let head = NSFont.systemFont(ofSize: 15, weight: .semibold)
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        for line in raw.components(separatedBy: "\n") {
            var attrs: [NSAttributedString.Key: Any] = [.font: body, .paragraphStyle: para, .foregroundColor: NSColor.labelColor]
            var text = line
            if line.hasPrefix("## ") {
                text = String(line.dropFirst(3))
                attrs[.font] = head
                attrs[.foregroundColor] = NSColor.controlAccentColor
                text = "\n" + text
            } else if line.hasPrefix("    ") && !line.hasPrefix("·") {
                text = String(line.dropFirst(4))
                attrs[.font] = mono
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
                text = "    " + text
            }
            out.append(NSAttributedString(string: text + "\n", attributes: attrs))
        }
        return out
    }

    // MARK: 表格代理

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let r = rows[row]
        let id = col?.identifier.rawValue ?? ""
        let isPeer = (r["kind"] as? String) == "peer"
        let addr = r["addr"] as? String ?? ""
        var text = ""
        var color: NSColor = .labelColor

        switch id {
        case "名称":
            text = (r["name"] as? String) ?? ""
            if !isPeer && disabled.contains(addr) { color = .tertiaryLabelColor }
        case "地址":
            text = addr
            color = .secondaryLabelColor
        case "开关":
            if isPeer {
                text = "—"
                color = .secondaryLabelColor
            } else if runningAddr == addr {
                text = "● 翻页中"
                color = .systemGreen
            } else if disabled.contains(addr) {
                text = "○ 已停用"
                color = .tertiaryLabelColor
            } else {
                text = "● 已启用"
                color = .systemBlue
            }
        default:
            if isPeer {
                let rssi = r["rssi"] as? Int ?? 0
                let hid = (r["hid"] as? Bool ?? false) ? "HID" : "无HID"
                text = "待配对 · \(hid) · \(rssi) dBm"
                color = .systemBlue
            } else {
                text = "已绑定 · " + ((r["addr_type"] as? String) ?? "public")
                color = .secondaryLabelColor
            }
        }
        let cell = NSTextField(labelWithString: text)
        cell.font = .systemFont(ofSize: 12)
        cell.textColor = color
        return cell
    }

    func tableViewSelectionDidChange(_ n: Notification) { updateButtons() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
