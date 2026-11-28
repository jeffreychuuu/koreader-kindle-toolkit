#!/usr/bin/env python3
"""Tests for scripts/collections_sync.py (stdlib unittest)."""

import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "scripts"))

import collections_sync as cs  # noqa: E402

SAMPLE = '''-- /mnt/us/koreader/settings/collection.lua
return {
    ["favorites"] = {
        ["settings"] = {
            ["order"] = 1,
        },
    },
    ["科幻"] = {
        ["settings"] = {
            ["order"] = 2,
            ["collate"] = "title",
            ["folders"] = {
                ["/mnt/us/documents/scifi"] = {
                    ["subfolders"] = true,
                },
            },
            ["filter"] = {
                ["add"] = {
                    ["filetype"] = "epub,pdf",
                },
            },
        },
        [1] = {
            ["file"] = "/mnt/us/documents/三體.epub",
            ["order"] = 1,
        },
    },
}
'''


class TestLuaRoundTrip(unittest.TestCase):
    def test_parse_shape(self):
        data = cs.parse_lua(SAMPLE)
        self.assertIn("favorites", data)
        self.assertEqual(data["科幻"]["settings"]["order"], 2)
        self.assertEqual(data["科幻"][1]["file"], "/mnt/us/documents/三體.epub")
        self.assertIs(data["科幻"]["settings"]["folders"]["/mnt/us/documents/scifi"]["subfolders"], True)
        self.assertEqual(data["科幻"]["settings"]["filter"]["add"]["filetype"], "epub,pdf")

    def test_round_trip_is_lossless(self):
        data = cs.parse_lua(SAMPLE)
        again = cs.parse_lua(cs.dump_lua(data))
        self.assertEqual(data, again)

    def test_dump_matches_koreader_shape(self):
        out = cs.dump_lua({"a": {"b": 1}})
        self.assertEqual(out, '{\n    ["a"] = {\n        ["b"] = 1,\n    },\n}')

    def test_strings_are_quoted_like_lua_q(self):
        self.assertEqual(cs.lua_quote('a"b'), '"a\\"b"')
        self.assertEqual(cs.lua_quote("a\\b"), '"a\\\\b"')
        self.assertEqual(cs.lua_quote("a\nb"), '"a\\nb"')
        self.assertEqual(cs.lua_quote("\x01"), '"\\001"')
        self.assertEqual(cs.parse_lua(cs.dump_lua({"k": "\x01\n\"\\"})), {"k": "\x01\n\"\\"})


class TestMatching(unittest.TestCase):
    def test_normalize_strips_noise(self):
        self.assertEqual(
            cs.normalize("告別玻璃心的十三件事 (Traditional Chinese Translated)"),
            cs.normalize("告別玻璃心的十三件事"),
        )
        self.assertEqual(cs.normalize("正義_ 一場思辨之旅"), cs.normalize("正義：一場思辨之旅"))

    def test_exact_and_substring_score_high(self):
        self.assertEqual(cs.score("君主論", "君主論"), 1.0)
        self.assertGreater(cs.score("沉思錄：世界名人", "沉思錄：世界名人、國家級領導人"), 0.9)

    def test_unrelated_score_low(self):
        self.assertLess(cs.score("量子引力", "漫步華爾街"), 0.5)


class TestCategories(unittest.TestCase):
    def test_parse_categories(self):
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False,
                                         encoding="utf-8") as fh:
            fh.write("# comment\n## 科幻\n三體\n沙丘\n\n## 歷史\n萬曆十五年\n")
            path = fh.name
        try:
            cats = cs.parse_categories(path)
        finally:
            os.unlink(path)
        self.assertEqual(cats, [("科幻", ["三體", "沙丘"]), ("歷史", ["萬曆十五年"])])


class TestWriteFile(unittest.TestCase):
    def test_writes_koreader_header_and_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "collection.lua")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("-- old\nreturn {\n}\n")
            cs.write_collection_file(path, {"a": {"settings": {"order": 1}}})
            with open(path, encoding="utf-8") as fh:
                body = fh.read()
            self.assertTrue(body.startswith("-- " + path + "\nreturn {"))
            self.assertTrue(body.endswith("}\n"))
            self.assertTrue(os.path.exists(path + ".bak"))
            self.assertEqual(cs.parse_lua(body), {"a": {"settings": {"order": 1}}})

    def test_missing_file_reads_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(cs.read_collection_file(os.path.join(tmp, "nope.lua")), {})


class TestScan(unittest.TestCase):
    def test_scan_skips_sdr_and_dicts(self):
        with tempfile.TemporaryDirectory() as tmp:
            for rel in ("a.epub", "b.sdr/x.epub", "Dictionary.azw", "c.txt", "d.jpg"):
                full = os.path.join(tmp, rel)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                open(full, "w").close()
            self.assertEqual(cs.scan_books(tmp), ["a.epub", "c.txt"])


if __name__ == "__main__":
    unittest.main()
