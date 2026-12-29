#!/bin/bash
# publish-feed.sh (CI port 2026-12-29, cooldroid/openwrt-feed) — sign + publish
# the FT-fix apk pair (wpad-openssl + hostapd-common, matched PKG_RELEASE;
# aarch64 runs also ship the JIDU kmod/ipq-wifi set) to the GitHub Pages apk
# feed, served per-arch at:
#   https://cooldroid.github.io/openwrt-feed/<arch>/packages.adb
# The gh-pages BRANCH layout mirrors the old CT-106 layout (<arch>/ at branch
# root), so consumers (routers customfeeds.list, CT-106 ASU repository_allow_list)
# change only the URL prefix. A Pages deployment swaps as a unit — index and
# apks stay coherent mid-publish (the rsync streaming window that caused the
# live 2026-12-25 owup UNTRUSTED truncation scare cannot occur); only VISIBILITY
# can lag (Pages CDN max-age ~600s on republishes).
# MUST run in the SAME CI job (same runner) as sdk-build-apks.sh — the signing
# step uses this run bootstrapped SDK volume.
#
# MATCHED PAIR since 2026-12-25 (revised from wpad-only the same day):
# hostapd-common MUST ship with wpad — apk pins same-source deps exactly
# (wpad-openssl r6 depends hostapd-common=...r6), so a wpad-only feed can
# never resolve while distfeed hostapd-common is rN-1 (broke a live owup
# ASU build 2026-12-25). wifi-scripts comes from the distfeed (upstream
# bumps its PKG_RELEASE per content change; pairing with our wpad is
# verified at build time by sdk-build-apks.sh's feed-pairing guard — a
# published local copy would outrank distfeed versions forever). Any
# wifi-scripts leftovers in apks/ are tolerated here with a NOTE but
# should not exist after a clean sdk-build-apks.sh run.
#
# What it does:
#   1. Verifies apks/ holds EXACTLY ONE FT-fix wpad-openssl apk (the pruned
#      output of sdk-build-apks.sh; retired trio leftovers are tolerated but
#      flagged).
#   2. Signs packages.adb with the SDK volume's private-key.pem (runs inside
#      docker; the private key never leaves the Mac) and generates the
#      owut-compatible index.json (version-2 format: name -> version string).
#   3. Saves the SDK public key to keys/ft-fix-public.pem — this is what
#      routers need in /etc/apk/keys/ (re-deploy it if the openwrt/sdk image
#      ever rotates its keys upstream).
#   4. commits apks + packages.adb + index.json to the gh-pages branch under
#      <arch>/ (other arch dirs preserved) and pushes.
#   5. Verifies the live Pages feed answers with the expected packages.
#
# Consumers: owut on the routers (via /etc/apk/repositories.d/customfeeds.list)
# and the CT-106 ASU (asu.toml repository_allow_list entry) pick it up
# automatically — no server-side config per publish.
#
# Usage: ./publish-feed.sh                            (run after ./sdk-build-apks.sh)
#        ARCH=aarch64_cortex-a53 ./publish-feed.sh    (SAME ARCH as the build)
set -euo pipefail

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
KEYS_DIR="$BUILD_DIR/keys"
GH_PAGES_BRANCH=${GH_PAGES_BRANCH:-gh-pages}
FEED_BASE_URL=${FEED_BASE_URL:-https://cooldroid.github.io/openwrt-feed}

# ---- arch (must match the sdk-build-apks.sh run that made the apks) -----------
# SIGNING KEY POLICY (unchanged): the feed runs on ONE canonical keypair so the
# single deployed public key (routers /etc/apk/keys/ft-fix.pem + the ASU
# request repository key) covers every arch dir — deploying a second per-arch
# key adds trust churn for no benefit. The x86_64 apk host binary signs
# any-arch packages; mkndx is arch-agnostic. CI (2026-12-29): each job signs on
# ITS OWN bootstrapped volume (the Mac used the resident mt7621 volume for
# every arch — runners only have the build run volume; equally valid).
# FT apks live in PER-ARCH dirs: apks/<arch>/ (restructured 2026-12-25).
ARCH=${ARCH:-mipsel_24kc}
case "$ARCH" in
  mipsel_24kc)        SDK_VOLUME=openwrt-mt7621-sdk;  SDK_IMAGE=openwrt/sdk:ramips-mt7621-SNAPSHOT ;;
  aarch64_cortex-a53) SDK_VOLUME=openwrt-ipq95xx-sdk; SDK_IMAGE=openwrt/sdk:qualcommbe-ipq95xx-SNAPSHOT ;;
  *) echo "ERROR: unknown ARCH=$ARCH (supported: mipsel_24kc, aarch64_cortex-a53)"; exit 1 ;;
esac
APKS_DIR="$BUILD_DIR/apks/$ARCH"

mkdir -p "$KEYS_DIR"
STAGE="$(mktemp -d /tmp/ft-feed.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/$ARCH"
# CI (2026-12-29): mktemp -d is 700 <runner-uid 1001>; the signing container
# (buildbot, uid 1000) must traverse /stage and WRITE packages.adb/index.json
# into /stage/$ARCH — real Linux perms on runner bind mounts (the Mac Docker
# VM relaxed these invisibly). chmod a+rX on the tree + wx on the arch dir.
chmod 755 "$STAGE"; chmod 777 "$STAGE/$ARCH"

