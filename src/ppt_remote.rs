//! PPT 翻页笔：蓝牙棒直连遥控器读按键，翻译成翻页键投给系统。
//! 另带终端菜单：扫描 / 配对添加 / 删除绑定 / 调试打印。

use remotehub_ble_hci_direct::collector::{BleDiscoveredPeer, BleDongleCollector};
use remotehub_core::source::SourceEvent;
use serde_json::{json, Value};
use std::io::{self, Write};
use std::os::raw::c_void;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

// macOS 虚拟键码
const VK_PAGEUP: u16 = 0x74;
const VK_PAGEDOWN: u16 = 0x79;
const VK_ESC: u16 = 0x35;
const VK_B: u16 = 0x0B; // 黑屏

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn CGEventCreateKeyboardEvent(source: *mut c_void, virtual_key: u16, key_down: bool) -> *mut c_void;
    fn CGEventPost(tap: u32, event: *mut c_void);
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(cf: *mut c_void);
}

fn tap_key(vk: u16) {
    unsafe {
        let down = CGEventCreateKeyboardEvent(std::ptr::null_mut(), vk, true);
        if down.is_null() {
            return;
        }
        CGEventPost(0, down);
        CFRelease(down);
        let up = CGEventCreateKeyboardEvent(std::ptr::null_mut(), vk, false);
        if up.is_null() {
            return;
        }
        CGEventPost(0, up);
        CFRelease(up);
    }
}

/// `hid:7:<十进制码>` → 翻页动作
fn key_action(trigger: &str) -> Option<(&'static str, u16)> {
    // 苹果 Siri Remote（A2854）：厂商 HID 报告，rid=251，2 字节按键码
    if let Some(code) = trigger.strip_prefix("raw:251:") {
        return match code {
            "0002" => Some(("上一页", VK_PAGEUP)),
            "0008" => Some(("下一页", VK_PAGEDOWN)),
            "0800" => Some(("下一页", VK_PAGEDOWN)),
            "4000" => Some(("退出放映", VK_ESC)),
            _ => None,
        };
    }
    let mut parts = trigger.split(':');
    if parts.next()? != "hid" || parts.next()? != "7" {
        return None;
    }
    let code: u32 = parts.next()?.parse().ok()?;
    Some(match code {
        0x52 => ("上一页", VK_PAGEUP),
        0x50 => ("上一页", VK_PAGEUP),
        0x51 => ("下一页", VK_PAGEDOWN),
        0x4F => ("下一页", VK_PAGEDOWN),
        0x28 => ("放映开关", 0),
        0x65 => ("退出放映", VK_ESC),
        0x3E => ("黑屏", VK_B),
        _ => return None,
    })
}

fn config_dir() -> PathBuf {
    std::env::var("REMOTEHUB_CONFIG_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| {
            PathBuf::from(std::env::var("HOME").unwrap_or_default())
                .join("Library/Application Support/RemoteHub")
        })
}

fn bonds_path(dir: &Path) -> PathBuf {
    dir.join("ble-bonds.json")
}

#[derive(Clone)]
struct Bond {
    addr: String,
    name: String,
    addr_type: String,
    last: u64,
}

fn list_bonds(dir: &Path) -> Vec<Bond> {
    let mut out = Vec::new();
    let Ok(raw) = std::fs::read_to_string(bonds_path(dir)) else {
        return out;
    };
    let Ok(v) = serde_json::from_str::<Value>(&raw) else {
        return out;
    };
    if let Some(map) = v.get("bonds").and_then(|b| b.as_object()) {
        for (k, b) in map {
            out.push(Bond {
                addr: b
                    .get("address")
                    .and_then(|x| x.as_str())
                    .unwrap_or(k)
                    .to_string(),
                name: b
                    .get("name")
                    .and_then(|x| x.as_str())
                    .unwrap_or("(未命名)")
                    .to_string(),
                addr_type: b
                    .get("address_type")
                    .and_then(|x| x.as_str())
                    .unwrap_or("public")
                    .to_string(),
                last: b.get("last_used_ms").and_then(|x| x.as_u64()).unwrap_or(0),
            });
        }
    }
    out.sort_by(|a, b| b.last.cmp(&a.last));
    out
}

