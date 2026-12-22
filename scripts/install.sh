#!/bin/bash
# 原聲 by N：一個指令安裝（給使用者與 AI 助理看）
#
# 用法（在這個專案資料夾裡）：
#   bash scripts/install.sh              完整安裝，缺什麼就停下來告訴你怎麼補
#   bash scripts/install.sh --check      只檢查，不改任何東西；結束碼 0 代表可以直接安裝
#   bash scripts/install.sh --auto       沒有 Python 3.12 時自動裝（用 uv 或 Homebrew；兩個都沒有就先下載一份 uv 放進專案資料夾）
#
# 旗標：
#   --check         只檢查，不下載、不建置、不寫任何檔案
#   --auto          允許腳本自己安裝 Python 3.12（uv 優先，其次 Homebrew；都沒有時下載 uv 到 .build/tools/）。不用 sudo、不改 shell 設定
#   --skip-models   不下載模型，也不取得會議分人模型（之後可重跑腳本補）
#   --with-voice    連「語音合成」模型（約 3.1 GB）一起下載；口述與開會用不到，只有製作旁白會用
#   --dictation-only 只下載口述的兩個模型（辨識、文字整理）；會議整理（重點、說定的事、標題）不能用，只有逐字稿
#   --no-install    只建置，不裝到 ~/Applications/
#   --no-open       裝完不自動開啟 App
#   -h, --help      顯示說明
#
# 可重跑：每一步先檢查是否已完成，已完成的會跳過並說明。更新時 git pull 後重跑同一個指令即可。
# 環境變數：OWNVOICE_PYTHON（指定 Python 3.12 的路徑，優先於自動尋找）、OWNVOICE_DATA_DIR（模型與資料位置，
#           預設 ~/Library/Application Support/OwnVoice）、OWNVOICE_MODEL_MANIFEST（模型清單，預設 config/models.json）。
#
# 結束碼對照（失敗時印出「哪一步、原因、可複製的修法」；--check 時回報第一個擋住安裝的項目）：
#    0  成功（--check 時代表可以直接安裝）
#    2  旗標用錯
#    3  專案檔案不完整（缺 config/models.json、scripts/setup.sh 等），請重新 git clone 或 git pull
#   10  不是 Apple Silicon Mac，或終端機正以 Rosetta 執行
#   11  macOS 低於 14.0
#   12  磁碟剩餘空間不夠
#   13  沒有 Xcode Command Line Tools（或 xcrun 找不到 swiftc）
#   14  找不到 Python 3.12，需要使用者或 AI 選一種裝法（或加 --auto）
#   15  --auto 安裝 Python 3.12 失敗
#   16  簽章身分建立失敗
#   17  .venv 或 Python 套件安裝失敗
#   18  App 建置失敗
#   19  模型下載失敗
#   20  安裝到 ~/Applications 失敗（含原聲正在執行，要先結束）
#   21  開啟 App 失敗
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ORIG_ARGS="$*"
CHECK=0; AUTO=0; SKIP_MODELS=0; WITH_VOICE=0; DICTATION_ONLY=0; NO_INSTALL=0; NO_OPEN=0
for arg in "$@"; do
  case "$arg" in
    --check) CHECK=1 ;;
    --auto) AUTO=1 ;;
    --skip-models) SKIP_MODELS=1 ;;
    --with-voice) WITH_VOICE=1 ;;
    --dictation-only) DICTATION_ONLY=1 ;;
    --no-install) NO_INSTALL=1 ;;
    --no-open) NO_OPEN=1 ;;
    -h|--help) sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "不認得的旗標：${arg}（用 --help 看可用的旗標）" >&2; exit 2 ;;
  esac
done
if [ "$WITH_VOICE" = 1 ] && [ "$DICTATION_ONLY" = 1 ]; then
  echo "--with-voice 與 --dictation-only 不能一起用：前者多下載語音合成，後者只留口述的兩個模型。" >&2
  exit 2
fi

TOTAL=9
# 這份腳本與專案實際驗證過的 macOS 版本（建置與使用都在這個版本上做過）。build.sh 沒有指定 -target，
# 建出來的程式最低系統版本等於建置當下的系統；原始碼用 macOS 15.2 與 26.5 的 SDK 檢查過編得過（2026-12-22），舊版編譯工具沒驗過。
VERIFIED_MACOS="27.2.1"
STEP_NO=0
STEP_NAME=""
BLOCK_COUNT=0
FIRST_CODE=0
CHILD_PID=""
LOG_FILE=""
DATA="${OWNVOICE_DATA_DIR:-$HOME/Library/Application Support/OwnVoice}"
MANIFEST="${OWNVOICE_MODEL_MANIFEST:-$ROOT/config/models.json}"
VENV_PY="$ROOT/.venv/bin/python"
APP="$ROOT/dist/原聲.app"
EXE="$APP/Contents/MacOS/OwnVoice"
INSTALLED_APP="$HOME/Applications/原聲.app"
PY=""
PY_SRC=""

cleanup() {
  if [ -n "$CHILD_PID" ]; then kill "$CHILD_PID" 2>/dev/null; fi
}
trap cleanup EXIT
trap 'echo; echo "已中斷。已完成的步驟不會丟失，重跑同一個指令會從還沒做的地方繼續。"; exit 130' INT TERM

say() { printf '%s\n' "$*"; }
step() { STEP_NO=$1; STEP_NAME=$2; say "［$1/${TOTAL}］$2…"; }
ok() { say "    已就緒：$*"; }
skip() { say "    已完成，跳過：$*"; }
todo() { say "    待安裝：$*"; }
note() { say "    $*"; }