echo "== preconditions: exactly one wpad-openssl AND one hostapd-common in apks/$ARCH/ =="
# find (not ls|wc): absent globs must not fail the pipeline — pipefail would
# abort the script silently under set -e (live lesson 2026-12-25), and $(( ))
# is arithmetic context, not command substitution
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

echo "== verify SDK public key against the canonical Mac keyring =="
# The canonical feed keypair lives in keys/ft-fix-{private,public}.pem; EVERY
# SDK volume is seeded/unified with it by sdk-build-apks.sh (per-volume
# bootstraps generate their OWN keypairs otherwise — proven live 2026-12-25,
# aarch64 apks failed mkndx verify with UNTRUSTED). The signing volume public
# key MUST equal the canonical copy: drift means the volume was bootstrapped
# without unification and its apks would fail trust on routers + ASU.
VOL_PUB_TMP=$(mktemp "${TMPDIR:-/tmp}/ft-pub.XXXXXX")
docker run --rm -v "$SDK_VOLUME":/builder:ro alpine cat /builder/public-key.pem > "$VOL_PUB_TMP"
cmp -s "$VOL_PUB_TMP" "$KEYS_DIR/ft-fix-public.pem" \
  || { echo "ERROR: SDK volume public key DRIFTED from keys/ft-fix-public.pem — re-run sdk-build-apks.sh (its key-unification step fixes the volume)"; rm -f "$VOL_PUB_TMP"; exit 1; }
rm -f "$VOL_PUB_TMP"
echo "  OK volume public key == keys/ft-fix-public.pem"
head -1 "$KEYS_DIR/ft-fix-public.pem"

echo "== publish to the gh-pages branch ($GH_PAGES_BRANCH) =="
# A Pages deployment swaps AS A UNIT: index and apks land together, so an
# apk fetch can never race a half-written index (the rsync streaming window
# that produced the live 2026-12-25 owup UNTRUSTED truncation cannot occur).
# Other arch dirs on the branch are preserved; only <arch>/ is replaced.
WT=$(mktemp -d /tmp/ft-ghpages.XXXXXX)
git fetch --depth=1 origin "$GH_PAGES_BRANCH" \
  || { echo "ERROR: origin/$GH_PAGES_BRANCH missing — create the orphan branch first (with .nojekyll)"; exit 1; }
git worktree add --detach "$WT" FETCH_HEAD \
  || { echo "ERROR: worktree add for $GH_PAGES_BRANCH failed"; exit 1; }
rm -rf "$WT/$ARCH"
mkdir -p "$WT/$ARCH"
cp "$STAGE/$ARCH/"*.apk "$WT/$ARCH/"
cp "$STAGE/$ARCH/packages.adb" "$STAGE/$ARCH/index.json" "$WT/$ARCH/"
[ -f "$WT/.nojekyll" ] || touch "$WT/.nojekyll"
WPADVER=$(python3 -c "import json; print(json.load(open('$WT/$ARCH/index.json'))['packages'].get('wpad-openssl','?'))")
git -C "$WT" add -A
git -C "$WT" -c user.name="${GIT_AUTHOR_NAME:-openwrt-feed-ci}" \
  -c user.email="${GIT_AUTHOR_EMAIL:-ci@users.noreply.github.com}" \
  commit -m "feed: $ARCH wpad-openssl $WPADVER" \
  || echo "NOTE: nothing changed on the branch (identical feed content)"
git -C "$WT" push origin "HEAD:$GH_PAGES_BRANCH" \
  || { echo "ERROR: push to $GH_PAGES_BRANCH failed"; git worktree remove --force "$WT"; exit 1; }
git worktree remove --force "$WT"

echo "== verify the live feed over HTTPS (Pages deploy can lag ~1 min; CDN ~10 min on republish) =="
VERIFY_URL="$FEED_BASE_URL/$ARCH/index.json"
FETCHED_INDEX=""
for i in $(seq 1 30); do
  if FETCHED_INDEX=$(curl -sf "$VERIFY_URL"); then break; fi
  echo "  not live yet (attempt $i/30) — waiting 10s"
  sleep 10
done
[ -n "$FETCHED_INDEX" ] || { echo "ERROR: feed never became live at $VERIFY_URL"; exit 1; }
printf '%s\n' "$FETCHED_INDEX" | python3 -c '
import json, sys
d = json.load(sys.stdin)["packages"]
want = d.get("wpad-openssl")
print(("  OK      " if want else "  MISSING ") + "wpad-openssl -> " + (want or "?"))
raise SystemExit(0 if want else 1)
'
curl -sf -o /dev/null -w "  packages.adb reachable: HTTP %{http_code}, %{size_download} bytes\n" "$FEED_BASE_URL/$ARCH/packages.adb"

echo
echo "=== DONE: feed live at $FEED_BASE_URL/$ARCH/packages.adb ==="