fn remove_bond(dir: &Path, needle: &str) -> Result<String, String> {
    let path = bonds_path(dir);
    let raw = std::fs::read_to_string(&path).map_err(|e| format!("读绑定文件失败：{e}"))?;
    let mut v: Value = serde_json::from_str(&raw).map_err(|e| format!("绑定文件格式异常：{e}"))?;
    let map = v
        .get_mut("bonds")
        .and_then(|b| b.as_object_mut())
        .ok_or_else(|| "绑定文件里没有 bonds 字段".to_string())?;
    let hit = map
        .iter()
        .find(|(k, b)| {
            k.as_str().eq_ignore_ascii_case(needle)
                || b.get("address")
                    .and_then(|x| x.as_str())
                    .is_some_and(|a| a.eq_ignore_ascii_case(needle))
                || b.get("name").and_then(|x| x.as_str()) == Some(needle)
        })
        .map(|(k, _)| k.clone());
    let Some(key) = hit else {
        return Err(format!("没有找到匹配 `{needle}` 的绑定"));
    };
    let name = map
        .get(&key)
        .and_then(|b| b.get("name"))
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_string();
    map.remove(&key);
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let backup = dir.join(format!("ble-bonds.json.bak-{stamp}"));
    std::fs::copy(&path, &backup).map_err(|e| format!("备份失败：{e}"))?;
    let pretty = serde_json::to_vec_pretty(&v).map_err(|e| format!("序列化失败：{e}"))?;
    std::fs::write(&path, pretty).map_err(|e| format!("写绑定文件失败：{e}"))?;
    Ok(format!("已删除 {name}（{key}），备份在 {}", backup.display()))
}

fn app_running() -> bool {
    Command::new("ps")
        .args(["-Ao", "comm"])
        .output()
        .map(|o| {
            String::from_utf8_lossy(&o.stdout).contains("10RemoteHub.app/Contents/MacOS/10RemoteHub")
        })
        .unwrap_or(false)
}

fn new_collector(dir: PathBuf) -> BleDongleCollector {
    BleDongleCollector::spawn_with_source(dir, |_sid, _ev| {})
}

fn read_line() -> String {
    let mut s = String::new();
    let _ = io::stdin().read_line(&mut s);
    s.trim().to_string()
}

fn pause() {
    print!("回车返回…");
    let _ = io::stdout().flush();
    read_line();
}

fn cmd_list(dir: &Path) {
    let bonds = list_bonds(dir);
    if bonds.is_empty() {
        println!("还没有任何绑定记录，用菜单 5) 添加。");
        return;
    }
    println!("已绑定遥控器（按最近使用排序）：");
    for (i, b) in bonds.iter().enumerate() {
        let ago = if b.last == 0 {
            "未知".to_string()
        } else {
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0);
            format!("{} 分钟前", now.saturating_sub(b.last) / 60_000)
        };
        println!(
            "  {}) {:<16} {}  [{}, {}]",
            i + 1,
            b.name,
            b.addr,
            b.addr_type,
            ago
        );
    }
}

fn cmd_scan(dir: &Path) -> Vec<BleDiscoveredPeer> {
    if app_running() {
        println!("警告：10RemoteHub 正在运行，蓝牙棒会被它占用，请先退出它。");
    }
    let c = new_collector(dir.to_path_buf());
    println!("扫描 10 秒，请按一下遥控器任意键让它广播…");
    match c.scan_peers(10_000) {
        Ok(peers) => {
            if peers.is_empty() {
                println!("没扫到任何 BLE 设备。");
            } else {
                println!("扫到 {} 个：", peers.len());
                for (i, p) in peers.iter().enumerate() {
                    println!(
                        "  {}) {:<18} {}  rssi={:<4} HID={} score={}",
                        i + 1,
                        p.name,
                        p.address,
                        p.rssi,
                        p.has_hid_uuid,
                        p.score
                    );
                }
            }
            peers
        }
        Err(e) => {
            println!("扫描失败：{e}");
            if !app_running() {
                println!("提示：确认蓝牙棒已插好；同一次插入只自动尝试一次，可拔下重插。");
            }
            Vec::new()
        }
    }
}

