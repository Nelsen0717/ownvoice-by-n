"""Package the reviewed brand artwork into native macOS icon resources."""
from pathlib import Path
import shutil
import subprocess

root = Path(__file__).resolve().parents[1]
source = root / "assets/brand/ownvoice-source.png"
iconset = root / ".build/OwnVoice.iconset"
resources = root / "dist/原聲.app/Contents/Resources"
resources.mkdir(parents=True, exist_ok=True)
subprocess.run(["xcrun", "swift", "-module-cache-path", str(root / ".build/module-cache"),
                str(root / "scripts/package_icon.swift"), str(source), str(iconset),
                str(resources / "OwnVoiceMark.png")], check=True)
subprocess.run(["/usr/bin/iconutil", "-c", "icns", str(iconset), "-o", str(resources / "OwnVoice.icns")], check=True)
shutil.copyfile(source, resources / "OwnVoiceBrand.png")
