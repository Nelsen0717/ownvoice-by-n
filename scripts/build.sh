#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ ! -f "$ROOT/.local-signing/identity.json" ]; then
  echo "Persistent signing identity missing. Run python3 scripts/local_signing.py setup once." >&2
  exit 1
fi
APP="$ROOT/dist/原聲.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$ROOT/.build/module-cache"
xcrun swiftc -swift-version 5 -parse-as-library -O -module-cache-path "$ROOT/.build/module-cache" \
  "$ROOT"/Sources/*.swift "$ROOT"/meeting/core/*.swift -o "$APP/Contents/MacOS/OwnVoice" \
  -framework SwiftUI -framework AppKit -framework AVFoundation -framework Carbon -framework CoreAudio -framework AudioToolbox
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>OwnVoice</string>
<key>CFBundleIdentifier</key><string>ai.nelsen.ownvoice</string>
<key>CFBundleName</key><string>原聲</string>
<key>CFBundleDisplayName</key><string>原聲 by N</string>
<key>NSHumanReadableCopyright</key><string>by N</string>
<key>CFBundleIconFile</key><string>OwnVoice.icns</string>
<key>CFBundleDevelopmentRegion</key><string>zh_TW</string>
<key>CFBundleLocalizations</key><array><string>zh_TW</string></array>
<key>CFBundleVersion</key><string>55</string>
<key>CFBundleShortVersionString</key><string>0.9.22</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSMicrophoneUsageDescription</key><string>原聲只在你開始口述或開始會議錄音時使用麥克風。錄音和辨識都在這台 Mac 上完成，不會上傳。</string>
<key>NSAudioCaptureUsageDescription</key><string>會議錄音時，原聲要錄這台 Mac 播出的聲音，線上會議裡對方說的話才會進逐字稿。只在你按下開始會議錄音後才錄，錄音只存在這台 Mac，不會上傳。</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
printf '%s\n' "$ROOT" > "$APP/Contents/Resources/project-path.txt"
# 提示音隨 App 附帶；沒有檔案時 App 會安靜，不會失敗。
python3 "$ROOT/scripts/make_sounds.py" > /dev/null
cp "$ROOT"/assets/sounds/*.wav "$APP/Contents/Resources/"
python3 "$ROOT/scripts/make_icon.py"
# 會議分人工具（FluidAudio 命令列）放在 Contents/Helpers；建不成也照樣建 App，會後整理會在記錄裡寫「沒有分人」的原因。
rm -rf "$APP/Contents/Helpers" "$APP/Contents/Resources/diarizer-licenses"
if DIARIZER="$("$ROOT/scripts/build_diarizer.sh")"; then
  mkdir -p "$APP/Contents/Helpers" "$APP/Contents/Resources/diarizer-licenses"
  cp "$DIARIZER" "$APP/Contents/Helpers/fluidaudiocli"
  cp "$(dirname "$DIARIZER")/LICENSE-FluidAudio.txt" "$APP/Contents/Resources/diarizer-licenses/"
  cp -R "$(dirname "$DIARIZER")/ThirdPartyLicenses" "$APP/Contents/Resources/diarizer-licenses/"
else
  echo "警告：會議分人工具沒有建成，這一版的會議記錄不會分說話人" >&2
fi
python3 "$ROOT/scripts/local_signing.py" sign "$APP"
echo "$APP"
