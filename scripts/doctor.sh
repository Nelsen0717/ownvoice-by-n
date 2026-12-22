#!/bin/bash
# 原聲 by N 體檢：唯讀，任何時候都能跑，不會改任何東西、不連網、不讀你的錄音與紀錄。
#
# 用法：bash scripts/doctor.sh
# 每一項一行：[正常] 或 [缺少]（後面寫怎麼補）或 [提醒]（不影響主要功能）。最後一行是總結。
# 只看這些東西：系統與硬體、開發工具、Python 與 .venv 套件、.local-signing/identity.json 存不存在（不讀內容）、
# dist 與 ~/Applications 裡 App 的版本、模型資料夾的名稱與大小（含模型自己的下載收據）、App 有沒有在跑。
# 結束碼：0 沒有缺少的項目；1 至少一項缺少。
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DATA="${OWNVOICE_DATA_DIR:-$HOME/Library/Application Support/OwnVoice}"
MANIFEST="${OWNVOICE_MODEL_MANIFEST:-$ROOT/config/models.json}"
VENV_PY="$ROOT/.venv/bin/python"
APP="$ROOT/dist/原聲.app"
EXE="$APP/Contents/MacOS/OwnVoice"
INSTALLED="$HOME/Applications/原聲.app"
# 專案實際驗證過的 macOS 版本；build.sh 沒指定 -target，建出來的程式最低系統版本等於建置當下的系統。
VERIFIED_MACOS="27.2.1"
MISSING=0
NOTES=0

good() { printf '[正常] %s\n' "$*"; }
miss() { printf '[缺少] %s\n' "$*"; MISSING=$((MISSING + 1)); }
warn() { printf '[提醒] %s\n' "$*"; NOTES=$((NOTES + 1)); }
gb() { awk -v b="$1" 'BEGIN{printf "%.1f", b/1000000000}'; }

