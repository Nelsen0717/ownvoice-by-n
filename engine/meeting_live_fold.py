"""會後整理收進錄音中的使用者動作（`live/user.jsonl`，見 meeting_live_notes）。由 meeting.process_session 呼叫。

- 標題：寫成 title.json 的使用者標題（整理照原本的規則讀它）。
- 隨手記：完全不進整理的提示（第三批評測：放進提示時，10 個情境 10 個都被寫成會議中說的），
  每一則原樣、帶時間，列在最後一節「你記的」；整理的提示與快取鑰匙跟沒有隨手記時一字不差。
- 點名（「現在講話的是…」）：分人、認人之後套上。看按下前 6 秒到按下後 1 秒誰講最多：占七成以上就用這個名字命名
  （name_source "user"、by "user_mark"，畫面算 named；不記住聲音）。兩位都占得多、同一個名字點到兩群、同一群被點成
  兩個名字、或這一群已經有別的名字：一律退成建議。
- 確認在場、手動加的人：變成建議（不是直接認定哪一位）。

沒有 `live/user.jsonl` 的場次（所有舊場次）完全不經過這裡，輸出跟以前逐位元組相同。
每一步都包在 try 裡：失敗只在 process.json 的 notes 記一句，整理照常做完。
"""
import bisect
import json
from pathlib import Path

import meeting_live_notes

SR = 16000
MARK_BEFORE_S = 6.0
MARK_AFTER_S = 1.0
MARK_SHARE = 0.7
YOURS = "你記的"
TITLE_APPLIED = "title-applied.json"   # 錄音中的標題寫進 title.json 時記下寫了什麼（判斷會後有沒有改過）
SLACK_S = 30.0   # 換算出的時間超出錄音範圍這麼多，就當這個時鐘對不上
ME = meeting_live_notes.ME


def start(folder, process, progress=print):
    """整理一開始呼叫。沒有 user.jsonl 回 None（舊場次什麼都不做）。標題在這裡就寫進 title.json。"""
    folder = Path(folder)
    if not meeting_live_notes.user_path(folder).is_file():
        return None
    fold = Fold(folder, process, progress)
    fold.guard("title", fold.write_title)
    return fold


