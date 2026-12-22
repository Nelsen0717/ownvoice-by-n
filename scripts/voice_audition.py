"""聲音試聽：用幾段不同的參考錄音，各唸同樣幾句話，做成一頁蒙著名字的試聽頁，讓本人自己聽、自己挑。

給使用者的 AI 助理用，流程在 docs/VOICE.md。全部在這台 Mac 上跑，不連網；產出的聲音檔只有擁有者讀得到。

在原聲的資料夾裡，用裝好的那個 Python（.venv/bin/python）執行。

  準備  一個資料夾，放 1 到 5 段參考錄音，建議三到四段（每段 3 到 30 秒，建議 8 到 20 秒；.wav／.m4a／.mp3 都可以），
        每段旁邊放同名的 .txt，寫那段錄音的逐字內容。
        沒有 .txt 的，第一次執行只會在本機聽寫一份放在旁邊就停下來；請本人核對、改對，再執行同一個指令。
  產生  .venv/bin/python scripts/voice_audition.py --refs <參考錄音資料夾> --out <新的資料夾>
        可以加 --lines <一行一句的文字檔>、--takes 2（每個組合唸幾次）、--tempo 1.0（成品語速，要調才需要 ffmpeg）。
        同一句最多十個版本：參考錄音的段數乘上 --takes 不能超過 10。
  試聽  打開 <新的資料夾>/index.html，每一句各有幾個版本，按「最像我」或「不能用」，最後按「複製結果」。
  計票  .venv/bin/python scripts/voice_audition.py --tally <新的資料夾> --result '<貼上複製的結果>'

想讓系統直接擋住這支工具上網，指令最前面加：sandbox-exec -f engine/local-only.sb

像不像只有本人聽得出來。這支工具只幫忙排好版本、核對有沒有唸錯字，不替人判斷。
"""
import argparse
import difflib
import html
import json
import random
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
AUDIO = {".wav", ".m4a", ".mp3", ".aiff", ".aif", ".flac"}
LABELS = "甲乙丙丁戊己庚辛壬癸"
DEFAULT_LINES = [
    "今天下午三點，我們在會議室討論下一季的計畫。",
    "這是我用自己的聲音唸的一段話，你聽聽看像不像。",
    "謝謝你花時間聽完，有任何想法都歡迎告訴我。",
]


DIGITS = str.maketrans("0123456789", "零一二三四五六七八九")


def compact(text):
    """比對用：拿掉標點與空白，阿拉伯數字換成國字（聽寫常把「四點」寫成「4點」）。"""
    return re.sub(r"[\W_]+", "", text).translate(DIGITS).casefold()


def runaway(seconds, line):
    """合成偶爾會停不下來，唸出好幾分鐘的雜音。正常語速一個字不到 0.3 秒，這裡放寬到 0.75 秒，再長就當成失敗。"""
    return seconds > max(8.0, len(compact(line)) * 0.75)


def match(expected, actual):
    """唸出來的字跟稿子有多一致（0 到 1），不看標點。"""
    expected, actual = compact(expected), compact(actual)
    blocks = difflib.SequenceMatcher(None, expected, actual, autojunk=False).get_matching_blocks()
    return sum(block.size for block in blocks) / max(1, len(expected), len(actual))


def find_references(folder):
    rows = []
    for path in sorted(folder.iterdir()):
        if path.suffix.lower() in AUDIO and not path.name.startswith("."):
            rows.append({"name": path.stem, "audio": path, "text_path": path.with_suffix(".txt")})
    return rows


def arrange(candidates, lines, seed):
    """每一句的版本各自打亂、貼上甲乙丙丁；回傳（試聽頁用的清單、對照表）。"""
    order = random.Random(seed)
    page, answer = [], {}
    for index, line in enumerate(lines):
        rows = [row for row in candidates if row["line"] == index]
        order.shuffle(rows)
        if len(rows) > len(LABELS):
            raise ValueError("同一句的版本太多，請減少參考錄音或次數")
        entries = []
        for label, row in zip(LABELS, rows):
            key = f"{index + 1}{label}"
            answer[key] = {"reference": row["reference"], "take": row["take"], "file": row["file"],
                           "text_match": row.get("text_match")}
            entries.append({"key": key, "label": label, "file": row["file"], "text_ok": row.get("text_ok", True)})
        page.append({"text": line, "entries": entries})
    return page, answer


