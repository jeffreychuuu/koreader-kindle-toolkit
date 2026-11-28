---
name: koreader-kindle-toolkit
description: 'Convert a Kindle KFX library to EPUB for KOReader on a jailbroken Kindle, using the Mac for the CPU work and the device only for its catalog and (when needed) DRM keys. Two delivery modes: (A) kindle.koplugin cache — cc_<uuid>.epub + .positions.json + .json, keeps the Kindle native library, covers and exact reading-position sync, and therefore keeps the .kfx; (B) plain EPUB in documents/ — one copy only, the .kfx can be deleted, but the Kindle native library entry, cover and position sync are lost. Use when a Kindle book sits on "Preparing…" forever, when asked to batch convert KFX/AZW for KOReader, or when working with kindle.koplugin, moon/月读 Kindle source, cc.db, or DRMION vouchers. Mode B also covers de-duplicating the converted library (report first, always ask the user before deleting) and stripping the macOS ._ files that look like 0-byte books on the device. Ships plugins/s2t.koplugin, an on-device KOReader plugin that gives chapter-type sources (七貓/番茄/Legado) 簡繁 char conversion, quote/ellipsis/dash and half-width punctuation conversion without a computer.'
---

# Kindle KFX → EPUB for KOReader

The Kindle plugin converts a book by shelling out to `kindle-helper convert`, which is
CPython + kfxlib running on a 1 GHz ARMv7 CPU: 20–110 s for a 0.3 MB book, and it blocks
the UI with no timeout. Run the same pipeline on the Mac instead (1–3 s per small book)
and only ship the result back.

## 0. Pick a delivery mode first

| | A. plugin cache (default) | B. plain EPUB |
|---|---|---|
| Written to | `koreader/cache/kindle.koplugin/cc_<uuid>.{epub,positions.json,json}` | `documents/<title>.epub` |
| Kindle native library + cover | kept | gone (`cc.db` points at a missing file) |
| moon / 月读 Kindle source | lists the book | does not list it |
| Exact reading-position sync with the Kindle reader | yes | no |
| Can the `.kfx` be deleted | **no** — the cache goes stale and re-conversion fails | yes |
| Disk cost | two copies | one copy |

Never delete a `.kfx` while a category-A cache entry depends on it. Re-downloading from
Amazon later is possible but the fresh copy may come back DRM-locked.

## 1. Device facts (verify, do not assume)

```sh
ssh <opts> root@<kindle-ip> '
  cat /etc/version.txt
  ls /mnt/us/koreader/plugins | grep -E "kindle|book"
  grep version /mnt/us/koreader/plugins/kindle.koplugin/_meta.lua
  grep version /mnt/us/koreader/plugins/book.koplugin/_meta.lua
  ls /mnt/us/koreader/cache/kindle.koplugin
  date; free -m; df -m /mnt/us'
```

Known-good baseline: jailbroken PW3, FW 5.16.2.1.1 (< 5.16.3 ⇒ `koreader-kindlepw2`
build), KOReader 2026.07.1, moon 0.8.x, kindle.koplugin v0.0.11, 512 MB RAM.

Reaching the device over SSH — two routes, both fine:

- **KOReader built-in SSH plugin**: READER menu → Tools → "SSH server". Default port 2222,
  needs `SSH_allow_no_password` (or a key) in `koreader/settings.reader.lua`.
- **KUAL extension** (mzlogin/kual-ssh-sftp-server): port 22, prints the IP with `fbink`.

Old dropbear needs legacy algorithms:

```sh
ssh -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa \
    -o KexAlgorithms=+diffie-hellman-group14-sha1 root@<ip>
```

The device sleeps after ~10 min idle and **takes Wi-Fi and every background process with
it**. Batch work must be split into pull (device awake) → convert (device may sleep) →
push (device awake). `lipc-set-prop com.lab126.powerd preventScreenSaver 1` only stops the
screensaver; it does not stop suspend.

## 2. Is the book actually DRM-locked?

```sh
python3 -c "d=open('book.kfx','rb').read(); print(d.count(b'DRMION'), d.count(b'VOUCHER'))"
```

