# KOReader Kindle Toolkit

[English](README.en.md) ｜ 繁體中文

給 Kindle + KOReader 用的一組工具：

1. **KFX / AZW3 → EPUB 批量轉換**：用 Mac 的算力轉檔，Kindle 只負責提供書目與（必要時）金鑰。
2. **KOReader 插件 `翻譯`**：在機上把網絡書（七貓、番茄、Legado 等）與本地 EPUB 轉成目標語言 —— 中文簡繁用內建詞表離線處理，其他語言用 Edge 線上翻譯；另含標點、排版處理。書名與檔名永不改動。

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

## 二、KOReader 插件：簡繁轉換

### 安裝

```sh
cp -R plugins/translate.koplugin /Volumes/Kindle/koreader/plugins/
# 重開 KOReader
```

設定檔：`koreader/s2t.cfg`

```ini
auto = 1        # 開書／切章時自動轉換
s2t = 1         # 0=原文 1=簡轉繁 2=繁轉簡
clean = 1       # 清除源頭 inline style，讓 KOReader 字體行距生效
quotes = 1      # 引號、省略號、破折號（「」↔“”、…↔……、—↔——）
halfwidth = 0   # 半形標點轉全形（只在中文字旁）
keep_orig = 1   # 保留 .orig 原文備份
bidir = 1       # 雙向快取，切換方向即時
```

### 選單

```
簡繁轉換
├ 自動轉換（開書／切章時）
├ 轉換本書（立即）
├ 還原本書原文
├ 字形 ▸        簡轉繁 / 繁轉簡 / 不改字形
├ 標點設定 ▸
├ 排版設定 ▸
├ 保留設定 ▸
│   ├ 保留原文備份
│   └ 保留雙向快取
├ 清除 ▸
│   ├ 清除原文備份
│   ├ 清除繁體快取
│   └ 清除簡體快取
└ 說明
```

### 行為

- **網絡書**：逐章就地轉換 `.moon/cache/<source>/book/<md5>/<idx>.html`，目錄、進度、書籤不受影響
- **本地 EPUB**：逐 zip entry 重寫，`mimetype` 以 store 寫入，圖片與字體原樣搬
- **書名與檔名永不轉換**（`.opf` 不處理），避免與檔案系統、書庫記錄不同步
- **雙向快取**：`.s2t` / `.t2s` 各存一份成品，切換方向只需複製檔案
- 已轉換過的書再按「轉換本書」會直接跳過，不會重跑

### 為什麼需要這個插件

月讀內建的簡繁轉換對章節型書源直接停用：

```lua
-- features/ime/convert.lua:204
if source == nil or source.type == "chapter" or ui.rolling == nil then return false end
```

原因是它把「整本書」重建成新的衍生檔，而章節書只有單章檔案、目錄可變、導航依賴 `chapter_idx`。本插件改在章節層處理，因此能保留導航。

---

## 已知限制

- 只處理已快取的章節；未下載的章節要先在月讀開啟過
- 圖多的書轉出來可能比原檔大（EPUB 會重新編碼圖片）
- 120 MB 以上的 EPUB 會被拒絕（PW3 記憶體）
- KOReader 的 `workers` 不存在時會退回同步模式（可能短暫卡頓）
- 簡繁詞表是 OpenCC 子集，專名詞仍可能誤轉

更多細節與踩過的坑見 [`SKILL.md`](SKILL.md)。

---

## 授權

程式碼以 MIT 授權釋出。`translate.koplugin` 依賴月讀（GPL-3.0）提供的 `workers` 模組與 `opencc.sqlite3` 詞表，使用與再散布時請遵守其授權。
