#!/bin/bash
# 在 macOS 上把本工程编译成 ipa。需要：Xcode 15.4+、XcodeGen（brew install xcodegen）
set -euo pipefail
cd "$(dirname "$0")"

TEAM_ID="${TEAM_ID:-}"          # 你的 Apple Developer Team ID，付费账号才能导出可安装 ipa
METHOD="${METHOD:-development}" # development / ad-hoc / app-store

if ! command -v xcodegen >/dev/null; then
  echo "缺少 XcodeGen，请先执行：brew install xcodegen"
  exit 1
fi

xcodegen generate

if [ -n "$TEAM_ID" ]; then
  SIGN_ARGS=(DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Automatic)
else
  SIGN_ARGS=(CODE_SIGNING_ALLOWED=NO)
fi

rm -rf build
xcodebuild \
  -project MayoMobile.xcodeproj \
  -scheme MayoMobile \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/MayoMobile.xcarchive \
  "${SIGN_ARGS[@]}" \
  archive

if [ -z "$TEAM_ID" ]; then
  # 无签名路线：生成未签名 ipa，交给 Sideloadly / AltStore / TrollStore 自签安装
  mkdir -p build/Payload
  cp -R build/MayoMobile.xcarchive/Products/Applications/MayoMobile.app build/Payload/
  (cd build && zip -qry MayoMobile-unsigned.ipa Payload)
  echo "已生成 build/MayoMobile-unsigned.ipa（未签名，需自签工具安装）"
  exit 0
fi

cat > build/ExportOptions.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>${METHOD}</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>compileBitcode</key><false/>
  <key>stripSwiftSymbols</key><true/>
</dict>
</plist>
PLIST

xcodebuild -exportArchive \
  -archivePath build/MayoMobile.xcarchive \
  -exportOptionsPlist build/ExportOptions.plist \
  -exportPath build/ipa

echo "完成：build/ipa/MayoMobile.ipa"
