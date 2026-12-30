#!/bin/bash
# sign-feed.sh (2026-12-29; docker-free rework 2026-12-30) — the SDK-dependent
# half of the feed pipeline: pair preconditions + mkndx signing with the SDK
# tree's own apk host binary (same job, same runner, no containers) +
# index.json generation + key-drift check. Output lands at stage/<arch>/
# (gitignored) for the artifact-upload step of the build job. The docker-FREE
# half (gh-pages commit + live verify) is publish-feed.sh, which runs in its
# own job from the uploaded artifact — so a publish/verify failure re-runs
# WITHOUT rebuilding.
# MUST run in the SAME CI job as sdk-build-apks.sh (uses ./sdk).
#
# Feed URL: https://cooldroid.github.io/openwrt-feed/<arch>/packages.adb
# Signing key policy (unchanged since 2026-12-25): ONE canonical keypair
# (keys/ft-fix-public.pem + the FT_FIX_PRIVATE_KEY secret) signs every arch,
# so the single deployed router/ASU trust root covers all arch dirs.
#
# Usage: ARCH=mipsel_24kc ./sign-feed.sh    (run right after ./sdk-build-apks.sh)
set -euo pipefail

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
KEYS_DIR="$BUILD_DIR/keys"
# Persistent under the repo (unlike the old mktemp): the artifact-upload step
# and local runs both need the staged files to survive this script.
STAGE_ROOT=${STAGE_ROOT:-$BUILD_DIR/stage}

# ---- arch (must match the sdk-build-apks.sh run that made the apks) -----------
ARCH=${ARCH:-mipsel_24kc}
case "$ARCH" in
  mipsel_24kc|aarch64_cortex-a53) SDK_ROOT=$BUILD_DIR/sdk ;;
  *) echo "ERROR: unknown ARCH (supported: mipsel_24kc, aarch64_cortex-a53)"; exit 1 ;;
esac
APKS_DIR="$BUILD_DIR/apks/$ARCH"

mkdir -p "$KEYS_DIR"
rm -rf "$STAGE_ROOT/$ARCH"          # local-run hygiene: never mix stale staged files in
mkdir -p "$STAGE_ROOT/$ARCH"

echo "== preconditions: exactly one wpad-openssl AND one hostapd-common in apks/$ARCH/ =="
# MATCHED PAIR since 2026-12-25: apk pins same-source deps exactly
# (wpad-openssl rN depends hostapd-common=...rN), so a wpad-only feed can
# never resolve while distfeed hostapd-common is rN-1 (broke a live owup ASU
# build 2026-12-25). wifi-scripts comes from the distfeed (upstream bumps its
# PKG_RELEASE per content change; pairing with our wpad is verified at build
# time by sdk-build-apks.sh's feed-pairing guard).
# find (not ls|wc): absent globs must not fail the pipeline — pipefail would
# abort the script silently under set -e (live lesson 2026-12-25).
for p in wpad-openssl hostapd-common wifi-scripts; do
  k=$(find "$APKS_DIR" -maxdepth 1 -name "$p-*.apk" | wc -l | tr -d ' ')
  if [ "$p" = "wpad-openssl" ] || [ "$p" = "hostapd-common" ]; then
    [ "$k" = 1 ] || { echo "ERROR: $p has $k apks in apks/$ARCH/ — need exactly one (matched pair; sdk-build-apks.sh prunes superseded releases)"; exit 1; }
  elif [ "$k" != "0" ]; then
    echo "NOTE: retired package $p still in apks/ ($k apk) — re-run sdk-build-apks.sh to clean; it would be published here"
  fi
done
# pair consistency: both apks at the same PKG_RELEASE (-rN before .apk)
WPREL=$(find "$APKS_DIR" -maxdepth 1 -name "wpad-openssl-*.apk" | sed -n "s/.*-r\([0-9]*\)\.apk$/\1/p")
HCREL=$(find "$APKS_DIR" -maxdepth 1 -name "hostapd-common-*.apk" | sed -n "s/.*-r\([0-9]*\)\.apk$/\1/p")
[ "$WPREL" = "$HCREL" ] || { echo "ERROR: pair releases differ (wpad r$WPREL vs hostapd-common r$HCREL) — re-run sdk-build-apks.sh to build a matched pair"; exit 1; }
ls "$APKS_DIR/"*.apk

echo "== sign packages.adb + build index.json (SDK host apk binary, direct) =="
# Docker-free (2026-12-30): the extracted SDK tree carries its own apk host
# binary — mkndx/adbdump are arch-agnostic, so any bootstrapped tree signs
# any arch. The canonical key eliminates per-arch keys.
APK="$SDK_ROOT/staging_dir/host/bin/apk"
[ -x "$APK" ] || { echo "ERROR: SDK apk host binary missing at $APK — run sdk-build-apks.sh first"; exit 1; }
[ -f "$SDK_ROOT/private-key.pem" ] || { echo "ERROR: SDK private-key.pem missing"; exit 1; }
cd "$STAGE_ROOT/$ARCH"
cp "$APKS_DIR/"*.apk .
rm -f packages.adb index.json adbdump.json
"$APK" mkndx --keys-dir "$SDK_ROOT" --sign "$SDK_ROOT/private-key.pem" --output packages.adb *.apk
[ -s packages.adb ] || { echo "ERROR: mkndx produced empty packages.adb"; exit 1; }
"$APK" adbdump --format json packages.adb > adbdump.json
python3 "$BUILD_DIR/scripts/make-index-json.py" -a "$ARCH" -f apk - < adbdump.json > index.json
rm -f adbdump.json
echo "feed package index ($ARCH):"
python3 -c "import json; [print(\"  \", n, v) for n, v in sorted(json.load(open(\"index.json\"))[\"packages\"].items())]"

echo "== verify SDK public key against the canonical keyring =="
# The signing tree public key MUST equal the canonical copy: drift means the
# tree was bootstrapped without the canonical seed and its apks would fail
# trust on routers + ASU (UNTRUSTED — proven live 2026-12-25, aarch64).
cmp -s "$SDK_ROOT/public-key.pem" "$KEYS_DIR/ft-fix-public.pem" \
  || { echo "ERROR: SDK public key DRIFTED from keys/ft-fix-public.pem — re-run sdk-build-apks.sh (its bootstrap seeds the canonical pair)"; exit 1; }
echo "  OK SDK public key == keys/ft-fix-public.pem"

echo
echo "=== DONE: signed feed staged at $STAGE_ROOT/$ARCH ==="
ls -la "$STAGE_ROOT/$ARCH/"
