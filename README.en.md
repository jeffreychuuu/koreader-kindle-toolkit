# KOReader Kindle Toolkit

English ｜ [繁體中文](README.md)

Two tools for Kindle + KOReader:

1. **KFX / AZW3 → EPUB batch conversion** — the Mac does the CPU work; the Kindle only supplies its catalog and, when needed, its keys.
2. **KOReader plugin `翻譯` (translate)** — converts chapter-type sources (Qimao, Fanqie, Legado…) and local EPUBs into a target language: Simplified↔Traditional uses the bundled offline dictionary, other languages go through Edge. Includes punctuation and style cleanup. Book titles and filenames are never changed.

> Use this only with books you own. The project ships no DRM-cracking code; DRM-protected books need your own device keys and you are responsible for local law.

---

## Layout

```
koreader-kindle-toolkit/
├── README.md                 # Traditional Chinese
├── README.en.md              # this file
├── SKILL.md                  # full technical notes (APIs, pitfalls)
├── scripts/
│   ├── device_list.py        # list pending books on the Kindle
│   ├── device_meta.py        # dump catalog + mtime/size on the Kindle
│   ├── mac_convert.py        # run kindle-helper on macOS (py3compat shim)
│   ├── batch_convert.py      # mode A: write into kindle.koplugin cache (SSH)
│   ├── usb_docs_batch.py     # mode B: EPUB into documents/ (USB)
│   ├── azw3_batch.py         # AZW3 → EPUB via KindleUnpack
│   └── dedupe_docs.py        # duplicate detection (reports by default)
└── plugins/
    └── translate.koplugin/   # KOReader plugin: translate
```

---

## Requirements

- Jailbroken Kindle with KOReader installed (tested on a PaperWhite 3, FW 5.16.2.1.1)
- Plugin: KOReader 2026.07+ with moon/月读 0.8.x (it reuses `workers.job` and `task_dialog`)
- Scripts: macOS or Linux, Python 3.9+
- `pip install --user pycryptodome beautifulsoup4`

---

## 1. KFX / AZW3 → EPUB

### Mode A — kindle.koplugin cache (keeps the .kfx)

Keeps the native Kindle library entry, cover and reading-position sync.

```sh
scp scripts/device_list.py root@<kindle-ip>:/mnt/us/koreader/
python3 scripts/batch_convert.py --host root@<kindle-ip> --mode cache
```

### Mode B — plain EPUB in `documents/` (the .kfx may be deleted)

One copy per book; the native Kindle library entry and cover are lost.

```sh
python3 scripts/device_meta.py > meta_raw.txt      # run on the Kindle
python3 scripts/usb_docs_batch.py --volume /Volumes/Kindle --workers 4
```

### AZW3

```sh
git clone --depth 1 https://github.com/kevinhendricks/KindleUnpack.git ku
python3 scripts/azw3_batch.py
```

### Deduplication

```sh
python3 scripts/dedupe_docs.py          # report only
python3 scripts/dedupe_docs.py --apply  # delete the extra copies
```

---

## 2. KOReader plugin: 簡繁轉換

### Install

```sh
cp -R plugins/translate.koplugin /Volumes/Kindle/koreader/plugins/
# restart KOReader
```

Config: `koreader/s2t.cfg`

```ini
auto = 1        # convert on book open / chapter switch
s2t = 1         # 0=original 1=simplified→traditional 2=traditional→simplified
clean = 1       # strip inline styles so KOReader typography applies
quotes = 1      # “” ↔ 「」, …… ↔ …, —— ↔ —
halfwidth = 0   # ASCII , . ? ! → full-width, only beside CJK
keep_orig = 1   # keep .orig backups
bidir = 1       # cache both directions, instant switching
```

### Menu

```
簡繁轉換
├ 自動轉換（開書／切章時）
├ 轉換本書（立即）
├ 還原本書原文
├ 字形 ▸        simplified→traditional / traditional→simplified / no change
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

### Behaviour

- **Chapter sources**: converts `.moon/cache/<source>/book/<md5>/<idx>.html` in place, chapter by chapter, so the TOC, progress and bookmarks keep working.
- **Local EPUB**: rewrites the archive entry by entry; `mimetype` is stored uncompressed, images and fonts are copied untouched.
- **Titles and filenames are never converted** (`.opf` is skipped), so the shelf and the filesystem cannot drift apart.
- **Bidirectional cache**: `.s2t` / `.t2s` hold one finished copy per direction; switching just copies a file.
- Already-converted books are skipped instead of re-converted.

### Why the plugin exists

Moon's built-in conversion refuses chapter-type sources:

```lua
-- features/ime/convert.lua:204
if source == nil or source.type == "chapter" or ui.rolling == nil then return false end
```

It rebuilds a whole book into a derived file, which cannot work for a source that only has one chapter on disk, a volatile TOC and `chapter_idx`-based navigation. This plugin works one level lower, so navigation survives.

---

## Limitations

- Only chapters already cached on the device are converted
- Image-heavy books can grow when re-encoded as EPUB
- EPUBs over 120 MB are refused (PW3 memory)
- Falls back to synchronous mode if moon's `workers` are unavailable (may briefly stall)
- The dictionary is an OpenCC subset; proper nouns can still be mis-converted

More detail: [`SKILL.md`](SKILL.md).

---

## License

MIT for the code. `translate.koplugin` depends on moon/月读 (GPL-3.0) for its `workers` modules and the `opencc.sqlite3` dictionary — respect that license when redistributing.