`0 0` ⇒ no DRM, no keys needed; `kindle-helper extract-key` answering
`{"ok": false, "message": "no voucher found for this book"}` is the same verdict, not a
failure. If `DRMION` is present, extract the key on the device first (Java + device key
store, seconds per book) and reuse it on the Mac:

```sh
PLUG=/mnt/us/koreader/plugins/kindle.koplugin
$PLUG/kindle-helper extract-key --input "<file>.kfx" \
    --cache-dir /mnt/us/koreader/cache/kindle.koplugin --plugin-dir $PLUG
```

## 3. Install the pieces (once)

```sh
# on the device: the listing helper the Mac script calls
scp <opts> scripts/device_list.py root@<ip>:/mnt/us/koreader/device_list.py
```

On the Mac, keep the plugin's python tree next to this skill folder (the batch script
defaults to `../distmac`; override with `--dist`):

```sh
ssh <opts> root@<ip> 'cd /mnt/us/koreader/plugins/kindle.koplugin/dist && tar czf - .' > dist.tgz
mkdir -p distmac && tar xzf dist.tgz -C distmac
```

## 4. Mac-side toolchain

The plugin's `dist/` is self-contained: `kindle_helper.py`, `dedrm/` (pure-Python Ion +
voucher decryption) and `kfxlib/` (John Howell's KFX Input, with pypdf bundled).

```sh
ssh <opts> root@<ip> 'cd /mnt/us/koreader/plugins/kindle.koplugin/dist && tar czf - .' > dist.tgz
mkdir distmac && tar xzf dist.tgz -C distmac
python3 -m pip install --user pycryptodome beautifulsoup4
```

Two known incompatibilities with a modern system Python:

- pycryptodome ≥ 4 removed `Crypto.Util.py3compat`; `dedrm/ion.py` imports `bchr` from it.
  Use `scripts/mac_convert.py`, which injects a two-line shim before importing.
- `No module named 'BeautifulSoup'` ⇒ install `beautifulsoup4` on the Mac, not on the device.

Convert one file:

```sh
python3 scripts/mac_convert.py convert --input book.kfx --output out.epub --cache-dir /tmp/kc
```

Success prints `{"version": 1, "ok": true, ...}` and writes `out.positions.json`
next to `out.epub`. Anything else prints `{"ok": false, "code": "...", "message": "..."}`.

## 5. Enumerate books and map uuid → file

The plugin keys everything on `cc.db`'s `p_uuid`, not on the filename:

```sh
PLUG=/mnt/us/koreader/plugins/kindle.koplugin
env PYTHONHOME=$PLUG/dist PYTHONPATH=$PLUG/dist \
  $PLUG/dist/lib/runtime/ld-linux-armhf.so.3 --library-path $PLUG/dist/lib/runtime \
  $PLUG/dist/bin/python3 /mnt/us/koreader/device_list.py --max-size 0
```

Output is `uuid|path|title|bytes`, smallest first. Paths contain Chinese and spaces:
**never glob them inside the device shell** — busybox there rewrites non-ASCII bytes to
`?` and `stat`/`open` then fail with `No such file or directory`. Pass the exact path in
quotes from your side, or address the file by the ASCII product id
(`*<32-char-id>.kfx`) and let scp do the matching.

## 6. Pull → convert → push

`scripts/batch_convert.py` does the whole loop with a mode switch:

```sh
python3 scripts/batch_convert.py --host root@192.168.0.171 --mode cache
python3 scripts/batch_convert.py --host root@192.168.0.171 --mode documents --limit 3
```

- `--mode cache` writes `cc_<uuid>.epub`, `.positions.json`, then stats the source **on the
  device** to write `cc_<uuid>.json`. Skip books the plugin already considers fresh.
- `--mode documents` copies `<title>.epub` into `/mnt/us/documents/` and never touches
  `cc.db`; only here may the `.kfx` be deleted afterwards.

**USB is faster for bulk** (PW3: ~10-20 MB/s vs 2-5 MB/s over Wi-Fi). The trade-off is
that `cc.db` and `stat` are invisible over USB, so dump them once over SSH and keep the
whole run offline:

```sh
ssh <opts> root@<ip> 'PLUG=/mnt/us/koreader/plugins/kindle.koplugin; ... device_meta.py' > meta_raw.txt
python3 scripts/usb_docs_batch.py --volume /Volumes/Kindle --workers 4   # no size cap
python3 scripts/dedupe_docs.py --apply                                    # ask first
```

`scripts/usb_docs_batch.py` copies the `.kfx` into `backup_kfx/` before deleting it from
the device, and writes nothing back to `cc.db`.
- It re-checks free space on the device before every book (default floor 220 MB) and is
  resumable. There is **no size cap**: the Mac converts a 55.8 MB 36-volume box set to a
  19.9 MB EPUB in about 3 minutes, so `--max-size` defaults to 0 (unlimited). Only the
  on-device converter needs a ceiling (512 MB RAM).

### AZW3 (MOBI8) needs a different pipeline

`kindle-helper convert` refuses AZW3 outright:

```
{"ok": false, "message": "Unknown main file type .azw3. Must be azw8, ion, kfx, kfx-zip, kpf, or zip."}
```

Use KindleUnpack (pure Python, no Calibre install) and delete the source only after the
EPUB exists. `scripts/azw3_batch.py` wraps it:

```sh
git clone --depth 1 https://github.com/kevinhendricks/KindleUnpack.git ku
python3 scripts/azw3_batch.py            # converts every .azw3 in documents/
```

It writes `<title>.epub` to `documents/`, moves the `.azw3` into `backup_azw3/`, removes
the `.sdr`, and skips titles that already have an EPUB. AZW3 files that duplicate an
existing EPUB should simply be deleted instead of converted.

### The cache freshness contract (get this wrong and the book reconverts)

Fresh only when all three exist **and** the metadata matches:

```
cc_<uuid>.epub             the book
cc_<uuid>.positions.json   written by the converter, required for position sync
cc_<uuid>.json             {"converter_version":"5","source_mtime":<int>,"source_size":<int>}
```

`source_mtime` is `lfs.attributes().modification` — epoch seconds from `stat -c %Y` on the
device, not the Mac's copy time. `converter_version` must equal `CacheManager.CONVERTER_VERSION`
(read it from `lua/cache_manager.lua`; bump means every cache entry is stale).

## 7. Verify

1. KOReader → file browser → **Kindle Library** → open a converted book.
2. It must open instantly with no "Preparing…" — that means cache hit, metadata matched.
3. If it reconverts, compare `cc_<uuid>.json` against `stat -c '%Y %s' <source>` first.
4. Spot-check the EPUB itself: `unzip -l out.epub | head`, and that `out.positions.json`
   parses as JSON.

## 8. Deduplication (mode B only — always ask the user first)

Amazon libraries routinely contain the same book twice (two product ids, two
`cc.db` rows, two `.kfx`). After a mode-B run, report the duplicates and let the
user decide; never delete silently.

```sh
# strip macOS AppleDouble junk first, it shows up as 0-byte books on the Kindle
find /Volumes/Kindle/documents -maxdepth 1 -name '._*' -delete

python3 scripts/dedupe_docs.py            # report only, this is the default
python3 scripts/dedupe_docs.py --apply    # only after the user says yes
```

How it decides:

- groups by title after NFKC normalisation, whitespace removal and case folding;
- same group **and** sizes within 1.5× ⇒ duplicate, keep the largest, drop the rest;
- sizes differing more than 1.5× ⇒ printed as `AMBIGUOUS` and **kept** — that is
  normally a different edition (e.g. a full book vs an abridged one), so surface it
  to the user instead of guessing;
- `._*` AppleDouble files are ignored by the script and must be deleted separately.

Ask the user in one line: keep every copy, or keep only the newest/largest? Default
to keeping everything until they answer. Mode A must never dedupe: two cache entries
map to two `cc.db` rows, and deleting one breaks that book's Kindle Library entry.

## 9. Disk maths and cleanup

Cache costs roughly 0.8–1.5× the KFX, plus 5–30 % for the position map; a 768 MB library
becomes ~800 MB–1 GB of cache. Options instead of deleting originals:

- convert only what you read soon (`--max-size`, `--limit`);
- let KOReader's "Clear Kindle Cache" drop the whole cache (originals untouched, books
  reconvert on next open);
