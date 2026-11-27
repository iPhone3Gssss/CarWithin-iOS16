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

# 把 Wi-Fi 相关授权预签进二进制：TrollStore 装机时会读出并原样保留（它用 SecCodeCopySigningInformation
# 取 entitlements，再 ldid 重签）。不加这一步，App 拿不到 wifi-info / wifi.manager-access，
# 三条读取当前 Wi-Fi 的来源会全部返回空。
codesign --force --sign - --entitlements Tools/CarWithin.entitlements "out/Payload/TDSCarKit.app"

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
echo "--- 预签授权（TrollStore 会原样保留）---"
codesign -d --entitlements :- "out/Payload/TDSCarKit.app" 2>/dev/null | tr -d '\n' | sed 's/.*<dict>//' | head -c 600
echo
