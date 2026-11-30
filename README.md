# KOReader Kindle Toolkit

[English](README.en.md) ｜ 繁體中文

給 Kindle + KOReader 用的一組工具：

1. **KFX / AZW3 → EPUB 批量轉換**：用 Mac 的算力轉檔，Kindle 只負責提供書目與（必要時）金鑰。
2. **KOReader 插件 `翻譯`**：在機上把網絡書（七貓、番茄、Legado 等）與本地 EPUB 轉成目標語言 —— 中文簡繁用內建詞表離線處理，其他語言用 Edge（免費）或 LLM 線上翻譯；另含標點、排版處理。書名與檔名永不改動。

> 只適用於你**自己購買或合法擁有**的書。本專案不含任何 DRM 破解零件；遇到有 DRM 的書需要你自己的裝置金鑰，請自行確認當地法律。

---

## 專案結構

```
koreader-kindle-toolkit/
├── README.md                 # 本檔
├── README.en.md              # English
├── SKILL.md                  # 完整技術筆記（踩過的坑、API 細節）
├── scripts/
│   ├── device_list.py        # 在 Kindle 上列書（uuid|path|title|size）
│   ├── device_meta.py        # 在 Kindle 上 dump 書目 + mtime/size
│   ├── mac_convert.py        # 在 Mac 上跑 kindle-helper（含 py3compat shim）
│   ├── batch_convert.py      # 模式 A：寫入 kindle.koplugin 快取（SSH）
│   ├── usb_docs_batch.py     # 模式 B：轉成 EPUB 放 documents（USB）
│   ├── azw3_batch.py         # AZW3 → EPUB（KindleUnpack）
│   └── dedupe_docs.py        # 重複書偵測（預設只報告）
└── plugins/
    └── translate.koplugin/   # KOReader 插件：翻譯
        ├── _meta.lua
        └── main.lua
```

---

## 需求

- 已越獄、已安裝 KOReader 的 Kindle（本專案在 PaperWhite 3、FW 5.16.2.1.1 上測試）
- 插件需要 KOReader 2026.07 以上（用到 `workers.job`、`task_dialog`，來自月讀 0.8.x）
- 轉換腳本需要 macOS 或 Linux、Python 3.9+
- `pip install --user pycryptodome beautifulsoup4`

---

## 一、KFX / AZW3 → EPUB

### 模式 A：寫入 kindle.koplugin 快取（保留 .kfx）

保留 Kindle 原生書庫、封面與閱讀位置同步。

```sh
# 在 Kindle 上列出待轉書目
scp scripts/device_list.py root@<kindle-ip>:/mnt/us/koreader/

# 在 Mac 上（需要先取得插件內的 Python 樹，見 SKILL.md §3）
python3 scripts/batch_convert.py --host root@<kindle-ip> --mode cache
```

### 模式 B：EPUB 放 documents（可刪 .kfx）

單一份檔案，KOReader 直接讀；Kindle 原生書庫與封面會失效。

```sh
# 先用 SSH 取得 metadata（uuid/mtime/size）
python3 scripts/device_meta.py > meta_raw.txt   # 在 Kindle 上執行

# 插 USB，逐本轉換並刪除原檔（原檔會備份到 backup_kfx/）
python3 scripts/usb_docs_batch.py --volume /Volumes/Kindle --workers 4
```

### AZW3

```sh
git clone --depth 1 https://github.com/kevinhendricks/KindleUnpack.git ku
python3 scripts/azw3_batch.py
```

### 去重

```sh
python3 scripts/dedupe_docs.py          # 只報告
python3 scripts/dedupe_docs.py --apply  # 確定要刪才加
```

---

## 二、KOReader 插件：翻譯

把網絡書（七貓、番茄、Legado 等）與本地 EPUB 轉成**目標語言**：

| 情況 | 做法 |
|---|---|
| 中文書 → 繁體／簡體 | 內建 OpenCC 詞表，**離線**轉換 |
| 其他語言 → 任何目標 | **Edge 線上翻譯（免費）**（需聯網） |

書名、檔名、目錄與 metadata 永不改動。

### 安裝

```sh
cp -R plugins/translate.koplugin /Volumes/Kindle/koreader/plugins/
# 完全退出再重開 KOReader
```

設定檔：`koreader/translate.cfg`（舊版 `s2t.cfg` 會於首次載入自動遷移）

