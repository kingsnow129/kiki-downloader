#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
identity_file="$HOME/Library/Application Support/KikiDownloader/code-signing-identity"
identity=""
if [[ -f "$identity_file" ]]; then
    IFS= read -r identity < "$identity_file" || {
        echo "无法读取代码签名身份：$identity_file" >&2
        exit 1
    }
    if [[ ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "代码签名身份无效：$identity_file" >&2
        exit 1
    fi
fi

swift build -c release
app="build/Kiki Downloader.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
bin="$(swift build -c release --show-bin-path)"
cp "$bin/KikiDownloader" "$app/Contents/MacOS/KikiDownloader"
cp "$bin/KikiBrowserHost" "$app/Contents/MacOS/KikiBrowserHost"
if [[ -d "$bin/KikiDownloader_KikiDownloader.bundle" ]]; then
    cp -R "$bin/KikiDownloader_KikiDownloader.bundle" "$app/Contents/Resources/"
fi
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
licenses="$app/Contents/Resources/Licenses"
dependency=".build/checkouts/swift-secp256k1"
mkdir -p "$licenses"
install -m 644 "$dependency/LICENSE" "$licenses/swift-secp256k1-MIT.txt"
install -m 644 "$dependency/Submodules/secp256k1/COPYING" "$licenses/libsecp256k1-MIT.txt"
install -m 644 "$dependency/Submodules/swift-crypto/LICENSE.txt" "$licenses/swift-crypto-Apache-2.0.txt"
install -m 644 "$dependency/Submodules/swift-crypto/NOTICE.txt" "$licenses/swift-crypto-NOTICE.txt"
if [[ -n "$identity" ]]; then
    codesign --force --sign "$identity" --timestamp=none "$app/Contents/MacOS/KikiBrowserHost"
    codesign --force --sign "$identity" --timestamp=none "$app"
    codesign --verify --deep --strict "$app"
    echo "已使用配置的证书签名。"
else
    echo "未配置固定签名证书，应用未使用固定签名。"
fi
echo "已生成：$app"
