#!/bin/bash
# sign-feed.sh (2026-12-29, cooldroid/openwrt-feed) — the volume-DEPENDENT half
# of the feed pipeline: pair preconditions + mkndx signing on THIS run's
# bootstrapped SDK volume + index.json generation + key-drift check. Output
# lands at stage/<arch>/ (gitignored) for the artifact-upload step of the
# build job. The docker-FREE half (gh-pages commit + live verify) is
# publish-feed.sh, which runs in its own job from the uploaded artifact —
# so a publish-side failure re-runs WITHOUT rebuilding.
# MUST run in the SAME CI job (same runner, same SDK volume) as
# sdk-build-apks.sh.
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
# CI: each job signs on ITS OWN bootstrapped volume (the Mac used the resident
# mt7621 volume for every arch — runners only have the build run volume; any
# volume works: the x86_64 apk host binary signs any-arch packages, mkndx is
# arch-agnostic, and the canonical key eliminates per-arch keys).
ARCH=${ARCH:-mipsel_24kc}
case "$ARCH" in
  mipsel_24kc)        SDK_VOLUME=openwrt-mt7621-sdk;  SDK_IMAGE=openwrt/sdk:ramips-mt7621-SNAPSHOT ;;
  aarch64_cortex-a53) SDK_VOLUME=openwrt-ipq95xx-sdk; SDK_IMAGE=openwrt/sdk:qualcommbe-ipq95xx-SNAPSHOT ;;
  *) echo "ERROR: unknown ARCH=$ARCH (supported: mipsel_24kc, aarch64_cortex-a53)"; exit 1 ;;
esac
APKS_DIR="$BUILD_DIR/apks/$ARCH"

mkdir -p "$KEYS_DIR"
rm -rf "$STAGE_ROOT/$ARCH"          # local-run hygiene: never mix stale staged files in
mkdir -p "$STAGE_ROOT/$ARCH"
# CI (2026-12-29): the GitHub runner user is uid 1001 while the signing
# container runs as buildbot uid 1000 — bind mounts apply REAL Linux perms
# (the Mac Docker VM relaxed them invisibly for months). buildbot must
# traverse the stage tree and WRITE packages.adb/index.json into the arch dir.
chmod 755 "$STAGE_ROOT"; chmod 777 "$STAGE_ROOT/$ARCH"
STAGE="$STAGE_ROOT"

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

echo "== sign packages.adb + build index.json (SDK volume, docker) =="
# ARCH is passed as an ENV VAR into the container because the single-quoted
# bash body below only sees container-side expansion, never the host shell
docker run --rm \
  -e ARCH=$ARCH \
  -v "$SDK_VOLUME":/builder -v "$APKS_DIR":/out:ro \
  -v "$STAGE":/stage -v "$BUILD_DIR/scripts":/mijs:ro \
  "$SDK_IMAGE" bash -ec '
set -o pipefail
APK=/builder/staging_dir/host/bin/apk
[ -x "$APK" ] || { echo "ERROR: SDK apk host binary missing (refresh SDK volume via sdk-build-apks.sh step 0)"; exit 1; }
[ -f /builder/private-key.pem ] || { echo "ERROR: SDK private-key.pem missing"; exit 1; }
cd /stage/$ARCH
cp /out/*.apk .
rm -f packages.adb index.json adbdump.json
"$APK" mkndx --keys-dir /builder --sign /builder/private-key.pem --output packages.adb *.apk
[ -s packages.adb ] || { echo "ERROR: mkndx produced empty packages.adb"; exit 1; }
"$APK" adbdump --format json packages.adb > adbdump.json
python3 /mijs/make-index-json.py -a $ARCH -f apk - < adbdump.json > index.json
rm -f adbdump.json
echo "feed package index ($ARCH):"
python3 -c "import json; [print(\"  \", n, v) for n, v in sorted(json.load(open(\"index.json\"))[\"packages\"].items())]"
'

echo "== verify SDK public key against the canonical keyring =="
# The signing volume public key MUST equal the canonical copy: drift means
# the volume was bootstrapped without the canonical seed and its apks would
# fail trust on routers + ASU (UNTRUSTED — proven live 2026-12-25, aarch64).
VOL_PUB_TMP=$(mktemp "${TMPDIR:-/tmp}/ft-pub.XXXXXX")
docker run --rm --entrypoint cat -v "$SDK_VOLUME":/builder:ro "$SDK_IMAGE" /builder/public-key.pem > "$VOL_PUB_TMP"
cmp -s "$VOL_PUB_TMP" "$KEYS_DIR/ft-fix-public.pem" \
  || { echo "ERROR: SDK volume public key DRIFTED from keys/ft-fix-public.pem — re-run sdk-build-apks.sh (its seed step fixes the volume)"; rm -f "$VOL_PUB_TMP"; exit 1; }
rm -f "$VOL_PUB_TMP"
echo "  OK volume public key == keys/ft-fix-public.pem"

echo
echo "=== DONE: signed feed staged at $STAGE_ROOT/$ARCH ==="
ls -la "$STAGE_ROOT/$ARCH/"
