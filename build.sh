#!/usr/bin/env bash
# SlideClick 一键构建：借上游 10RemoteHub 的库编译后端，编译界面，组装 dist/SlideClick.app
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
UPSTREAM_REPO="https://github.com/yizhixiaoheigou/10RemoteHub"
UP="$ROOT/.upstream"
APP="$ROOT/dist/SlideClick.app"
BUILD="$ROOT/.build"

echo "==> 1/5 准备上游依赖"
if [ ! -d "$UP/.git" ]; then
  git clone --depth 1 "$UPSTREAM_REPO" "$UP"
else
  echo "    已存在 .upstream/，跳过克隆"
fi

echo "==> 2/5 放入本项目后端源码"
cp "$ROOT/src/ppt_remote.rs" "$UP/v1/crates/ble-hci-direct/examples/ppt_remote.rs"

echo "==> 3/5 编译后端（能通用就通用）"
mkdir -p "$BUILD"
( cd "$UP/v1" && cargo build --release -p remotehub-ble-hci-direct --example ppt_remote )
BACKEND="$UP/v1/target/release/examples/ppt_remote"
if command -v rustup >/dev/null 2>&1; then
  rustup target add x86_64-apple-darwin >/dev/null 2>&1 || true
fi
if rustup target list --installed 2>/dev/null | grep -q x86_64-apple-darwin; then
  ( cd "$UP/v1" && cargo build --release --target x86_64-apple-darwin -p remotehub-ble-hci-direct --example ppt_remote )
  lipo -create "$BACKEND" "$UP/v1/target/x86_64-apple-darwin/release/examples/ppt_remote" -output "$BUILD/ppt-remote"
  BACKEND="$BUILD/ppt-remote"
  echo "    已合成通用后端（Intel + Apple 芯片）"
else
  echo "    只编译了本机架构（缺 x86_64 target，Intel Mac 上需要它的可自行补）"
fi

echo "==> 4/5 编译界面（能通用就通用）"
GUI_ARM="$BUILD/gui-arm64"
GUI_X86="$BUILD/gui-x86_64"
xcrun swiftc -O -target arm64-apple-macos11 -framework AppKit -o "$GUI_ARM" "$ROOT/ui/main.swift"
GUI="$GUI_ARM"
if xcrun swiftc -O -target x86_64-apple-macos11 -framework AppKit -o "$GUI_X86" "$ROOT/ui/main.swift" 2>/dev/null; then
  lipo -create "$GUI_ARM" "$GUI_X86" -output "$BUILD/SlideClick" && GUI="$BUILD/SlideClick"
  echo "    已合成通用界面二进制（Intel + Apple 芯片）"
else
  echo "    只能编译本机架构，跳过通用合成"
fi

echo "==> 5/5 组装 App"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/ui/Info.plist" "$APP/Contents/Info.plist"
cp "$GUI" "$APP/Contents/MacOS/SlideClick"
cp "$BACKEND" "$APP/Contents/Resources/ppt-remote"
cp "$ROOT/ui/icon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/ui/icon/avatar.png" "$APP/Contents/Resources/avatar.png"
chmod +x "$APP/Contents/MacOS/SlideClick" "$APP/Contents/Resources/ppt-remote"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "    （自签名失败，可忽略，运行时右键打开即可）"

echo
echo "完成：$APP"
echo "首次打开请右键 → 打开（本地自签名）"
echo "然后在 系统设置 → 隐私与安全性 → 辅助功能 里勾选 SlideClick"