class Fold:
    def __init__(self, folder, process, progress):
        self.folder = folder
        self.process = process
        self.progress = progress
        self.state = meeting_live_notes.state(folder)
        self.marks = []          # [{"who", "t"}]
        self.note_starts = {}    # 隨手記編號 → 整場的秒數（對不到錄音範圍是 None）
        self.mark_suggestions = []
        self.info = process.setdefault("live_fold", {"title": False, "notes": len(self.state["notes"]), "marks": len(self.state["marks"]),
                                                     "people": len(self.state["people"])})

    def guard(self, step, fn, *args):
        try:
            return fn(*args)
        except Exception as exc:   # 收不進來只記一句，整理照常
            self.process.setdefault("notes", []).append(f"錄音時記下的{step}沒有收進來：{type(exc).__name__}")
            self.progress(f"[錄音時] {step} 沒有收進來：{type(exc).__name__}")
            return None

    # ------------------------------------------------ 標題

    def write_title(self):
        """錄音中改的標題只在「會後沒有改過」時寫進 title.json。
        寫過一次就在 live/title-applied.json 記下寫了什麼；之後 title.json 的使用者標題跟它不一樣（會後改過、清掉過），
        就以會後的為準，重跑幾次都不動。還沒寫過時，title.json 已經有別的使用者標題（錄完、整理前就改了）也以它為準。"""
        import meeting
        title = self.state.get("title")
        if not title:
            return
        record = meeting.read_title_record(self.folder) or {}
        user = record.get("user")
        marker = self.folder / "live" / TITLE_APPLIED
        applied = _read_applied(marker)
        if applied is not None:
            if user != applied["title"] or user == title:
                return            # 會後改過（或已經是這個標題）：不動
        elif user is not None and user != title:
            return                # 第一次整理前就已經有使用者自己定的標題
        meeting.write_title_record(self.folder, user=title, auto=record.get("auto"))
        meeting.write_json(marker, {"title": title})
        self.info["title"] = True

    # ------------------------------------------------ 時間

    def bind(self, tracks, offsets):
        """錄音時間軸（每條第一段的 .timeline.jsonl）把 host_ns／牆上時間換成整場的秒數。
        先用 host_ns；換出來落在錄音範圍外（例如畫面沒給、引擎補的時鐘對不上）就改用牆上時間。"""
        clocks = []
        for tr in tracks:
            rows = _anchors(tr.get("timeline"))
            if rows and tr["name"] in offsets:
                clocks.append((offsets[tr["name"]], rows))
        clocks.sort(key=lambda c: c[0])

        def seconds(host_ns, wall):
            for offset, rows in clocks:
                for field, value, scale in (("host_ns", host_ns, 1e9), ("wall", wall, 1.0)):
                    if value is None:
                        continue
                    have = [(r[field], r["frame"]) for r in rows if r.get(field) is not None]
                    if not have:
                        continue
                    keys = [h for h, _ in have]
                    i = max(0, bisect.bisect_right(keys, value) - 1)
                    base, frame = have[i]
                    t = frame / SR + (float(value) - float(base)) / scale
                    if -SLACK_S <= t <= have[-1][1] / SR + SLACK_S:   # 落在錄音範圍外：這個時鐘對不上，換下一個
                        return round(t + offset, 2)
            return None

        self.marks = [{"who": m["who"], "t": seconds(m.get("host_ns"), m.get("wall"))} for m in self.state["marks"]]
        for n in self.state["notes"]:
            t = seconds(n.get("host_ns"), n.get("wall"))
            self.note_starts[n["id"]] = t if t is not None and t >= 0 else None

    # ------------------------------------------------ 隨手記

    def add_yours(self, notes_doc):
        """每一則隨手記照記下的順序列在最後一節「你記的」：text 只放使用者打的原文（保留換行），
        start 是從錄音開始算的秒數（對不到錄音範圍是 None），wall 是按下那一刻的牆上時間。
        不看整理有沒有做成、不看有沒有被某一點講到：使用者記的每一則都在，也不會被寫成會議中有人說的。"""
        notes = self.state["notes"]
        if not notes:
            return
        rows = yours_rows(notes, self.note_starts)
        notes_doc["sections"] = [s for s in notes_doc.get("sections") or [] if s.get("title") != YOURS] + [{"title": YOURS, "points": rows}]
        self.info["notes_listed"] = len(rows)

    def keep_for_failure(self):
        """這一輪如果失敗或被中斷，畫面也要讀得到「你記的」：用目前知道的時間（對好時間軸之後才有 start）補寫。"""
        ensure_user_notes(self.folder, self.note_starts)

    # ------------------------------------------------ 點名

    def apply_marks(self, speakers, segments):
        """分人、認人之後套上點名。回傳改過的 speakers（同一個 dict）。"""
        if not self.marks or not speakers or speakers.get("status") != "ok":
            return speakers
        by_id = {sp["id"]: sp for sp in speakers.get("speakers") or []}
        hits = []          # (speaker, name, mark)
        weak = []          # 退成建議的 (speaker, name, mark, why)
        stats = {"named": 0, "suggested": 0, "no_speech": 0, "me": 0, "on_me": 0}
        for mark in self.marks:
            if mark["t"] is None:
                stats["no_speech"] += 1
                continue
            share = talk_share(segments, mark["t"] - MARK_BEFORE_S, mark["t"] + MARK_AFTER_S)
            if not share:
                stats["no_speech"] += 1
                continue
            top, top_share = max(share.items(), key=lambda kv: kv[1])
            if mark["who"] == ME:
                stats["me"] += 1   # 「我」靠自己的聲音特徵認，點名只當紀錄
                continue
            if top in by_id and by_id[top].get("is_me"):
                stats["on_me"] += 1   # 點名落在「我」講話的時候：不命名、不建議（使用者自己不會被改名）
                continue
            if top_share >= MARK_SHARE and top in by_id:
                hits.append((top, mark["who"], mark))
            elif top in by_id:
                weak.append((top, mark["who"], mark, "two_speakers"))
        names_of, speakers_of = {}, {}
        for sp, name, _ in hits:
            names_of.setdefault(sp, set()).add(name)
            speakers_of.setdefault(name, set()).add(sp)
        for sp, name, mark in hits:
            existing = by_id[sp].get("name") if by_id[sp].get("name_source") in ("my_name", "remembered", "user") else None
            if by_id[sp].get("is_me") or len(names_of[sp]) > 1 or len(speakers_of[name]) > 1 or (existing and existing != name):
                weak.append((sp, name, mark, "conflict"))
            elif existing == name:
                continue
            else:
                by_id[sp].update(name=name, name_source="user", by="user_mark")
                stats["named"] += 1
        seen = set()
        for sp, name, mark, why in weak:
            if by_id[sp].get("is_me"):
                continue
            if (sp, name) in seen or (by_id[sp].get("name") == name and by_id[sp].get("by") == "user_mark"):
                continue
            seen.add((sp, name))
            self.mark_suggestions.append({"speaker": sp, "name": name, "at": [[round(max(0.0, mark["t"] - MARK_BEFORE_S), 2),
                                                                                round(mark["t"] + MARK_AFTER_S, 2)]]})
            stats["suggested"] += 1
        self.info["marks_applied"] = stats
        if stats["named"]:
            from meeting import write_json
            write_json(self.folder / "speakers.json", speakers)
        return speakers

    # ------------------------------------------------ 建議

    def add_suggestions(self, notes_doc, speakers):
        """點名退下來的、在場的人，加進 notes.json 的名字建議（每位說話者最多一個；點名的優先於模型猜的）。"""
        if not speakers or speakers.get("status") != "ok":
            return
        sug = notes_doc.setdefault("suggestions", {"names": [], "fixes": []})
        names = sug.setdefault("names", [])
        by_id = {sp["id"]: sp for sp in speakers.get("speakers") or []}
        for g in self.mark_suggestions:
            if (by_id.get(g["speaker"]) or {}).get("is_me"):
                continue
            names[:] = [x for x in names if x.get("speaker") != g["speaker"]]
            names.append({"id": "", "speaker": g["speaker"], "kind": "marked", "name": g["name"], "lines": [], "at": g["at"]})
        used = {sp.get("name") for sp in speakers.get("speakers") or [] if sp.get("name")}
        present = [p["name"] for p in self.state["people"] if p.get("state") == "present" and p["name"] not in used]
        if present:
            taken = {x.get("speaker") for x in names}
            for sp in speakers.get("speakers") or []:
                if sp["id"] in taken or sp.get("is_me") or (sp.get("name") and sp.get("name_source") in ("my_name", "remembered", "user")):
                    continue
                names.append({"id": "", "speaker": sp["id"], "kind": "present", "names": list(present), "lines": [], "at": []})
        for i, g in enumerate(names, 1):
            g["id"] = f"n{i}"
        self.info["suggestions"] = {"marked": len(self.mark_suggestions), "present_names": len(present)}


