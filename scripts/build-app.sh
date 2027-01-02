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
if [[ -n "${KIKI_VERSION:-}" ]]; then
    plutil -replace CFBundleShortVersionString -string "$KIKI_VERSION" "$app/Contents/Info.plist"
    plutil -replace CFBundleVersion -string "$KIKI_VERSION" "$app/Contents/Info.plist"
fi
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
rm -rf "$sparkle"
mkdir -p "$app/Contents/Frameworks"
ditto "$bin/Sparkle.framework" "$sparkle"
install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/KikiDownloader"
licenses="$app/Contents/Resources/Licenses"
dependency=".build/checkouts/swift-secp256k1"
mkdir -p "$licenses"
install -m 644 .build/checkouts/Sparkle/LICENSE "$licenses/Sparkle.txt"
install -m 644 "$dependency/LICENSE" "$licenses/swift-secp256k1-MIT.txt"
install -m 644 "$dependency/Submodules/secp256k1/COPYING" "$licenses/libsecp256k1-MIT.txt"
install -m 644 "$dependency/Submodules/swift-crypto/LICENSE.txt" "$licenses/swift-crypto-Apache-2.0.txt"
install -m 644 "$dependency/Submodules/swift-crypto/NOTICE.txt" "$licenses/swift-crypto-NOTICE.txt"
# Without a configured certificate the bundle is signed ad hoc, which updates require.
sign() { codesign --force --sign "${identity:--}" --timestamp=none "$@"; }
sign "$sparkle/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
sign "$sparkle/Versions/B/Autoupdate"
sign "$sparkle/Versions/B/Updater.app"
sign "$sparkle"
sign "$app/Contents/MacOS/KikiBrowserHost"
sign "$app"
codesign --verify --deep --strict "$app"
if [[ -n "$identity" ]]; then
    echo "已使用配置的证书签名。"
else
    echo "未配置固定签名证书，应用使用临时签名。"
fi
echo "已生成：$app"