def build_page(page):
    blocks = []
    for index, group in enumerate(page):
        cards = []
        for entry in group["entries"]:
            note = "" if entry["text_ok"] else '<small>這一版可能唸錯字</small>'
            cards.append(
                f'<div class="c" data-key="{html.escape(entry["key"])}"><b>{html.escape(entry["label"])}</b>'
                f'<audio controls preload="none" src="{html.escape(entry["file"])}"></audio>'
                f'<button data-v="like">最像我</button><button data-v="bad">不能用</button>{note}</div>')
        blocks.append(f'<section><h2>第 {index + 1} 句</h2><p>{html.escape(group["text"])}</p>{"".join(cards)}</section>')
    return """<!doctype html><html lang="zh-Hant"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>聲音試聽</title><style>
body{font-family:-apple-system,"PingFang TC",sans-serif;max-width:720px;margin:40px auto;padding:0 20px;color:#212926;background:#fff;line-height:1.6}
h1{font-size:22px;margin:0 0 6px}h2{font-size:15px;margin:34px 0 2px;color:#1f664f}p{margin:0 0 12px}
.c{display:flex;align-items:center;gap:10px;flex-wrap:wrap;padding:10px 0;border-top:1px solid #e7e9e5}
.c b{width:1.4em;font-size:17px}.c audio{flex:1;min-width:220px;height:36px}.c small{width:100%;color:#8a5a00}
button{font:inherit;font-size:14px;padding:6px 14px;border-radius:8px;border:1px solid #c9cec9;background:#fff;color:#212926;cursor:pointer}
button.on[data-v=like]{background:#1f664f;border-color:#1f664f;color:#fff}button.on[data-v=bad]{background:#212926;border-color:#212926;color:#fff}
#copy{margin-top:34px;padding:10px 22px;background:#12332b;border-color:#12332b;color:#fff}#done{margin-left:12px;color:#1f664f}
.lead{color:#5b635f;font-size:14px}</style>
<h1>哪一個聽起來最像你</h1>
<p class="lead">每一句有幾個版本，名字先蓋起來。聽完按「最像我」，完全不行的按「不能用」，可以都不按。這一頁與聲音檔都只在這台電腦上。</p>
""" + "".join(blocks) + """
<button id="copy">複製結果</button><span id="done"></span>
<script>
const KEY = 'voice-audition:' + location.pathname;
const store = (() => { try { return window.localStorage; } catch (e) { return null; } })();   // 有些瀏覽器設定不給本機網頁存東西，那就只記在這一次
let state = {}; try { state = JSON.parse((store && store.getItem(KEY)) || '{}'); } catch (e) {}
const save = () => { try { if (store) store.setItem(KEY, JSON.stringify(state)); } catch (e) {} };
const paint = () => document.querySelectorAll('.c').forEach(c => c.querySelectorAll('button').forEach(b => b.classList.toggle('on', state[c.dataset.key] === b.dataset.v)));
document.querySelectorAll('.c button').forEach(b => b.onclick = () => { const k = b.closest('.c').dataset.key;
  if (state[k] === b.dataset.v) delete state[k]; else state[k] = b.dataset.v; save(); paint(); });
document.getElementById('copy').onclick = async () => { const text = JSON.stringify(state);
  try { await navigator.clipboard.writeText(text); document.getElementById('done').textContent = '已複製，貼回給你的 AI 助理'; }
  catch (e) { const box = document.getElementById('result') || document.createElement('textarea'); box.id = 'result'; box.readOnly = true; box.value = text; box.style.cssText = 'display:block;width:100%;margin-top:12px;font:inherit';
    document.getElementById('done').textContent = '複製下面這一段，貼回給你的 AI 助理'; document.getElementById('done').after(box); box.select(); } };
paint();
</script></html>
"""


def tally(answer, result):
    """把本人的選擇對回參考錄音：每段參考錄音拿到幾個「最像我」、幾個「不能用」。"""
    score = {}
    for row in answer.values():
        score.setdefault(row["reference"], {"like": 0, "bad": 0, "versions": 0})["versions"] += 1
    for key, verdict in result.items():
        if key in answer and verdict in ("like", "bad"):
            score[answer[key]["reference"]][verdict] += 1
    ranked = sorted(score.items(), key=lambda item: (-item[1]["like"], item[1]["bad"], item[0]))
    return [{"reference": name, **counts} for name, counts in ranked]


