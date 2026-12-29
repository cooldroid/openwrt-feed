#!/usr/bin/env python3
"""Feed-pairing guard for the wpad-only FT build (2026-12-25).

Replaces the retired wifi-scripts companion (see memory:
wifi-scripts-companion-requirement). wpad-openssl's hostapd.uc +
wpa_supplicant.uc import named symbols from the "common" ucode module
(/usr/share/hostapd/common.uc) — shipped by wifi-scripts, which now comes
from the DISTFEED, not from a local companion. Upstream bumps wifi-scripts
PKG_RELEASE per content change (r7->r12 in 3 days, verified 2026-12-25),
so feed versions are trustworthy again.

The residual risk this guard closes: our wpad is built from LIVE main
(the FT quilt patch must track the current hostapd series), while the
distfeed's wifi-scripts lags main by ~1 CI bump. If main's hostapd.uc
gained an import the feed's common.uc does not export yet, flashing would
reproduce the 2026-12-09 dead-radio boot ("module common.uc does not
export ...").

Check: for the last GUARD_DEPTH wifi-scripts release-bump commits on
openwrt/main (the distfeed's realistic version window), verify common.uc
at that commit declares `function <name>(` for EVERY symbol our overlay's
hostapd.uc/wpa_supplicant.uc import from "common". Fails CLOSED.

If it fails: wait for the distfeed to catch up (~a day) and re-run, or
resurrect the companion (sdk-build-apks.sh.trio-20261225 backup).

Usage: feed-pairing-guard.py <openwrt-main-tarball>
"""
import json
import os
import re
import sys
import tarfile
import urllib.request

# CI (2026-12-29, cooldroid/openwrt-feed): unauthenticated api.github.com from
# GitHub-hosted runners 403s with rate-limit-exceeded (shared/NATed runner IPs
# burn the 60/hr anon budget). GITHUB_API_TOKEN or GITHUB_TOKEN (the workflow
# passes the job token) authenticates the ONE api.github.com call; the
# raw.githubusercontent.com fetches are left plain (different, generous
# budget, worked fine on runners). Empty env = unauthenticated (Mac behavior).
TOKEN = (os.environ.get("GITHUB_API_TOKEN")
         or os.environ.get("GITHUB_TOKEN")
         or "").strip()

# Last N release-bump commits = plausible distfeed versions at build/flash
# time (observed lag 2026-12-25: main r12, feed r11 — one bump; 3 = margin).
GUARD_DEPTH = 3

MAKEFILE = "package/network/config/wifi-scripts/Makefile"
COMMON_UC = "package/network/config/wifi-scripts/files/usr/share/hostap/common.uc"
HOSTAPD_UC = "package/network/services/hostapd/files/hostapd.uc"
WPA_SUPPLICANT_UC = "package/network/services/hostapd/files/wpa_supplicant.uc"


def fetch(url):
    req = urllib.request.Request(url)
    if TOKEN and url.startswith("https://api.github.com/"):
        req.add_header("Authorization", "Bearer " + TOKEN)
        req.add_header("Accept", "application/vnd.github+json")
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


def common_imports(text):
    """Symbols imported from the "common" module by a .uc file."""
    m = re.search(r'import\s*\{([^}]+)\}\s*from\s*"common"\s*;', text, re.S)
    if not m:
        return set()
    return {s.strip() for s in m.group(1).replace("\n", " ").split(",") if s.strip()}


def main():
    tgz = sys.argv[1] if len(sys.argv) > 1 else ""
    if not tgz:
        sys.exit(__doc__)

    needed = set()
    with tarfile.open(tgz, "r:gz") as t:
        # members are "<repo>-<sha>/"-prefixed; normalize to package/... paths
        members = {m.name.split("/", 1)[1]: m for m in t.getmembers() if "/" in m.name}
        for path in (HOSTAPD_UC, WPA_SUPPLICANT_UC):
            m = members.get(path)
            if m is None:
                sys.exit("ERROR: %s not found in main tarball — upstream layout changed? "
                         "Update scripts/feed-pairing-guard.py" % path)
            needed |= common_imports(t.extractfile(m).read().decode())
    if not needed:
        sys.exit('ERROR: no \'from "common"\' imports parsed from hostapd .uc files — '
                 "upstream import syntax changed? Update scripts/feed-pairing-guard.py")
    print("  wpad .uc files import %d symbols from wifi-scripts' common.uc" % len(needed))

    commits = json.loads(fetch(
        "https://api.github.com/repos/openwrt/openwrt/commits?path="
        + MAKEFILE + "&per_page=%d" % GUARD_DEPTH))

    failed = False
    for c in commits:
        sha = c["sha"]
        mk = fetch("https://raw.githubusercontent.com/openwrt/openwrt/%s/%s"
                   % (sha, MAKEFILE)).decode()
        rel_m = re.search(r"^PKG_RELEASE:=(\d+)$", mk, re.M)
        rel = rel_m.group(1) if rel_m else "?"
        cc = fetch("https://raw.githubusercontent.com/openwrt/openwrt/%s/%s"
                   % (sha, COMMON_UC)).decode()
        # ucode module exports are declared as functions in common.uc
        missing = {s for s in needed
                   if not re.search(r"function\s+" + re.escape(s) + r"\s*\(", cc)}
        if missing:
            failed = True
            print("  [FAIL] wifi-scripts r%s (bump commit %s): missing: %s"
                  % (rel, sha[:9], ", ".join(sorted(missing))))
        else:
            print("  [OK]   wifi-scripts r%s (bump commit %s): all exports present"
                  % (rel, sha[:9]))

    if failed:
        sys.exit("\nERROR: distfeed wifi-scripts window cannot satisfy wpad's ucode "
                 "imports — building/flashing now risks the 2026-12-09 dead-radio boot. "
                 "Wait for the distfeed to catch up (~a day) and re-run, or resurrect "
                 "the companion (sdk-build-apks.sh.trio-20261225 backup).")
    print("  feed-pairing guard PASSED")


if __name__ == "__main__":
    main()
