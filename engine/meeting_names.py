"""會議記錄裡的名字：改名字、記住或忘記一個人的聲音。全本機、不連網、不跑辨識也不叫模型。

  python engine/meeting_names.py rename <這場的資料夾> <誰> <名字> [--remember] [--data-dir <資料目錄>]
  python engine/meeting_names.py rename <這場的資料夾> <誰> --clear
  python engine/meeting_names.py forget <名字> [--data-dir <資料目錄>]
  python engine/meeting_names.py people [--data-dir <資料目錄>]

給 App 畫面用（輸出都是一行 JSON，不含逐字稿內容；會改檔的都可以 undo，整理中會回錯）：
  sessions                              所有場次：標題、開始時間、長度、狀態、有誰、幾位不知道是誰、幾條建議沒處理
  speakers <這場>                       每一位：名字怎麼來的（我／聲音認出／你確認或改的／有建議／不知道）、
                                        建議的名字與根據的行號和時間、聽哪一句確認；另外列寫法建議
  confirm <這場> <誰> [--name 名字]      把建議變成真的：定下名字＋記住聲音（聲音分不出是 A 或 B 時要給 --name）
  merge <這場> <誰> <併到誰>             同一個人被分成兩位：整位併過去
  move <這場> <秒數> <給誰>              把蓋到這個時間的那一句改給另一位
  apply-fix <這場> <建議編號>            套用一個寫法建議（只改那一句的那一個位置）
  restore-name <這場> <建議編號或聽到的寫法>  把套用過的寫法放回原樣
  set-title <這場> <標題>                改這場的標題（session.json、notes.json、三份 md 一起改）
  check-action <這場> <第幾條> <true|false>  把第幾條要做的事（從 1 數）勾成做完或取消勾
  dismiss-suggestion <這場> <建議編號>    不採用這條建議（名字建議 n1 或寫法建議 f1），之後不再列出
  undo <這場>                           退回上一個動作
  reprocess-check <這場>                 現在重新整理會丟掉哪些修改（只看不改；沒有就是空清單）
  remove-action <這場> <第幾條>           這不是待辦：拿掉這一條（重新整理後也不再列）
  outline-remove <這場> <said-1|todo-1…>   拿掉一條說定的事或要做的事（重新整理後同一句不再列）；可以 undo
  outline-check <這場> <todo-1…> <true|false>  把「誰說要做什麼」的一條勾成做完或取消；可以 undo

改字（2026-11-28；字一律放在「--」後面；只做一模一樣的字串，不做近音推廣，模型不碰逐字稿的字）：
  edit-line <這場> <開始秒數> --end <結束秒數> [--index <第幾句>] -- <新的整句>
                                               改這一句（時間、說話者不動；原本聽到的留在 heard）；對不上或不只一句回 line_not_found。
                                               沒給 --end 的舊寫法：剛好只有一句蓋到這個時間才改
  replace-preview <這場> -- <錯的> <對的>        只看不改：每一處在哪、前後各 12 個字、提醒
  replace <這場> [--skip id,id] [--learn] [--check 碼] -- <錯的> <對的>
                                        照預覽改（--skip 的位置不改）；--learn 以後的會議都這樣寫（寫進 meeting-terms.json）
  spot-words <這場>                      這一場出現的英文詞與次數（扣掉你的詞與常見英文字），最多 30 個
  resummarize <這場> [--kind talk]       只重整重點（不重新辨識、不重新分人）：背景跑，立刻回 started
  suggest-fixes <這場>                   這一場可能聽錯的詞（唸起來或拼起來跟你的詞一樣或很像；只是提議）
  dismiss-fix <這場> [--always] -- <錯的> <對的>  這條提議不要再提（--always：以後每一場都不提）
  parse-fix -- <一句話>                  「把會圓都改成會員」→ 錯的與對的（只認固定句型，不叫模型）

會議用詞與自動換字（資料目錄的 meeting-terms.json；口述不讀）：
  terms-show | terms-add -- <詞> | terms-remove -- <詞>
  replacement-add -- <錯的> <對的> | replacement-remove -- <錯的> | replacement-toggle <on|off> -- <錯的>
  not-remove -- <錯的> <對的>            把「以後都不要提」的那一組拿掉（回整份，同 terms-show）
  people                                人物頁：記住的人、自己的聲音特徵在不在、人物這邊能不能退一步
  rename-person <名字> <新名字>          人物頁：一個人改名字（記住的聲音＋出現過的場次記錄一起改）
  forget <名字>                         人物頁：忘記這個人（刪掉存的聲音特徵，記錄不改）
  undo-person                           人物頁：退回上一個改名字或忘記

會議錄音中（只有 meeting-recording.lock 指著這一場時才收；寫進 <場次>/live/user.jsonl，會後整理時收進記錄）：
  live-state <這場>                              錄音中的標題、隨手記、在場的人、點名、可以退回的那一步（只看，錄完也能看）
  live-title <這場> -- <標題>                    改標題
  live-note <這場> [--host-ns N] [--wall T] -- <文字>   隨手記（時間給開始打字那一刻）
  live-note-remove <這場> <n1>                   拿掉一條隨手記
  live-person-add <這場> -- <名字>               手動加一位在場的人
  live-person-confirm <這場> -- <名字>           這位在場（是）
  live-person-dismiss <這場> -- <名字>           這位不在場（不是）
  live-mark <這場> [--host-ns N] [--wall T] -- <名字或我>   現在講話的是誰（只記這一刻，不記聲音）
  live-undo <這場>                               退回上一個錄音中的動作

成功：{"ok": true, ...}（sessions 是 {"ok": true, "sessions": [...]}），結束碼 0。
失敗：{"ok": false, "error": "一句看得懂的話"}，同一句也寫到 stderr，結束碼 1（rename 少給名字是 2）；
寫到一半失敗時已經寫進去的會放回原樣。每個指令的欄位見 docs/MEETING.md「給 App 的指令」。

<誰> 可以是記錄上的稱呼（「說話者 2」；舊場次的「說話人 2」也收）、名字，或 speakers.json 裡的編號（mic:S2）。
改完重寫 逐字稿.md、重點.md、會議記錄.md，重點與待辦前面的稱呼一起換。

--remember：另外把這個人在這一場的聲音特徵存到資料目錄的 voiceprints/people.json，往後的會議比對到就直接標名字。
只有明確加這個選項才會存別人的聲音特徵。forget 刪掉那個名字存的特徵（不改已經寫好的記錄）。
資料目錄預設是環境變數 OWNVOICE_DATA_DIR，沒有就是原聲 App 的資料夾（~/Library/Application Support/OwnVoice），
App 整理會議時讀的就是這裡，記住的人才會在下一場用上。
"""
import argparse
import json
import os
import sys
from pathlib import Path

