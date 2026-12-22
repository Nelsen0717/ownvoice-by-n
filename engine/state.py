"""Small, explicit local state. Never writes to the user's notes or learns from generation."""
import hashlib
import difflib
import json
import os
import re
import sqlite3
from datetime import datetime, timezone
from pathlib import Path

from personal import load_profile, section_pattern

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_DATA = Path.home() / "Library/Application Support/OwnVoice"
ROLES = ("ownvoice.asr", "ownvoice.polish", "ownvoice.tts", "ownvoice.rewrite")
# 整理版模型比較大，預設不隨 download_models.py 一起下載，要用時才單獨下載。
OPTIONAL_ROLES = ("ownvoice.rewrite",)
def private_dir(path):
    path = Path(path).expanduser()
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    path.chmod(0o700)
    return path


class ModelRegistry:
    def __init__(self, manifest=None, data_dir=None, central=None):
        self.manifest = Path(manifest or os.environ.get("OWNVOICE_MODEL_MANIFEST", ROOT / "config/models.json")).expanduser()
        self.data_dir = Path(data_dir or os.environ.get("OWNVOICE_DATA_DIR", DEFAULT_DATA)).expanduser()
        # 模型清單覆蓋檔：只有明確指定（參數、OWNVOICE_CENTRAL_MODELS、個人設定）才讀，沒有預設路徑。
        overlay = central or os.environ.get("OWNVOICE_CENTRAL_MODELS") or load_profile(self.data_dir)["model_roles_overlay"]
        self.central = Path(overlay).expanduser() if overlay else None
        self.config = json.loads(self.manifest.read_text())

    def role(self, role):
        if role not in ROLES:
            raise ValueError("未知模型角色")
        spec = dict(self.config["roles"][role])
        source = str(self.manifest)
        if self.central is not None and self.central.is_file():
            central = json.loads(self.central.read_text()).get("roles", {}).get(role)
            if central:
                if central.get("provider", "local") not in ("local", "mlx", "huggingface"):
                    raise ValueError(f"{role} 中央角色不是本機模型，已拒絕")
                # A changed model must not inherit an unrelated pinned revision.
                if central.get("model") != spec["model"]:
                    spec.pop("revision", None)
                spec.update(central)
                source = str(self.central)
        model_id = spec["model"]
        if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", model_id):
            raise ValueError("模型必須是 Hugging Face repo id；不接受網路 API")
        spec["role"] = role
        spec["source"] = source
        override = os.environ.get(role.upper().replace(".", "_") + "_PATH")
        spec["path"] = str(Path(override).expanduser().resolve() if override else self.data_dir / "models" / model_id.replace("/", "--"))
        return spec

    def status(self):
        result = []
        for role in ROLES:
            # 測試用的 manifest 可以只列部分角色；沒列的角色不當作缺模型。
            if role not in self.config["roles"]:
                continue
            spec = self.role(role)
            path = Path(spec["path"])
            receipt = path / "ownvoice-download.json"
            spec["available"] = (path / "config.json").is_file() and receipt.is_file()
            if spec["available"]:
                try:
                    record = json.loads(receipt.read_text())
                    spec["available"] = record["model"] == spec["model"] and (not spec.get("revision") or record.get("revision") == spec["revision"])
                    spec["downloaded_bytes"] = record.get("bytes")
                except (ValueError, KeyError):
                    spec["available"] = False
            result.append(spec)
        return result

    def local_path(self, role):
        spec = next((s for s in self.status() if s["role"] == role), None)
        if spec is None:
            raise FileNotFoundError(f"目前的模型清單沒有 {role}")
        if not spec["available"]:
            raise FileNotFoundError(f"{spec['label']} 尚未備妥；請先執行本機模型準備")
        return Path(spec["path"]).resolve()


class WritingReference:
    """使用者自己指定的寫作範例（筆記資料夾裡列名的幾個檔），內容草稿時參考。

    預設關閉：個人設定（personal-profile.json）沒有指定資料夾就什麼都不讀。
    只讀列名的檔；連結不能跳出那個資料夾；含鎖頭的段落一律略過；有指定段落就只取那一段。
    """

    def __init__(self, root=None, files=()):
        self.root = Path(root).expanduser().resolve() if root else None
        self.files = list(files)

    @classmethod
    def from_profile(cls, profile):
        reference = profile.get("writing_reference")
        if not reference:
            return cls()
        return cls(reference["folder"], reference["files"])

    def read(self):
        sources, passages = [], []
        if self.root is None:
            return {"sources": [], "text": ""}
        for entry in self.files:
            file = self.root / entry["path"]
            # No symlink may escape the configured folder.
            if file.is_symlink() or not file.is_file() or not file.resolve().is_relative_to(self.root):
                sources.append({"path": str(file), "title": entry.get("title", ""), "available": False})
                continue
            text = file.read_text(encoding="utf-8")
            if entry.get("section"):
                match = re.search(section_pattern(entry["section"]), text)
                text = match.group(0) if match else ""
            # Locked/private paragraphs are never included, even in a voice file.
            text = "\n\n".join(p for p in text.split("\n\n") if "🔒" not in p)
            selected = text[:3500]
            sources.append({"path": str(file), "title": entry.get("title", ""), "available": bool(selected), "scope": entry.get("scope", "寫作範例"), "sha256": hashlib.sha256(selected.encode()).hexdigest()})
            passages.append(selected)
        return {"sources": sources, "text": "\n\n".join(passages)[:10000]}


