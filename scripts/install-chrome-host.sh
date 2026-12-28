#!/bin/bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "用法：bash scripts/install-chrome-host.sh <Chrome 扩展 ID>" >&2
  exit 1
fi

cd "$(dirname "$0")/.."
host="$PWD/build/Kiki Downloader.app/Contents/MacOS/KikiBrowserHost"
if [ ! -x "$host" ]; then
  echo "找不到浏览器连接程序，请先运行 bash scripts/build-app.sh。" >&2
  exit 1
fi
"$host" --install "$1"