# problem 結束碼 原因 修法：安裝時印出三件事並結束；--check 時記下來繼續往下檢查
problem() {
  local code=$1 reason=$2 fix=$3
  say ""
  if [ "$CHECK" = 1 ]; then
    say "    缺少：第 $STEP_NO 步「${STEP_NAME}」需要你先處理（結束碼 ${code}）"
    say "    原因：$reason"
    say "    修法（可直接複製）："
    printf '%s\n' "$fix" | sed 's/^/        /'
    BLOCK_COUNT=$((BLOCK_COUNT + 1))
    if [ "$FIRST_CODE" = 0 ]; then FIRST_CODE=$code; fi
    return 0
  fi
  say "【失敗】第 $STEP_NO 步「${STEP_NAME}」"
  say "原因：$reason"
  say "修法（可直接複製）："
  printf '%s\n' "$fix" | sed 's/^/    /'
  say "修好後重跑：bash scripts/install.sh $ORIG_ARGS"
  say "結束碼：$code"
  exit "$code"
}

gb() { awk -v b="$1" 'BEGIN{printf "%.1f", b/1000000000}'; }
tail_of() { tail -n "${2:-8}" "$1" 2>/dev/null | sed 's/^/        /'; }

# ---------------------------------------------------------------- 狀態探測（只讀）

py312_ok() {
  [ -n "${1:-}" ] && [ -x "$1" ] && "$1" -B -c 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)' >/dev/null 2>&1
}

find_uv() {
  local c
  for c in "$(command -v uv 2>/dev/null)" "$ROOT/.build/tools/uv" "$HOME/.local/bin/uv" "$HOME/.cargo/bin/uv" /opt/homebrew/bin/uv /usr/local/bin/uv; do
    if [ -n "$c" ] && [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  return 1
}

# 這台沒有 uv 也沒有 Homebrew 時（全新的 Mac 多半如此），從 uv 的官方發行頁抓一份放進專案的 .build/tools/。
# 只放在專案資料夾裡：不改 PATH、不動 shell 設定檔、不用 sudo；刪掉專案資料夾就一起消失。
UV_RELEASE_URL="https://github.com/astral-sh/uv/releases/latest/download/uv-aarch64-apple-darwin.tar.gz"
bootstrap_uv() {
  local dir="$ROOT/.build/tools" tmp want got
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/ownvoice-uv.XXXXXX")" || return 1
  if curl -fsSL --retry 2 -o "$tmp/uv.tar.gz" "$UV_RELEASE_URL" \
     && curl -fsSL --retry 2 -o "$tmp/uv.sha256" "$UV_RELEASE_URL.sha256"; then
    want="$(awk '{print $1; exit}' "$tmp/uv.sha256")"
    got="$(shasum -a 256 "$tmp/uv.tar.gz" | awk '{print $1}')"
    if [ -n "$want" ] && [ "$want" = "$got" ] && tar -xzf "$tmp/uv.tar.gz" -C "$tmp" 2>/dev/null; then
      mkdir -p "$dir" && cp "$tmp"/uv-*/uv "$dir/uv" 2>/dev/null && chmod +x "$dir/uv"
    fi
  fi
  rm -rf "$tmp"
  [ -x "$dir/uv" ] && "$dir/uv" --version >/dev/null 2>&1
}

find_brew() {
  local c
  for c in "$(command -v brew 2>/dev/null)" /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -n "$c" ] && [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  return 1
}

# 依序找：OWNVOICE_PYTHON、PATH 的 python3.12、Homebrew、uv。找到時設 PY 與 PY_SRC。
find_python312() {
  local c uv
  PY=""; PY_SRC=""
  if [ -n "${OWNVOICE_PYTHON:-}" ]; then
    if py312_ok "$OWNVOICE_PYTHON"; then PY="$OWNVOICE_PYTHON"; PY_SRC="環境變數 OWNVOICE_PYTHON"; return 0; fi
    PY_SRC="bad-env"; return 1
  fi
  c="$(command -v python3.12 2>/dev/null)"
  if py312_ok "$c"; then PY="$c"; PY_SRC="PATH 裡的 python3.12"; return 0; fi
  for c in /opt/homebrew/bin/python3.12 /opt/homebrew/opt/python@3.12/bin/python3.12 /usr/local/bin/python3.12 /usr/local/opt/python@3.12/bin/python3.12; do
    if py312_ok "$c"; then PY="$c"; PY_SRC="Homebrew"; return 0; fi
  done
  uv="$(find_uv)"
  if [ -n "$uv" ]; then
    # 從根目錄找，避免 uv 把專案自己的 .venv 當成系統 Python
    c="$(cd / && env -u VIRTUAL_ENV "$uv" python find --no-project 3.12 2>/dev/null)"
    if [ -n "$c" ] && [ "$c" != "$ROOT/.venv/bin/python3" ] && [ "$c" != "$ROOT/.venv/bin/python" ] && py312_ok "$c"; then
      PY="$c"; PY_SRC="uv"; return 0
    fi
  fi
  for c in "$HOME"/.local/share/uv/python/cpython-3.12*/bin/python3.12; do
    if py312_ok "$c"; then PY="$c"; PY_SRC="uv 管理的版本"; return 0; fi
  done
  return 1
}

VENV_STATE="none"   # none（沒有）／broken（壞的或不是 3.12）／ok
venv_check() {
  if [ ! -e "$VENV_PY" ]; then VENV_STATE="none"; return; fi
  if py312_ok "$VENV_PY"; then VENV_STATE="ok"; else VENV_STATE="broken"; fi
}

# 印出缺的或版本不符的套件（空字串代表都齊）
pkg_missing() {
  "$VENV_PY" -B -c '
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
' "$ROOT/engine/requirements.txt" 2>/dev/null
}

PKG_STATE="none"    # ok／missing／none（沒有 .venv 可查）
PKG_DETAIL=""
pkg_check() {
  PKG_DETAIL=""
  if [ "$VENV_STATE" != ok ]; then PKG_STATE="none"; return; fi
  PKG_DETAIL="$(pkg_missing)"
  if [ -z "$PKG_DETAIL" ] && "$VENV_PY" -B -c 'pass' >/dev/null 2>&1; then PKG_STATE="ok"; else PKG_STATE="missing"; fi
}

APP_STATE="none"    # none／stale／ok
APP_WHY=""
app_check() {
  local newer
  APP_WHY=""
  if [ ! -x "$EXE" ]; then APP_STATE="none"; return; fi
  if [ "$(cat "$APP/Contents/Resources/project-path.txt" 2>/dev/null)" != "$ROOT" ]; then
    APP_STATE="stale"; APP_WHY="App 記的專案位置跟現在不同（資料夾被搬過）"; return
  fi
  if ! /usr/bin/codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    APP_STATE="stale"; APP_WHY="簽章驗證沒過"; return
  fi
  newer="$(find "$ROOT/Sources" "$ROOT/meeting/core" "$ROOT/assets" "$ROOT/scripts/build.sh" "$ROOT/scripts/build_diarizer.sh" \
    "$ROOT/scripts/make_sounds.py" "$ROOT/scripts/make_icon.py" "$ROOT/scripts/package_icon.swift" -newer "$EXE" -print -quit 2>/dev/null)"
  if [ -n "$newer" ]; then APP_STATE="stale"; APP_WHY="原始碼比建好的 App 新（更新過）"; return; fi
  APP_STATE="ok"
}

app_running() { ps -axo comm= 2>/dev/null | grep -q '/Contents/MacOS/OwnVoice$'; }

# 模型：名稱、大小、位置都從 config/models.json 讀（用 macOS 內建的 plutil，不需要 Python）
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
role_purpose() {
  case "$1" in
    ownvoice.asr) printf '語音辨識（口述與會議逐字稿都要用）' ;;
    ownvoice.polish) printf '口述文字整理（補標點、去贅詞）' ;;
    ownvoice.rewrite) printf '會議重點整理與自動標題、「整理口述」模式' ;;
    ownvoice.tts) printf '語音合成（製作旁白用；口述與開會用不到）' ;;
    *) printf '%s' "$1" ;;
  esac
}
wanted_roles() {
  printf 'ownvoice.asr ownvoice.polish'
  if [ "$DICTATION_ONLY" = 0 ]; then printf ' ownvoice.rewrite'; fi
  if [ "$WITH_VOICE" = 1 ]; then printf ' ownvoice.tts'; fi
}