- for KOReader-only reading, switch those books to mode B and delete the `.kfx`.

## 10. Failure modes seen in the field

| Symptom | Cause | Fix |
|---|---|---|
| Stuck on "Preparing…" forever | helper hung; `io.popen` has no timeout | convert on the Mac |
| Batch stops silently mid-run | device suspended, killed the process, Wi-Fi gone | split pull/convert/push, keep screen awake |
| `No such file or directory` with `????` | non-ASCII path mangled by the device shell | pass quoted exact paths, or scp by product id |
| `no voucher found for this book` | book is not DRM-locked | ignore, convert directly |
| `No module named 'Crypto'` / `Crypto.Util.py3compat` | missing/stale pycryptodome | `pip install --user pycryptodome`, use `mac_convert.py` shim |
| `No module named 'BeautifulSoup'` | missing bs4 on the Mac | `pip install --user beautifulsoup4` |
| Big book takes minutes then fails on the device | 512 MB RAM, kfxlib memory | convert on the Mac instead — 55.8 MB -> 19.9 MB in ~3 min, no cap needed |
| Kindle library shows no cover / book missing | `.kfx` was deleted while mode A in use | restore the `.kfx` or switch the book to mode B |

## 11. 網絡書（章節型書源）簡繁轉換 — on-device plugin

