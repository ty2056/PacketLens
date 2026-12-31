#!/usr/bin/env bash
#
# 一键构建 PacketLens.ipa（TrollStore 用）
#
# 用法:
#   ./build.sh              # Release
#   ./build.sh Debug        # Debug
#
# 前置:
#   - macOS + Xcode 14 或更高
#   - ldid（brew install ldid）
#
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-Release}"
OUT="build"
APP_NAME="PacketLens"
IPA_NAME="PacketLens.ipa"

echo "==> 清理"
rm -rf "$OUT"
mkdir -p "$OUT"

echo "==> 编译 ($CONFIG)"
xcodebuild \
  -project PacketLens.xcodeproj \
  -scheme PacketLens \
  -configuration "$CONFIG" \
  -sdk iphoneos \
  -derivedDataPath "$OUT/dd" \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  ONLY_ACTIVE_ARCH=NO \
  build

APP="$OUT/dd/Build/Products/$CONFIG-iphoneos/$APP_NAME.app"

if [ ! -d "$APP" ]; then
  echo "构建产物不存在: $APP"
  exit 1
fi

echo "==> 清理扩展属性（macOS 的 xattr 混进 ipa 会导致 TrollStore 装不上）"
xattr -cr "$APP" 2>/dev/null || true
find "$APP" -name ".DS_Store" -delete 2>/dev/null || true

echo "==> 假签名（TrollStore）"
if command -v ldid >/dev/null 2>&1; then
  # 注意：-S 与 entitlements 路径要紧贴，不要留空格
  ldid -S"PacketLens/PacketLens.entitlements" "$APP/$APP_NAME"

  TUNNEL_BIN="$APP/PlugIns/PacketTunnel.appex/PacketTunnel"
  if [ -f "$TUNNEL_BIN" ]; then
    ldid -S"PacketTunnel/PacketTunnel.entitlements" "$TUNNEL_BIN"
  else
    echo "警告: 未找到隧道扩展二进制，扩展可能没被打进去"
  fi

  echo "   已注入 entitlements:"
  echo "   主 App:"
  ldid -e "$APP/$APP_NAME" | sed 's/^/     /'

  # 关键自检：no-sandbox 这类平台特权 entitlement 会让 TrollStore 装上的 App 点开就闪退
  if ldid -e "$APP/$APP_NAME" | grep -q "no-sandbox"; then
    echo ""
    echo "!!! 致命：entitlements 里带了 com.apple.private.security.no-sandbox"
    echo "!!! 这个权限只有 Apple 平台签名能用，假签名带上会在启动时被系统直接杀掉（表现为闪退）"
    exit 1
  fi
else
  echo "   未安装 ldid，跳过假签名（TrollStore 会拒绝安装）"
  echo "   安装: brew install ldid"
fi

echo "==> 打包 ipa"
rm -rf "$OUT/Payload" "$OUT/$IPA_NAME"
mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
(cd "$OUT" && zip -qry "$IPA_NAME" Payload)

SIZE=$(du -h "$OUT/$IPA_NAME" | cut -f1)
echo ""
echo "完成: $OUT/$IPA_NAME ($SIZE)"
echo ""
echo "安装到手机:"
echo "  1. 用 AirDrop / 文件 App / 爱思助手 把 ipa 传到手机"
echo "  2. 在 TrollStore 里打开这个 ipa → Install"
echo "  3. 首次启动点开抓包开关，允许添加 VPN 配置"
echo "  4. 到「证书」页安装根证书，并去 设置→通用→关于本机→证书信任设置 打开开关"
