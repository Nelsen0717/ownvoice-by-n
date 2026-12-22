# 第三方來源

此來源包未包含模型權重、Python 安裝環境或第三方二進位檔；建置出來的 App 會另外附一個第三方二進位檔（會議分人工具 FluidAudio，見下）。下載及使用各套件／模型時，適用其原始授權；模型商用條件請以選用 revision 的模型卡為準。

- [MLX](https://github.com/ml-explore/mlx)、[mlx-whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper)、[mlx-lm](https://github.com/ml-explore/mlx-lm)
- [mlx-audio](https://github.com/Blaizzy/mlx-audio)：Qwen3-TTS 執行與音訊 codec；本專案使用 MLX 快取上限控制暫存；未修改套件、權重或解碼演算法。原始套件的 MIT 授權副本見 licenses/mlx-audio-MIT.txt。
- [Whisper large-v3-turbo MLX](https://huggingface.co/mlx-community/whisper-large-v3-turbo)
- [Qwen3 1.7B 4bit](https://huggingface.co/mlx-community/Qwen3-1.7B-4bit)
- [Qwen3-TTS 1.7B Base 8bit](https://huggingface.co/mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit)
- [OpenCC](https://github.com/BYVoid/OpenCC)、[opencc-python](https://github.com/yichen0831/opencc-python)
- [SoundFile](https://github.com/bastibe/python-soundfile)、NumPy、SciPy、Hugging Face Hub 及其他套件：依 `engine/requirements.txt` 安裝，不另附複本。
- [FluidAudio](https://github.com/FluidInference/FluidAudio)（FluidInference，**Apache-2.0**）：會議會後分人的命令列 `fluidaudiocli`。`scripts/build_diarizer.sh` 從原始碼建置（釘在提交 16780f0，0.18.3），`scripts/build.sh` 把它放進 `原聲.app/Contents/Helpers/`，授權全文與它靜態連結的第三方元件授權一起放在 `Contents/Resources/diarizer-licenses/`。未修改原始碼。
- pyannote [speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1)（pyannote.audio／pyannoteAI，**CC-BY-4.0**）經 FluidInference 轉成 Core ML 的分人模型：**不隨 App 附帶**，沿用本機 `~/Library/Application Support/FluidAudio/Models/speaker-diarization/` 既有的檔案（做法見 App 內「會議」的說明）。
- [Yogurt](https://github.com/FrigadeHQ/yogurt)（Copyright 2026 Frigade，**MIT**）：`meeting/core/MeetingSpeakerWatch.swift` 讀 Teams／Meet／Zoom 畫面上「誰在講話」的判斷邏輯改寫自它的 `app/src/main/callNames/parse.ts` 與 `app/native/yogurt-mac/main.swift`（提交 f6b9571）；沒有複製整個套件。MIT 授權副本見 licenses/yogurt-MIT.txt。
- FFmpeg 與選用 RNN 降噪模型：由本機或下載器準備；詳細來源及作者說明隨該模型的原始來源附上。

品牌圖示由專案 `scripts/make_icon.py` 產生；介面使用 macOS 系統字體與 SF Symbols。未使用 Typeless 的原始碼、私有模型或圖示。