TODO_ROLES=""
TODO_BYTES=0
WANT_BYTES=0
plan_models() {
  local role b
  TODO_ROLES=""; TODO_BYTES=0; WANT_BYTES=0
  for role in $(wanted_roles); do
    b="$(role_field "$role" download_bytes)"
    b="${b:-0}"
    WANT_BYTES=$((WANT_BYTES + b))
    if ! role_ready "$role"; then
      TODO_ROLES="$TODO_ROLES $role"
      TODO_BYTES=$((TODO_BYTES + b))
    fi
  done
}

avail_bytes() {
  local p=$1
  while [ ! -d "$p" ]; do p="$(dirname "$p")"; done
  df -Pk "$p" | awk 'NR==2{print $4 * 1024}'
}
fs_of() {
  local p=$1
  while [ ! -d "$p" ]; do p="$(dirname "$p")"; done
  df -Pk "$p" | awk 'NR==2{print $1}'
}

# ---------------------------------------------------------------- 開始

say "原聲 by N 安裝腳本"
say "專案資料夾：$ROOT"
if [ "$CHECK" = 1 ]; then say "模式：只檢查，不會改任何東西"; fi
say ""

for f in config/models.json scripts/setup.sh scripts/build.sh scripts/local_signing.py scripts/install_app.py engine/download_models.py engine/requirements.txt; do
  if [ ! -f "$ROOT/$f" ]; then
    STEP_NO=0; STEP_NAME="確認專案檔案"
    problem 3 "專案裡少了 ${f}，可能是下載不完整或不在原聲的專案資料夾裡。" "cd \"$ROOT\" && git status && git pull"
    if [ "$CHECK" = 1 ]; then break; fi
  fi
done
if [ ! -f "$MANIFEST" ]; then
  say "找不到模型清單 ${MANIFEST}，無法繼續。"
  exit 3
fi

venv_check
pkg_check
app_check
plan_models

# ---------------------------------------------------------------- 1. Mac 與磁碟
step 1 "檢查這台 Mac（晶片、系統版本、磁碟空間）"
if [ "$(uname -s)" != Darwin ]; then
  problem 10 "原聲只能在 macOS 上安裝。" "（沒有修法：請改用 Apple Silicon 的 Mac）"
elif [ "$(uname -m)" != arm64 ]; then
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then
    problem 10 "這台是 Apple Silicon Mac，但目前的終端機用 Rosetta（Intel 模式）在跑。" "arch -arm64 bash scripts/install.sh $ORIG_ARGS"
  else
    problem 10 "這是 Intel Mac；原聲的語音引擎（MLX）只支援 Apple Silicon（M1 以後）。" "（沒有修法：請改用 Apple Silicon 的 Mac）"
  fi