fn cmd_add(dir: &Path) {
    let peers = cmd_scan(dir);
    if peers.is_empty() {
        return;
    }
    print!("输入序号配对（回车取消）：");
    let _ = io::stdout().flush();
    let input = read_line();
    let Ok(idx) = input.parse::<usize>() else {
        println!("已取消。");
        return;
    };
    let Some(p) = peers.get(idx.saturating_sub(1)) else {
        println!("序号超出范围。");
        return;
    };
    println!("正在配对 {} ({})…", p.name, p.address);
    let c = new_collector(dir.to_path_buf());
    match c.connect_peer(p.address.clone(), p.address_type.clone(), p.name.clone()) {
        Ok(b) => println!(
            "配对成功，绑定已保存：{}  {}\n之后菜单 1) 或 `run` 就能直接用它翻页。",
            p.name, b.address
        ),
        Err(e) => println!(
            "配对失败：{e}\n提示：让遥控器进入配对模式（多数是同时按住两个键几秒）后重试。"
        ),
    }
}

fn cmd_remove(dir: &Path) {
    let bonds = list_bonds(dir);
    if bonds.is_empty() {
        println!("没有可删除的绑定。");
        return;
    }
    for (i, b) in bonds.iter().enumerate() {
        println!("  {}) {:<16} {}", i + 1, b.name, b.addr);
    }
    print!("输入序号或地址（回车取消）：");
    let _ = io::stdout().flush();
    let input = read_line();
    if input.is_empty() {
        println!("已取消。");
        return;
    }
    let needle = input
        .parse::<usize>()
        .ok()
        .and_then(|i| bonds.get(i.saturating_sub(1)).map(|b| b.addr.clone()))
        .unwrap_or_else(|| input.clone());
    match remove_bond(dir, &needle) {
        Ok(msg) => println!("{msg}"),
        Err(e) => println!("{e}"),
    }
}

