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
  echo ""
  echo "!!! 没装 ldid，无法假签名"
  echo "!!! 这样打出来的 ipa 结构上不完整，TrollStore 会拒绝安装、或者装上启动即被杀"
  echo "!!! 先装: brew install ldid"
  exit 1
fi

# ------------------------------------------------------------------
# 签名完整性校验
#
# 静态审查里最常见的误判是「包里没有 _CodeSignature 目录 = 没签名」。
# TrollStore 走的是 ad-hoc（ldid）签名：签名数据是直接嵌进 Mach-O 的
# LC_CODE_SIGNATURE 段里的，不需要 _CodeSignature 这个目录。
# 所以这里直接查二进制里那三个东西：签名段在不在、entitlement 在不在、有没有特权项。
# ------------------------------------------------------------------
echo "==> 校验签名与权限"
verify_binary() {
  local bin="$1"
  local label="$2"
  local require_ne="$3"

  if [ ! -f "$bin" ]; then
    echo "!!! $label 二进制不存在: $bin"
    exit 1
  fi

  # 1) 签名数据段
  if ! otool -l "$bin" 2>/dev/null | grep -q LC_CODE_SIGNATURE; then
    echo "!!! $label 没有 LC_CODE_SIGNATURE —— 这个二进制没被签名"
    exit 1
  fi

  # 2) 关键权限
  local ent
  ent="$(ldid -e "$bin" 2>/dev/null || true)"
  if [ -z "$ent" ]; then
    echo "!!! $label 取不到 entitlements"
    exit 1
  fi
  case "$ent" in
    *networkextension*) : ;;
    *) echo "!!! $label 缺少 com.apple.developer.networking.networkextension（扩展会被系统拒绝加载）"; exit 1 ;;
  esac
  if [ "$require_ne" = "1" ]; then
    case "$ent" in
      *packet-tunnel-provider*) : ;;
      *) echo "!!! $label 缺少 packet-tunnel-provider"; exit 1 ;;
    esac
  fi

  # 3) 会让进程启动即被杀的特权项
  case "$ent" in
    *no-sandbox*)
      echo "!!! $label 带了 com.apple.private.security.no-sandbox"
      echo "!!! 这个权限只有 Apple 平台签名能用，假签名带上会闪退"
      exit 1 ;;
  esac

  echo "   OK  $label"
}

verify_binary "$APP/$APP_NAME" "主 App" 0
if [ -f "$APP/PlugIns/PacketTunnel.appex/PacketTunnel" ]; then
  verify_binary "$APP/PlugIns/PacketTunnel.appex/PacketTunnel" "隧道扩展" 1
else
  echo "!!! 没找到 PlugIns/PacketTunnel.appex/PacketTunnel"
  echo "!!! 扩展没打进去，抓包功能在手机上根本不存在"
  exit 1
fi

# 4) 扩展的嵌入位置和 NSExtensionPoint 必须是 packet-tunnel
if ! /usr/libexec/PlistBuddy -c "Print :NSExtension:NSExtensionPointIdentifier" \
      "$APP/PlugIns/PacketTunnel.appex/Info.plist" 2>/dev/null | grep -q "packet-tunnel"; then
  echo "!!! 扩展的 NSExtensionPointIdentifier 不是 packet-tunnel"
  exit 1
fi
echo "   扩展点、权限、签名段全部校验通过"

echo "==> 打包 ipa"
rm -rf "$OUT/Payload" "$OUT/$IPA_NAME"
mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
(cd "$OUT" && zip -qry "$IPA_NAME" Payload)

# 打包后再验一次：ipa 里必须真的有主程序、扩展、以及签名段
if ! unzip -l "$OUT/$IPA_NAME" | grep -q "Payload/$APP_NAME.app/$APP_NAME"; then
  echo "!!! ipa 里没有主程序"
  exit 1
fi
if ! unzip -l "$OUT/$IPA_NAME" | grep -q "Payload/$APP_NAME.app/PlugIns/PacketTunnel.appex/PacketTunnel"; then
  echo "!!! ipa 里没有隧道扩展"
  exit 1
fi
echo "   ipa 结构校验通过（主程序 + 扩展）"

SIZE=$(du -h "$OUT/$IPA_NAME" | cut -f1)
echo ""
echo "完成: $OUT/$IPA_NAME ($SIZE)"
echo ""
echo "安装到手机:"
echo "  1. 用 AirDrop / 文件 App / 爱思助手 把 ipa 传到手机"
echo "  2. 在 TrollStore 里打开这个 ipa → Install"
echo "  3. 首次启动点开抓包开关，允许添加 VPN 配置"
echo "  4. 到「证书」页安装根证书，并去 设置→通用→关于本机→证书信任设置 打开开关"
