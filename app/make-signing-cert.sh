#!/bin/zsh
# 建听记专用的签名钥匙串，里面放本机自签名代码签名证书「tingji local signing」（证书照 OpenBean 的签名证书创建做法）。
# 用它签名，系统按「App 标识 + 证书」认听记：以后重装，麦克风、蓝牙权限都不用重新给。只用于本机。
#
# 为什么不放登录钥匙串：2026-11-13 实测，codesign 用登录钥匙串里的私钥会弹框要开机密码（私钥的分区列表里没有 codesign，
# 放行要输登录钥匙串的密码）。专用钥匙串的密码是这里随机生成、存在旁边的（只有本机这个用户能读），
# 所以能用 set-key-partition-list 放行 codesign，签名不弹任何框。
# 专用钥匙串不留在系统的钥匙串搜索列表里（重启后它是锁着的，留在列表里别的程序搜证书时可能弹框要它的密码），
# build.sh 签名时用 --keychain 直接指它、先用存的密码解锁。
set -e
NAME="tingji local signing"
D="$HOME/Library/Application Support/Tingji/signing"
KC="$D/tingji-signing.keychain-db"
PWF="$D/keychain-password"
if [ -f "$KC" ] && [ -f "$PWF" ] && security find-identity -p codesigning "$KC" 2>/dev/null | grep -q "\"$NAME\""; then
  echo "已存在：$KC"; exit 0
fi
mkdir -p "$D"; chmod 700 "$D"
[ -f "$PWF" ] || { openssl rand -hex 24 > "$PWF"; chmod 600 "$PWF"; }
KP=$(cat "$PWF")
BEFORE=("${(@f)$(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$//')}")
[ -f "$KC" ] || security create-keychain -p "$KP" "$KC"
security list-keychains -d user -s "${BEFORE[@]}"   # create-keychain 会把它加进搜索列表，改回原样
security set-keychain-settings "$KC"                 # 不按时间、不在睡眠时自动上锁
security unlock-keychain -p "$KP" "$KC"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
openssl req -x509 -newkey rsa:2048 -keyout "$T/key.pem" -out "$T/cert.pem" -days 3650 -nodes -subj "/CN=$NAME" \
  -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:false" 2>/dev/null
P=$(openssl rand -hex 12)
openssl pkcs12 -export -legacy -out "$T/id.p12" -inkey "$T/key.pem" -in "$T/cert.pem" -name "$NAME" -passout pass:$P 2>/dev/null
security import "$T/id.p12" -k "$KC" -P $P -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KP" "$KC" >/dev/null
echo "已创建：$KC"
security find-identity -p codesigning "$KC"