def prepare_references(folder, workdir):
    """檢查每段參考錄音的長度；不是 WAV／FLAC 的，先用 macOS 內建的 afconvert 轉成 WAV 放進暫存資料夾。"""
    import soundfile as sf
    rows = find_references(folder)
    if not rows:
        raise SystemExit("參考錄音資料夾裡沒有聲音檔（.wav／.m4a／.mp3）")
    names = [row["name"] for row in rows]
    repeated = sorted({name for name in names if names.count(name) > 1})
    if repeated:
        raise SystemExit("有兩段錄音的檔名一樣（只差副檔名）：" + "、".join(repeated) + "。請改成不同的名字。")
    for row in rows:
        source = row["audio"]
        if source.suffix.lower() not in (".wav", ".flac"):
            converted = Path(workdir) / f"{row['name']}.wav"
            done = subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@24000", "-c", "1", str(source), str(converted)],
                                  capture_output=True)
            if done.returncode:
                raise SystemExit(f"{source.name} 轉不了檔，請改存成 WAV 或 M4A")
            converted.chmod(0o600)
            row["audio"] = converted
        try:
            seconds = sf.info(str(row["audio"])).duration
        except Exception:
            raise SystemExit(f"{source.name} 打不開，可能是壞掉的檔。請重錄或換一個檔。")
        if not 3 <= seconds <= 30:
            raise SystemExit(f"{source.name} 長 {seconds:.0f} 秒。參考錄音要在 3 到 30 秒之間，建議 8 到 20 秒。")
    return rows


def generate(args):
    if args.out.exists():
        raise SystemExit("輸出資料夾已經存在。請換一個新的資料夾，舊的試聽不會被蓋掉。")
    if not args.refs.is_dir():
        raise SystemExit("找不到參考錄音資料夾")
    lines = DEFAULT_LINES
    if args.lines:
        lines = [row.strip() for row in args.lines.read_text(encoding="utf-8").splitlines() if row.strip()]
    if not lines:
        raise SystemExit("沒有要唸的句子")
    if abs(args.tempo - 1.0) > 0.005 and not shutil.which("ffmpeg"):
        raise SystemExit("調語速（--tempo）需要 ffmpeg。先不調語速，或用 brew install ffmpeg 裝好再來。")
    sys.path.insert(0, str(ROOT / "engine"))
    try:
        from server import Engine
        from text_rules import traditional
        import mlx.core as mx
    except ImportError:
        raise SystemExit("請在原聲的資料夾裡用 .venv/bin/python 執行這支工具（系統的 python3 沒有需要的套件）")
    with tempfile.TemporaryDirectory(prefix="voice-audition-") as workdir:
        references = prepare_references(args.refs, workdir)
        if len(references) * args.takes > len(LABELS):
            raise SystemExit(f"同一句最多十個版本：現在是 {len(references)} 段參考錄音 × 每段 {args.takes} 次。請減少段數或 --takes。")
        engine = Engine(read_only_learning=True)
        candidates = []
        try:
            missing = [row for row in references if not row["text_path"].exists()]
            for row in missing:                                 # 沒有逐字稿的，先在本機聽寫一份放在旁邊，然後停下來給本人核對
                heard = engine.transcribe({"audio_path": str(row["audio"])})["text"].strip()
                row["text_path"].write_text(heard + "\n", encoding="utf-8")
            if missing:
                print("這幾段沒有逐字稿，已經在本機聽寫一份放在錄音旁邊：" + "、".join(row["text_path"].name for row in missing))
                print("請本人打開核對、把聽錯的字改對，再執行同一個指令。還沒有產生任何試聽。")
                return 2
            for row in references:
                row["text"] = row["text_path"].read_text(encoding="utf-8").strip()
                if not row["text"]:
                    raise SystemExit(f"{row['text_path'].name} 是空的，請填上那段錄音的逐字內容")
            engine.unload()
            args.out.mkdir(parents=True, mode=0o700)
            import soundfile as sf
            total, skipped = len(references) * len(lines) * args.takes, 0
            for r_index, row in enumerate(references):
                for l_index, line in enumerate(lines):
                    for take in range(args.takes):
                        name = f"v{len(candidates) + 1:02d}.wav"
                        target = args.out / name
                        for attempt in range(3):                # 唸不停的那種失敗，換一個亂數種子重做，最多做三次
                            seed = args.seed + r_index * 1000 + l_index * 10 + take + attempt * 7919
                            mx.random.seed(seed)
                            engine.synthesize({"text": line, "reference_audio": str(row["audio"]), "reference_text": row["text"],
                                               "output_path": str(target), "use_pronunciation_preferences": True})
                            if not runaway(sf.info(str(target)).duration, line):
                                break
                        else:
                            target.unlink()
                            skipped += 1
                            print(f"{row['name']} 第 {l_index + 1} 句第 {take + 1} 次：三次都唸不停，略過", flush=True)
                            continue
                        if abs(args.tempo - 1.0) > 0.005:       # 語速只在成品上調，不改模型
                            fast = args.out / f".{name}"
                            subprocess.run(["ffmpeg", "-y", "-v", "error", "-i", str(target), "-af", f"atempo={args.tempo}",
                                            "-f", "wav", str(fast)], check=True)
                            fast.replace(target)
                        target.chmod(0o600)
                        candidates.append({"reference": row["name"], "line": l_index, "take": take + 1, "seed": seed, "file": name})
                        print(f"{len(candidates) + skipped}/{total} 已處理", flush=True)
            engine.unload()                                     # 先放掉合成模型，再用聽寫模型核對有沒有唸錯
            for row in candidates:
                heard = engine.transcribe({"audio_path": str(args.out / row["file"])})["text"]
                row["text_match"] = round(match(traditional(lines[row["line"]]), traditional(heard)), 3)
                row["text_ok"] = row["text_match"] >= 0.9
        finally:
            engine.unload()
            engine.learning.db.close()
    if not candidates:
        try:
            args.out.rmdir()                                    # 裡面是空的才拿得掉，下次可以用同一個資料夾名
        except OSError:
            pass
        raise SystemExit("每一個版本都合成失敗。請換一段參考錄音（8 到 20 秒、安靜、逐字稿跟錄音對得上）再試。")
    page, answer = arrange(candidates, lines, args.seed)
    for name, content in (("index.html", build_page(page)),
                          ("answer.json", json.dumps({"lines": lines, "answer": answer}, ensure_ascii=False, indent=2))):
        path = args.out / name
        path.write_text(content, encoding="utf-8")
        path.chmod(0o600)
    doubtful = sum(1 for row in candidates if not row["text_ok"])
    print(f"試聽頁：{args.out / 'index.html'}（{len(candidates)} 個版本，其中 {doubtful} 個可能唸錯字）")
    if skipped:
        print(f"另外有 {skipped} 個版本合成失敗（唸不停），已經略過。")
    print("對照表在 answer.json，本人選完之前先不要打開給他看。")
    return 0