ONLY_USER_NOTES = "only_user_notes"   # notes.json 只有「你記的」（整理沒做完時補寫的），不算整理好了


def yours_rows(notes, starts=None):
    """「你記的」每一點：text 只放原文（保留換行），start 是錄音第幾秒（對不到是 None），wall 是按下那一刻的牆上時間。"""
    starts = starts or {}
    return [{"text": n["text"], "speaker": None, "start": starts.get(n["id"]), "wall": n.get("wall")} for n in notes]


def ensure_user_notes(folder, starts=None):
    """整理失敗、被中斷、還沒做到寫 notes.json 時，補一份只有「你記的」的 notes.json（ok false、only_user_notes true），
    格式跟整理成功時那一節一樣。已經有完整的 notes.json（上一輪整理好的）就不動；沒有隨手記就什麼都不寫。
    不寫 md、不動 process.json：失敗狀態、原因、重試都照舊（清單看到 only_user_notes 不會當成整理好了）。"""
    import meeting
    folder = Path(folder)
    if not meeting_live_notes.user_path(folder).is_file():
        return False
    notes = meeting_live_notes.state(folder)["notes"]
    if not notes:
        return False
    path = folder / "notes.json"
    current = meeting.read_json(path)
    if isinstance(current, dict) and current and not current.get(ONLY_USER_NOTES):
        return False
    meeting.write_json(path, {"version": meeting.NOTES_VERSION, ONLY_USER_NOTES: True, "ok": False, "title": None, "when": None,
                              "length": None, "overview": "", "sections": [{"title": YOURS, "points": yours_rows(notes, starts)}],
                              "actions": [], "failed_blocks": [], "breaks": [], "multi_source": False})
    return True


def _read_applied(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) and isinstance(data.get("title"), str) else None


def _anchors(path):
    rows = []
    if not path:
        return rows
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    row = json.loads(line)
                    rows.append({"frame": int(row["frame"]), "wall": float(row["wall"]) if row.get("wall") is not None else None,
                                 "host_ns": int(row["host_ns"]) if row.get("host_ns") else None})
                except (ValueError, KeyError, TypeError):
                    continue
    except OSError:
        pass
    return rows


def talk_share(segments, lo, hi):
    """[lo, hi] 這段時間每位說話者講了幾成（只算有說話者的句子）。"""
    talk = {}
    for s in segments:
        who = s.get("speaker")
        if not who or s.get("failed"):
            continue
        overlap = min(hi, s["end"]) - max(lo, s["start"])
        if overlap > 0:
            talk[who] = talk.get(who, 0.0) + overlap
    total = sum(talk.values())
    return {k: v / total for k, v in talk.items()} if total > 0 else {}