```ini
auto = 1            # 開書／切章時自動轉換
lang = zh-Hant      # 目標語言；留空 = 原文
force_online = 0    # 1 = 忽略書本標明的語言，一律用線上引擎
engine = edge       # edge | llm
llm_endpoint =      # 例如 https://api.example.com/v1
llm_key =           # API 密鑰（明文存於本檔）
llm_model =         # 例如 gpt-4o-mini
llm_temperature = 0.2
llm_fallback_edge = 1   # LLM 失敗時改用 Edge
clean = 1           # 清除源頭 inline style，讓 KOReader 字體行距生效
quotes = 1          # 引號、省略號、破折號（「」↔“”、…↔……、—↔——）
halfwidth = 0       # 半形標點轉全形（只在中文字旁）
keep_orig = 1       # 保留 .orig 原文備份
bidir = 1           # 每種語言各留一份成品，切換語言即時套用
```

### 選單

```
翻譯
├ 自動轉換（開書／切章時）
├ 強制線上翻譯（忽略書本標明的語言）
├ 轉換本書（立即）
├ 還原本書原文
├ 目標語言：繁體中文 ▸     原文 / 繁體 / 简体 / English / 日本語 / 한국어 / …
├ 翻譯引擎：Edge ▸           Edge（免費）/ LLM
├ LLM 設定 ▸                 接口地址 / API 密鑰 / 模型 / 溫度 / LLM 失敗時改用 Edge
├ 重新排版本書（立即）       只清理樣式，不翻譯
├ 排版設定 ▸                翻譯時一併重新排版（清理源頭樣式）
├ 快取與備份 ▸
│   ├ 保留 ▸
│   │   ├ 保留：原文備份
│   │   └ 保留：語言快取（切換目標語言時即時套用）
│   └ 清除 ▸
│       ├ 清除：原文備份     ← 只有仍存在備份時才顯示
│       └ 清除：<語言> 快取   ← 只列出實際存在的語言
└ 說明
```

### 翻譯流程

- **語言判斷**：先看書本 `dc:language`（`zh-Hant*`／`zh-TW` 判為繁體、`zh-CN`／`zh-Hans` 判為簡體）；只有淨 `zh` 或完全冇標明時，才抽樣內文判斷
- **離線 vs 線上**：中文書配中文目標 → 離線；其餘走線上引擎
- **線上翻譯**：預設用 Edge（免費）；可選 LLM（OpenAI 相容 `/chat/completions`）
- **LLM 備援**：LLM 失敗的段落自動改交 Edge，整批失敗則冷卻 10 分鐘；Edge 失敗不會反向呼叫 LLM，避免無謂費用；可在選單關閉備援
- **進度視窗**：需要線上翻譯時一律會開一個進度視窗，可按「後台運行」繼續閱讀，或「取消」中止
- **批次與重試**：每批 40 段／4000 字；整批失敗會對半再試，最後只剩單段仍失敗就跳過該段並保留原文，不會令整本書失敗
- **文字快取**：`book.tr-<lang>.jsonl` 逐段記錄已譯內容，斷線、取消或中途退出後再譯不會重做
- **就地改寫**：EPUB 逐 zip entry、章節書逐個 `<idx>.html`；`.opf`／`.ncx`（書名、作者、目錄）不處理
- **快取命中**：已用相同設定轉換過的書再按「轉換本書（立即）」只會複製快取，不會重新呼叫 API

### 為什麼需要自己寫簡繁轉換

月讀內建的簡繁轉換對章節型書源直接停用：

```lua
-- features/ime/convert.lua:204
if source == nil or source.type == "chapter" or ui.rolling == nil then return false end
```

原因是它把「整本書」重建成新的衍生檔，而章節書只有單章檔案、目錄可變、導航依賴 `chapter_idx`。本插件改在章節層處理，因此能保留導航；翻譯同樣沿用這個機制。

## 已知限制

- 只處理已快取的章節；未下載的章節要先在月讀開啟過
- 圖多的書轉出來可能比原檔大（EPUB 會重新編碼圖片）
- 120 MB 以上的 EPUB 會被拒絕（PW3 記憶體）
- KOReader 的 `workers` 不存在時會退回同步模式（可能短暫卡頓）
- 簡繁詞表是 OpenCC 子集，專名詞仍可能誤轉
- **線上翻譯需要聯網**（Edge 或 LLM）；離線時只會做簡繁轉換
- Edge 是微軟的免費端點，沒有 SLA，偶爾會限速或拒絕個別段落；失敗的段落會保留原文並記錄，可用「清除 → 清除 <語言> 快取」重試
- EPUB 的進度只顯示已處理數量（串流讀取，無法預先得知總數）
- 翻譯完成前不要退出 KOReader，否則任務會中止（已譯內容仍在快取，重開可續）

更多細節與踩過的坑見 [`SKILL.md`](SKILL.md)。

---

## 授權

程式碼以 MIT 授權釋出。`translate.koplugin` 依賴月讀（GPL-3.0）提供的 `workers` 模組與 `opencc.sqlite3` 詞表，使用與再散布時請遵守其授權。