def count(args):
    answer = json.loads((args.tally / "answer.json").read_text(encoding="utf-8"))["answer"]
    result = json.loads(args.result)
    rows = tally(answer, result)
    for row in rows:
        print(f"{row['reference']}：最像我 {row['like']}　不能用 {row['bad']}　（共 {row['versions']} 個版本）")
    best = rows[0] if rows and rows[0]["like"] > 0 else None
    if best and best["bad"] == 0 and (len(rows) == 1 or best["like"] > rows[1]["like"]):
        print(f"建議用「{best['reference']}」當參考聲音。")
    else:
        print("沒有一段明顯勝出。換幾段不同語氣或不同收音的參考錄音，再試一輪。")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--refs", type=Path, help="放參考錄音與同名 .txt 的資料夾")
    parser.add_argument("--out", type=Path, help="新的輸出資料夾（不能已經存在）")
    parser.add_argument("--lines", type=Path, help="一行一句要唸的文字檔；不給就用內建的三句")
    parser.add_argument("--takes", type=int, default=2, help="每段參考錄音、每一句唸幾次（預設 2）")
    parser.add_argument("--tempo", type=float, default=1.0, help="成品語速，0.8 到 1.25（預設 1.0）")
    parser.add_argument("--seed", type=int, default=20261221)
    parser.add_argument("--tally", type=Path, help="計票：試聽資料夾")
    parser.add_argument("--result", help="計票：試聽頁「複製結果」得到的那一段")
    args = parser.parse_args()
    if args.tally:
        if not args.result:
            raise SystemExit("計票要給 --result '<貼上複製的結果>'")
        count(args)
        return 0
    if not args.refs or not args.out:
        raise SystemExit("請給 --refs <參考錄音資料夾> 與 --out <新的資料夾>")
    if not 1 <= args.takes <= 5 or not 0.8 <= args.tempo <= 1.25:
        raise SystemExit("--takes 要在 1 到 5 之間，--tempo 要在 0.8 到 1.25 之間")
    return generate(args)


if __name__ == "__main__":
    sys.exit(main() or 0)