ENGINE = Path(__file__).resolve().parent
sys.path.insert(0, str(ENGINE))
DEFAULT_DATA = Path(os.environ.get("OWNVOICE_DATA_DIR") or Path.home() / "Library/Application Support/OwnVoice")


class JsonArgumentParser(argparse.ArgumentParser):
    """參數給錯（少給、多給、型別不對）也回一行 {"ok": false, "error": …}，結束碼 2；說明照樣寫到 stderr。"""

    def error(self, message):
        self.print_usage(sys.stderr)
        print(json.dumps({"ok": False, "error": argument_error(message)}, ensure_ascii=False))
        sys.exit(2)


DASH_HINT = "（名字或標題開頭是「-」的話，請放在「--」後面，例如：rename-person -- -x 新名字）"


ARG_WORDS = {"command": "指令", "folder": "這場的資料夾", "who": "誰", "name": "名字", "new_name": "新名字", "into": "併到誰",
             "at": "秒數", "to": "給誰", "fix": "建議編號", "fix_id": "建議編號", "title": "標題", "number": "第幾條",
             "done": "做完沒有", "suggestion": "建議編號", "text": "文字", "note_id": "隨手記編號",
             "source": "要改的字", "target": "要換成的字", "on": "開或關"}


def argument_error(message):
    """argparse 的英文錯誤 → 一句中文（給畫面直接顯示）。"""
    import re
    message = re.sub(r"(?<![-\w])([a-z_]+)(?![-\w])", lambda m: ARG_WORDS.get(m.group(1), m.group(1)), message) \
        if message.startswith("the following arguments are required") else message
    message = re.sub(r"^argument ([a-z_]+):", lambda m: f"argument {ARG_WORDS.get(m.group(1), m.group(1))}:", message)
    m = re.match(r"the following arguments are required: (.+)", message)
    if m:
        return f"少給了：{m.group(1)}{DASH_HINT}"
    m = re.match(r"unrecognized arguments: (.+)", message)
    if m:
        return f"多給了看不懂的參數：{m.group(1)}{DASH_HINT if m.group(1).startswith('-') else ''}"
    m = re.match(r"argument (.+?): invalid choice: '([^']*)' \(choose from (.+)\)", message)
    if m:
        options = "、".join(x.strip(" '") for x in m.group(3).split(","))
        if m.group(1) == "指令":
            return f"沒有「{m.group(2)}」這個指令；有的是：{options}"
        return f"「{m.group(1)}」只能是 {options}，收到的是「{m.group(2)}」"
    m = re.match(r"argument (?:--wall|--host-ns): (.+時間要是數字.+)", message)
    if m:
        return m.group(1)
    m = re.match(r"argument (.+?): invalid (?:int|float) value: '([^']*)'", message)
    if m:
        return f"「{m.group(1)}」要是數字，收到的是「{m.group(2)}」"
    m = re.match(r"argument (.+?): expected one argument", message)
    if m:
        return f"「{m.group(1)}」後面要接一個值{DASH_HINT}"
    m = re.match(r"argument (.+?): not allowed with argument (.+)", message)
    if m:
        return f"「{m.group(1)}」跟「{m.group(2)}」不能一起用"
    return "指令的參數不對，請看 docs/MEETING.md「給 App 的指令」"


