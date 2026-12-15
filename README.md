# SlideClick · 翻页笔

把**电视 / 机顶盒的蓝牙遥控器**改造成 PPT 翻页笔：用一支 USB 蓝牙棒直连遥控器读按键，翻译成 PowerPoint / Keynote 的翻页键。macOS 原生小工具，不需要装驱动，不接管系统蓝牙，也不依赖任何商业遥控器软件。

**不想自己编译？直接下 [Releases](https://github.com/ershixiongdi-spec/slideclick/releases) 里的通用版 zip（v1.3 起一个包里两版 App）。**

## 两个版本（v1.3）

- **SlideClick.app**：通用版。适合 `0416:0301` 这类标准 BLE HID 遥控器，配对后直连、按键表固定，开箱即翻页。
- **SlideClickATV.app**：Apple TV Siri Remote 版（Model A2854 等，走苹果私有厂商 HID 报告页 0xFF00）。这类遥控器没有标准按键表，所以先要**抓包建键表**：面板上「上 / 下 / 确定 / 返回 / 放映键」逐个采一次，程序把键表和「翻页开关」记进 `~/Library/Application Support/SlideClickATV/config.json`，之后打开就自动载入键表并自动连接，不用再抓。
  - 实测键表：上 `0002`、下 `0008`、确定 `0800`、返回 `4000`（rid=251，2 字节，`0000` 为松开帧）。
  - 「放映键」用于一键进/出全屏放映（PowerPoint 走 `run slide show` / `exit slide show`，Keynote 走 `start/stop slideshow`）。
  - 遥控器广播地址每次随机（RPA 轮换），所以是"扫描 → 配对 → 按键"按需连，断了自己重连。

![界面](docs/screenshot.png)

## 它能做什么

- **蓝牙棒直连**：走 USB-HCI，程序自己完成 BLE 绑定、GATT 发现、HID 报告解析，全程不碰系统蓝牙（所以系统蓝牙被占用、甚至本机没有蓝牙控制器都能用）。
- **按键 → 翻页**：上/左 = PageUp，下/右 = PageDown，菜单 = Esc，语音键 = B（黑屏）。
- **确定键 = 放映开关**：按一下进全屏放映，再按一下退出（PowerPoint / Keynote 自动识别）。
- **多只遥控器，单独开关**：每只遥控器有自己的开关状态（翻页中 / 已启用 / 已停用），可以随时切换，停用的不参与翻页。
- **图形调试界面**：实时显示原始键值（`hid:7:81`）、映射结果、连接与电量状态，方便给自己手上的遥控器补键位。
- **启动体检**：双击运行后先查三件事——蓝牙棒是否插上、辅助功能是否授权、遥控器是否已配对；哪项不满足就直接弹窗说清，左上角常驻显示「蓝牙棒：已检测到 / 未检测到」。
- **自定义名字**：列表里的名字认错（例如 TCL 遥控器被识别成 Apple TV）可以选中后「改名选中」，别名按蓝牙地址存在 `~/Library/Application Support/SlideClick/aliases.json`。
- **界面里配对/删除**：扫描周边 BLE 设备、配对、删除绑定，删除前自动备份绑定文件。


## 实测遥控器

| 实物 | 型号 / 识别 | 用哪版 | 状态 |
| --- | --- | --- | --- |
| <img src="docs/remotes/tcl-0416-0301.jpg" width="120"> | TCL 蓝牙遥控器 `0416:0301`（12 键，标准 HID） | SlideClick.app | ✅ 稳定翻页 |
| <img src="docs/remotes/xiaomi-mi-rc.jpg" width="120"> | 小米遥控器（MI RC，`08:EB:29:9B:8E:73`） | SlideClick.app | 可配对，键值待补 |
| <img src="docs/remotes/apple-tv-siri-remote.jpg" width="120"> | Apple TV Siri Remote（Model A2854，厂商页 `0xFF00`，rid 251） | SlideClickATV.app | ✅ 抓包后可用（上/下/确定/返回/放映键） |

> Apple TV 这支遥控器的 `◱`（电视/电脑图标）键就是 SlideClickATV 里的「放映键」：一下进全屏放映，再一下退出。

## 系统要求

- macOS 11 或更新（Intel / Apple 芯片均可）
- 一支 USB 蓝牙棒（型号不限，CSR8510 / `0A12:0001` 这类几十块的小 U 盘最常见）。程序会识别已知型号，也认「USB 设备类 = 无线控制器/蓝牙」的任何棒子，界面左上角实时显示是否检测到
- 目标遥控器：本项目实测 `0416:0301`（TCL 运营商 BLE 遥控器，12 键）。其它 BLE HID 遥控器大概率也能用，键值可能不同，按键调试面板里能直接看到。

## 构建

需要 Xcode Command Line Tools 和 Rust stable（`rustup`）。

```bash
./build.sh          # 克隆上游依赖并编译，产物在 dist/SlideClick.app
```

`build.sh` 会把上游 [10RemoteHub](https://github.com/yizhixiaoheigou/10RemoteHub) 浅克隆到 `.upstream/`，借用其中的 `remotehub-ble-hci-direct` 库（USB-HCI 驱动蓝牙棒、BLE 绑定与 GATT 发现、HID 报告解析三层），再把本仓库的 `src/ppt_remote.rs` 编译成后端、`ui/main.swift` 编译成界面，组装成 `.app` 并做本地自签名。

## 使用

1. **首次打开**：Finder 里右键点 `SlideClick.app` → 打开 → 再确认一次（本地自签名，苹果没盖章，属正常现象）。
2. **授权合成按键**：先把 App 放到最终位置（推荐「应用程序」文件夹，App 本身自包含、不依赖固定目录），再到系统设置 → 隐私与安全性 → 辅助功能，点左下角 `+` 选中 SlideClick.app；也可点 App 弹窗里的「在 Finder 里显示本 App」，把高亮的图标直接拖进列表。没有这一步，日志里能看到 `→ 下一页` 但 PPT 不动。授权后别再移动 App，macOS 按路径认程序，挪了位置需要重新勾一次。
3. **配对遥控器**：打开 App → 扫描周边（约 10 秒）→ 选中带蓝色「待配对」的行 → 添加选中（配对）。遥控器按任意键唤醒即可；扫不到就按它的说明书让它进入配对广播。
4. **翻页**：点「开始翻页」，PPT 全屏放映，按遥控器即可。

界面右下角有 **「使用说明 ?」** 按钮，点开就是这份上手指南（开始前三个条件、首次打开、日常使用、键位、排障、隐私），离线可看：

![使用说明](docs/manual.png)

如果本机也装了 10RemoteHub，请先退出——蓝牙棒同一时间只能被一个进程占用。

## 键位

| 遥控器键 | 发出 |
|---|---|
| 上 / 左 | PageUp（上一页） |
| 下 / 右 | PageDown（下一页） |
| 确定 | PageDown（下一页） |
| 菜单 | Esc（退出放映） |
| 语音 | B（黑屏开/关） |

改键位：编辑 `src/ppt_remote.rs` 里的 `map_key()`，重新 `./build.sh`。

## 内部结构

```
src/ppt_remote.rs   后端：蓝牙棒直连 + 按键映射 + CGEvent 投递；
                    另有一套 serve 模式（stdin/stdout JSON 行）供界面调用
ui/main.swift       界面：AppKit 纯代码，单窗口，表格 + 调试日志
ui/icon/            应用图标与界面上那个小头像
build.sh            一键构建
```

后端模式：

```bash
./dist/SlideClick.app/Contents/Resources/ppt-remote list     # 列出绑定
./dist/SlideClick.app/Contents/Resources/ppt-remote run      # 命令行直接当翻页笔
./dist/SlideClick.app/Contents/Resources/ppt-remote debug    # 只打印按键不投递
./dist/SlideClick.app/Contents/Resources/ppt-remote serve    # JSON 桥（界面用这个）
```

绑定信息与 10RemoteHub 共用 `~/Library/Application Support/RemoteHub/ble-bonds.json`（权限 0600），所以两边的配对可以互相复用；也可以设置 `REMOTEHUB_CONFIG_DIR` 指向别处。

## 已知限制

- 只做了按键映射，没做语音：这只 `0416:0301` 的语音音频要主机先发私有命令才开流，本项目不涉及（详见 `docs/voice-note.md`）。
- 按键投递需要辅助功能授权；macOS 不允许静默获得。
- 界面是自签名 App，分发时对方第一次要右键打开。

## 许可

MIT，见 [LICENSE](LICENSE)。借用上游 [10RemoteHub](https://github.com/yizhixiaoheigou/10RemoteHub) 的 MIT 代码，归属说明见 [NOTICE](NOTICE)。
