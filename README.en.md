# KOReader Kindle Toolkit

English ｜ [繁體中文](README.md)

Two tools for Kindle + KOReader:

1. **KFX / AZW3 → EPUB batch conversion** — the Mac does the CPU work; the Kindle only supplies its catalog and, when needed, its keys.
2. **KOReader plugin `翻譯` (translate)** — converts chapter-type sources (Qimao, Fanqie, Legado…) and local EPUBs into a target language: Simplified↔Traditional uses the bundled offline dictionary, other languages go through Edge (free). Includes punctuation and style cleanup. Book titles and filenames are never changed.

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

## 2. KOReader plugin: 翻譯 (translate)

Converts web-novel chapters (Qimao, Fanqie, Legado…) and local EPUBs into a
**target language**:

| Case | How |
|---|---|
| Chinese book → Traditional / Simplified | bundled OpenCC dictionary, **offline** |
| anything → any target | **Edge translate (free)**, needs network |

Titles, filenames, tables of contents and metadata are never touched.

### Install

```sh
cp -R plugins/translate.koplugin /Volumes/Kindle/koreader/plugins/
# fully quit and restart KOReader
```

Config: `koreader/translate.cfg` (an old `s2t.cfg` is migrated on first load)

```ini
auto = 1            # convert on book open / chapter switch
lang = zh-Hant      # target language; empty = leave the text alone
force_online = 0    # 1 = ignore the book's declared language, always use Edge
clean = 1           # strip inline styles so KOReader typography applies
quotes = 1          # “” ↔ 「」, …… ↔ …, —— ↔ —
halfwidth = 0       # ASCII , . ? ! → full-width, only beside CJK
keep_orig = 1       # keep .orig backups
bidir = 1           # keep one cached copy per language, instant switching
```

### Menu

```
翻譯
├ convert this book now
├ restore the original text
├ translation settings ▸
│   ├ auto translate on open / chapter switch
│   ├ target language ▸    original / Traditional / Simplified / English / 日本語 / …
│   ├ force Edge translation (ignore the book's declared language)
│   └ punctuation ▸        only shown for Chinese targets
├ re-typeset this book only (no translation)
├ typography ▸            clean source styles when translating (checkbox)
├ caches & backups ▸
│   ├ keep ▸
│   │   ├ keep: .orig backups
│   │   └ keep: per-language caches
│   └ clear ▸
│       ├ clear: original backups   ← only when a backup still exists
│       └ clear: <language> cache   ← only languages that actually exist
└ help
```

### How translation works

- **Language detection**: the book's `dc:language` wins (`zh-Hant*` / `zh-TW` is
  Traditional, `zh-CN` / `zh-Hans` is Simplified); sampling is used only for a
  bare `zh` or a missing tag
- **Offline vs online**: a Chinese book with a Chinese target stays offline;
  everything else goes through Edge (free); failed segments keep the original
  text and can be retried after clearing that language's cache
- **Progress dialog**: every online run opens a progress window with “run in background”
  and “cancel”
- **Batching and retries**: 40 segments / 4000 chars per request; a failed batch
  is retried in halves and a segment that still fails is skipped with its
  original text, so one bad paragraph never fails the whole book
- **Text cache**: `book.tr-<lang>.jsonl` records every translated segment, so an
  interrupted run resumes instead of starting over
- **In-place rewrite**: EPUB entries and chapter `<idx>.html` files are rewritten
  in place; `.opf` / `.ncx` (title, author, TOC) are left alone
- **Cache hit**: pressing “convert this book now” again with the same settings
  only copies the cached result, no API calls

## Limitations

- Only chapters already cached on the device are converted
- Image-heavy books can grow when re-encoded as EPUB
- EPUBs over 120 MB are refused (PW3 memory)
- Falls back to synchronous mode if moon's `workers` are unavailable (may briefly stall)
- The dictionary is an OpenCC subset; proper nouns can still be mis-converted
- **Edge (free) translation needs a network connection**; offline runs only do script conversion
- Edge is a free Microsoft endpoint with no SLA: it can rate-limit or reject individual
  segments. Rejected segments keep their original text and are logged; retry via
  clear → clear <language> cache
- EPUB progress shows only segments processed (the archive is streamed, the total is unknown)
- Do not quit KOReader mid-run: the job stops, though translated parts stay cached

More detail: [`SKILL.md`](SKILL.md).

---

## License

MIT for the code. `translate.koplugin` depends on moon/月读 (GPL-3.0) for its `workers` modules and the `opencc.sqlite3` dictionary — respect that license when redistributing.

## Updates

- Translate settings ▸ **Check for updates (current x.y.z)** compares the tag of
  the latest GitHub release with `version` in `_meta.lua`
- Files are downloaded one by one, compiled as a syntax check, then the plugin
  directory is swapped atomically; a failure keeps the old version
- When the GitHub API is rate-limited (403), it falls back to the Atom feed for
  versions, `files.txt` for the file list and jsDelivr for downloads
- Restart KOReader after updating; plugins cannot be hot-swapped safely
- `translate.cfg` and book caches live outside the plugin directory and are kept

### Test updates (development builds)

- Translate ▸ **Advanced options**: every entry shows a warning first; after confirmation an advanced page opens with “Test update”
- “Test update” looks up the latest **`dev`** commit and shows the target `dev@…`, current install and commit message; only confirmation downloads it
- The row reads “Check for updates (dev@abc1234)” or “(v0.3.19)”, showing the **installed build commit/tag**, not the plugin version number
- Installs directly from the latest commit on `dev`; no release needed
- A warning is shown first: development builds can contain bugs or even stop
  the plugin from loading; the previous copy is kept as `translate.koplugin.bak`
- The stable “Check for updates” item is unaffected

### Branch workflow

- `dev`: all day-to-day work, push directly; Test update follows `dev`
- `main`: only updated when you say “merge to main”
- **Merging is not releasing**: main can stay unreleased; only “release” tags it

```sh
./scripts/merge_dev.sh   # dev -> main, no release
./scripts/release.sh     # release (must be on main, dev merged)
```

### Publishing a release

1. Merge `dev` into `main` first
2. Bump `version` in `plugins/translate.koplugin/_meta.lua` and commit
3. Run `./scripts/release.sh` (validates branch and merge state)
4. GitHub Actions creates the release; OTA only reads releases, not plain tags