from meeting_live_notes import LiveNotesError  # noqa: E402


TIME_FLAGS = ("--wall", "--host-ns")
TIME_RULES = {"wall": "--wall 時間要是數字：2000 到 2100 年之間的秒數", "host_ns": "--host-ns 時間要是數字：0 以上的整數奈秒"}


def _time_arg(field):
    """--wall／--host-ns 的把關：nan、inf、1e400、負數、超出範圍一律回參數錯誤（結束碼 2、中文說明）。"""
    import meeting_live_notes as notes

    def parse(text):
        value = notes._parse(text, float if field == "wall" else int)
        ok = notes._wall(value) if field == "wall" else notes._host_ns(value)
        if ok is None:
            raise argparse.ArgumentTypeError(f"{TIME_RULES[field]}，收到的是「{text}」")
        return ok
    return parse


def _join_time_flags(argv):
    """「--wall -inf」這種值開頭是「-」，argparse 會當成另一個參數；在「--」之前先併成「--wall=-inf」，交給時間把關回中文錯誤。"""
    out = []
    i = 0
    while i < len(argv):
        if argv[i] == "--":
            return out + argv[i:]
        if argv[i] in TIME_FLAGS and i + 1 < len(argv) and argv[i + 1] != "--":
            out.append(f"{argv[i]}={argv[i + 1]}")
            i += 2
            continue
        out.append(argv[i])
        i += 1
    return out