fn run_loop(dir: PathBuf, target: Option<String>, debug: bool) {
    if app_running() {
        println!("警告：10RemoteHub 还在运行，蓝牙棒只能被一个程序占用，请先退出它。");
    }
    let collector = BleDongleCollector::spawn_with_source(dir, move |_sid, ev| match ev {
        SourceEvent::Key { trigger, down, raw_packet } => {
            if debug {
                println!("按键 {} {}", trigger, if down { "按下" } else { "松开" });
                if let Some(rp) = raw_packet.as_ref() {
                    let hex = if down { &rp.press_hex } else { &rp.release_hex };
                    if !hex.is_empty() {
                        println!("   原始报文 rid={} {}", rp.report_id.map(|r| r.to_string()).unwrap_or_else(|| "-".into()), hex);
                    }
                }
                if down {
                    match key_action(&trigger) {
                        Some((label, _)) => println!("   → {label}"),
                        None => println!("   → 未映射"),
                    }
                }
            } else if down {
                if let Some((label, vk)) = key_action(&trigger) {
                    println!("{trigger} → {label}");
                    tap_key(vk);
                }
            }
        }
        SourceEvent::StatusChanged(st) => println!("状态：按键通道 {:?}", st.keys),
        SourceEvent::Battery(level) => println!("遥控器电量 {level}%"),
        SourceEvent::Disconnected => println!("遥控器断开，等待重连…（按一下遥控器任意键唤醒）"),
        _ => {}
    });
    if let Some(addr) = target {
        println!("目标遥控器 {addr}");
        collector.set_preferred_address(Some(addr));
    }
    println!("运行中，Ctrl+C 结束。\n");
    loop {
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn menu(dir: &Path) {
    loop {
        println!();
        println!("=== PPT 翻页笔（蓝牙棒直连） ===");
        let bonds = list_bonds(dir);
        if let Some(b) = bonds.first() {
            println!("最近使用的遥控器：{}  {}", b.name, b.addr);
        }
        println!("  1) 开始翻页");
        println!("  2) 调试模式（只打印按键，不投递）");
        println!("  3) 列出已绑定遥控器");
        println!("  4) 扫描周边遥控器");
        println!("  5) 添加（配对）遥控器");
        println!("  6) 删除已绑定遥控器");
        println!("  q) 退出");
        print!("选择：");
        let _ = io::stdout().flush();
        match read_line().as_str() {
            "1" => run_loop(dir.to_path_buf(), bonds.first().map(|b| b.addr.clone()), false),
            "2" => run_loop(dir.to_path_buf(), bonds.first().map(|b| b.addr.clone()), true),
            "3" => {
                cmd_list(dir);
                pause();
            }
            "4" => {
                cmd_scan(dir);
                pause();
            }
            "5" => {
                cmd_add(dir);
                pause();
            }
            "6" => {
                cmd_remove(dir);
                pause();
            }
            "q" | "Q" => return,
            _ => {}
        }
    }
}

// ---------- 图形界面用的 JSON 桥 ----------

fn emit(v: Value) {
    static OUT: Mutex<()> = Mutex::new(());
    let _guard = OUT.lock().unwrap_or_else(|e| e.into_inner());
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{v}");
    let _ = out.flush();
}

fn bonds_json(dir: &Path) -> Vec<Value> {
    list_bonds(dir)
        .into_iter()
        .map(|b| json!({"addr": b.addr, "name": b.name, "addr_type": b.addr_type, "last": b.last}))
        .collect()
}

/// 现场枚举 USB 蓝牙棒：已知 VID:PID，或设备类 0xE0/0x01/0x01（Bluetooth）
fn dongle_json() -> Value {
    let mut items = Vec::new();
    if let Ok(devs) = nusb::list_devices() {
        for d in devs {
            let vid = d.vendor_id();
            let pid = d.product_id();
            let known = remotehub_ble_hci_direct::hci_proto::is_known_external_bt_dongle(vid, pid);
            let bt_class = d.class() == 0xE0 && d.subclass() == 0x01 && d.protocol() == 0x01;
            if known || bt_class {
                items.push(json!({
                    "vid": format!("{:04X}", vid),
                    "pid": format!("{:04X}", pid),
                    "name": d.product_string().unwrap_or("USB 蓝牙棒"),
                    "known": known
                }));
            }
        }
    }
    json!({"ev": "dongle", "found": !items.is_empty(), "items": items})
}

/// stdin 收 JSON 命令，stdout 吐 JSON 事件；给 Swift 界面用。
fn serve(dir: PathBuf) {
    use std::io::BufRead;
    emit(json!({"ev": "hello", "text": "蓝牙棒桥接已启动"}));
    emit(dongle_json());
    emit(json!({"ev": "bonds", "items": bonds_json(&dir)}));
    let mut collector: Option<BleDongleCollector> = None;
    for line in io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let v: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(e) => {
                emit(json!({"ev": "error", "text": format!("命令不是合法 JSON：{e}")}));
                continue;
            }
        };
        let cmd = v.get("cmd").and_then(|c| c.as_str()).unwrap_or("");
        match cmd {
            "list" => emit(json!({"ev": "bonds", "items": bonds_json(&dir)})),
            "probe" => emit(dongle_json()),
            "scan" => {
                if app_running() {
                    emit(json!({"ev": "error", "text": "10RemoteHub 正在运行，蓝牙棒被它占用，请先退出"}));
                }
                if collector.is_none() {
                    collector = Some(new_collector(dir.clone()));
                }
                emit(json!({"ev": "msg", "text": "扫描中，请按一下遥控器任意键让它广播"}));
                let ms = v
                    .get("ms")
                    .and_then(|x| x.as_u64())
                    .map(|m| m.clamp(1_000, 10_000))
                    .unwrap_or(10_000);
                let res = collector.as_ref().unwrap().scan_peers(ms);
                match res {
                    Ok(ps) => {
                        let items: Vec<Value> = ps
                            .iter()
                            .map(|p| {
                                json!({
                                    "addr": p.address, "name": p.name, "addr_type": p.address_type,
                                    "rssi": p.rssi, "hid": p.has_hid_uuid, "score": p.score
                                })
                            })
                            .collect();
                        emit(json!({"ev": "peers", "items": items}));
                    }
                    Err(e) => emit(json!({"ev": "error", "text": e})),
                }
            }
            "pair" => {
                let addr = v.get("addr").and_then(|x| x.as_str()).unwrap_or("").to_string();
                let at = v
                    .get("addr_type")
                    .and_then(|x| x.as_str())
                    .unwrap_or("public")
                    .to_string();
                let name = v
                    .get("name")
                    .and_then(|x| x.as_str())
                    .unwrap_or("遥控器")
                    .to_string();
                if collector.is_none() {
                    collector = Some(new_collector(dir.clone()));
                }
                emit(json!({"ev": "msg", "text": format!("正在配对 {addr} …")}));
                match collector.as_ref().unwrap().connect_peer(addr, at, name) {
                    Ok(b) => {
                        emit(json!({"ev": "msg", "text": format!("配对成功：{}", b.address)}));
                        emit(json!({"ev": "bonds", "items": bonds_json(&dir)}));
                    }
                    Err(e) => emit(json!({"ev": "error", "text": e})),
                }
            }
            "remove" => {
                let addr = v.get("addr").and_then(|x| x.as_str()).unwrap_or("").to_string();
                match remove_bond(&dir, &addr) {
                    Ok(m) => {
                        emit(json!({"ev": "msg", "text": m}));
                        emit(json!({"ev": "bonds", "items": bonds_json(&dir)}));
                    }
                    Err(e) => emit(json!({"ev": "error", "text": e})),
                }
            }
            "run" => {
                let addr = v.get("addr").and_then(|x| x.as_str()).map(|s| s.to_string());
                collector = None; // 先释放再按目标重建
                emit(json!({"ev": "msg", "text": "开始翻页：按键会直接投递到系统"}));
                collector = Some(BleDongleCollector::spawn_with_source(
                    dir.clone(),
                    move |_sid, ev| match ev {
                        SourceEvent::Key { trigger, down, raw_packet } => {
                            let label = key_action(&trigger);
                            if down {
                                if let Some((_, vk)) = label {
                                    if vk != 0 { tap_key(vk); }
                                }
                            }
                            let hex = raw_packet.as_ref().map(|rp| {
                                if down { rp.press_hex.clone() } else { rp.release_hex.clone() }
                            }).unwrap_or_default();
                            let rid = raw_packet.as_ref().and_then(|rp| rp.report_id);
                            emit(json!({
                                "ev": "key", "trigger": trigger, "down": down,
                                "label": label.map(|(l, _)| l).unwrap_or(""),
                                "hex": hex, "rid": rid
                            }));
                        }
                        SourceEvent::StatusChanged(st) => {
                            emit(json!({"ev": "status", "keys": format!("{:?}", st.keys)}))
                        }
                        SourceEvent::Battery(level) => {
                            emit(json!({"ev": "battery", "level": level}))
                        }
                        SourceEvent::Disconnected => {
                            emit(json!({"ev": "disconnected", "text": "遥控器断开，等待重连"}))
                        }
                        _ => {}
                    },
                ));
                if let Some(a) = addr {
                    emit(json!({"ev": "running", "addr": a.clone()}));
                    collector
                        .as_ref()
                        .unwrap()
                        .set_preferred_address(Some(a));
                } else {
                    emit(json!({"ev": "running", "addr": ""}));
                }
            }
            "stop" => {
                collector = None;
                emit(json!({"ev": "running", "addr": ""}));
                emit(json!({"ev": "msg", "text": "已停止翻页，蓝牙棒已释放"}));
            }
            "quit" => break,
            other => emit(json!({"ev": "error", "text": format!("未知命令 {other}")})),
        }
    }
    collector = None;
}

