#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${OWNVOICE_PYTHON:-python3.12}"
if [ "$(uname -m)" != arm64 ] || [ "$(uname -s)" != Darwin ]; then
  echo "原聲目前需要 Apple Silicon Mac。" >&2
  exit 1
fi
if ! command -v "$PYTHON" >/dev/null 2>&1; then
  echo "請先安裝 Python 3.12，或用 OWNVOICE_PYTHON 指定 Python 3.12 的路徑。" >&2
  exit 1
fi
"$PYTHON" -c 'import sys; assert sys.version_info[:2] == (3,12), "請使用 Python 3.12"'
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "請先安裝 Xcode Command Line Tools。" >&2
  exit 1
fi
if [ ! -x "$ROOT/.venv/bin/python" ]; then "$PYTHON" -m venv "$ROOT/.venv"; fi
"$ROOT/.venv/bin/python" -m pip install -r "$ROOT/engine/requirements.txt"
bash "$ROOT/scripts/build.sh"
echo "App 已建置。接著執行 .venv/bin/python engine/download_models.py 下載本機模型。"
echo "開啟 dist/原聲.app；目前 App 仍依賴此專案位置。"
