#!/bin/bash
# 建置會議分人用的命令列工具 fluidaudiocli（FluidAudio，Apache-2.0）到 .build/diarizer/。
# 版本釘在下面的提交；已經建好同一版就直接結束。第一次建置要連網抓原始碼（只抓程式碼，不送出任何資料）。
# 工具執行時完全不連網；模型（CC-BY-4.0）沿用 ~/Library/Application Support/FluidAudio/Models/speaker-diarization，見 docs/MEETING.md。
#   FLUIDAUDIO_GIT_URL：換原始碼來源（例如本機已有的一份 clone），預設 GitHub 官方 repo。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIN="16780f04d2ece24f67d0fc00efccd0296491c1a8"   # FluidAudio 0.18.3（podspec 版本號），2026-11-13
URL="${FLUIDAUDIO_GIT_URL:-https://github.com/FluidInference/FluidAudio.git}"
SRC="$ROOT/.build/fluidaudio-src"
OUT="$ROOT/.build/diarizer"

if [ -x "$OUT/fluidaudiocli" ] && [ "$(cat "$OUT/PIN" 2>/dev/null)" = "$PIN" ]; then
  echo "$OUT/fluidaudiocli"
  exit 0
fi
if [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC"
  git clone --quiet --no-checkout "$URL" "$SRC"
fi
if ! git -C "$SRC" cat-file -e "$PIN^{commit}" 2>/dev/null; then
  git -C "$SRC" fetch --quiet origin "$PIN" || git -C "$SRC" fetch --quiet origin
fi
git -C "$SRC" -c advice.detachedHead=false checkout --quiet --force "$PIN"
# 只建命令列工具；release 最佳化，Core ML 推論在 Neural Engine／GPU 上跑
swift build --package-path "$SRC" -c release --product fluidaudiocli >&2
BIN="$(swift build --package-path "$SRC" -c release --show-bin-path)/fluidaudiocli"
mkdir -p "$OUT"
cp "$BIN" "$OUT/fluidaudiocli.tmp"
mv -f "$OUT/fluidaudiocli.tmp" "$OUT/fluidaudiocli"
cp "$SRC/LICENSE" "$OUT/LICENSE-FluidAudio.txt"
rm -rf "$OUT/ThirdPartyLicenses"
cp -R "$SRC/ThirdPartyLicenses" "$OUT/ThirdPartyLicenses"
printf '%s\n' "$PIN" > "$OUT/PIN"
echo "$OUT/fluidaudiocli"