def live_command(args, folder, data_dir):
    """錄音中的 live-* 指令。live-state 只看；其他只在 meeting-recording.lock 指著這一場時才收。"""
    import meeting_live_notes as notes
    import meeting_review
    recording = meeting_review._recording_folder(data_dir) == folder.name
    if args.command == "live-state":
        now = notes.state(folder)
        title = now.pop("title")
        return {"recording": recording, "title": {"text": title, "source": "user"} if title else None, **now}
    if not recording:
        raise LiveNotesError("這場已經結束錄音（或不是正在錄的那一場），錄音中的動作不能用；錄完請在會議記錄頁改")
    if args.command == "live-title":
        return notes.set_title(folder, args.title)
    if args.command == "live-note":
        return notes.add_note(folder, args.text, host_ns=args.host_ns, wall=args.wall)
    if args.command == "live-note-remove":
        return notes.remove_note(folder, args.note_id)
    if args.command == "live-person-add":
        return notes.add_person(folder, args.name)
    if args.command in ("live-person-confirm", "live-person-dismiss"):
        return notes.answer_person(folder, args.name, args.command == "live-person-confirm")
    if args.command == "live-mark":
        return notes.mark(folder, args.name, host_ns=args.host_ns, wall=args.wall)
    return notes.undo(folder)


from meeting_vocab import TermsFileError  # noqa: E402


def word_command(args, folder, data_dir):
    """改字、只重整重點、提議、會議用詞管理（2026-11-28 第一批）。"""
    import meeting_edits
    import meeting_vocab
    c = args.command
    if c == "edit-line":
        return meeting_edits.edit_line(folder, args.at, args.text, end=args.end, index=args.index)
    if c == "replace-preview":
        return meeting_edits.replace_preview(folder, args.source, args.target, data_dir=data_dir)
    if c == "replace":
        return meeting_edits.replace(folder, args.source, args.target, skip=args.skip.split(","), learn=args.learn,
                                     check=args.check, data_dir=data_dir)
    if c == "resummarize":
        import meeting_resummarize
        return meeting_resummarize.start(folder, data_dir, kind=args.kind)
    if c in ("suggest-fixes", "dismiss-fix", "parse-fix", "spot-words"):
        import meeting_suggest
        if c == "spot-words":
            return meeting_suggest.spot_words(folder, data_dir)
        if c == "parse-fix":
            return meeting_suggest.parse_fix(args.text)
        if c == "suggest-fixes":
            return meeting_suggest.suggest_fixes(folder, data_dir)
        return meeting_suggest.dismiss_fix(folder, args.source, args.target, always=args.always, data_dir=data_dir)
    if c == "replacement-add":   # 以後每一場都自動換：跟「取代時勾以後都這樣寫」同一套防護
        problem = meeting_vocab.learn_problem(args.source, args.target, meeting_edits._known_words(None, data_dir))
        if problem:
            raise TermsFileError(problem, code=meeting_vocab.TOO_SHORT_TO_LEARN)
    if c != "terms-show":
        change = {"terms-add": lambda d: meeting_vocab.add_term(d, args.text),
                  "terms-remove": lambda d: meeting_vocab.remove_term(d, args.text),
                  "replacement-add": lambda d: meeting_vocab.add_replacement(d, args.source, args.target),
                  "replacement-remove": lambda d: meeting_vocab.remove_replacement(d, args.source),
                  "replacement-toggle": lambda d: meeting_vocab.toggle_replacement(d, args.source, args.on == "on"),
                  "not-remove": lambda d: meeting_vocab.remove_not(d, (args.source or "").strip(), (args.target or "").strip())}[c]
        meeting_vocab.edit(data_dir, change)
    return meeting_vocab.show(data_dir)


