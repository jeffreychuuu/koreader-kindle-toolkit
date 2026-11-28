#!/usr/bin/env python3
"""Run the Kindle helper's converter on macOS.

The bundled dedrm code imports Crypto.Util.py3compat.bchr, which pycryptodome 4.x
removed. Inject a minimal shim before importing the helper.

    python3 mac_convert.py convert --input book.kfx --output out.epub --cache-dir /tmp/kc
"""

import sys
import types

_shim = types.ModuleType("Crypto.Util.py3compat")
_shim.bchr = lambda x: bytes([x])
sys.modules["Crypto.Util.py3compat"] = _shim

import kindle_helper  # noqa: E402

if __name__ == "__main__":
    sys.argv[0] = "kindle_helper.py"
    sys.exit(kindle_helper.main())
