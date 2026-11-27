#!/bin/bash
# 编译 CarWithin（iOS 16 补丁版，不签名：TrollStore 会用自己的方式永久签名）
# 前置：装了完整 Xcode（/Applications/Xcode.app），仅 Command Line Tools 不行
set -euo pipefail
cd "$(dirname "$0")"

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "找不到 Xcode。请先安装 Xcode，并执行：sudo xcode-select -s /Applications/Xcode.app"
  exit 1
fi

if [ ! -f App/BundledIdentity/certificate.p7b ] || [ ! -f App/BundledIdentity/leaf.cer ] || [ ! -f App/BundledIdentity/private.x963 ]; then
  echo "App/BundledIdentity 下的三个身份文件不全，先回填再编译"
  exit 1
fi

# 重新生成工程（会保留已写入的 Bundle ID）
TDS_BUNDLE_IDENTIFIER=com.hanlinzhou.SameDeviceCarPlayPoC python3 Tools/generate_project.py

# 注意两处必须这么做，否则编译不过/装出来没图标：
#   1) 用 -target 而不是 -scheme：scheme 会把 destination 解析成 macOS，编出 macos13.3 的包。
#   2) ASSETCATALOG_COMPILER_APPICON_NAME=""：本机没有 iOS 模拟器 runtime 时，
#      actool 的 thinned 变体会报 "No available simulator runtimes for platform iphonesimulator"。
#      图标改由下面从 assets/ 注入（内容与官方包完全相同）。
rm -rf build/source
xcodebuild -project TDSCarKit.xcodeproj -target TDSCarKit \
  -configuration Release -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  ASSETCATALOG_COMPILER_APPICON_NAME="" \
  SYMROOT="$PWD/build/source" OBJROOT="$PWD/build/source/obj"

APP="build/source/Release-iphoneos/TDSCarKit.app"
[ -d "$APP" ] || { echo "构建产物不存在：$APP"; exit 1; }

for f in certificate.p7b leaf.cer private.x963; do
  [ -f "$APP/$f" ] || { echo "构建产物缺少 $f，身份资源没被打进包"; exit 1; }
done

# 注入图标（Assets.car 与两个 png 取自官方 1.0.5 包，源资源相同）
if [ -f assets/Assets.car ] && [ ! -f "$APP/Assets.car" ]; then
  cp assets/Assets.car assets/AppIcon60x60@2x.png assets/AppIcon76x76@2x~ipad.png "$APP/"
  PB=/usr/libexec/PlistBuddy
  $PB -c "Add :CFBundleIcons dict" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons:CFBundlePrimaryIcon dict" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconFiles array" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconFiles:0 string AppIcon60x60" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName string AppIcon" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons~ipad dict" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons~ipad:CFBundlePrimaryIcon dict" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconFiles array" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconFiles:0 string AppIcon60x60" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconFiles:1 string AppIcon76x76" "$APP/Info.plist" 2>/dev/null || true
  $PB -c "Add :CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconName string AppIcon" "$APP/Info.plist" 2>/dev/null || true
  echo "已注入图标资源"
fi

echo "编译完成：$APP"