else
  ver="$(sw_vers -productVersion 2>/dev/null)"
  major="${ver%%.*}"
  rest="${ver#*.}"; if [ "$rest" = "$ver" ]; then minor=0; else minor="${rest%%.*}"; fi
  case "$major" in ''|*[!0-9]*) major=0 ;; esac
  case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
  if [ "$major" -lt 14 ]; then
    problem 11 "macOS 是 ${ver}，原聲最低需要 14.0。" "到「系統設定 > 一般 > 軟體更新」升級 macOS，再重跑本腳本。"
  else
    ok "Apple Silicon、macOS $ver"
    patch="${rest#*.}"; if [ "$patch" = "$rest" ]; then patch=0; fi
    case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
    vmajor="${VERIFIED_MACOS%%.*}"; vrest="${VERIFIED_MACOS#*.}"; vminor="${vrest%%.*}"; vpatch="${vrest#*.}"
    if [ $((major * 1000000 + minor * 1000 + patch)) -lt $((vmajor * 1000000 + vminor * 1000 + vpatch)) ]; then
      note "提醒：作者是在 macOS $VERIFIED_MACOS 上用的，這個版本還沒有人長期用過。如果建置那一步失敗，先到「軟體更新」更新開發工具再重跑，或把錯誤訊息交給 AI 助理。"
    fi
    if [ "$major" -eq 14 ] && [ "$minor" -lt 4 ]; then
      note "提醒：macOS 14.4 以上才能在會議中錄電腦播出的聲音；目前這版只能錄麥克風。口述不受影響，要用這項功能請升級 macOS。"
    fi
  fi
  need_env=0
  if [ "$VENV_STATE" != ok ] || [ "$PKG_STATE" != ok ] || [ "$APP_STATE" != ok ]; then need_env=6000000000; fi
  margin=1000000000
  root_avail="$(avail_bytes "$ROOT")"
  data_avail="$(avail_bytes "$DATA")"
  if [ "$(fs_of "$ROOT")" = "$(fs_of "$DATA")" ]; then
    need=$((need_env + TODO_BYTES + margin))
    if [ "$root_avail" -lt "$need" ]; then
      problem 12 "剩餘空間約 $(gb "$root_avail") GB，這次預計要 $(gb "$need") GB（Python 套件與建置約 $(gb "$need_env") GB 的估計值、待下載的模型 $(gb "$TODO_BYTES") GB、保留 1 GB）。" \
"清出至少 $(gb $((need - root_avail))) GB（清空垃圾桶、刪不用的 App 或下載資料夾）後重跑；
或先裝 App、之後再下載模型：bash scripts/install.sh --skip-models"
    else
      ok "剩餘空間約 $(gb "$root_avail") GB，這次預計用約 $(gb $((need_env + TODO_BYTES))) GB"
    fi
  else
    if [ "$root_avail" -lt $((need_env + margin)) ] || [ "$data_avail" -lt $((TODO_BYTES + margin)) ]; then
      problem 12 "專案所在的磁碟剩 $(gb "$root_avail") GB（需要約 $(gb $((need_env + margin))) GB），模型位置的磁碟剩 $(gb "$data_avail") GB（需要約 $(gb $((TODO_BYTES + margin))) GB）。" "清出空間後重跑。"
    else
      ok "兩個磁碟的剩餘空間都夠"
    fi
  fi
fi

