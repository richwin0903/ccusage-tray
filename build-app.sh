#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
APP="$ROOT/build/CCUsage.app"
CCUSAGE_BIN="${CCUSAGE_BIN:-}"
CCUSAGE_LICENSE="${CCUSAGE_LICENSE:-}"

cd "$ROOT"
swift build -c release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
cp .build/release/CCUsageMenuBar "$APP/Contents/MacOS/CCUsageMenuBar"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/ClaudeSymbol.svg "$APP/Contents/Resources/ClaudeSymbol.svg"
cp Resources/CCUsage.icns "$APP/Contents/Resources/CCUsage.icns"

if [[ -n "$CCUSAGE_BIN" ]]; then
  if [[ ! -x "$CCUSAGE_BIN" ]]; then
    print -u2 "CCUSAGE_BIN 不可执行: $CCUSAGE_BIN"
    exit 1
  fi
  mkdir -p "$APP/Contents/Resources/bin"
  cp "$CCUSAGE_BIN" "$APP/Contents/Resources/bin/ccusage"
  chmod +x "$APP/Contents/Resources/bin/ccusage"
  if [[ -n "$CCUSAGE_LICENSE" && -f "$CCUSAGE_LICENSE" ]]; then
    cp "$CCUSAGE_LICENSE" "$APP/Contents/Resources/ccusage-LICENSE.txt"
  fi
elif ! command -v ccusage >/dev/null 2>&1 && [[ ! -x "$HOME/.local/bin/ccusage" && ! -x "/opt/homebrew/bin/ccusage" ]]; then
  print -u2 "提示：本机未检测到全局 ccusage，运行前请先安装 ccusage（如 npm install -g ccusage）或在打包时指定 CCUSAGE_BIN。"
fi

codesign --force --deep --sign - "$APP"
echo "$APP"
