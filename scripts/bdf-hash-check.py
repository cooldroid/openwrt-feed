#!/usr/bin/env python3
"""bdf-hash-check.py — verify a modded JIDU6811 BDF actually shipped inside a
built ipq-wifi apk (called from sdk-build-apks.sh's docker block).

apk-tools v3 packages are ADB containers (ADBd magic), not tarballs — inspect
via `apk adbdump --format json` output instead. The dump's paths[] nest as
dir-entries with files[] whose entries carry a sha256 content hash. This
script checks that the board-2.bin installed for the given target subdir
matches the expected hash (sha256 of our modded BDF input, byte-identical via
INSTALL_DATA).

Usage: bdf-hash-check.py <adbdump-json> <subdir e.g. IPQ9574/hw1.0> <sha256>
Prints:
  Y            board-2.bin found and hash matches
  N:<hash>     board-2.bin found but hash differs (STOCK board shipped)
  noentry      no board-2.bin under ath11k/<subdir> in the package
  E:undumpable adbdump output is not parseable JSON
"""
import json
import sys


def main() -> int:
    if len(sys.argv) != 4:
        print("E:usage")
        return 0
    dump, sub, want = sys.argv[1], sys.argv[2], sys.argv[3]
    try:
        with open(dump) as f:
            d = json.load(f)
    except Exception:
        print("E:undumpable")
        return 0
    for p in d.get("paths", []):
        # sub arrives as e.g. "IPQ9574/hw1.0" (suffix-to-dir mapping) — do NOT
        # append /hw1.0 again; match the dir entry directly
        if p.get("name", "").endswith("/ath11k/" + sub):
            for fle in p.get("files", []):
                if fle.get("name") == "board-2.bin":
                    h = str(fle.get("hash"))
                    print("Y" if h == want else "N:" + h)
                    return 0
    print("noentry")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