月讀's built-in 簡繁轉換 refuses chapter-type sources by design:

```lua
-- features/ime/convert.lua:204
if source == nil or source.type == "chapter" or ui.rolling == nil then return false end
```

The reason is architectural, not a bug: `Convert` rebuilds the *whole book* into a derived
file with its own identity, while a chapter source only ever has one chapter on disk
(`.moon/cache/<source>/book/<md5(stable_id)>/<idx>.html`), a volatile TOC and
`session.identity.chapter_idx` to keep navigation working. `features/reflow/init.lua:108`
has the same guard for the same reason.

`plugins/s2t.koplugin` works one level lower — per chapter file — and therefore
keeps TOC, progress and bookmarks intact. Install it, then:

```
Tools → 網絡書簡繁轉換
  ☐ 自動轉換（開書／切章時）
  ▸ 字形（簡轉繁 / 繁轉簡 / 不改字形）
  ☑ 轉換標點          quotes “” ‘” ↔ 「」 『』, …… ↔ …, —— ↔ —
  ☐ 半形標點轉全形    , . ? ! : ; ( ) → ，。？！：；（） only beside CJK
  ▸ 轉換本書章節（立即）
  ▸ 還原本書原文
  ☑ 清理源頭樣式
```

State lives in `koreader/s2t.cfg` (`auto`, `s2t`, `clean`, `quotes`, `halfwidth`,
`debug`) plus a per-book `.typography` and `.applied_mode` marker inside the book's cache
directory. Every converted chapter keeps `<idx>.html.orig` so 還原 is lossless.

### Hard-won details — do not repeat these mistakes

1. **Convert per text node, never per batch.** A batching implementation (16 KB chunks)
   whose output array is indexed per *paragraph* swallowed an entire chapter into the
   `<title>` node and left the paragraphs Simplified. `html:gsub(">([^<]+)<", ...)` per
   node is fast enough for 10–40 KB chapters.
2. **LuaJIT has no `\u{XXXX}` escapes.** Use decimal byte escapes (`"\226\128\156"` =
   `“`) or raw UTF-8 literals.
3. **Hook from the plugin's `init()`, not from a user patch.** A patch that wraps
   `DocumentRegistry:openDocument` never fires: 月讀 opens chapters via
   `ReaderUI:switchDocument` → `showReader`. Even wrapping those from a patch produced no
   calls (module not ready that early); from `init()` it works.
4. **Menu API:** this KOReader has no `menu_items.tool_menu`. Use
   `menu_items.<name> = {...}` in `addToMainMenu`.
5. **Don't delete the `.kfx`/cache source while a plugin cache depends on it** (see §0), and
   keep the `.orig` files if you want reversibility.
6. Quotes/ellipsis/dash conversion must be CJK-aware: `O’Brien` and `1990—2000` stay
   untouched, and a `—` is only doubled when the neighbours are not digits.