case "$ROOT" in
  /tmp/*|/private/tmp/*|/var/folders/*|/private/var/folders/*|"$HOME"/Downloads/*|"$HOME"/Library/Mobile\ Documents/*)
    note "提醒：專案放在 ${ROOT}。原聲會一直使用這個資料夾，放在暫存、下載或 iCloud 雲碟裡，可能被系統清掉或被同步搬走；建議搬到像 ~/ownvoice 的地方，再重跑本腳本。"
    ;;
esac
if [ "$NO_INSTALL" = 0 ] && [ -d "$INSTALLED_APP" ] && app_running; then
  note "提醒：原聲正在執行。最後一步安裝時需要先結束原聲。可以現在就結束它（選單列的原聲圖示 >「結束」），或等腳本停下來再結束、重跑。"
fi

# ---------------------------------------------------------------- 2. Command Line Tools
step 2 "檢查 Xcode Command Line Tools（編譯 App 要用）"
dev_dir="$(xcode-select -p 2>/dev/null)"
if [ -z "$dev_dir" ] || [ ! -d "$dev_dir" ]; then
  problem 13 "這台 Mac 還沒有安裝 Command Line Tools。下面的指令會跳出 macOS 系統視窗，要你本人按「安裝」並同意條款，下載安裝約需幾分鐘；腳本不能代按。" \
"xcode-select --install
# 視窗跑完、顯示「軟體已安裝」之後，重跑 bash scripts/install.sh $ORIG_ARGS"
elif ! xcrun --find swiftc >/dev/null 2>&1; then
  problem 13 "找得到開發工具資料夾，但 xcrun 找不到 swiftc（若裝了完整 Xcode，常見原因是還沒同意授權條款）。" \
"sudo xcodebuild -license accept
# 這行需要你本人輸入電腦的登入密碼；或開一次 Xcode.app 同意條款"
else
  ok "Command Line Tools（${dev_dir}）"
fi

# ---------------------------------------------------------------- 3. Python 3.12
step 3 "準備 Python 3.12（語音引擎要用）"
if find_python312; then
  ok "Python 3.12：${PY}（來源：${PY_SRC}）"
elif [ "$PY_SRC" = "bad-env" ]; then
  problem 14 "環境變數 OWNVOICE_PYTHON 指到的 $OWNVOICE_PYTHON 不存在，或不是 Python 3.12。" \
"unset OWNVOICE_PYTHON
# 或改成正確的 3.12 路徑：export OWNVOICE_PYTHON=/path/to/python3.12"
elif [ "$VENV_STATE" = ok ]; then
  PY="$VENV_PY"
  ok "沿用專案裡已有的 .venv（Python 3.12）"
else
  UV="$(find_uv)"; BREW="$(find_brew)"
  NEED_UV=0
  if [ "$AUTO" = 1 ] && [ -z "$UV" ] && [ -z "$BREW" ]; then NEED_UV=1; fi
  if [ "$NEED_UV" = 1 ] && [ "$CHECK" = 0 ]; then
    note "這台沒有 uv 也沒有 Homebrew。依 --auto 從 uv 官方發行頁下載一份（約 15 MB）放進專案的 .build/tools/，只給這個專案用。"
    if bootstrap_uv; then
      UV="$ROOT/.build/tools/uv"
    else
      problem 15 "下載 uv 沒有成功（沒有網路、被防火牆擋住，或下載的檔案核對不符）。" "# 確認這台連得到 github.com 後重跑：
bash scripts/install.sh $ORIG_ARGS
# 或自己裝好 Python 3.12（python.org 的安裝檔也可以），再設定 OWNVOICE_PYTHON 指到它後重跑"
    fi
  fi
  if [ "$AUTO" = 1 ] && { [ -n "$UV" ] || [ -n "$BREW" ] || [ "$NEED_UV" = 1 ]; }; then
    if [ -n "$UV" ] || [ "$NEED_UV" = 1 ]; then tool="uv"; else tool="Homebrew"; fi
    if [ "$CHECK" = 1 ]; then
      if [ "$NEED_UV" = 1 ]; then
        todo "會先下載 uv（約 15 MB，放進專案的 .build/tools/），再用它安裝 Python 3.12（--auto）"
      else
        todo "會用 $tool 安裝 Python 3.12（--auto）"
      fi
    else
      note "沒有找到 Python 3.12，依 --auto 用 $tool 安裝（需要連網，通常一兩分鐘）…"
      if [ -n "$UV" ]; then
        "$UV" python install 3.12
      else
        "$BREW" install python@3.12
      fi
      rc=$?
      find_python312
      if [ -z "$PY" ]; then
        if [ -n "$UV" ]; then
          problem 15 "用 uv 安裝 Python 3.12 沒有成功（指令結束碼 ${rc}），或安裝後仍找不到。" "\"$UV\" python install 3.12
# 成功後重跑 bash scripts/install.sh $ORIG_ARGS"
        else
          problem 15 "用 Homebrew 安裝 python@3.12 沒有成功（指令結束碼 ${rc}），或安裝後仍找不到。" "\"$BREW\" install python@3.12
# 成功後重跑 bash scripts/install.sh $ORIG_ARGS"
        fi
      else
        ok "Python 3.12 已安裝：${PY}（來源：${PY_SRC}）"
      fi
    fi
  else
    why="沒有加 --auto，腳本不會自己裝東西。"
    fix="# 最省事：讓腳本代勞（不用 sudo；這台沒有 uv 或 Homebrew 時，會先下載一份 uv 放進專案資料夾）
bash scripts/install.sh --auto ${ORIG_ARGS/--check/}
# 或自己來，任選一種："
    if [ -n "$UV" ]; then fix="$fix
\"$UV\" python install 3.12"; fi
    if [ -n "$BREW" ]; then fix="$fix
\"$BREW\" install python@3.12"; fi
    if [ -z "$UV" ] && [ -z "$BREW" ]; then fix="$fix
# 到 python.org 下載 Python 3.12 的安裝檔裝好"; fi
    fix="$fix
# 裝好後重跑：bash scripts/install.sh $ORIG_ARGS"
    problem 14 "找不到 Python 3.12（找過 OWNVOICE_PYTHON、PATH、Homebrew、uv）。$why" "$fix"
  fi
fi

# ---------------------------------------------------------------- 4. 簽章身分
step 4 "建立這台 Mac 專用的簽章身分（只做一次）"
SIGN_DIR="$ROOT/.local-signing"
if [ -f "$SIGN_DIR/identity.json" ]; then
  skip "簽章身分已存在；之後重新建置 App，你給過的系統權限不會被重設"
elif [ "$CHECK" = 1 ]; then
  if [ -d "$SIGN_DIR" ]; then
    todo "上次建立簽章身分中斷了，安裝時會把殘留資料夾改名收起來再重建"
  else
    todo "第一次安裝會建立（約十秒；不會跳視窗、不需要輸入密碼）"
  fi
else
  note "這一步會在專案資料夾的 .local-signing/ 建立一把只給這份原聲用的自簽憑證與獨立鑰匙圈。"
  note "預期不會跳出任何視窗，也不需要輸入密碼（鑰匙圈密碼是隨機產生的，存在該資料夾）；不會更動系統的信任設定。"
  note "若 macOS 還是跳出視窗，請先暫停，把視窗上的字告訴你的 AI 助理再決定。"
  if [ -e "$SIGN_DIR" ]; then
    moved="$ROOT/.local-signing.incomplete-$(date +%Y%m%d-%H%M%S)"
    mv "$SIGN_DIR" "$moved"
    note "發現上次中斷的殘留資料夾，已改名為 $(basename "$moved")（沒有刪除，確定不要時可自己刪掉）。"
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    problem 16 "找不到 openssl 指令，簽章身分建不起來。" "ls -l /usr/bin/openssl
# 正常的 macOS 都有這個檔；沒有的話請回報給 AI 助理"
  fi
  sign_log="$(mktemp "${TMPDIR:-/tmp}/ownvoice-sign.XXXXXX")"
  if ! python3 "$ROOT/scripts/local_signing.py" setup >"$sign_log" 2>&1 || [ ! -f "$SIGN_DIR/identity.json" ]; then
    reason="local_signing.py setup 沒有成功。最後幾行輸出：
$(tail_of "$sign_log" 6)"
    rm -f "$sign_log"
    problem 16 "$reason" "# 殘留的 .local-signing/ 下次重跑會自動改名收起來；確認原因後重跑即可
bash scripts/install.sh $ORIG_ARGS"
  fi
  rm -f "$sign_log"
  ok "簽章身分已建立"
fi

# ---------------------------------------------------------------- 5. 環境與建置
step 5 "建立 Python 環境、安裝套件並建置 App（第一次要好幾分鐘）"
if [ "$VENV_STATE" = broken ]; then
  if [ "$CHECK" = 1 ]; then
    note ".venv 存在但不能用（Python 壞了或不是 3.12，常見原因是資料夾被搬過）。安裝時會把它改名為 .venv.broken-日期時間（不刪除），再建新的。"
  else
    moved="$ROOT/.venv.broken-$(date +%Y%m%d-%H%M%S)"
    mv "$ROOT/.venv" "$moved"
    note ".venv 不能用（常見原因是資料夾被搬過），已改名為 $(basename "$moved")（沒有刪除，確定不要時可自己刪掉），接著建新的。"
    VENV_STATE="none"; PKG_STATE="none"
  fi
fi
if [ "$CHECK" = 1 ]; then
  case "$VENV_STATE:$PKG_STATE" in
    ok:ok) ok ".venv 與 Python 套件都齊了" ;;
    ok:missing) todo "Python 套件要補裝：${PKG_DETAIL:-無法檢查}" ;;
    *) todo "會建立 .venv 並安裝 engine/requirements.txt 的套件（需要連網）" ;;
  esac
  case "$APP_STATE" in
    ok) ok "dist/原聲.app 已建好、簽章有效、跟原始碼同步" ;;
    stale) todo "需要重新建置 dist/原聲.app：$APP_WHY" ;;
    *) todo "會建置 dist/原聲.app（第一次會連網抓會議分人工具的原始碼並編譯）" ;;
  esac
else
  if [ "$VENV_STATE" = ok ] && [ "$PKG_STATE" = ok ] && [ "$APP_STATE" = ok ]; then
    skip ".venv、套件與 App 都已是最新"
  else
    if [ "$VENV_STATE" = ok ] && [ "$PKG_STATE" = ok ]; then
      note ".venv 與套件已齊，只重新建置 App（原因：${APP_WHY:-還沒建過}）…"
      script="build.sh"
    else
      note "沒有可用的 .venv 或套件不齊（${PKG_DETAIL:-需要建立}），會建立並安裝，再建置 App。需要連網。"
      script="setup.sh"
    fi
    note "畫面一陣子沒動是正常的，每分鐘會回報一次還在進行。"
    LOG_FILE="$(mktemp "${TMPDIR:-/tmp}/ownvoice-build.XXXXXX")"
    OWNVOICE_PYTHON="$PY" bash "$ROOT/scripts/$script" >"$LOG_FILE" 2>&1 &
    CHILD_PID=$!
    waited=0
    while kill -0 "$CHILD_PID" 2>/dev/null; do
      sleep 5
      waited=$((waited + 5))
      if [ $((waited % 60)) -eq 0 ]; then note "…還在進行（已約 $((waited / 60)) 分鐘）"; fi
    done
    wait "$CHILD_PID"; rc=$?
    CHILD_PID=""
    venv_check; pkg_check; app_check
    if [ "$rc" -ne 0 ] || [ "$APP_STATE" != ok ]; then
      if [ "$VENV_STATE" != ok ]; then
        code=17; what="建立 .venv 失敗"
      elif [ "$PKG_STATE" != ok ]; then
        code=17; what="安裝 Python 套件失敗（${PKG_DETAIL:-不明}）；常見原因是沒有網路"
      else
        code=18; what="建置 App 失敗"
      fi
      problem "$code" "${what}（scripts/$script 結束碼 ${rc}）。完整輸出留在 $LOG_FILE ，最後幾行：
$(tail_of "$LOG_FILE" 10)" "bash scripts/install.sh $ORIG_ARGS
# 仍失敗時，把 $LOG_FILE 的內容交給 AI 助理判讀"
    fi
    rm -f "$LOG_FILE"; LOG_FILE=""
    ok "環境與 App 已備妥：$APP"
  fi
fi

# ---------------------------------------------------------------- 6. 模型
step 6 "下載本機語音模型"
if [ "$SKIP_MODELS" = 1 ]; then
  skip "依 --skip-models 略過模型下載（沒有模型時 App 不能口述；之後重跑腳本不帶這個旗標即可補下載）"
else
  note "存放位置：$DATA/models/（只在你的 Mac 上，不會上傳）"
  note "來源：huggingface.co（需要連網；只下載模型檔，不傳任何資料）"
  for role in $(wanted_roles); do
    b="$(role_field "$role" download_bytes)"
    if role_ready "$role"; then state="已下載"; else state="待下載"; fi
    note "$(printf '%-6s %5s GB  %s｜%s' "$state" "$(gb "${b:-0}")" "$(role_field "$role" model)" "$(role_purpose "$role")")"
  done
  if [ "$WITH_VOICE" = 0 ]; then note "沒有下載：語音合成模型（約 $(gb "$(role_field ownvoice.tts download_bytes)") GB），要用「製作旁白」時加 --with-voice 補下載。"; fi
  if [ "$DICTATION_ONLY" = 1 ]; then note "沒有下載：會議整理模型 Qwen3 4B（約 $(gb "$(role_field ownvoice.rewrite download_bytes)") GB）。會議整理（重點、說定的事、誰要做什麼、標題）不能用，會議只會有逐字稿；之後不加 --dictation-only 重跑即可補下載。"; fi
  if [ -z "$TODO_ROLES" ]; then
    skip "需要的模型都已下載（共 $(gb "$WANT_BYTES") GB）"
  elif [ "$CHECK" = 1 ]; then
    todo "會下載 $(gb "$TODO_BYTES") GB（需要連網）"
  else
    note "這次要下載合計 $(gb "$TODO_BYTES") GB。以每秒 10 MB 估算約 $(awk -v b="$TODO_BYTES" 'BEGIN{printf "%d", b/10000000/60 + 1}') 分鐘，實際看你的網速；中斷後重跑會續傳。"
    if [ ! -x "$VENV_PY" ]; then
      problem 17 "還沒有可用的 .venv，沒辦法執行模型下載。" "bash scripts/install.sh $ORIG_ARGS   # 不要加 --skip-models 以外的略過旗標，讓上一步先完成"
    fi
    if [ -t 1 ]; then
      # shellcheck disable=SC2086
      "$VENV_PY" "$ROOT/engine/download_models.py" --roles $TODO_ROLES
      rc=$?
    else
      # 不是終端機（例如 AI 助理執行）：關掉進度條，下載放背景，每 60 秒回報一次
      export HF_HUB_DISABLE_PROGRESS_BARS=1
      # shellcheck disable=SC2086
      "$VENV_PY" "$ROOT/engine/download_models.py" --roles $TODO_ROLES &
      CHILD_PID=$!
      waited=0
      while kill -0 "$CHILD_PID" 2>/dev/null; do
        sleep 5
        waited=$((waited + 5))
        if [ $((waited % 60)) -eq 0 ]; then
          have="$(du -sk "$DATA/models" 2>/dev/null | awk '{print $1 * 1024}')"
          note "…還在下載（已約 $((waited / 60)) 分鐘，目前約 $(gb "${have:-0}") GB／共 $(gb "$WANT_BYTES") GB）"
        fi
      done
      wait "$CHILD_PID"; rc=$?
      CHILD_PID=""
    fi
    plan_models
    if [ "$rc" -ne 0 ] || [ -n "$TODO_ROLES" ]; then
      problem 19 "模型下載沒有完成（download_models.py 結束碼 ${rc}；還缺：${TODO_ROLES:-無}）。常見原因是網路中斷或磁碟空間不足。" "bash scripts/install.sh $ORIG_ARGS
# 已下載完的檔案會跳過，沒下完的會續傳"
    fi
    ok "模型已下載並通過檔案大小與 SHA-256 核對"
  fi
fi

# ---------------------------------------------------------------- 7. 會議分人模型
step 7 "取得會議「分出誰在說話」的模型（約 21 MB，選用）"
DIAR_DIR="${OWNVOICE_DIARIZER_MODELS:-$HOME/Library/Application Support/FluidAudio/Models/speaker-diarization}"
diar_present() {
  local p
  for p in Segmentation Embedding FBank PldaRho; do [ -e "$DIAR_DIR/$p.mlmodelc" ] || return 1; done
  return 0
}
diar_tool() {
  if [ -x "$ROOT/.build/diarizer/fluidaudiocli" ]; then printf '%s' "$ROOT/.build/diarizer/fluidaudiocli"
  elif [ -x "$APP/Contents/Helpers/fluidaudiocli" ]; then printf '%s' "$APP/Contents/Helpers/fluidaudiocli"
  else return 1; fi
}
if diar_present; then
  skip "分人模型已在 $DIAR_DIR"
elif [ "$SKIP_MODELS" = 1 ]; then
  skip "依 --skip-models 略過；沒有這個模型時，會議記錄照常，只是不會分出誰在說話"
elif [ "$CHECK" = 1 ]; then
  todo "安裝時會取得（約 21 MB，需要連網）；取不到也不擋安裝，只是會議記錄不會分出誰在說話"
elif [ -n "${OWNVOICE_DIARIZER_MODELS:-}" ]; then
  note "OWNVOICE_DIARIZER_MODELS 指到 $DIAR_DIR ，但裡面的分人模型不齊，腳本不會替自訂位置下載。會議記錄照常，只是不會分出誰在說話。"
else
  note "分人工具（FluidAudio）第一次處理聲音時會自己從 huggingface.co 下載分人模型（約 21 MB）到 ~/Library/Application Support/FluidAudio/。"
  note "這裡用一段 3 秒的合成測試音（不是你的錄音）觸發一次，之後 App 的整理行程在斷網沙盒裡跑，只讀這個資料夾。"
  tool="$(diar_tool)"; wpy="${VENV_PY}"; [ -x "$wpy" ] || wpy="${PY:-}"
  if [ -z "$tool" ] || [ ! -x "$wpy" ]; then
    note "找不到分人工具或 Python，這一步略過。會議記錄照常，只是不會分出誰在說話。"
  else
    work="$(mktemp -d "${TMPDIR:-/tmp}/ownvoice-diar.XXXXXX")"
    "$wpy" -B -c '
import math, struct, sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(b"".join(struct.pack("<h", int(3000 * math.sin(2 * math.pi * (180 + 40 * math.sin(i / 4000.0)) * i / 16000.0))) for i in range(16000 * 3)))
' "$work/warm.wav"
    "$tool" process "$work/warm.wav" --mode offline --output "$work/out.json" >"$work/log.txt" 2>&1 &
    CHILD_PID=$!
    waited=0
    while kill -0 "$CHILD_PID" 2>/dev/null && [ "$waited" -lt 600 ]; do sleep 3; waited=$((waited + 3)); done
    if kill -0 "$CHILD_PID" 2>/dev/null; then kill "$CHILD_PID" 2>/dev/null; fi
    wait "$CHILD_PID" 2>/dev/null; CHILD_PID=""
    if diar_present; then
      ok "分人模型已取得（${DIAR_DIR}）"
    else
      note "沒有取得分人模型（常見原因是沒有網路）。這不影響安裝：會議記錄照常，只是不會分出誰在說話。工具最後的輸出："
      tail_of "$work/log.txt" 4
      note "之後要補：連上網路後執行"
      note "    \"$tool\" process 任一段.wav --mode offline --output /tmp/diar-out.json"
      note "（任一段 wav 用你自己的短錄音即可；工具只在你的 Mac 上處理，成功後資料夾裡會出現 Segmentation、Embedding、FBank、PldaRho 四個項目）"
    fi
    rm -rf "$work"
  fi
fi

# ---------------------------------------------------------------- 8. 安裝 App
step 8 "把 App 裝到 ~/Applications/"
if [ "$NO_INSTALL" = 1 ]; then
  skip "依 --no-install 略過；App 在 $APP"
elif [ "$CHECK" = 1 ]; then
  if [ -x "$INSTALLED_APP/Contents/MacOS/OwnVoice" ] && [ -x "$EXE" ] && cmp -s "$EXE" "$INSTALLED_APP/Contents/MacOS/OwnVoice"; then
    ok "~/Applications 裡已是這一版"
  elif [ -x "$INSTALLED_APP/Contents/MacOS/OwnVoice" ]; then
    todo "會更新 ~/Applications/原聲.app（舊版會保留在 .build/recovery/）；更新前需要先結束正在執行的原聲"
  else
    todo "會安裝到 ~/Applications/原聲.app"
  fi
else
  if [ -x "$INSTALLED_APP/Contents/MacOS/OwnVoice" ] && cmp -s "$EXE" "$INSTALLED_APP/Contents/MacOS/OwnVoice"; then
    skip "~/Applications/原聲.app 已經是這一版"
  else
    if app_running; then
      problem 20 "原聲正在執行；為了不動到執行中的程式，安裝需要先把它結束。" "# 在選單列點原聲的圖示選「結束」，或在原聲裡按 ⌘Q，然後：
bash scripts/install.sh $ORIG_ARGS"
    fi
    inst_log="$(mktemp "${TMPDIR:-/tmp}/ownvoice-install.XXXXXX")"
    if ! python3 "$ROOT/scripts/install_app.py" >"$inst_log" 2>&1; then
      problem 20 "install_app.py 沒有成功。最後幾行輸出：
$(tail_of "$inst_log" 6)" "bash scripts/install.sh $ORIG_ARGS"
    fi
    rm -f "$inst_log"
    ok "已安裝到 ${INSTALLED_APP}（舊版若有，保留在 $ROOT/.build/recovery/）"
  fi
fi

# ---------------------------------------------------------------- 9. 開啟
step 9 "開啟原聲"
if [ "$NO_OPEN" = 1 ]; then
  skip "依 --no-open 略過"
elif [ "$CHECK" = 1 ]; then
  if app_running; then ok "原聲正在執行"; else todo "安裝完成後會開啟原聲"; fi
else
  if [ "$NO_INSTALL" = 1 ]; then target="$APP"; else target="$INSTALLED_APP"; fi
  if ! open "$target"; then
    problem 21 "open 沒辦法開啟 $target 。" "open \"$target\"
# 仍失敗時，在 Finder 裡對 App 按右鍵選「打開」，並把畫面上的訊息告訴 AI 助理"
  fi
  ok "已送出開啟指令；第一次啟動要等幾秒，選單列會出現原聲的圖示"
fi

# ---------------------------------------------------------------- 結尾
say ""
if [ "$CHECK" = 1 ]; then
  if [ "$BLOCK_COUNT" -eq 0 ]; then
    say "檢查結果：可以直接安裝。標示「待安裝」的項目，執行 bash scripts/install.sh 時會自動完成。"
    exit 0
  fi
  say "檢查結果：有 $BLOCK_COUNT 項要先處理（上面標示「缺少」的項目），第一項的結束碼是 ${FIRST_CODE}。"
  exit "$FIRST_CODE"
fi

say "安裝完成。接下來要你本人做的事（系統權限只有你能按，腳本與 AI 助理都不能代按）："
say ""
say "1. 麥克風"
say "   第一次按住 fn 說話（或開始會議錄音）時，macOS 會跳出「原聲想要使用麥克風」，按「好」。"
say "   事後檢查：系統設定 > 隱私權與安全性 > 麥克風，確認「原聲」是開的。"
say "   為什麼：原聲要聽你說的話；錄音與辨識都在這台 Mac 上完成，不會上傳。"
say "2. 輔助使用"
say "   系統設定 > 隱私權與安全性 > 輔助使用，把「原聲」加進去並打開（App 會提示時照提示做）。"
say "   為什麼：fn 單鍵要由原聲接管才不會跳出表情符號視窗，辨識出的文字也要靠它貼進你正在用的 App。"
say "3. 會議要錄電腦播出的聲音（只有開線上會議記錄時才需要，需 macOS 14.4 以上）"
say "   第一次開始會議錄音時，macOS 會詢問是否允許錄製系統音訊，按「允許」。"
say "   若錯過了：系統設定 > 隱私權與安全性 > 螢幕與系統音訊錄製（舊版 macOS 叫「螢幕錄製」），找到原聲打開。"
say "   為什麼：線上會議裡對方說的話，是從電腦播出的聲音錄下來的。"
say ""
say "請記得："
say "- App 會用這個資料夾裡的引擎與 .venv，所以 $ROOT 不要搬走或刪掉；真的搬了，到新位置重跑本腳本。"
say "- .local-signing/ 也不要刪：它是這份原聲的身分，刪掉後系統權限要重新給一次。"
say "- 更新：在這個資料夾執行 git pull，然後重跑 bash scripts/install.sh --auto（已完成的步驟會自動跳過）。"
say "- 會議的「分說話人」模型若上面沒取得成功，會議記錄照常、只是不會分出誰在說話；補法見第 7 步的說明或 docs/FEATURES.md。"
say "- 隨時體檢：bash scripts/doctor.sh"
exit 0