fn main() {
    let dir = config_dir();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("");

    match cmd {
        "serve" => serve(dir),
        "list" => cmd_list(&dir),
        "scan" => {
            cmd_scan(&dir);
        }
        "add" => cmd_add(&dir),
        "remove" | "forget" => match args.get(1) {
            Some(a) => match remove_bond(&dir, a) {
                Ok(m) => println!("{m}"),
                Err(e) => println!("{e}"),
            },
            None => cmd_remove(&dir),
        },
        "dongle-addr" => {
            let arg = args.get(1).map(|s| s.as_str()).filter(|s| *s != "show");
            match remotehub_ble_hci_direct::collector::dongle_bd_addr(&dir, arg) {
                Ok(m) => println!("{m}"),
                Err(e) => println!("{e}"),
            }
        }
        "debug" => {
            let target = args.get(1).cloned();
            run_loop(dir, target, true)
        }
        "run" => {
            let target = args
                .get(1)
                .cloned()
                .or_else(|| std::env::var("PPT_REMOTE_ADDR").ok())
                .or_else(|| list_bonds(&dir).first().map(|b| b.addr.clone()));
            run_loop(dir, target, false)
        }
        "" => menu(&dir),
        other => {
            println!("未知命令 `{other}`");
            println!("用法：ppt-remote [run [地址] | debug [地址] | list | scan | add | remove <地址>]");
            println!("不带参数则进入菜单。");
        }
    }
}
