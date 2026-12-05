#!/bin/bash
# 构建「听记」.app；加 --install 装到 /Applications 并用 launchd 开机自启
# 默认使用听记专用签名钥匙串里的自签名证书「tingji local signing」（首次运行 ./make-signing-cert.sh 自动创建）：
# 系统按「App 标识 + 证书」识别听记，后续改代码重装不会丢麦克风与蓝牙权限，也不会弹钥匙串密码框。
# 临时签名构建：TINGJI_SIGN_IDENTITY=- ./build.sh；或指定已有证书：TINGJI_SIGN_IDENTITY="Apple Development" ./build.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="听记"
APP="$ROOT/build/${APP_NAME}.app"
LABEL="com.biancuihuo.tingji.recorder"
SIGN_DIR="${TINGJI_HOME:-$HOME/Library/Application Support/Tingji}/signing"
KC="$SIGN_DIR/tingji-signing.keychain-db"

if [ -n "${TINGJI_SIGN_IDENTITY:-}" ]; then
  IDENTITY="$TINGJI_SIGN_IDENTITY"; KC=""
elif [ -f "$KC" ] && [ -f "$SIGN_DIR/keychain-password" ]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password")" "$KC"
  IDENTITY=$(security find-identity -p codesigning "$KC" | awk '/"tingji local signing"/ {print $2; exit}')
  [ -n "$IDENTITY" ] || { echo "专用钥匙串里没有「tingji local signing」，先跑 ./make-signing-cert.sh"; exit 1; }
else
  echo "没有听记专用签名钥匙串，先跑 ./make-signing-cert.sh（或临时签名：TINGJI_SIGN_IDENTITY=- ./build.sh）"; exit 1
fi

swift build -c release --package-path "$ROOT"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/Tingji" "$APP/Contents/MacOS/Tingji"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"

if [ "$IDENTITY" = "-" ]; then
  codesign --force --sign - "$APP"
elif [ -n "$KC" ]; then
  perl -e "alarm 20; exec @ARGV" codesign --force --sign "$IDENTITY" --keychain "$KC" "$APP" || { echo "签名失败，未安装"; exit 1; }
else
  perl -e "alarm 20; exec @ARGV" codesign --force --sign "$IDENTITY" "$APP" || { echo "签名失败，未安装"; exit 1; }
fi
codesign -dr - "$APP" 2>&1 | tail -1
echo "已构建：$APP"

if [ "${1:-}" = "--install" ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  pkill -x Tingji 2>/dev/null || true
  sleep 1
  rm -rf "/Applications/${APP_NAME}.app"
  ditto "$APP" "/Applications/${APP_NAME}.app"
  PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
  mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
  sed -e "s#__HOME__#$HOME#g" "$ROOT/../launchd/$LABEL.plist.in" > "$PLIST"
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo "已安装并启动：/Applications/${APP_NAME}.app（菜单栏波形图标）"
fi
