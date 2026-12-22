# 原聲 by N

裝在 Mac 上的語音輸入與會議記錄。聽你說話、幫你整理的模型全部在你的電腦裡，裝好之後不連網也能用。

自己用免費。想裝的話，把這一頁的網址交給你的 AI 助理，請它照[安裝](#安裝)那一節做就可以。

[![原聲的介紹影片，兩分鐘](docs/media/launch-poster.jpg)](https://nelsen0717.github.io/ownvoice-by-n/media/ownvoice-launch.mp4)

點上面的圖看兩分鐘的介紹影片（字幕檔是 [docs/media/ownvoice-launch.srt](docs/media/ownvoice-launch.srt)）。可以先試一下它怎麼用的網頁在 [nelsen0717.github.io/ownvoice-by-n](https://nelsen0717.github.io/ownvoice-by-n/)。

## 它做什麼

- **按住一個鍵說話，字就出現在你正在用的地方。** 訊息、信件、文件，游標在哪就打在哪。
- **說錯重講、嗯嗯啊啊，它會拿掉。** 你的原話永遠留著，隨時可以對照。
- **它會記得你。** 聽錯的名字你改一次，下一次它自己就寫對。學了什麼都列得出來，每一筆都可以叫它忘記。
- **開會時在旁邊錄。** 會後給你逐字稿、重點、說定的事、誰說要做什麼，並分出每一句是誰說的。
- **說中文，打出英文。** 還可以選一段字，用說的叫它改寫。
- **用你自己的聲音唸出來。** 給它一段你的錄音，它就能用那個聲音把文字唸成旁白。想挑出最像你的那一段，請你的 AI 助理照 [docs/VOICE.md](docs/VOICE.md) 帶你試聽。
- **連會議的名字，都照你取名的習慣先擬好。**

完整的功能與限制在 [docs/FEATURES.md](docs/FEATURES.md)。

## 你的資料

- 負責辨識與整理的引擎被系統禁止上網。規則檔只有三行，你可以自己看。
- 沒有帳號、沒有雲端同步、沒有使用統計。
- 唯一會讓文字離開這台 Mac 的功能是「把問答口述交給你自己的 Claude Code」，預設關閉。

細節與刪除方式在 [docs/PRIVACY.md](docs/PRIVACY.md)。

## 需要什麼

- Apple Silicon 的 Mac（M1 以後）。
- macOS 15 以上。作者平常用的是 macOS 27，另外在乾淨的 macOS 15 與 26 上從零裝過（26 那一台裝到能聽寫）。macOS 14 還沒有實測過，安裝腳本不會擋，但有可能編不過。
- 記憶體 16 GB 以上比較保險。8 GB 的機器還沒有人試過。
- 大約 11 GB 的空間：模型約 4.9 GB，加上建置用的工具與套件。要用聲音工作室，再加約 3.1 GB。
- 第一次安裝要連網下載，之後就不用了。

## 安裝

現在還沒有下載後雙擊就能用的安裝檔，要在你的電腦上現場把它組裝起來。有兩種做法。

### 交給你的 AI 助理

把下面這段話貼給**會在你電腦上執行指令的 AI 助理**，例如 Claude Code 或 Codex。網頁上的聊天視窗碰不到你的電腦，做不到這件事。

```text
請幫我在這台 Mac 安裝「原聲」：https://github.com/Nelsen0717/ownvoice-by-n
先讀 repo 裡的 docs/INSTALL.md，照它一步一步做。每一步先告訴我你要做什麼；需要我本人按的地方停下來等我。
```

### 自己來

打開「終端機」，貼上這一行：

```bash
git clone https://github.com/Nelsen0717/ownvoice-by-n ~/ownvoice && cd ~/ownvoice && bash scripts/install.sh --auto
```

腳本會一步一步告訴你它在做什麼，一般情況不需要管理員密碼。缺什麼就停下來，告訴你怎麼補；補好再到那個資料夾跑一次 `bash scripts/install.sh --auto`，會從還沒做的地方接著做。每一步的說明與常見問題在 [docs/INSTALL.md](docs/INSTALL.md)。

## 第一次使用

1. 打開原聲的設定，按「開啟輔助使用設定」，在跳出來的系統設定裡把「原聲」打開。這是 macOS 的一個權限，原聲要有它，才能把字打進你正在用的 App。
2. 游標放在任何可以打字的地方，按住鍵盤左下角的 fn（地球鍵）說一句話，放開。第一次會問你要不要讓它用麥克風，按「好」。
3. 要開會時，連按兩下右邊的 ⌘ 開始錄，會議結束再連按兩下。

## 限制

- 以中文為主，不支援台語；整段英文的口述沒有驗過。
- 線上會議的「分出誰在說話」還沒有用真實的線上會議驗過。
- 坐得離講者很遠時，專有名詞與數字會錯很多。
- 目前只有 Mac 版，沒有多台同步。手機與其他裝置是作者接下來想做的，還沒有時間表。
- 原聲會使用你下載的那個資料夾裡的引擎，資料夾不能搬走或刪掉。

完整清單在 [docs/FEATURES.md](docs/FEATURES.md) 的「限制」一節。

## 更新與移除

- 更新：`cd ~/ownvoice && git pull && bash scripts/install.sh --auto`
- 移除：步驟在 [docs/INSTALL.md](docs/INSTALL.md) 最後一節。

## 致謝

原聲用到的開源模型與工具列在 [docs/THIRD_PARTY.md](docs/THIRD_PARTY.md)。

## 作者與授權

原聲由 N（Nelsen Chen）製作。

- 你自己用，免費，包含用在你自己的工作上。
- 公司提供給員工或客戶使用、拿去賣、架成收費的服務、放進收費的產品裡，要先取得商用授權（授權金或分潤，另外談）。請在這個 repo 開一則 issue。
- 條款全文在 [LICENSE](LICENSE)。

有幫到你的話，可以[請 N 喝一杯](https://nelsen0717.github.io/ownvoice-by-n/#coffee)。

## English

OwnVoice (原聲 by N) is a dictation and meeting-notes app for Apple Silicon Macs. Speech recognition, clean-up, translation and meeting summaries all run on models on your own machine; the engine is launched inside a macOS sandbox that denies all network access. The interface and the speech model are tuned for Mandarin as spoken in Taiwan. There is no notarized installer yet: you build it from source with `bash scripts/install.sh`, or hand [docs/INSTALL.md](docs/INSTALL.md) to a coding agent. See [docs/FEATURES.md](docs/FEATURES.md) for what works and what does not.

Voice Studio reads text aloud in your own voice from a short reference recording you provide; see [docs/VOICE.md](docs/VOICE.md) (Traditional Chinese).

Made by N (Nelsen Chen). Free for personal use, including your own work. Commercial use needs a license; see [LICENSE](LICENSE).
