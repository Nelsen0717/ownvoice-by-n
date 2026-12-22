"""Persistent, project-local signing. Never fall back to ad-hoc signing.

No trust settings or default keychain are changed. codesign requires its
keychain on the search list while signing; that temporary entry is removed
in finally without overwriting concurrent changes to other entries.
The private directory is deliberately outside disposable .build/.
"""
from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import secrets
import shlex
import fcntl
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
STATE = ROOT / ".local-signing"
KEYCHAIN = STATE / "ownvoice.keychain-db"
MANIFEST = STATE / "identity.json"
BUNDLE_ID = "ai.nelsen.ownvoice"


def run(*args: str, **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(args, check=True, capture_output=True, **kwargs)


def search_list() -> bytes:
    return run("/usr/bin/security", "list-keychains", "-d", "user").stdout


def setup() -> None:
    if STATE.exists():
        raise RuntimeError("Signing directory already exists. Refusing to replace the app identity.")
    before = search_list()
    STATE.mkdir(mode=0o700)
    password = secrets.token_urlsafe(32)
    (STATE / "password").write_text(password)
    os.chmod(STATE / "password", 0o600)
    # The Security CLI's create-keychain adds to the search list; the underlying
    # API lets us create an isolated keychain without changing that shared list.
    security = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
    create = security.SecKeychainCreate
    create.argtypes = [ctypes.c_char_p, ctypes.c_uint32, ctypes.c_char_p,
                       ctypes.c_bool, ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    create.restype = ctypes.c_int32
    result = ctypes.c_void_p()
    status = create(os.fsencode(KEYCHAIN), len(password.encode()), password.encode(),
                    False, None, ctypes.byref(result))
    if status:
        raise RuntimeError(f"Could not create isolated keychain: {status}")
    core = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    core.CFRelease.argtypes = [ctypes.c_void_p]
    core.CFRelease(result)
    if search_list() != before:
        raise RuntimeError("Unexpected keychain search-list change; stop before importing a key.")
    with tempfile.TemporaryDirectory(dir=STATE) as directory:
        temp = Path(directory)
        config = temp / "certificate.cnf"
        config.write_text("""[req]
distinguished_name = name
x509_extensions = signing
prompt = no
[name]
CN = OwnVoice Local Development
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
""")
        run("openssl", "req", "-new", "-newkey", "rsa:3072", "-x509", "-sha256",
            "-days", "3650", "-nodes", "-config", str(config),
            "-keyout", str(temp / "key.pem"), "-out", str(STATE / "certificate.pem"))
        # macOS's security tool only imports the older PKCS#12 encryption. OpenSSL 3 needs
        # -legacy to produce it; the LibreSSL that ships with macOS produces it by default
        # and rejects the flag.
        probe = subprocess.run(["openssl", "pkcs12", "-help"], capture_output=True)
        legacy = ["-legacy"] if b"-legacy" in probe.stdout + probe.stderr else []
        run("openssl", "pkcs12", "-export", *legacy, "-inkey", str(temp / "key.pem"),
            "-in", str(STATE / "certificate.pem"), "-out", str(temp / "identity.p12"),
            "-passout", "file:" + str(STATE / "password"))
        run("/usr/bin/security", "import", str(temp / "identity.p12"), "-k", str(KEYCHAIN),
            "-P", password, "-x", "-T", "/usr/bin/codesign")
    run("/usr/bin/security", "set-key-partition-list", "-S", "apple-tool:", "-s",
        "-k", password, str(KEYCHAIN))
    der = run("openssl", "x509", "-in", str(STATE / "certificate.pem"), "-outform", "DER").stdout
    fingerprint = hashlib.sha1(der).hexdigest().upper()
    MANIFEST.write_text(json.dumps({"certificate_sha1": fingerprint,
                                  "bundle_id": BUNDLE_ID}, indent=2) + "\n")
    for path in STATE.iterdir():
        if path.is_file():
            os.chmod(path, 0o600)
    run("/usr/bin/security", "lock-keychain", str(KEYCHAIN))
    if search_list() != before:
        raise RuntimeError("Unexpected keychain search-list change.")
    print("Created isolated persistent OwnVoice identity; no system trust settings changed.")


def sign(app: Path) -> None:
    if not MANIFEST.is_file() or not KEYCHAIN.is_file():
        raise RuntimeError("Persistent signing identity missing. Run scripts/local_signing.py setup once; do not regenerate an existing identity.")
    identity = json.loads(MANIFEST.read_text())
    fingerprint = identity["certificate_sha1"]
    der = run("openssl", "x509", "-in", str(STATE / "certificate.pem"), "-outform", "DER").stdout
    if hashlib.sha1(der).hexdigest().upper() != fingerprint:
        raise RuntimeError("Certificate changed; refusing to change the app identity.")
    import plistlib
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise RuntimeError("Unexpected bundle identifier.")
    password = (STATE / "password").read_text()
    with (STATE / "sign.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        run("/usr/bin/security", "unlock-keychain", "-p", password, str(KEYCHAIN))
        try:
            original = shlex.split(search_list().decode())
            if str(KEYCHAIN) in original:
                raise RuntimeError("Signing keychain unexpectedly remains on shared search list.")
            run("/usr/bin/security", "list-keychains", "-d", "user", "-s", *original, str(KEYCHAIN))
            try:
                requirement = f'=designated => identifier "{BUNDLE_ID}" and certificate leaf = H"{fingerprint}"'
                run("/usr/bin/codesign", "--force", "--sign", fingerprint, "--keychain", str(KEYCHAIN),
                    "--timestamp=none", "--requirements", requirement, str(app.resolve()))
                run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app.resolve()))
            finally:
                current = shlex.split(search_list().decode())
                run("/usr/bin/security", "list-keychains", "-d", "user", "-s",
                    *[item for item in current if item != str(KEYCHAIN)])
        finally:
            run("/usr/bin/security", "lock-keychain", str(KEYCHAIN))
        if str(KEYCHAIN) in shlex.split(search_list().decode()):
            raise RuntimeError("Signing keychain was not removed from the search list.")
    print("Verified persistent certificate signature.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["setup", "sign"])
    parser.add_argument("app", nargs="?", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "setup":
            setup()
        elif args.app:
            sign(args.app)
        else:
            parser.error("sign requires an app bundle")
    except subprocess.CalledProcessError as error:
        # Never print argv: keychain commands include the local unlock secret.
        raise SystemExit(f"Signing command failed ({error.returncode}): {error.stderr.decode(errors='replace').strip()}")
    except RuntimeError as error:
        raise SystemExit(str(error))
