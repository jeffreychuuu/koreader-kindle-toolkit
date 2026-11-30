# Graph Report - .  (2026-11-30)

## Corpus Check
- Corpus is ~27,263 words - fits in a single context window. You may not need a graph.

## Summary
- 341 nodes · 551 edges · 28 communities (18 shown, 10 thin omitted)
- Extraction: 82% EXTRACTED · 18% INFERRED · 0% AMBIGUOUS · INFERRED: 98 edges (avg confidence: 0.81)
- Token cost: 0 input · 0 output

## Community Hubs (Navigation)
- 專案總覽與設計原則
- 章節書檔案處理
- Edge 翻譯引擎
- 自動觸發與外掛初始化
- 轉換與清理流程
- 書櫃分類同步腳本
- Google 翻譯引擎
- 分類同步測試
- 引擎分流與 HTML 翻譯
- 翻譯快取與語言記錄
- 設定與戳記
- 選單整合
- 未定義檢查器
- AZW3 批次轉換
- 文件去重腳本
- 裝置書單工具
- 宣告順序檢查器
- 重複定義檢查器
- EPUB 路徑辨識
- EPUB 書名讀取
- 進度對話框
- 部署腳本
- 測試書重置腳本

## God Nodes (most connected - your core abstractions)
1. `Qimao:autoPrepare()` - 9 edges
2. `main()` - 9 edges
3. `KOReader Plugin 翻譯 (Translate)` - 9 edges
4. `plugins/s2t.koplugin (On-Device Chapter Conversion)` - 9 edges
5. `Jobs.run()` - 8 edges
6. `Kindle KFX to EPUB Conversion Pipeline` - 8 edges
7. `dbg()` - 7 edges
8. `Qimao:autoPrepareEpub()` - 7 edges
9. `Conv.clean()` - 7 edges
10. `Fs.listDir()` - 7 edges

## Surprising Connections (you probably didn't know these)
- `KFX / AZW3 to EPUB Batch Conversion` --semantically_similar_to--> `Kindle KFX to EPUB Conversion Pipeline`  [INFERRED] [semantically similar]
  README.en.md → SKILL.md
- `Mode A - kindle.koplugin Cache Delivery` --semantically_similar_to--> `模式 A：寫入 kindle.koplugin 快取`  [INFERRED] [semantically similar]
  README.en.md → README.md
- `Mode A - kindle.koplugin Cache Delivery` --semantically_similar_to--> `Delivery Mode A - Plugin Cache (cc_<uuid>.*)`  [INFERRED] [semantically similar]
  README.en.md → SKILL.md
- `Mode B - Plain EPUB in documents/` --semantically_similar_to--> `模式 B：EPUB 放 documents（可刪 .kfx）`  [INFERRED] [semantically similar]
  README.en.md → README.md
- `Mode B - Plain EPUB in documents/` --semantically_similar_to--> `Delivery Mode B - Plain EPUB in documents/`  [INFERRED] [semantically similar]
  README.en.md → SKILL.md

## Import Cycles
- None detected.

## Hyperedges (group relationships)
- **Two EPUB Delivery Modes (cache vs documents)** — readme_en_mode_a_cache, readme_en_mode_b_documents, skill_delivery_mode_a, skill_delivery_mode_b [INFERRED 0.95]
- **Translate Plugin Execution Pipeline** — readme_en_language_detection, readme_en_offline_opencc_conversion, readme_en_edge_translation, readme_en_engine_fallback, readme_en_batching_retries, readme_en_text_cache_jsonl, readme_en_inplace_rewrite [EXTRACTED 1.00]
- **Chapter-Level Conversion Design and Lessons** — skill_moon_convert_guard, skill_per_chapter_conversion, skill_s2t_plugin, skill_convert_per_text_node, skill_cjk_aware_punctuation [EXTRACTED 1.00]

## Communities (28 total, 10 thin omitted)

### Community 0 - "專案總覽與設計原則"
Cohesion: 0.06
Nodes (47): 章節書導航（chapter_idx 依賴）, 40 Segments / 4000 Chars Batching with Halving Retry, Duplicate Detection (report by default), No DRM-Cracking Code - User Owns Books and Keys, Edge Online Translation Engine, Engine Fallback with 10-Minute Cooldown, In-Place EPUB and Chapter HTML Rewrite, KFX / AZW3 to EPUB Batch Conversion (+39 more)

### Community 1 - "章節書檔案處理"
Cohesion: 0.09
Nodes (27): isChapterDir(), Qimao:chapterSample(), Qimao:currentDir(), Qimao:dirNeedsWork(), Qimao:htmlIsChinese(), Qimao:purgeConvFiles(), Qimao:restoreDir(), Chapter.currentDir() (+19 more)

### Community 3 - "Edge 翻譯引擎"
Cohesion: 0.10
Nodes (23): buildUrl(), eachText(), encodeBatch(), M.batches(), M.decode(), M.escape(), M.isChineseLang(), M.isScriptTarget() (+15 more)