class LearningStore:
    def __init__(self, data_dir, read_only=False):
        if read_only:
            # 會後整理用：只讀 App 的修正範例，不建表、不改權限、不寫檔；檔案不存在就用空的記憶體資料庫。
            self.root = Path(data_dir).expanduser()
            self.path = self.root / "learning.sqlite3"
            if self.path.is_file():
                self.db = sqlite3.connect(f"{self.path.resolve().as_uri()}?mode=ro", uri=True)
            else:
                self.db = sqlite3.connect(":memory:")
                self.db.execute("CREATE TABLE corrections (id INTEGER PRIMARY KEY, before TEXT NOT NULL, after TEXT NOT NULL, created_at TEXT NOT NULL, source TEXT NOT NULL DEFAULT 'user_edit', UNIQUE(before,after))")
            return
        self.root = private_dir(data_dir)
        self.path = self.root / "learning.sqlite3"
        self.db = sqlite3.connect(self.path)
        self.path.chmod(0o600)
        self.db.execute("CREATE TABLE IF NOT EXISTS corrections (id INTEGER PRIMARY KEY, before TEXT NOT NULL, after TEXT NOT NULL, created_at TEXT NOT NULL, source TEXT NOT NULL DEFAULT 'user_edit', UNIQUE(before,after))")
        self.db.commit()

    def learn(self, before, after):
        if not isinstance(before, str) or not isinstance(after, str):
            raise ValueError("修改前後必須是文字")
        before, after = before.strip(), after.strip()
        if not before or not after or before == after:
            raise ValueError("只記住使用者明確修改過、且前後不同的文字")
        if max(len(before), len(after)) > 12000:
            raise ValueError("單筆修改最多 12000 字")
        with self.db:
            self.db.execute("INSERT OR IGNORE INTO corrections(before,after,created_at) VALUES(?,?,?)", (before, after, datetime.now(timezone.utc).isoformat()))
        return {"learned_pairs": self.count(), "source": "user_edit", "method": "本機修正範例；未微調模型權重"}

    def count(self):
        return self.db.execute("SELECT COUNT(*) FROM corrections").fetchone()[0]

    def list_examples(self):
        rows = self.db.execute("SELECT id,before,after,created_at FROM corrections ORDER BY id DESC").fetchall()
        return [{"id": row[0], "before": row[1], "after": row[2], "created": row[3]} for row in rows]

    def vocabulary_corrections(self, known_terms):
        """Derive short proper-name replacements, never general writing opinions."""
        result = {}
        for row in reversed(self.list_examples()):
            before, after = row["before"], row["after"]
            for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, before, after).get_opcodes():
                old, new = before[i1:i2], after[j1:j2]
                if tag != "replace":
                    continue
                # A shared first character (黃小名→黃小明) is outside the diff.
                # Expand only to a known whole name, never to arbitrary prose.
                for term in sorted(known_terms, key=len):
                    found = False
                    for occurrence in re.finditer(re.escape(term), after):
                        start, end = occurrence.span()
                        left, right = j1 - start, end - j2
                        if left >= 0 and right >= 0 and i1 >= left and i2 + right <= len(before):
                            candidate = before[i1-left:i2+right]
                            if candidate[:left] == term[:left] and (right == 0 or candidate[-right:] == term[-right:]):
                                old, new, found = candidate, term, True
                                break
                    if found:
                        break
                # Spaces inserted around an English name are typography, not
                # part of the name. Do not remove internal spaces or join words.
                old, new = old.strip(), new.strip()
                if not 2 <= len(old) <= 20 or not 2 <= len(new) <= 40:
                    continue
                if any(c.isdigit() for c in old + new) or any(c in old + new for c in "不沒無非否未勿別"):
                    continue
                # A known whole name can contain spaces (Visual Studio Code / Zeta
                # Bot). A spaced source must retain the same token structure
                # and at least one unchanged word, e.g. Zeda Bot → Zeta Bot;
                # this does not authorize joining split words like Cl aude.
                old_words, new_words = old.split(' '), new.split(' ')
                spaced_name = (len(old_words) == len(new_words) > 1 and
                    all(re.fullmatch(r'[A-Za-z]+', word) for word in old_words + new_words) and
                    any(a == b for a, b in zip(old_words, new_words)))
                if not re.fullmatch(r"[A-Za-z\u4e00-\u9fff]+", old) and not spaced_name:
                    continue
                if not re.fullmatch(r"[A-Za-z\u4e00-\u9fff]+(?: [A-Za-z]+)*", new):
                    continue
                is_name = new in known_terms
                if is_name:
                    result[old] = {"before": old, "after": new, "source_id": row["id"]}
        return sorted(result.values(), key=lambda row: len(row["before"]), reverse=True)

    def forget(self, identifier):
        if not isinstance(identifier, int) or isinstance(identifier, bool):
            raise ValueError("id 必須是修正紀錄的整數編號")
        with self.db:
            cursor = self.db.execute("DELETE FROM corrections WHERE id=?", (identifier,))
        self.db.execute("VACUUM")
        return {"deleted": cursor.rowcount > 0, "learned_pairs": self.count()}

    def examples(self, text, limit=4):
        rows = self.db.execute("SELECT before,after FROM corrections ORDER BY id DESC LIMIT 200").fetchall()
        chars = set(text)
        rows.sort(key=lambda p: len(chars.intersection(set(p[0]))) / max(1, len(set(p[0]))), reverse=True)
        return [{"before": b[:1000], "after": a[:1000]} for b, a in rows[:limit]]

    def clear(self):
        with self.db:
            self.db.execute("DELETE FROM corrections")
        self.db.execute("VACUUM")
        return {"learned_pairs": 0}
