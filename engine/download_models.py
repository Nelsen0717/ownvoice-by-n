#!/usr/bin/env python3
"""Explicit model-only network step. No audio, notes folder, or learning store is read."""
import argparse
import hashlib
import json
import os
from pathlib import Path

from state import ModelRegistry, OPTIONAL_ROLES, ROLES, private_dir


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--roles", nargs="+", choices=ROLES, default=[r for r in ROLES if r not in OPTIONAL_ROLES],
                        help="預設下載日常三個角色；整理版模型要明確指定 --roles ownvoice.rewrite")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    os.environ["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    from huggingface_hub import HfApi, snapshot_download
    registry = ModelRegistry()
    planned = []
    total = 0
    api = HfApi(token=False)
    for role in args.roles:
        spec = registry.role(role)
        info = api.model_info(spec["model"], revision=spec.get("revision"), files_metadata=True)
        files = [f for f in info.siblings if not f.rfilename.startswith(".") and not f.rfilename.endswith(".md")]
        size = sum(f.size or 0 for f in files)
        total += size
        planned.append((spec, info.sha, files, size))
    if total > registry.config["max_download_bytes"]:
        raise SystemExit(f"模型共 {total / 1e9:.2f} GB，超過 manifest 上限，沒有開始下載")
    print(json.dumps({"download_bytes": total, "roles": args.roles, "only_model_files": True}, ensure_ascii=False), flush=True)
    if args.dry_run:
        return
    for spec, revision, files, size in planned:
        target = private_dir(spec["path"])
        print(f"準備 {spec['label']}，{size / 1e6:.0f} MB", flush=True)
        snapshot_download(spec["model"], revision=revision, local_dir=target, allow_patterns=[f.rfilename for f in files], token=False, max_workers=2)
        hashes = {}
        for file in files:
            path = target / file.rfilename
            if not path.is_file() or path.stat().st_size != file.size:
                raise RuntimeError(f"下載不完整：{file.rfilename}")
            digest = hashlib.sha256()
            with path.open("rb") as handle:
                for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                    digest.update(chunk)
            hashes[file.rfilename] = digest.hexdigest()
        receipt = {"model": spec["model"], "revision": revision, "bytes": size, "sha256": hashes}
        (target / "ownvoice-download.json").write_text(json.dumps(receipt, indent=2))
        print(f"完成 {spec['role']}（本機檔案與 SHA-256 已確認）", flush=True)


if __name__ == "__main__":
    main()