### Community 4 - "自動觸發與外掛初始化"
Cohesion: 0.13
Nodes (26): dbg(), pathKey(), Qimao:autoPrepare(), Qimao:autoPrepareEpub(), Qimao:init(), Qimao:installHooks(), Qimao:runMoonJob(), Qimao:setLang() (+18 more)

### Community 5 - "轉換與清理流程"
Cohesion: 0.18
Nodes (24): getArchiver(), Qimao:cleanDir(), Qimao:cleanEpubFile(), Qimao:convertDirBlocking(), Qimao:convertEpubAsync(), Qimao:convertEpubBlocking(), Qimao:convertEpubFile(), Qimao:scriptCounts() (+16 more)

### Community 6 - "書櫃分類同步腳本"
Cohesion: 0.18
Nodes (20): Any, dump_lua(), find_paths(), lua_quote(), _lua_scalar(), LuaParseError, main(), _next_index() (+12 more)

### Community 7 - "Google 翻譯引擎"
Cohesion: 0.18
Nodes (9): buildUrl(), M.batches(), M.compose(), M.languageCode(), M.parseReply(), M.split(), M.translateListSync(), M.urlEncode() (+1 more)

### Community 8 - "分類同步測試"
Cohesion: 0.12
Nodes (5): TestCategories, TestLuaRoundTrip, TestMatching, TestScan, TestWriteFile

### Community 9 - "引擎分流與 HTML 翻譯"
Cohesion: 0.20
Nodes (10): Qimao:cleanBookNow(), Qimao:translateHtmlSync(), Engine.isDown(), Engine.modules(), Engine.reset(), Engine.translateListSync(), other(), run() (+2 more)

### Community 10 - "翻譯快取與語言記錄"
Cohesion: 0.18
Nodes (13): Qimao:appliedLang(), Qimao:appliedLangFile(), Qimao:listCaches(), Qimao:setAppliedLang(), Qimao:trCacheFile(), Qimao:trPaths(), Cache.appliedLang(), Cache.appliedLangFile() (+5 more)

### Community 11 - "設定與戳記"
Cohesion: 0.43
Nodes (4): C.parseKv(), C.read(), C.setLang(), C.write()

### Community 12 - "選單整合"
Cohesion: 0.40
Nodes (4): Qimao:addToMainMenu(), Qimao:hookPanel(), Menu.build(), Menu.hookPanel()

### Community 13 - "未定義檢查器"
Cohesion: 0.60
Nodes (4): check(), main(), Blank out comments and string literals, preserving line structure., strip_noise()

## Knowledge Gaps
- **12 isolated node(s):** `deploy_plugin.sh script`, `reset_test_books.sh script`, `OpenCC Dictionary (opencc.sqlite3 subset)`, `In-Place EPUB and Chapter HTML Rewrite`, `模式 A：寫入 kindle.koplugin 快取` (+7 more)
  These have ≤1 connection - possible missing edges or undocumented components.
- **10 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `run()` connect `引擎分流與 HTML 翻譯` to `自動觸發與外掛初始化`?**
  _High betweenness centrality (0.006) - this node is a cross-community bridge._
- **Why does `Qimao:autoPrepare()` connect `自動觸發與外掛初始化` to `外掛主流程與入口`, `EPUB 路徑辨識`?**
  _High betweenness centrality (0.006) - this node is a cross-community bridge._
- **Are the 5 inferred relationships involving `Qimao:autoPrepare()` (e.g. with `Jobs.clearDeclined()` and `Jobs.clearStarting()`) actually correct?**
  _`Qimao:autoPrepare()` has 5 INFERRED edges - model-reasoned connections that need verification._
- **Are the 2 inferred relationships involving `KOReader Plugin 翻譯 (Translate)` (e.g. with `KOReader 插件：翻譯` and `plugins/s2t.koplugin (On-Device Chapter Conversion)`) actually correct?**
  _`KOReader Plugin 翻譯 (Translate)` has 2 INFERRED edges - model-reasoned connections that need verification._
- **Are the 2 inferred relationships involving `plugins/s2t.koplugin (On-Device Chapter Conversion)` (e.g. with `KOReader Plugin 翻譯 (Translate)` and `自製簡繁轉換（章節層處理）`) actually correct?**
  _`plugins/s2t.koplugin (On-Device Chapter Conversion)` has 2 INFERRED edges - model-reasoned connections that need verification._
- **Are the 4 inferred relationships involving `Jobs.run()` (e.g. with `Qimao:runMoonJob()` and `Dbg.write()`) actually correct?**
  _`Jobs.run()` has 4 INFERRED edges - model-reasoned connections that need verification._
- **What connects `deploy_plugin.sh script`, `reset_test_books.sh script`, `OpenCC Dictionary (opencc.sqlite3 subset)` to the rest of the system?**
  _12 weakly-connected nodes found - possible documentation gaps or missing edges._