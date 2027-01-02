#!/bin/bash
# 用法：scripts/release.sh 版本号 [更新说明.md]
set -euo pipefail

cd "$(dirname "$0")/.."
version="${1:?用法：scripts/release.sh 版本号 [更新说明.md]}"
notes="${2:-}"
if ! plutil -extract SUPublicEDKey raw Resources/Info.plist >/dev/null 2>&1; then
    echo "Resources/Info.plist 缺少 SUPublicEDKey，请先按 README 生成更新签名密钥。" >&2
    exit 1
fi

KIKI_VERSION="$version" bash scripts/build-app.sh
output="build/release/$version"
rm -rf "$output"
mkdir -p "$output"
name="Kiki-Downloader-$version"
ditto -c -k --sequesterRsrc --keepParent "build/Kiki Downloader.app" "$output/$name.zip"

# 生成 DMG（含指向 /Applications 的软链接，便于拖拽安装）
dmg_stage="$output/dmg"
rm -rf "$dmg_stage"
mkdir -p "$dmg_stage"
cp -R "build/Kiki Downloader.app" "$dmg_stage/"
ln -s /Applications "$dmg_stage/Applications"
hdiutil create -volname "Kiki Downloader" -srcfolder "$dmg_stage" -ov -format UDZO "$output/$name.dmg" >/dev/null
rm -rf "$dmg_stage"

if [[ -n "$notes" ]]; then
    cp "$notes" "$output/$name.md"
fi
# appcast 只应包含 zip（Sparkle 实际分发的包），dmg 与 zip 同版本会导致
# generate_appcast 报「Duplicate updates」。因此在独立目录中仅放 zip 生成 appcast。
appcast_dir="$output/appcast"
rm -rf "$appcast_dir"
mkdir -p "$appcast_dir"
cp "$output/$name.zip" "$appcast_dir/"
.build/artifacts/sparkle/Sparkle/bin/generate_appcast --embed-release-notes \
    --download-url-prefix "https://github.com/kingsnow129/kiki-downloader/releases/download/v$version/" \
    "$appcast_dir"
cp "$appcast_dir/appcast.xml" "$output/appcast.xml"
rm -rf "$appcast_dir"

# 生成 SHA256 校验文件（覆盖 zip 与 dmg）
(
    cd "$output"
    shasum -a 256 "$name.zip" "$name.dmg" > SHA256SUMS
)

echo "请创建 GitHub Release v${version}，并上传 ${output} 中的 ${name}.zip、${name}.dmg、appcast.xml 和 SHA256SUMS。"
