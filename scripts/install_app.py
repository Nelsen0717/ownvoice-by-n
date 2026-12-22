"""Verify, stage and atomically exchange a stopped local OwnVoice installation.

Does not quit, launch, grant permissions, or overwrite a running executable.
The previous bundle remains available for recovery.
"""
from __future__ import annotations

import argparse
import ctypes
from datetime import datetime
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

from local_signing import ROOT, MANIFEST, BUNDLE_ID


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True)


def running_pids():
    lines = run("/bin/ps", "-axo", "pid=,comm=").stdout.splitlines()
    return [int(line.strip().split(maxsplit=1)[0]) for line in lines
            if line.strip().endswith("/Contents/MacOS/OwnVoice")]


def identity(app: Path):
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))
    data = run("/usr/bin/codesign", "-d", "--verbose=4", "-r-", str(app))
    text = data.stdout + data.stderr
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise RuntimeError("Unexpected app identifier.")
    return {"version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
            "cdhash": next(line.split("=", 1)[1] for line in text.splitlines() if line.startswith("CDHash=")),
            "requirement": next(line for line in text.splitlines() if "designated =>" in line)}


def atomic_exchange(a: Path, b: Path):
    libc = ctypes.CDLL(None, use_errno=True)
    swap = libc.renameatx_np
    swap.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    swap.restype = ctypes.c_int
    if swap(-2, os.fsencode(a), -2, os.fsencode(b), 2):  # AT_FDCWD, RENAME_SWAP
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def install(candidate: Path, destination: Path):
    candidate, destination = candidate.resolve(), destination.absolute()
    if destination.is_symlink() or destination.name != "原聲.app":
        raise RuntimeError("Destination must be a real 原聲.app bundle path.")
    if candidate == destination:
        raise RuntimeError("Candidate and destination are the same.")
    candidate_info = identity(candidate)
    fingerprint = json.loads(MANIFEST.read_text())["certificate_sha1"]
    requirement = f'identifier "{BUNDLE_ID}" and certificate leaf = H"{fingerprint}"'
    run("/usr/bin/codesign", "--verify", "--strict", "-R=" + requirement, str(candidate))
    expected_dr = f'designated => identifier "{BUNDLE_ID}" and certificate leaf = H"{fingerprint.lower()}"'
    if candidate_info["requirement"] != expected_dr:
        raise RuntimeError("Candidate designated requirement changed; existing permissions would not be stable.")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with (destination.parent / ".ownvoice-install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if running_pids():
            raise RuntimeError("OwnVoice is running. Quit it normally before installing; no files changed.")
        previous = identity(destination) if destination.exists() else None
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
        recovery = ROOT / ".build/recovery" / (stamp + ".app")
        recovery.parent.mkdir(parents=True, exist_ok=True)
        temp = Path(tempfile.mkdtemp(prefix=".ownvoice-stage-", dir=destination.parent))
        staged = temp / "原聲.app"
        exchanged = False
        try:
            run("/usr/bin/ditto", str(candidate), str(staged))
            if identity(staged) != candidate_info:
                raise RuntimeError("Staged identity mismatch; existing app untouched.")
            if running_pids():
                raise RuntimeError("OwnVoice restarted while staging; existing app untouched.")
            if destination.exists():
                atomic_exchange(staged, destination)
                exchanged = True
                # The old executable inode is preserved, even if LaunchServices
                # raced our last process check. Never modify files in-place.
                try:
                    if identity(destination) != candidate_info:
                        raise RuntimeError("Installed identity mismatch.")
                except Exception:
                    atomic_exchange(staged, destination)
                    exchanged = False
                    raise
                shutil.move(str(staged), str(recovery))
            else:
                os.rename(staged, destination)
        finally:
            if exchanged and staged.exists():
                # If archival/rollback failed, this is the old app, not scratch.
                # Retain it even if a later filesystem operation also fails.
                print("Previous bundle retained at: " + str(staged))
            else:
                shutil.rmtree(temp)
        receipt = {"installed": candidate_info, "previous": previous,
                   "recovery": str(recovery) if previous else None,
                   "running_after_exchange": running_pids(),
                   "permission_continuity": "requires_live_verification"}
        (recovery.parent / (stamp + ".json")).write_text(json.dumps(receipt, ensure_ascii=False, indent=2))
        print(json.dumps(receipt, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", type=Path, default=ROOT / "dist/原聲.app")
    parser.add_argument("--destination", type=Path, default=Path.home() / "Applications/原聲.app")
    args = parser.parse_args()
    try:
        install(args.candidate, args.destination)
    except (RuntimeError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
