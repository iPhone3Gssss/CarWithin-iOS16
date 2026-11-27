#!/bin/bash
# 把编译产物打成 TrollStore 可安装的 IPA
set -euo pipefail
cd "$(dirname "$0")"

APP="build/source/Release-iphoneos/TDSCarKit.app"
IPA="CarWithin-1.0.5-fixed.ipa"

[ -d "$APP" ] || { echo "没有编译产物，先运行 ./build.sh"; exit 1; }

rm -rf out "$IPA"
mkdir -p out/Payload
cp -R "$APP" out/Payload/
rm -rf "out/Payload/TDSCarKit.app/_CodeSignature"
find out -name ".DS_Store" -delete
find out -name "__MACOSX" -type d -prune -exec rm -rf {} +

( cd out && zip -qry "../$IPA" Payload )

echo "打包完成：$(pwd)/$IPA"
echo "--- 包内校验 ---"
unzip -l "$IPA" | grep -E "certificate.p7b|leaf.cer|private.x963|Assets.car|TDSCarKit$" || true
echo "--- 版本 ---"
/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" -c "Print :CFBundleShortVersionString" -c "Print :CFBundleVersion" \
  "out/Payload/TDSCarKit.app/Info.plist"
echo "--- 图标键 ---"
/usr/libexec/PlistBuddy -c "Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName" \
  "out/Payload/TDSCarKit.app/Info.plist"
echo "--- 签名状态（应为 not signed at all，TrollStore 才装得上）---"
codesign -dv "out/Payload/TDSCarKit.app" 2>&1 | head -2 || true
