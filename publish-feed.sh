#!/bin/bash
# publish-feed.sh (docker-free half, restructured 2026-12-29) — commit the
# SIGNED feed dirs to the gh-pages branch and verify the live Pages feed.
# Input: a directory (FEED_SRC, default ./dist) holding one or more <arch>/
# dirs, each with packages.adb + index.json + apks — exactly what sign-feed.sh
# staged and what the build jobs upload as the feed-<arch> artifacts (the
# publish job downloads them merge-multiple into dist/).
#
# NO docker here, deliberately: this runs in its own CI job so a
# publish/verify failure re-runs ONLY this job (~2 min, no rebuild, no SDK).
# The signing half that needs the run's SDK volume is sign-feed.sh, which
# stays in the build job.
#
# Feed URL: https://cooldroid.github.io/openwrt-feed/<arch>/packages.adb
# The gh-pages BRANCH layout mirrors the old CT-106 layout (<arch>/ at branch
# root), so consumers (routers customfeeds.list, CT-106 ASU
# repository_allow_list) change only the URL prefix. A Pages deployment swaps
# as a unit — ALL arch dirs in this publish land in ONE commit/deployment, so
# index and apks stay coherent mid-publish (the rsync streaming window that
# caused the live 2026-12-25 owup UNTRUSTED truncation scare cannot occur);
# only VISIBILITY can lag (Pages CDN max-age ~600s on republishes).
#
# Partial-failure policy (the multi-arch split, 2026-12-29): publish whatever
# arch dirs landed in FEED_SRC. If one build leg failed, its arch simply isn't
# here yet — the others still publish (per-arch feed dirs are independent
# consumers). GitHub re-runs the failed build leg AND this dependent publish
# job together on "Re-run failed jobs" (docs: re-running failed jobs also
# re-runs dependent jobs; successful legs keep their artifacts).
#
# Usage:
#   FEED_SRC=dist  ./publish-feed.sh    (CI publish job; artifacts merged)
#   FEED_SRC=stage ./publish-feed.sh    (local run, after sign-feed.sh)
#   ./publish-feed.sh                   (defaults to ./dist)
set -euo pipefail

BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
GH_PAGES_BRANCH=${GH_PAGES_BRANCH:-gh-pages}
FEED_BASE_URL=${FEED_BASE_URL:-https://cooldroid.github.io/openwrt-feed}
# CI: the publish job downloads feed-<arch> artifacts (merge-multiple: true)
# into dist/. Local fallback runs can point this at stage/ (sign-feed.sh's
# output root).
FEED_SRC=${FEED_SRC:-$BUILD_DIR/dist}
SUPPORTED_ARCHES="mipsel_24kc aarch64_cortex-a53"

echo "== discover arch dirs in $FEED_SRC =="
ARCHES=""
for d in "$FEED_SRC"/*/; do
  [ -d "$d" ] || continue
  a=$(basename "$d")
  ok=0
  for s in $SUPPORTED_ARCHES; do [ "$a" = "$s" ] && ok=1; done
  [ "$ok" = 1 ] || { echo "ERROR: $FEED_SRC/$a is not a supported arch dir (supported: $SUPPORTED_ARCHES)"; exit 1; }
  ARCHES="$ARCHES $a"
done
ARCHES=$(echo $ARCHES | xargs) # trim
[ -n "$ARCHES" ] || { echo "ERROR: no arch dirs in $FEED_SRC — no build artifacts landed (a build job failed before its upload step?)"; exit 1; }
echo "  publishing:$ARCHES"

echo "== per-arch preconditions =="
# MATCHED PAIR since 2026-12-25: apk pins same-source deps exactly
# (wpad-openssl rN depends hostapd-common=...rN). sign-feed.sh asserts this
# on the staging side; this re-asserts on the artifact boundary (artifacts
# are the only thing this job trusts).
# find (not ls|wc): absent globs must not fail the pipeline — pipefail would
# abort the script silently under set -e (live lesson 2026-12-25).
for a in $ARCHES; do
  D="$FEED_SRC/$a"
  for f in packages.adb index.json; do
    [ -s "$D/$f" ] || { echo "ERROR: $a/$f is missing or empty"; exit 1; }
  done
  for p in wpad-openssl hostapd-common; do
    k=$(find "$D" -maxdepth 1 -name "$p-*.apk" | wc -l | tr -d ' ')
    [ "$k" = 1 ] || { echo "ERROR: $p has $k apks in $a/ — need exactly one (matched pair)"; exit 1; }
  done
  WPREL=$(find "$D" -maxdepth 1 -name "wpad-openssl-*.apk" | sed -n "s/.*-r\([0-9]*\)\.apk$/\1/p")
  HCREL=$(find "$D" -maxdepth 1 -name "hostapd-common-*.apk" | sed -n "s/.*-r\([0-9]*\)\.apk$/\1/p")
  [ "$WPREL" = "$HCREL" ] || { echo "ERROR: $a pair releases differ (wpad r$WPREL vs hostapd-common r$HCREL)"; exit 1; }
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["packages"]; sys.exit(0 if "wpad-openssl" in d and "hostapd-common" in d and d.get("wpad-openssl","").split("r")[-1]==d.get("hostapd-common","").split("r")[-1] else 1)' "$D/index.json" \
    || { echo "ERROR: $a index.json does not list a matched FT pair"; exit 1; }
  echo "  $a: matched pair r$WPREL, $(find "$D" -maxdepth 1 -name '*.apk' | wc -l | tr -d ' ') apks, index OK"
done

echo "== publish to the gh-pages branch ($GH_PAGES_BRANCH) =="
# A Pages deployment swaps AS A UNIT: all arch dirs land in ONE commit, so an
# apk fetch can never race a half-written index (the rsync streaming window
# that produced the live 2026-12-25 owup UNTRUSTED truncation cannot occur).
# Other arch dirs on the branch are preserved; only the published <arch>/s
# are replaced.
# The worktree prepare + push re-runs up to 3 times (2026-12-29, with
# per-arch build concurrency): two arch legs finishing close together can
# race the gh-pages push (non-fast-forward rejection). The losing publish
# re-prepares on a fresh FETCH_HEAD and re-pushes — its unit swap then
# includes the winner's arch dir, NEVER a force push.
WT=$(mktemp -d /tmp/ft-ghpages.XXXXXX)
trap 'git worktree remove --force "$WT" 2>/dev/null || rm -rf "$WT"' EXIT
PUSHED=0
for ATTEMPT in 1 2 3; do
  git fetch --depth=1 origin "$GH_PAGES_BRANCH" \
    || { echo "ERROR: origin/$GH_PAGES_BRANCH missing — create the orphan branch first (with .nojekyll)"; exit 1; }
  git worktree remove --force "$WT" 2>/dev/null || rm -rf "$WT"
  git worktree add --detach "$WT" FETCH_HEAD \
    || { echo "ERROR: worktree add for $GH_PAGES_BRANCH failed"; exit 1; }
  for a in $ARCHES; do
    rm -rf "$WT/$a"
    mkdir -p "$WT/$a"
    cp "$FEED_SRC/$a/"*.apk "$WT/$a/"
    cp "$FEED_SRC/$a/packages.adb" "$FEED_SRC/$a/index.json" "$WT/$a/"
  done
  [ -f "$WT/.nojekyll" ] || touch "$WT/.nojekyll"
  MSG="feed:$(for a in $ARCHES; do printf ' %s=%s' "$a" "$(python3 -c "import json; print(json.load(open('$WT/$a/index.json'))['packages'].get('wpad-openssl','?'))")"; done)"
  git -C "$WT" add -A
  git -C "$WT" -c user.name="${GIT_AUTHOR_NAME:-openwrt-feed-ci}" \
    -c user.email="${GIT_AUTHOR_EMAIL:-ci@users.noreply.github.com}" \
    commit -m "$MSG" \
    || echo "NOTE: nothing changed on the branch (identical feed content)"
  if git -C "$WT" push origin "HEAD:$GH_PAGES_BRANCH"; then
    PUSHED=1
    break
  fi
  echo "push attempt $ATTEMPT/3 rejected (concurrent publish won?) — re-preparing on a fresh $GH_PAGES_BRANCH head"
done
[ "$PUSHED" = 1 ] || { echo "ERROR: push to $GH_PAGES_BRANCH failed after 3 attempts"; exit 1; }

echo "== verify the live feed over HTTPS (Pages deploy can lag ~1 min; CDN ~10 min on republish) =="
# NOTE: on a republish with identical or version-bumped content the CDN may
# serve the PREVIOUS index for up to ~10 min — the presence check below can
# pass against the old index on version bumps. That is accepted (visibility
# lag only; the delegated feed content is never incoherent).
FAIL=0
for a in $ARCHES; do
  VERIFY_URL="$FEED_BASE_URL/$a/index.json"
  FETCHED_INDEX=""
  for i in $(seq 1 30); do
    if FETCHED_INDEX=$(curl -sf "$VERIFY_URL"); then break; fi
    echo "  [$a] not live yet (attempt $i/30) — waiting 10s"
    sleep 10
  done
  if [ -z "$FETCHED_INDEX" ]; then
    echo "ERROR: feed never became live at $VERIFY_URL"
    FAIL=1
    continue
  fi
  printf '%s\n' "$FETCHED_INDEX" | python3 -c '
import json, sys
d = json.load(sys.stdin)["packages"]
want = d.get("wpad-openssl")
print(("  OK      " if want else "  MISSING ") + "[" + sys.argv[1] + "] wpad-openssl -> " + (want or "?"))
raise SystemExit(0 if want else 1)
' "$a" || FAIL=1
  curl -sf -o /dev/null -w "  [$a] packages.adb reachable: HTTP %{http_code}, %{size_download} bytes\n" "$FEED_BASE_URL/$a/packages.adb" || FAIL=1
done

echo
if [ "$FAIL" != 0 ]; then
  echo "=== PUBLISH INCOMPLETE — see the ERROR lines above (re-run THIS job: gh run rerun <run> --job <job-id>) ==="
  exit 1
fi
echo "=== DONE: feed live at $FEED_BASE_URL/<arch>/packages.adb for:$ARCHES ==="
