# 給 AI 助理

這個 repo 是「原聲 by N」：macOS（Apple Silicon）上的本機語音輸入與會議記錄。

如果使用者請你**安裝、更新、檢查或移除**原聲，請先讀 [docs/INSTALL.md](docs/INSTALL.md)，照裡面的步驟做。重點：

- 安裝只有一個入口：`bash scripts/install.sh --auto`。先跑 `bash scripts/install.sh --check --auto` 看缺什麼、要下載多少，講給使用者聽，他同意再裝。
- 不要用 `sudo`，不要自己改寫建置或簽章的步驟，不要跳過腳本直接呼叫裡面的子腳本。
- 有幾步一定要使用者本人按（安裝 Command Line Tools 的系統視窗、鑰匙圈的允許、系統設定裡的權限）。遇到就停下來，用白話告訴他要按什麼、為什麼。
- 使用者的資料在 `~/Library/Application Support/OwnVoice/`。那是他的口述、錄音與會議記錄：不要讀、不要搬、不要刪，除非他明確要求。
- 出問題先跑 `bash scripts/doctor.sh`，把輸出給使用者看，再照 INSTALL.md 的「常見問題」處理。

如果使用者想**讓原聲用他自己的聲音唸**，請讀 [docs/VOICE.md](docs/VOICE.md)，照裡面的五步帶他做。重點：

- 他的錄音與合成出來的聲音都留在這台 Mac，沒有他明確同意不要傳到任何地方。
- 像不像由他本人聽了決定。你準備版本、照他的選擇調整，不替他判斷。

功能與限制在 [docs/FEATURES.md](docs/FEATURES.md)，資料與隱私在 [docs/PRIVACY.md](docs/PRIVACY.md)。