py312_ok() {
  [ -n "${1:-}" ] && [ -x "$1" ] && "$1" -B -c 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)' >/dev/null 2>&1
}
find_uv() {
  local c
  for c in "$(command -v uv 2>/dev/null)" "$HOME/.local/bin/uv" "$HOME/.cargo/bin/uv" /opt/homebrew/bin/uv /usr/local/bin/uv; do
    if [ -n "$c" ] && [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  return 1
}
PY=""; PY_SRC=""
find_python312() {
  local c uv
  if [ -n "${OWNVOICE_PYTHON:-}" ]; then
    if py312_ok "$OWNVOICE_PYTHON"; then PY="$OWNVOICE_PYTHON"; PY_SRC="環境變數 OWNVOICE_PYTHON"; return 0; fi
    return 1
  fi
  c="$(command -v python3.12 2>/dev/null)"
  if py312_ok "$c"; then PY="$c"; PY_SRC="PATH"; return 0; fi
  for c in /opt/homebrew/bin/python3.12 /opt/homebrew/opt/python@3.12/bin/python3.12 /usr/local/bin/python3.12 /usr/local/opt/python@3.12/bin/python3.12; do
    if py312_ok "$c"; then PY="$c"; PY_SRC="Homebrew"; return 0; fi
  done
  uv="$(find_uv)"
  if [ -n "$uv" ]; then
    c="$(cd / && env -u VIRTUAL_ENV "$uv" python find --no-project 3.12 2>/dev/null)"
    if [ -n "$c" ] && [ "$c" != "$ROOT/.venv/bin/python3" ] && [ "$c" != "$ROOT/.venv/bin/python" ] && py312_ok "$c"; then PY="$c"; PY_SRC="uv"; return 0; fi
  fi
  for c in "$HOME"/.local/share/uv/python/cpython-3.12*/bin/python3.12; do
    if py312_ok "$c"; then PY="$c"; PY_SRC="uv 管理的版本"; return 0; fi
  done
  return 1
}

mj() { plutil -extract "$1" raw -o - "$MANIFEST" 2>/dev/null; }
role_field() {
  local esc
  esc="$(printf '%s' "$1" | sed 's/\./\\./g')"
  mj "roles.$esc.$2"
}
role_dir() { printf '%s/models/%s' "$DATA" "$(role_field "$1" model | sed 's#/#--#g')"; }
role_ready() {
  local d m rev r
  d="$(role_dir "$1")"
  [ -f "$d/config.json" ] && [ -f "$d/ownvoice-download.json" ] || return 1
  m="$(plutil -extract model raw -o - "$d/ownvoice-download.json" 2>/dev/null)"
  [ "$m" = "$(role_field "$1" model)" ] || return 1
  rev="$(role_field "$1" revision)"
  if [ -n "$rev" ]; then
    r="$(plutil -extract revision raw -o - "$d/ownvoice-download.json" 2>/dev/null)"
    [ "$r" = "$rev" ] || return 1
  fi
  return 0
}
plist_val() { plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null; }

echo "原聲 by N 體檢（唯讀）"
echo "專案資料夾：$ROOT"
echo ""

# ---- 硬體與系統
chip="$(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
mem="$(sysctl -n hw.memsize 2>/dev/null)"
if [ "$(uname -s)" != Darwin ]; then
  miss "系統：這不是 macOS。原聲只能在 Apple Silicon 的 Mac 上用。"
elif [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" != 1 ]; then
  miss "晶片：${chip:-不明}，不是 Apple Silicon。原聲的語音引擎只支援 M1 以後的 Mac，沒有補救辦法。"
elif [ "$(uname -m)" != arm64 ]; then
  miss "晶片：Apple Silicon，但終端機用 Rosetta 在跑。改用 arch -arm64 bash scripts/doctor.sh，安裝時也一樣。"
else
  good "晶片：${chip:-Apple Silicon}，記憶體 $(gb "${mem:-0}") GB"
fi

ver="$(sw_vers -productVersion 2>/dev/null)"
major="${ver%%.*}"
rest="${ver#*.}"; if [ "$rest" = "$ver" ]; then minor=0; else minor="${rest%%.*}"; fi
case "$major" in ''|*[!0-9]*) major=0 ;; esac
case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
if [ "$major" -lt 14 ]; then
  miss "macOS ${ver}：低於最低需求 14.0。到「系統設定 > 一般 > 軟體更新」升級。"
elif [ "$major" -eq 14 ] && [ "$minor" -lt 4 ]; then
  good "macOS ${ver}（滿足最低需求 14.0）"
  warn "macOS 14.4 以上才能在會議中錄電腦播出的聲音；目前只能錄麥克風。"
else
  good "macOS $ver"
fi
if [ "$major" -ge 14 ]; then
  patch="${rest#*.}"; if [ "$patch" = "$rest" ]; then patch=0; fi
  case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
  vmajor="${VERIFIED_MACOS%%.*}"; vrest="${VERIFIED_MACOS#*.}"; vminor="${vrest%%.*}"; vpatch="${vrest#*.}"
  if [ $((major * 1000000 + minor * 1000 + patch)) -lt $((vmajor * 1000000 + vminor * 1000 + vpatch)) ]; then
    warn "macOS $ver 還沒有人驗過（專案在 macOS $VERIFIED_MACOS 上驗證），建置時可能失敗。"
  fi
fi

avail="$(df -Pk "$HOME" | awk 'NR==2{print $4 * 1024}')"
if [ "${avail:-0}" -lt 3000000000 ]; then
  miss "磁碟：剩餘 $(gb "$avail") GB，不到 3 GB。清出空間再用，模型與錄音都要地方放。"
else
  good "磁碟：剩餘 $(gb "$avail") GB"
fi

# ---- 開發工具
dev_dir="$(xcode-select -p 2>/dev/null)"
if [ -n "$dev_dir" ] && [ -d "$dev_dir" ] && xcrun --find swiftc >/dev/null 2>&1; then
  good "Command Line Tools：$dev_dir"
else
  miss "Command Line Tools：沒有。執行 xcode-select --install（會跳出系統視窗，要你本人按安裝），裝完重跑 bash scripts/install.sh。"
fi

# ---- Python 與 .venv
if find_python312; then
  good "Python 3.12：${PY}（來源：${PY_SRC}）"
elif py312_ok "$VENV_PY"; then
  good "Python 3.12：沿用 .venv 裡的版本（系統上另外沒有裝）"
else
  miss "Python 3.12：找不到。執行 uv python install 3.12 或 brew install python@3.12，然後 bash scripts/install.sh。"
fi

VENV_OK=0
if [ ! -e "$VENV_PY" ]; then
  miss ".venv：不存在。執行 bash scripts/install.sh。"
elif ! py312_ok "$VENV_PY"; then
  miss ".venv：存在但不能用（Python 壞了或不是 3.12，常見原因是資料夾被搬過）。執行 rm -rf \"$ROOT/.venv\" 後重跑 bash scripts/install.sh。"
else
  VENV_OK=1
  bad="$("$VENV_PY" -B -c '
import sys
from importlib import metadata as m
bad = []
for line in open(sys.argv[1]):
    line = line.split("#")[0].strip()
    if not line:
        continue
    name, _, ver = line.partition("==")
    name, ver = name.strip(), ver.strip()
    try:
        have = m.version(name)
    except m.PackageNotFoundError:
        bad.append(name + "（沒裝）")
        continue
    if ver and have != ver:
        bad.append("%s（要 %s，目前 %s）" % (name, ver, have))
print("、".join(bad))
' "$ROOT/engine/requirements.txt" 2>/dev/null)"
  if [ -z "$bad" ]; then
    good ".venv：Python 3.12，engine/requirements.txt 的套件版本都對"
  else
    miss ".venv 套件：${bad}。執行 bash scripts/install.sh 補齊。"
  fi
fi

# ---- 簽章身分（只看檔案存不存在）
if [ -f "$ROOT/.local-signing/identity.json" ]; then
  good "簽章身分：.local-signing/identity.json 存在（不要刪，刪了系統權限要重給）"
else
  miss "簽章身分：沒有 .local-signing/identity.json。執行 bash scripts/install.sh 會建立。"
fi

# ---- App
if [ -x "$EXE" ]; then
  v="$(plist_val "$APP" CFBundleShortVersionString)"; b="$(plist_val "$APP" CFBundleVersion)"
  where="$(cat "$APP/Contents/Resources/project-path.txt" 2>/dev/null)"
  if [ "$where" != "$ROOT" ]; then
    miss "dist 的 App：版本 ${v}（build ${b}），但它記的專案位置是「${where:-沒有}」，跟現在的位置不同。執行 bash scripts/install.sh 重新建置。"
  elif ! /usr/bin/codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    miss "dist 的 App：版本 ${v}（build ${b}），簽章驗證沒過。執行 bash scripts/install.sh 重新建置。"
  else
    newer="$(find "$ROOT/Sources" "$ROOT/meeting/core" "$ROOT/assets" "$ROOT/scripts/build.sh" -newer "$EXE" -print -quit 2>/dev/null)"
    if [ -n "$newer" ]; then
      miss "dist 的 App：版本 ${v}（build ${b}），但原始碼比它新。執行 bash scripts/install.sh 重新建置。"
    else
      good "dist 的 App：版本 ${v}（build ${b}），簽章有效，跟原始碼同步"
    fi
  fi
else
  miss "dist 的 App：還沒建置（dist/原聲.app 不存在）。執行 bash scripts/install.sh。"
fi

if [ -x "$INSTALLED/Contents/MacOS/OwnVoice" ]; then
  iv="$(plist_val "$INSTALLED" CFBundleShortVersionString)"; ib="$(plist_val "$INSTALLED" CFBundleVersion)"
  if [ -x "$EXE" ] && cmp -s "$EXE" "$INSTALLED/Contents/MacOS/OwnVoice"; then
    good "~/Applications 的 App：版本 ${iv}（build ${ib}），跟 dist 相同"
  elif [ -x "$EXE" ]; then
    warn "~/Applications 的 App：版本 ${iv}（build ${ib}），跟 dist 不同。要更新就先結束原聲，再執行 bash scripts/install.sh。"
  else
    good "~/Applications 的 App：版本 ${iv}（build ${ib}）"
  fi
else
  miss "~/Applications 的 App：沒有裝。執行 bash scripts/install.sh（不要加 --no-install）。"
fi

# ---- 模型
if [ ! -f "$MANIFEST" ]; then
  miss "模型清單：找不到 ${MANIFEST}。執行 git pull 或重新 git clone。"
else
  for role in ownvoice.asr ownvoice.polish ownvoice.rewrite ownvoice.tts; do
    model="$(role_field "$role" model)"
    [ -z "$model" ] && continue
    dir="$(role_dir "$role")"
    size_info=""
    if [ -d "$dir" ]; then size_info="，磁碟用量 $(du -sh "$dir" 2>/dev/null | awk '{print $1}')"; fi
    case "$role" in
      ownvoice.asr) what="語音辨識"; need="必要"; fix="bash scripts/install.sh" ;;
      ownvoice.polish) what="口述文字整理"; need="必要"; fix="bash scripts/install.sh" ;;
      ownvoice.rewrite) what="會議重點整理與整理口述"; need="建議"; fix="bash scripts/install.sh" ;;
      *) what="語音合成（製作旁白）"; need="選用"; fix="bash scripts/install.sh --with-voice" ;;
    esac
    if role_ready "$role"; then
      good "模型 ${what}：$model 已下載（約 $(gb "$(role_field "$role" download_bytes)") GB）$size_info"
    elif [ "$need" = "必要" ]; then
      miss "模型 ${what}：$model 還沒下載完整（約 $(gb "$(role_field "$role" download_bytes)") GB）${size_info}。執行 ${fix}。"
    else
      warn "模型 ${what}（${need}）：$model 還沒下載（約 $(gb "$(role_field "$role" download_bytes)") GB）${size_info}。需要時執行 ${fix}。"
    fi
  done
  if [ ! -f "$ROOT/.venv/bin/python" ] && [ "$VENV_OK" = 0 ]; then :; fi