def main(argv=None):
    parser = JsonArgumentParser(description="會議記錄的名字：改名字、記住或忘記一個人的聲音（全本機）")
    sub = parser.add_subparsers(dest="command", required=True)
    r = sub.add_parser("rename", help="把某一場的某位說話者改成指定名字")
    r.add_argument("folder")
    r.add_argument("who", help="記錄上的稱呼、名字或編號")
    r.add_argument("name", nargs="?", default=None)
    r.add_argument("--clear", action="store_true", help="拿掉名字，回到「說話者 N」")
    r.add_argument("--remember", action="store_true", help="記住這個人的聲音，往後的會議直接標名字")
    f = sub.add_parser("forget", help="忘記一個人（刪掉存的聲音特徵）")
    f.add_argument("name")
    p = sub.add_parser("people", help="列出記住的人（只有名字與秒數）")
    ss = sub.add_parser("sessions", help="所有場次與參與者摘要")
    sv = sub.add_parser("speakers", help="這場每一位的狀態、建議與可以聽的那一句")
    sv.add_argument("folder")
    c = sub.add_parser("confirm", help="把建議變成真的（定名字＋記住聲音）")
    c.add_argument("folder")
    c.add_argument("who")
    c.add_argument("--name", default=None, help="聲音分不出是哪一位時，選其中一個名字")
    mg = sub.add_parser("merge", help="把一整位說話者併到另一位")
    mg.add_argument("folder")
    mg.add_argument("who")
    mg.add_argument("into")
    m = sub.add_parser("move", help="把一句改給另一位")
    m.add_argument("folder")
    m.add_argument("at", type=float)
    m.add_argument("to")
    af = sub.add_parser("apply-fix", help="套用一個寫法建議")
    af.add_argument("folder")
    af.add_argument("fix")
    rn = sub.add_parser("restore-name", help="把套用過的寫法放回原樣")
    rn.add_argument("folder")
    rn.add_argument("fix")
    st = sub.add_parser("set-title", help="改這場的標題")
    st.add_argument("folder")
    st.add_argument("title")
    ca = sub.add_parser("check-action", help="把第幾條要做的事勾成做完或取消")
    ca.add_argument("folder")
    ca.add_argument("number", type=int, help="第幾條，從 1 數")
    ca.add_argument("done", choices=["true", "false"])
    ds = sub.add_parser("dismiss-suggestion", help="不採用這條建議")
    ds.add_argument("folder")
    ds.add_argument("suggestion", help="建議編號（n1、f1…）")
    u = sub.add_parser("undo", help="退回上一個動作")
    u.add_argument("folder")
    rp = sub.add_parser("rename-person", help="人物頁：一個人改名字（記住的聲音與記錄上的名字一起改）")
    rp.add_argument("name")
    rp.add_argument("new_name")
    up = sub.add_parser("undo-person", help="人物頁：退回上一個改名字或忘記")
    rc = sub.add_parser("reprocess-check", help="現在重新整理這一場會丟掉哪些修改（只看不改）")
    rc.add_argument("folder")
    ra = sub.add_parser("remove-action", help="這不是待辦：把第幾條拿掉（重新整理後也不再列）")
    ra.add_argument("folder")
    ra.add_argument("number", type=int)
    orm = sub.add_parser("outline-remove", help="拿掉一條說定的事或要做的事（said-1、todo-2…；重新整理後也不再列）")
    orm.add_argument("folder")
    orm.add_argument("item")
    ock = sub.add_parser("outline-check", help="把「誰說要做什麼」的一條勾成做完或取消")
    ock.add_argument("folder")
    ock.add_argument("item", help="todo-1、todo-2…")
    ock.add_argument("done", choices=["true", "false"])
    live = {}
    for name, value, timed, help_text in (("live-state", None, False, "錄音中：標題、隨手記、在場的人、點名"),
                                          ("live-title", "title", False, "錄音中：改標題"),
                                          ("live-note", "text", True, "錄音中：隨手記"),
                                          ("live-note-remove", "note_id", False, "錄音中：拿掉一條隨手記"),
                                          ("live-person-add", "name", False, "錄音中：手動加人"),
                                          ("live-person-confirm", "name", False, "錄音中：這位在場"),
                                          ("live-person-dismiss", "name", False, "錄音中：這位不在場"),
                                          ("live-mark", "name", True, "錄音中：現在講話的是誰"),
                                          ("live-undo", None, False, "錄音中：退回上一個動作")):
        x = live[name] = sub.add_parser(name, help=help_text)
        x.add_argument("folder")
        if value:
            x.add_argument(value)
        if timed:
            x.add_argument("--host-ns", type=_time_arg("host_ns"), default=None, help="這個動作發生的單調時鐘（奈秒，0 以上的整數）")
            x.add_argument("--wall", type=_time_arg("wall"), default=None, help="這個動作發生的牆上時間（秒，2000～2100 年之間）")
    el = sub.add_parser("edit-line", help="改一句（只改字）")
    el.add_argument("folder")
    el.add_argument("at", type=float, help="這一句的開始秒數（舊寫法：蓋到這個時間的那一句）")
    el.add_argument("--end", type=float, default=None, help="這一句的結束秒數")
    el.add_argument("--index", type=int, default=None, help="這一句是第幾句（speakers／transcript.json 的順序，從 0 開始）")
    el.add_argument("text")
    rpv = sub.add_parser("replace-preview", help="整場取代：只看不改")
    rpv.add_argument("folder")
    rpv.add_argument("source")
    rpv.add_argument("target")
    rpl = sub.add_parser("replace", help="整場取代：照預覽改")
    rpl.add_argument("folder")
    rpl.add_argument("source")
    rpl.add_argument("target")
    rpl.add_argument("--skip", default="", help="不要改的位置（預覽的 id，用逗號隔開）")
    rpl.add_argument("--learn", action="store_true", help="以後的會議都這樣寫")
    rpl.add_argument("--check", default=None, help="預覽給的 check（核對這場從預覽之後沒變）")
    rs = sub.add_parser("resummarize", help="只重整重點（背景跑）")
    rs.add_argument("folder")
    rs.add_argument("--kind", choices=("meeting", "talk"), default=None, help="順便改這一場的種類（talk＝一個人講，不列待辦）")
    sf = sub.add_parser("suggest-fixes", help="這一場可能聽錯的詞")
    sf.add_argument("folder")
    df = sub.add_parser("dismiss-fix", help="這條提議不要再提")
    df.add_argument("folder")
    df.add_argument("source")
    df.add_argument("target")
    df.add_argument("--always", action="store_true", help="以後每一場都不提")
    sw = sub.add_parser("spot-words", help="這一場出現的英文詞與次數（扣掉你的詞與常見英文字）")
    sw.add_argument("folder")
    pf = sub.add_parser("parse-fix", help="把一句話解析成錯的與對的")
    pf.add_argument("text")
    tw = {"terms-show": sub.add_parser("terms-show", help="會議用詞與自動換字")}
    for name, fields in (("terms-add", ("text",)), ("terms-remove", ("text",)), ("replacement-add", ("source", "target")),
                         ("replacement-remove", ("source",)), ("replacement-toggle", ("on", "source")), ("not-remove", ("source", "target"))):
        tw[name] = sub.add_parser(name)
        for field in fields:
            if field == "on":
                tw[name].add_argument("on", choices=["on", "off"])
            else:
                tw[name].add_argument(field)
    for x in (r, f, p, ss, sv, c, mg, m, af, rn, st, ca, ds, u, rp, up, rc, ra, orm, ock, el, rpv, rpl, rs, sf, df, sw, pf, *tw.values(), *live.values()):
        x.add_argument("--data-dir", default=str(DEFAULT_DATA))
    args = parser.parse_args(_join_time_flags(sys.argv[1:] if argv is None else list(argv)))

    import meeting
    import meeting_people
    import meeting_review
    from personal import load_profile
    data_dir = Path(args.data_dir).expanduser()
    folder = Path(args.folder).expanduser() if getattr(args, "folder", None) else None

    def fail(message, code=1, error_code=None):
        print(json.dumps({"ok": False, "error": message, **({"code": error_code} if error_code else {})}, ensure_ascii=False))
        print(message, file=sys.stderr)
        return code

    import meeting_voices
    try:   # 含聲音特徵、超過 24 小時的退回快照順手刪掉（刪不掉不影響這個指令）
        meeting_voices.prune_voice_snapshots(data_dir)
    except Exception:
        pass
    try:
        if folder is not None:
            meeting_review.require_session(folder)   # 不存在的場次：每個指令都回「找不到這一場」
            if not args.command.startswith("live-"):
                meeting_review._settle(folder)   # 整理行程被砍留下的殘局，在讀這一場之前先收好（重驗：備份活不過下一個指令）
        if args.command.startswith("live-"):
            done = live_command(args, folder, data_dir)
        elif args.command == "rename":
            if not args.clear and not args.name:
                return fail("請給名字，或用 --clear 拿掉名字", 2)
            done = meeting_review.rename(folder, args.who, None if args.clear else args.name,
                                         remember=args.remember, data_dir=data_dir, my_name=load_profile(data_dir).get("my_name"))
        elif args.command == "sessions":
            done = {"sessions": meeting_review.list_sessions(data_dir / "meetings")}
        elif args.command == "speakers":
            done = meeting_review.speakers_view(folder, data_dir)
        elif args.command == "confirm":
            done = meeting_review.confirm(folder, args.who, data_dir, name=args.name)
        elif args.command == "merge":
            done = meeting_review.merge(folder, args.who, args.into)
        elif args.command == "apply-fix":
            done = meeting_review.apply_fix(folder, args.fix)
        elif args.command == "move":
            done = meeting_review.move_sentence(folder, args.at, args.to)
        elif args.command == "restore-name":
            done = meeting_review.restore_fix(folder, args.fix)
        elif args.command == "set-title":
            done = meeting_review.set_title(folder, args.title, recording=meeting_review._recording_folder(data_dir))
        elif args.command == "check-action":
            done = meeting_review.check_action(folder, args.number, args.done == "true")
        elif args.command == "dismiss-suggestion":
            done = meeting_review.dismiss_suggestion(folder, args.suggestion)
        elif args.command == "remove-action":
            done = meeting_review.remove_action(folder, args.number)
        elif args.command == "outline-remove":
            import meeting_outline
            done = meeting_outline.remove_item(folder, args.item)
        elif args.command == "outline-check":
            import meeting_outline
            done = meeting_outline.check(folder, args.item, args.done == "true")
        elif args.command == "reprocess-check":
            done = meeting_review.reprocess_preview(folder)
        elif args.command in ("edit-line", "replace-preview", "replace", "resummarize", "suggest-fixes", "dismiss-fix", "parse-fix",
                              "spot-words") \
                or args.command.startswith(("terms-", "replacement-")) or args.command == "not-remove":
            done = word_command(args, folder, data_dir)
        elif args.command == "undo":
            done = meeting_review.undo(folder, data_dir)
        elif args.command == "forget":
            done = meeting_people.forget_person(data_dir, args.name)
        elif args.command == "rename-person":
            done = meeting_people.rename_person(data_dir, args.name, args.new_name)
        elif args.command == "undo-person":
            done = meeting_people.undo_person(data_dir)
        else:
            done = meeting_people.overview(data_dir)
    except meeting.RenameError as exc:
        return fail(str(exc), error_code=getattr(exc, "code", None))
    except LiveNotesError as exc:
        return fail(str(exc))
    except TermsFileError as exc:
        return fail(str(exc), error_code=getattr(exc, "code", None))
    except OSError as exc:
        # 動作本身已經放回原樣（meeting_review._fail）；這裡接的是讀檔階段或動作外的寫入錯
        return fail(meeting_review.write_error(exc))
    except (KeyError, TypeError, ValueError, AttributeError, IndexError):
        # 最後一道防線：檔案裡有我們沒料到的壞法時回一句話，不丟一大串錯誤
        return fail("這場的整理檔有一部分壞了，請在原聲選單「重新整理」這一場再試")
    print(json.dumps({"ok": True, **done}, ensure_ascii=False))
    return 0

if __name__ == "__main__":
    sys.exit(main())
