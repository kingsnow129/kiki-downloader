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
if [[ -n "$notes" ]]; then
    cp "$notes" "$output/$name.md"
fi
.build/artifacts/sparkle/Sparkle/bin/generate_appcast --embed-release-notes \
    --download-url-prefix "https://github.com/kingsnow129/kiki-downloader/releases/download/v$version/" \
    "$output"
echo "请创建 GitHub Release v$version，并上传 $output 中的 $name.zip 和 appcast.xml。"