fi

# ---- 會議分說話人（選用）
DIAR_DIR="${OWNVOICE_DIARIZER_MODELS:-$HOME/Library/Application Support/FluidAudio/Models/speaker-diarization}"
diar_ok=1
for part in Segmentation Embedding FBank PldaRho; do [ -e "$DIAR_DIR/$part.mlmodelc" ] || diar_ok=0; done
if [ -x "$ROOT/.build/diarizer/fluidaudiocli" ]; then diar_tool="$ROOT/.build/diarizer/fluidaudiocli"; elif [ -x "$APP/Contents/Helpers/fluidaudiocli" ]; then diar_tool="$APP/Contents/Helpers/fluidaudiocli"; else diar_tool=""; fi
if [ -z "$diar_tool" ]; then
  warn "會議分說話人：分人工具還沒有。還沒建置過 App 時這是正常的，執行 bash scripts/install.sh 建置後就會有；沒有它，會議記錄照常，只是不會分出誰在說話。"
elif [ "$diar_ok" = 1 ]; then
  good "會議分說話人：分人工具與模型（Segmentation、Embedding、FBank、PldaRho）都在"
else
  warn "會議分說話人：分人工具在，但模型不在（${DIAR_DIR}）。會議記錄照常，只是不會分出誰在說話；執行 bash scripts/install.sh 會嘗試取得（約 21 MB，需要連網）。"
fi

# ---- 執行狀態
if ps -axo comm= 2>/dev/null | grep -q '/Contents/MacOS/OwnVoice$'; then
  good "原聲：正在執行"
else
  warn "原聲：目前沒有在執行（要用時從 ~/Applications 開啟）。"
fi

echo ""
if [ "$MISSING" -eq 0 ]; then
  if [ "$NOTES" -gt 0 ]; then
    echo "總結：沒有缺少的項目，另有 $NOTES 項提醒（不影響日常口述與會議）。"
  else
    echo "總結：全部正常。"
  fi
  echo "結束碼 0：沒有 [缺少] 的項目（[提醒] 不影響結束碼）。"
  exit 0
fi
echo "總結：有 $MISSING 項缺少，先處理上面第一個標示 [缺少] 的項目；多數情況重跑 bash scripts/install.sh 就會補齊。"
echo "結束碼 1：至少有一項 [缺少]（[提醒] 不影響結束碼）。"
exit 1
