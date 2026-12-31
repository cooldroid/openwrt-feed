#!/bin/bash
# Rebuild the FT-fix wpad-openssl apk (openwrt PR #26652, patch file
# 9999-ft-defer-PTK-installation-for-unassociated-AP-clients.patch) against
# the CURRENT upstream hostapd feed tree, with PKG_RELEASE auto-set to ONE
# past upstream's so apk always treats our build as newer and the FT fix is
# never shadowed by an upstream release bump (gotcha from 2026-11: upstream
# bumped to r7 for an unrelated ucode fix and shadowed an identical-version
# local build).
#
# FEED MODEL since 2026-12-25, revised same day: MATCHED PAIR of
# wpad-openssl + hostapd-common at one PKG_RELEASE (never wpad alone —
# apk pins same-source deps exactly, so a wpad-only feed can NEVER resolve
# when distfeed hostapd-common differs; proven live 2026-12-25: the ASU
# ImageBuilder died on "breaks: wpad-openssl-r6[hostapd-common=...r6]").
# wifi-scripts is NOT published (distfeed bumps it per content change) —
# see the Step 0.5 notes below for the rationale and the feed-pairing guard.
#
# Outputs to ./apks/<arch>/ in this repo and prunes superseded releases
# there, so publish can never pick up a stale one.
#
# DOCKER-FREE REWORK (2026-12-30, user decision): this script is now
# DEDICATED to GitHub Actions Linux runners and builds the way a Linux box
# would — no openwrt/sdk bootstrapper image, no docker volumes, no
# containers. The SDK tarball is fetched directly from the OpenWrt CDN
# (downloads.cdn.openwrt.org) into ./sdk/ (<arch> at a time), and
# every build step runs as plain bash on the runner. The SDK ships its own
# prebuilt host tools + cross toolchain (staging_dir/), so a stock
# ubuntu-latest runner plus ccache is the whole requirement. This retires
# the entire docker-trap zoo: uid 1000/1001 bind-mount perms, gosu/entrypoint
# bypass, container spins. The Mac legacy pipeline lives on in
# router-upgrade/scripts/ — do NOT run this copy on macOS (SDK host tools
# are Linux ELF binaries).
#
# Usage (GitHub Actions build job, or any Linux box with curl/git/zstd):
#   ARCH=mipsel_24kc ./sdk-build-apks.sh                   # auto: release = upstream PKG_RELEASE + 1
#   ARCH=aarch64_cortex-a53 NEW_RELEASE=r9 ./sdk-build-apks.sh
#
# SDK TREE CACHE (2026-12-30, user decision): ./sdk/ is cached by the
# workflow via actions/cache under the key sdkvol-<arch>-<version_code> —
# THE KEY FORMAT IS FROZEN (user instruction 2026-12-30: do not change the
# cache key). What changed is only the PAYLOAD under it (the extracted tree
# instead of the old docker-volume tgz). Because Actions caches are
# immutable, the workflow PURGES (gh cache delete) any key that restores
# an invalid tree (e.g. an old-format entry) before re-saving — a poisoned
# key can never survive one run. The .sdk_snapshot stamp written at
# bootstrap is validated against the live upstream version_code on every
# restore: a changed SDK tarball = automatic fresh bootstrap + new key.
#
# CCACHE (2026-12-30, user decision): target compiles route through ccache
# (CONFIG_CCACHE=y; apt ccache symlinked into the SDK host tools). The
# mandatory per-run `make package/hostapd/clean` forces a recompile, but
# with ccache that rebuild is served from the object cache — an unchanged
# FT patch + same toolchain = near-instant rebuilds. CCACHE_DIR lives
# OUTSIDE ./sdk/ (./.ccache/) on purpose: it is cached under its own key
# (ccache-<arch>-..., re-saved EVERY run — content-addressed and
# self-validating, so prefix-restore fallback is safe there, unlike the
# SDK tree where any staleness must fail closed).
#
# The FT patch + the build block are arch-independent — only the SDK
# download target differs per arch. Sign with sign-feed.sh (same ARCH env,
# same job), publish with publish-feed.sh.
#
# JIDU EXTENSION (aarch64 only, 2026-12-28): the aarch64 run ALSO overlays
# the JIDU6811 Wi-Fi improvements from SahilB69/jidu6j11-openwrt as apks
# (inputs live in jidu/ next to this script):
#   - ath11k stability patches 957-959 (private RxDMA page-frag caches, lazy
#     monitor buffers, DP-ring scaling) into package/kernel/mac80211/patches/
#     ath11k/  -> kmod-mac80211/cfg80211/ath11k/ath11k-ahb/ath11k-pci family
#     at PKG_RELEASE+1. Built from the SDK-PINNED mac80211 tree, deliberately
#     NOT the live-main overlay: kmods must bind the SDK kernel EXACTLY, and
#     the Step-0 fresh-SDK bootstrap is what keeps SDK == current snapshot.
#     Upstream patches/ath11k currently ends at 956; the stage aborts on slot
#     collision (renumber if upstream grows into 957+, hostapd-9999 lesson).
#   - modded 6811 BDFs staged as package-local src/ into package/firmware/
#     ipq-wifi (upstream board data now comes from the qca-wireless.git
#     PKG_SOURCE — the package git dir is Makefile-only; Build/Prepare/Default
#     copies ./src/. over the unpacked source, overriding the stock 6811
#     boards) -> ipq-wifi-jiorouter_ax6000-jidu6811 at PKG_RELEASE+1,
#     apk-internal board-2.bin md5-checked against our inputs.
#   - 960 (DFS-strip) / 961 (2.4G rule widening) are LOCAL-TEST-ONLY by their
#     own author and live in jidu/patches-ath11k-optional/ — opt in by moving
#     them into patches-ath11k/. Not applied by default.
# Version anchoring (fail closed): every aarch64 run fetches the CURRENT
# upstream snapshot indexes (target kmods + target packages feeds) and
# requires our build to reproduce the distfeed version bases EXACTLY (kernel
# string for kmods; date~hash for ipq-wifi) — a mismatch means the SDK sits
# on a different snapshot than live upstream, and a mismatched kmod in the
# feed would silently fall back to distfeed ones in the IB. The full 5-kmod
# family ships as one matched set (same source tree, one release).
set -e

# CI port (2026-12-29, docker-free rework 2026-12-30): GitHub Actions runners
# AND any Linux box. Differences from the router-upgrade original:
#   - BUILD_DIR = this repo root (self-locating, not the Mac path)
#   - signing private key comes from FT_FIX_PRIVATE_KEY_FILE (the workflow
#     writes the Actions secret FT_FIX_PRIVATE_KEY there); local fallback =
#     keys/ft-fix-private.pem (never committed — public repo)
#   - NO docker anywhere: SDK tarball bootstrap + direct execution
#   - md5sum (GNU), never the macOS md5 -q form
BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
NEW_RELEASE=${NEW_RELEASE:-auto}               # 'auto' or manual rN (digits, 'r' optional)

# Resilient fetch (2026-12-30, live lessons runs 52798947967/52799847020:
# downloads.openwrt.org dropped the big sha256sums mid-transfer twice from
# runner IPs — first err 92 h2-PROTOCOL_ERROR, then err 18 with ~28MB
# missing — and curl --retry *restarted from byte 0* each time, stalling
# ~15 min before giving up). Instead: RESUME, don't restart — -C - picks up
# from the partial file; --http1.1 sidesteps the h2 error class;
# --speed-limit/--speed-time abort a stalled transfer within ~30s so the
# next attempt comes fast; bounded attempts; every bootstrapped artifact is
# still sha256-verified after landing, so partial data can never pass.
fsize() {
  # portable file size (GNU stat -c %s doesn't exist on BSD/macOS; wc is universal)
  if [ -f "$1" ]; then wc -c < "$1" 2>/dev/null | tr -d "[:space:]"; else echo 0; fi
}

fetch() {
  local url=$1 out=$2 tries=${3:-12} n=1
  while [ "$n" -le "$tries" ]; do
    if curl -fsSL --http1.1 --connect-timeout 15 --speed-limit 51200 --speed-time 30 \
         -C - "$url" -o "$out"; then
      [ "$n" -gt 1 ] && echo "    (fetched $url after $n attempts)"
      return 0
    fi
    echo "  (fetch attempt $n/$tries failed on $url — resuming from byte $(fsize "$out"))"
    n=$((n + 1))
    sleep 3
  done
  echo "ERROR: could not fetch $url after $tries attempts"
  return 1
}

# Parallel-range fetch for the one BIG artifact (the ~460MB SDK tarball,
# 2026-12-30: primary downloads.openwrt.org is slow PER-CONNECTION from
# runner IPs — user-observed crawl on run 52805852857). Mirrors don't help:
# the entire snapshots tree is releases-only on every mirror checked
# (pixeldeck/FAU/AARNet/TUNA/NJU 2026-12-30 — all 404
# snapshots/targets/...; the tree churns too fast for mirroring). Instead:
# split into N HTTP Range chunks fetched CONCURRENTLY, each part resumable
# by exact range arithmetic; assemble only when every part is byte-exact.
# Server range support is verified up front (HTTP 206 preflight; the
# resume-fetch already proved this server honors ranges); no 206 = plain
# single-stream fetch(). Integrity is unchanged (TLS + exact-size assembly
# + zstd frame checksum + tar EOF).
pfetch() {
  local url=$1 out=$2 parts=${3:-8} tries=${4:-4}
  local size code
  code=$(curl -s -o /dev/null -w '%{http_code}' --http1.1 --connect-timeout 15 -r 0-0 "$url" 2>/dev/null || echo 000)
  if [ "$code" != "206" ]; then
    echo "  (no range support on $url (HTTP $code) — single-stream)"
    fetch "$url" "$out"
    return
  fi
  size=$(curl -fsSI --http1.1 --connect-timeout 15 "$url" | tr -d "\r" | awk 'tolower($1)=="content-length:"{print $2}')
  [ -n "$size" ] || { echo "  (no content-length on $url — single-stream)"; fetch "$url" "$out"; return; }
  echo "    parallel download: $size bytes in $parts range chunks"
  local chunk=$(( (size + parts - 1) / parts ))
  local t i
  for t in $(seq 1 "$tries"); do
    for ((i = 0; i < parts; i++)); do
      (
        local s=$(( i * chunk )) e=$(( (i + 1) * chunk - 1 ))
        [ "$e" -ge "$size" ] && e=$(( size - 1 ))
        [ "$s" -gt "$e" ] && exit 0
        local p="$out.part$i" have=0
        have=$(fsize "$p")
        [ "$have" -ge $(( e - s + 1 )) ] && exit 0
        # no stall-abort here on purpose (2026-12-31 live lesson): with the
        # observed ~100-250KB/s degraded egress, an 8-way split runs BELOW
        # 50KB/s per stream and the 30s stall-kill truncated EVERY pass
        # (run 52903652491: 64MB/459MB in 4 passes of ~30s windows). h2
        # ALPN (no forced http1.1): Fastly multiplexes it better.
        # --max-time bounds a truly hung part so the pass always terminates.
        curl -fsS --connect-timeout 15 --max-time 900 \
          -r $(( s + have ))-$e -o - "$url" >> "$p" 2>/dev/null
      ) &
    done
    wait || true
    local ok=1 done_bytes=0 p want have
    for ((i = 0; i < parts; i++)); do
      p="$out.part$i"
      s=$(( i * chunk )); e=$(( (i + 1) * chunk - 1 )); [ "$e" -ge "$size" ] && e=$(( size - 1 ))
      want=$(( e - s + 1 )); [ "$s" -gt "$e" ] && want=0
      have=$(fsize "$p")
      # over-length part = server ignored the range (whole-file body) — abort
      [ "$have" -gt "$want" ] && { rm -f "$out".part*; fetch "$url" "$out"; return; }
      [ "$have" -eq "$want" ] || ok=0
      done_bytes=$(( done_bytes + have ))
    done
    echo "    (pass $t/$tries: $done_bytes/$size bytes, all parts exact: $([ "$ok" = 1 ] && echo yes || echo no))"
    if [ "$ok" = 1 ]; then
      : > "$out"
      for ((i = 0; i < parts; i++)); do cat "$out.part$i" >> "$out"; done
      rm -f "$out".part*
      return 0
    fi
  done
  # all passes exhausted: assemble the largest CONTIGUOUS prefix out of the
  # parts (part bytes are positional — any prefix, including a partial part
  # cut short, is the correct file prefix) and finish single-stream with the
  # resuming fetch(). The partial file also survives this RUN's failure via
  # the workflow's sdkdl cache — the next dispatch resumes from it.
  local built=0 i
  : > "$out"
  for ((i = 0; i < parts; i++)); do
    local p="$out.part$i"
    local s=$(( i * chunk )) e=$(( (i + 1) * chunk - 1 )); [ "$e" -ge "$size" ] && e=$(( size - 1 ))
    local want=$(( e - s + 1 )); [ "$s" -gt "$e" ] && want=0
    local have; have=$(fsize "$p")
    [ "$have" -gt "$want" ] && break   # over-length = corrupt part; prefix ends before it
    cat "$p" >> "$out"
    built=$(( built + have ))
    [ "$have" -lt "$want" ] && break   # this part incomplete: prefix ends mid-part
  done
  rm -f "$out".part*
  if [ "$built" -eq "$size" ]; then return 0; fi
  echo "    (assembled contiguous prefix $built/$size — completing single-stream with resume)"
  fetch "$url" "$out"
}

# ---- canonical signing private key (fail closed) -------------------------------
# ONE keypair signs every arch so the single deployed trust root (routers
# /etc/apk/keys/ft-fix.pem + the ASU repository key) covers everything forever.
# The public half is committed (keys/ft-fix-public.pem); the private half must
# be supplied: CI = FT_FIX_PRIVATE_KEY_FILE (from the FT_FIX_PRIVATE_KEY
# secret), local = keys/ft-fix-private.pem (gitignored).
if [ -z "${FT_FIX_PRIVATE_KEY_FILE:-}" ]; then
  if [ -f "$BUILD_DIR/keys/ft-fix-private.pem" ]; then
    FT_FIX_PRIVATE_KEY_FILE=$BUILD_DIR/keys/ft-fix-private.pem
  else
    echo "ERROR: no signing key — set FT_FIX_PRIVATE_KEY_FILE (CI) or provide keys/ft-fix-private.pem (uncommitted)"
    exit 1
  fi
fi
[ -s "$FT_FIX_PRIVATE_KEY_FILE" ] || { echo "ERROR: FT_FIX_PRIVATE_KEY_FILE is empty: $FT_FIX_PRIVATE_KEY_FILE"; exit 1; }
head -1 "$FT_FIX_PRIVATE_KEY_FILE" | grep -q "BEGIN" || { echo "ERROR: FT_FIX_PRIVATE_KEY_FILE is not a PEM private key"; exit 1; }
chmod 600 "$FT_FIX_PRIVATE_KEY_FILE" 2>/dev/null || true

# ---- target arch (2026-12-25, JIDU6811) ---------------------------------------
# mipsel_24kc (default) = the mt7621 routers (DIR-3040 + Archer C6).
# aarch64_cortex-a53 = qualcommbe/ipq95xx (JioRouter AX6000 JIDU6811; support
# merged upstream PR #26498 on 2026-12-21, snapshot-only target, kernel 6.18.x).
# FT apks live in PER-ARCH dirs — apk filenames carry NO arch (they would
# collide across arches). Both arches build + publish with the same ARCH env.
ARCH=${ARCH:-mipsel_24kc}
case "$ARCH" in
  mipsel_24kc)
    SDK_TARGET=ramips/mt7621
    ;;
  aarch64_cortex-a53)
    SDK_TARGET=qualcommbe/ipq95xx
    ;;
  *)
    echo "ERROR: unknown ARCH (supported: mipsel_24kc, aarch64_cortex-a53)"
    exit 1
    ;;
esac
# SDK source = the CDN endpoint (user instruction 2026-12-31). Honest note
# after checking openwrt/docker's setup.sh: the docker image actually
# downloads from the PLAIN host via wget (and parses the 'hash *filename'
# sha256sums format with cut -d "*") — both hosts ride the same Fastly and
# BOTH crawled at ~100-250KB/s from runner IPs 2026-12-30/31 after being
# fast (105 s for the same 459MB) on 12-30 morning. So the durable fix is
# not the URL but PERSISTENCE: resume across retries, merge-to-single-stream
# fallback, and a partial download that survives RUNS (sdkdl/ cached under
# its own key; a failed run banks its partial, the next dispatch resumes).
# Mirrors are NOT an option: every one checked (pixeldeck/FAU/AARNet/TUNA/
# NJU 2026-12-30) carries releases only — snapshots 404.
DL_BASE=https://downloads.cdn.openwrt.org/snapshots/targets/$SDK_TARGET
SDK_ROOT=$BUILD_DIR/sdk
APKS_DIR=$BUILD_DIR/apks/$ARCH

mkdir -p $APKS_DIR

# ---- ccache (2026-12-30, user decision) ---------------------------------------
# Outside the SDK tree ON PURPOSE (see header): its own cache key, re-saved
# every run. Content-addressed + self-validating, so any restored content is
# at worst a hit-rate question, never an artifact-correctness question —
# which is also why the workflow may prefix-restore ccache but must fail
# closed on the SDK tree.
CCACHE_DIR=${CCACHE_DIR:-$BUILD_DIR/.ccache}
CCACHE_MAXSIZE=${CCACHE_MAXSIZE:-2G}
export CCACHE_DIR CCACHE_MAXSIZE
mkdir -p "$CCACHE_DIR"

# The standalone patch file must already exist in $BUILD_DIR (fetched from
# the PR branch raw URL — do NOT extract it from pr-26652.diff with awk/sed;
# that approach produced a malformed patch, see sdk-build.log 2026-11-20).
#
# SLOT 9999 (2026-12-09): openwrt/main's hostapd quilt series grew to 280
# patches numbered through 999 (a big new MLD-FT/MBSSID/TWT sub-series,
# 981-999, added AFTER the PR author's 2026-12-07 rebase). The PR head puts
# the FT patch at slot 928, but main now has its OWN 928 and its 988
# (AP-MLD-FT-over-the-DS) patches the same wpa_auth.h region — our patch at
# 928 breaks 988's context; OUR patch at <=999 breaks the same way in
# reverse. Slot 9999 applies ours LAST, after the whole series — verified
# 2026-12-09: wpa_auth.h clean, ft.c at +524 offset, glue.c at +202.
# The wpa_auth.h hunk was re-anchored for the post-999 tree (context:
# ft_ds_resp_mld / ft_keys_at_reassoc / #endif above add_sta_ft). If main
# renumbers again past 9999, re-slot to 99999+ (make -n probing is NOT
# reliable: it exits nonzero on the SDK stamp bookkeeping, do not use it).
# Refresh from the PR when it changes (fetch from the AUTHOR FORK —
# openwrt/openwrt does not carry the branch; PR head sha:
# https://api.github.com/repos/openwrt/openwrt/pulls/26652 -> head.sha):
#   curl -sL "https://raw.githubusercontent.com/WiFiGUY512/openwrt/<PR-head-sha>/package/network/services/hostapd/patches/928-ft-defer-PTK-installation-for-unassociated-AP-clients.patch" \
#     -o $BUILD_DIR/9999-ft-defer-PTK-installation-for-unassociated-AP-clients.patch
# ...then re-anchor the wpa_auth.h hunk to the current series-era context.
# GOTCHA (2026-12-09, cost ~1h): unified-diff CONTEXT LINES START WITH A
# SPACE (" \tint (*add_sta_ft)..."). Writing hunk bodies with tabs dropped
# the leading space and made GNU patch silently skip one context line
# (a #endif line got eaten as a comment) and misparse ALL following file
# sections as hunks of the first file. Always diff two real trees instead
# of hand-editing hunks when possible.
PATCH_FILE=$BUILD_DIR/9999-ft-defer-PTK-installation-for-unassociated-AP-clients.patch
[ -f "$PATCH_FILE" ] || { echo "ERROR: $PATCH_FILE missing — fetch it from the PR (see comment above)"; exit 1; }
head -1 "$PATCH_FILE" | grep -q "^From " || { echo "ERROR: $PATCH_FILE looks malformed (no From header)"; exit 1; }

# ---- Step 0.5: feed-model rationale + host-side main tarball + feed guard ----
# RUNS FIRST — before the Step-0 SDK bootstrap (moved up 2026-12-29): this
# block is cheap (no SDK needed yet), so the known pairing-drift failure mode
# aborts in seconds instead of after the multi-minute bootstrap + compile.
# (2026-12-25; revised same day wpad-only → matched pair) We build and
# publish wpad-openssl + hostapd-common as a MATCHED PAIR at one PKG_RELEASE:
#   - the FT fix (PR #26652) lives entirely in the wpad-openssl binaries
#     (wpa_auth.h / wpa_auth_ft.c / wpa_auth_glue.c → daemon code only)
#   - hostapd-common MUST ship with wpad: same-source apk deps are pinned
#     exactly (wpad-openssl r6 depends hostapd-common=2026.12.03~...r6).
#     distfeed hostapd-common r5 cannot satisfy that pin, so a wpad-only
#     feed is unsolvable in the ASU ImageBuilder AND in router apk add —
#     the 2026-12-25 wpad-only model was broken by construction and broke
#     a live owup build the same day. hostapd-common is content-stable
#     (tiny scripts package, distfeed r5 for weeks) and bumps together
#     with wpad, so the pair shadows nothing and any distfeed bump would
#     simply outrank us exactly when a wpad FT rebuild is needed anyway.
#   - wifi-scripts: upstream NOW bumps PKG_RELEASE per content change
#     (r7 → r12 in 3 days, verified 2026-12-25), so distfeed versions are
#     trustworthy; a local rN+1 companion would only shadow distfeed progress
#     (our CT-106 r8 was already outranked by distfeed r11). wifi-scripts
#     stays DISTFEED-ONLY — wpad depends on it UNPINNED (plain dep, no trap).
# The remaining pairing risk: our wpad is built from LIVE main while the
# distfeed's wifi-scripts lags ~1 CI bump — a new import in hostapd.uc/
# wpa_supplicant.uc not yet in the feed's common.uc is EXACTLY the
# 2026-12-09 dead-radio boot class. scripts/feed-pairing-guard.py verifies
# the distfeed's whole realistic version window (last GUARD_DEPTH
# release-bump commits) exports every symbol our build's .uc files import —
# the build fails CLOSED if not.
echo "=== feed-pairing guard (wpad .uc imports vs distfeed wifi-scripts window) ==="
MAIN_TGZ_HOST="$(mktemp "${TMPDIR:-/tmp}/ft-main.tgz.XXXXXX")"
trap 'rm -f "$MAIN_TGZ_HOST"; rm -rf "${JIDU_TMP:-/nonexistent}"' EXIT
fetch https://codeload.github.com/openwrt/openwrt/tar.gz/refs/heads/main "$MAIN_TGZ_HOST" \
  || { echo "ERROR: could not fetch openwrt main tarball"; exit 1; }
python3 "$BUILD_DIR/scripts/feed-pairing-guard.py" "$MAIN_TGZ_HOST" \
  || { echo "ERROR: feed-pairing guard FAILED — see above"; exit 1; }


# ---- Step 0: SDK tree bootstrap (docker-free 2026-12-30; buildinfo-stamped) ----
# The SDK comes from downloads.cdn.openwrt.org (the fast CDN endpoint the
# old docker SDK image's setup.sh always used), three small fetches:
#   1. version.buildinfo (18 BYTES) — the per-target BUILD STAMP, written by
#      the same buildbot run that publishes the SDK tarball, so it moves
#      exactly when the SDK actually changes — unlike profiles.json
#      version_code, which moves with every main commit even when this
#      target hasn't rebuilt (user insight 2026-12-30; also replaces the
#      flaky ~28MB sha256sums fetch that died from runner IPs twice).
#   2. the target dir index (~300KB) — grep out the SDK tarball filename
#      (openwrt-sdk-<target>_gcc-X.Y.Z_musl.Linux-x86_64.tar.zst; the gcc
#      version changes with toolchain bumps, so the name is NOT derivable,
#      but the grep is).
#   3. the SDK tarball itself.
# Integrity WITHOUT sha256sums (why this is sufficient): transport is TLS;
# fetch() only returns success when the server's full Content-Length/Range
# answer arrived (resume completes the exact remaining bytes); zstd verifies
# the frame checksum on decompression; and tar reads the archive to its
# structured end. Corruption cannot pass silently — the 28MB checksum file
# added nothing but the flake.
# The tree carries the .sdk_snapshot stamp = the version.buildinfo value; a
# restored tree whose stamp does not match the CURRENT build stamp is
# discarded (the workflow validates this at restore time; the check below is
# the belt-and-suspenders for manual runs). The stamp alone pins the
# toolchain, headers and feeds — the old docker bootstrapper image + volume
# are gone.
# Runner prep: ccache is not stock on ubuntu-latest; zstd for the SDK
# tarball (usually present — quick install if not). build-essential, git,
# python3 ship with the runner image.
if ! command -v ccache >/dev/null 2>&1 || ! command -v zstd >/dev/null 2>&1; then
  sudo apt-get install -y -q ccache zstd >/dev/null 2>&1 \
    || { sudo apt-get update -q && sudo apt-get install -y -q ccache zstd; }
fi
command -v ccache >/dev/null 2>&1 || { echo "ERROR: ccache unavailable — apt install failed"; exit 1; }
command -v zstd  >/dev/null 2>&1 || { echo "ERROR: zstd unavailable — apt install failed"; exit 1; }

SDK_VOL_SNAP=$(cat "$SDK_ROOT/.sdk_snapshot" 2>/dev/null || echo "")
if [ ! -f "$SDK_ROOT/rules.mk" ]; then
  echo "SDK tree not present in ./sdk — will bootstrap (fresh checkout: normal; or workflow cache miss)"
  VOL_ACTION=bootstrap
elif [ -n "${SDK_CURRENT_SNAPSHOT:-}" ] && [ "$SDK_VOL_SNAP" != "$SDK_CURRENT_SNAPSHOT" ]; then
  echo "SDK tree build stamp ($SDK_VOL_SNAP) != current upstream build stamp ($SDK_CURRENT_SNAPSHOT from version.buildinfo) — will re-bootstrap"
  VOL_ACTION=refresh
else
  echo "SDK tree current — keeping (build stamp: $SDK_VOL_SNAP)"
  VOL_ACTION=keep
fi
if [ "$VOL_ACTION" != "keep" ]; then
  echo "=== BOOTSTRAPPING SDK tree (fetch + unpack current $SDK_TARGET snapshot SDK) ==="
  rm -rf "$SDK_ROOT"
  mkdir -p "$SDK_ROOT"
  BL=$(mktemp "${TMPDIR:-/tmp}/sdkbuildinfo.XXXXXX")
  IDX=$(mktemp "${TMPDIR:-/tmp}/sdkindex.XXXXXX")
  # PERSISTED download dir (gitignored): the partially-downloaded tarball
  # survives RUNS — the workflow caches sdkdl/ under sdkdl-<arch>-<stamp>
  # and saves it even on FAILURE, so a failed dispatch banks its partial and
  # the next one resumes. The only thing that beats a temporarily degraded
  # egress path is resume across runs. (Restored automatically by the
  # workflow before this step; on a cold start the dir is simply empty.)
  mkdir -p "$BUILD_DIR/sdkdl/$ARCH"
  SDK_TGZ=$BUILD_DIR/sdkdl/$ARCH/$SDK_FILE
  fetch "$DL_BASE/version.buildinfo" "$BL" \
    || { echo "ERROR: could not fetch $DL_BASE/version.buildinfo"; exit 1; }
  SDK_STAMP=$(tr -d "[:space:]" < "$BL")
  [ -n "$SDK_STAMP" ] || { echo "ERROR: empty version.buildinfo"; rm -f "$BL" "$IDX"; exit 1; }
  echo "SDK build stamp (version.buildinfo): $SDK_STAMP"
  fetch "$DL_BASE/" "$IDX" \
    || { echo "ERROR: could not fetch $DL_BASE directory index"; exit 1; }
  SDK_FILE=$(grep -oE 'openwrt-sdk-[^"<> ]*x86_64\.tar\.zst' "$IDX" | head -1)
  [ -n "$SDK_FILE" ] || { echo "ERROR: no SDK tarball in the $DL_BASE index"; rm -f "$BL" "$IDX"; exit 1; }
  # SDK tarball source: primary by default. DL_MIRROR (optional env) is used
  # ONLY after proving the mirror carries THIS build (buildinfo equality) —
  # mirrors lag, and a stale SDK would silently break snapshot pinning.
  # 2026-12-30 survey: every mirror checked carries releases only (pixeldeck
  # included — snapshots tree 404s), so default is empty.
  TARBALL_SRC=$DL_BASE
  if [ -n "${DL_MIRROR:-}" ]; then
    MB=$(mktemp "${TMPDIR:-/tmp}/sdkmbi.XXXXXX")
    if fetch "$DL_MIRROR/snapshots/targets/$SDK_TARGET/version.buildinfo" "$MB"; then
      MBS=$(tr -d "[:space:]" < "$MB")
      if [ "$MBS" = "$SDK_STAMP" ]; then
        TARBALL_SRC=$DL_MIRROR/snapshots/targets/$SDK_TARGET
        echo "mirror $DL_MIRROR carries this build — using it for the tarball"
      else
        echo "mirror $DL_MIRROR stale (buildinfo $MBS != $SDK_STAMP) — using primary"
      fi
    else
      echo "mirror $DL_MIRROR unreachable — using primary"
    fi
    rm -f "$MB"
  fi
  echo "downloading: $TARBALL_SRC/$SDK_FILE"
  pfetch "$TARBALL_SRC/$SDK_FILE" "$SDK_TGZ" \
    || { echo "ERROR: SDK tarball download failed"; rm -f "$BL" "$IDX" "$SDK_TGZ"; exit 1; }
  tar -I zstd -xf "$SDK_TGZ" -C "$SDK_ROOT" --strip-components=1 \
    || { echo "ERROR: SDK tarball unpack failed (fetch completed but the archive is corrupt — this is what the tar/zstd integrity layers catch)"; rm -f "$BL" "$IDX" "$SDK_TGZ"; exit 1; }
  rm -f "$BL" "$IDX" "$SDK_TGZ"
  [ -f "$SDK_ROOT/rules.mk" ] || { echo "ERROR: unpacked tree has no rules.mk"; exit 1; }
  # build stamp (cache id): the tree IS this SDK build — version.buildinfo
  # content verbatim. The workflow keys the SDK-tree cache on this stamp and
  # validates restored trees against the CURRENT upstream buildinfo; the
  # script-side keep-decision re-checks via SDK_CURRENT_SNAPSHOT.
  printf "%s" "$SDK_STAMP" > "$SDK_ROOT/.sdk_snapshot"
  # KEY UNIFICATION (2026-12-25): every fresh SDK bootstrap generates its OWN
  # signing keypair internally (proven live: UNTRUSTED apks from a per-volume
  # key), so every bootstrap is overwritten with the CANONICAL pair (public
  # half committed at keys/ft-fix-public.pem; private half from
  # FT_FIX_PRIVATE_KEY_FILE) — one deployed trust root covers every arch.
  cp "$FT_FIX_PRIVATE_KEY_FILE" "$SDK_ROOT/private-key.pem"
  cp "$BUILD_DIR/keys/ft-fix-public.pem" "$SDK_ROOT/public-key.pem"
  chmod 600 "$SDK_ROOT/private-key.pem"
  echo "=== SDK tree bootstrapped (current snapshot SDK in place) ==="
fi

# ccache wiring: the OpenWrt build routes target compiles through
# staging_dir/host/bin/ccache when CONFIG_CCACHE=y (set in the build block
# below). Only symlink when absent — if the SDK ships its own ccache, keep it.
mkdir -p "$SDK_ROOT/staging_dir/host/bin"
[ -e "$SDK_ROOT/staging_dir/host/bin/ccache" ] || ln -s "$(command -v ccache)" "$SDK_ROOT/staging_dir/host/bin/ccache"
[ -e "$SDK_ROOT/staging_dir/host/bin/ccache" ] || { echo "ERROR: ccache not wired into the SDK host tools"; exit 1; }

# ---- Step 0.6 (aarch64 only, 2026-12-28): JIDU inputs + upstream anchors ------
# For the JIDU aarch64 run: verify the overlay inputs exist, then anchor the
# CURRENT upstream snapshot state so the build can (a) target a release one
# past the distfeed and (b) fail closed unless the SDK reproduces the live
# distfeed version bases (stale-tree guard — a mismatched kmod version base
# would silently fall back to distfeed kmods inside the IB). adbdump is
# arch-agnostic; the SDK's own apk host binary dumps both indexes directly.
JIDU_STAGE=0
JIDU_TMP=""
JIDU_KMODS="kmod-mac80211 kmod-cfg80211 kmod-ath11k kmod-ath11k-ahb kmod-ath11k-pci"
if [ "$ARCH" = aarch64_cortex-a53 ]; then
  JIDU_STAGE=1
  JIDU_DIR=$BUILD_DIR/jidu
  JIDU_MANDATORY="bdf/board-jiorouter_ax6000-jidu6811.ipq9574
bdf/board-jiorouter_ax6000-jidu6811.qcn9074
patches-ath11k/957-wifi-ath11k-use-private-page-frag-caches-for-rxdma.patch
patches-ath11k/958-wifi-ath11k-allocate-rxdma-monitor-buffers-lazily.patch
patches-ath11k/959-wifi-ath11k-scale-dp-rings-on-low-memory-systems.patch"
  for f in $JIDU_MANDATORY; do
    [ -s "$JIDU_DIR/$f" ] || { echo "ERROR: missing JIDU overlay input: $JIDU_DIR/$f"; exit 1; }
  done
  JIDU_TMP=$(mktemp -d "${TMPDIR:-/tmp}/jidu.XXXXXX")
  echo "=== JIDU anchors: current upstream snapshot state ==="
  fetch "$DL_BASE/profiles.json" "$JIDU_TMP/profiles.json" \
    || { echo "ERROR: could not fetch $SDK_TARGET profiles.json"; exit 1; }
  JIDU_KMETA=$(python3 - "$JIDU_TMP/profiles.json" <<-'PYEOF'
import json, sys
k = json.load(open(sys.argv[1]))["linux_kernel"]
print(k["release"]); print(k["version"]); print(k["vermagic"])
PYEOF
)
  JIDU_KREL=$(printf %s\\n "$JIDU_KMETA" | sed -n 1p)
  JIDU_KVER=$(printf %s\\n "$JIDU_KMETA" | sed -n 2p)
  JIDU_VERMAGIC=$(printf %s\\n "$JIDU_KMETA" | sed -n 3p)
  [ -n "$JIDU_VERMAGIC" ] || { echo "ERROR: could not read kernel vermagic from profiles.json"; exit 1; }
  JIDU_KMODS_URL="$DL_BASE/kmods/$JIDU_KVER-$JIDU_KREL-$JIDU_VERMAGIC/packages.adb"
  JIDU_TGT_URL="$DL_BASE/packages/packages.adb"
  fetch "$JIDU_KMODS_URL" "$JIDU_TMP/kmods.adb" || { echo "ERROR: kmods index fetch failed: $JIDU_KMODS_URL"; exit 1; }
  fetch "$JIDU_TGT_URL" "$JIDU_TMP/target.adb" || { echo "ERROR: target feed index fetch failed: $JIDU_TGT_URL"; exit 1; }
  "$SDK_ROOT/staging_dir/host/bin/apk" adbdump --format json "$JIDU_TMP/kmods.adb" \
    > "$JIDU_TMP/kmods.json" 2>/dev/null || { echo "ERROR: adbdump of kmods index failed"; exit 1; }
  "$SDK_ROOT/staging_dir/host/bin/apk" adbdump --format json "$JIDU_TMP/target.adb" \
    > "$JIDU_TMP/target.json" 2>/dev/null || { echo "ERROR: adbdump of target index failed"; exit 1; }
  JIDU_ANCHORS=$(python3 - "$JIDU_TMP/kmods.json" "$JIDU_TMP/target.json" "$JIDU_KMODS" <<-'PYEOF'
import json, sys
kmods, tgt, family = sys.argv[1], sys.argv[2], sys.argv[3].split()
k = {p["name"]: p["version"] for p in json.load(open(kmods))["packages"]}
t = {p["name"]: p["version"] for p in json.load(open(tgt))["packages"]}
miss = [n for n in family if n not in k]
if miss:
    print("MISSING:" + " ".join(miss)); raise SystemExit(0)
bases, rels = [], []
for n in family:
    base, rel = k[n].rsplit("-r", 1)
    bases.append(base); rels.append(int(rel))
if len(set(bases)) != 1 or len(set(rels)) != 1:
    print("INCONSISTENT: " + repr(dict((n, k[n]) for n in family))); raise SystemExit(0)
if "ipq-wifi-jiorouter_ax6000-jidu6811" not in t:
    print("MISSING:ipq-wifi"); raise SystemExit(0)
ib, ir = t["ipq-wifi-jiorouter_ax6000-jidu6811"].rsplit("-r", 1)
print(bases[0]); print(rels[0]); print(ib); print(ir)
PYEOF
)
  if printf %s "$JIDU_ANCHORS" | grep -qE "^(MISSING|INCONSISTENT)"; then
    echo "ERROR: distfeed JIDU anchors incomplete: $JIDU_ANCHORS"; exit 1
  fi
  JIDU_DIST_KMOD_VER_BASE=$(printf %s\\n "$JIDU_ANCHORS" | sed -n 1p)
  JIDU_DIST_KMOD_REL=$(printf %s\\n "$JIDU_ANCHORS" | sed -n 2p)
  JIDU_DIST_IPQWIFI_VER_BASE=$(printf %s\\n "$JIDU_ANCHORS" | sed -n 3p)
  JIDU_DIST_IPQWIFI_REL=$(printf %s\\n "$JIDU_ANCHORS" | sed -n 4p)
  [ -n "$JIDU_DIST_IPQWIFI_REL" ] || { echo "ERROR: JIDU anchor parse failed"; exit 1; }
  echo "kernel: $JIDU_KVER-$JIDU_KREL vermagic $JIDU_VERMAGIC"
  echo "distfeed kmod anchor: $JIDU_DIST_KMOD_VER_BASE-r$JIDU_DIST_KMOD_REL (family: $JIDU_KMODS)"
  echo "distfeed ipq-wifi anchor: $JIDU_DIST_IPQWIFI_VER_BASE-r$JIDU_DIST_IPQWIFI_REL"
  JIDU_VERSION_CODE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version_code"])' "$JIDU_TMP/profiles.json" 2>/dev/null || true)
  echo "ASU pin (hard constraint — kmods anchor this exact snapshot): version_code=${JIDU_VERSION_CODE:-unknown}"
fi

# ---- Step 0.7: signing-key asserts (2026-12-25) --------------------------------
# The bootstrap places the canonical pair into the SDK tree; these asserts
# catch the two proven failure modes before any minute-long compile:
# (a) the private key is unreadable, (b) the tree public key drifted from
# the canonical one (drift = apks signed with a per-bootstrap keypair =
# UNTRUSTED on routers + ASU).
[ -r "$SDK_ROOT/private-key.pem" ] \
  || { echo "ERROR: key check: SDK private-key.pem not readable (restored from cache without the workflow re-seed? re-run the bootstrap)"; exit 1; }
[ "$(md5sum "$SDK_ROOT/public-key.pem" | cut -d" " -f1)" = "$(md5sum "$BUILD_DIR/keys/ft-fix-public.pem" | cut -d" " -f1)" ] \
  || { echo "ERROR: key check failed (SDK public key != keys/ft-fix-public.pem)"; exit 1; }
echo "signing keys verified: readable private key, tree public key == keys/ft-fix-public.pem"

echo "=== building FT apks (release: $NEW_RELEASE) in $SDK_ROOT ==="
# The build block is plain bash now (docker-free 2026-12-30): cd into the
# SDK tree and run the OpenWrt build the way a Linux box would. All paths
# are workspace paths; no -e env mirrors, no bind mounts, no uid games.
(
  set -o pipefail
  cd "$SDK_ROOT"

  find_hostapd() {
    local d=feeds/base_root/package/network/services/hostapd
    [ -d "$d" ] || d=$(find feeds -maxdepth 6 -type d -name hostapd -path "*network/services*" | head -1)
    echo "$d"
  }

  # Undo any local edits left by a previous run BEFORE feeds update, so the
  # git pull never trips over a dirty PKG_RELEASE Makefile, and again after,
  # so we always read pristine upstream state.
  sanitize() {
    local dir; dir=$(find_hostapd)
    [ -n "$dir" ] && [ -d "$dir" ] || return 0
    rm -f "$dir"/patches/*ft-defer-PTK-installation-for-unassociated-AP-clients.patch
    local root=${dir%%/package/*}
    if [ -e "$root/.git" ]; then
      git -C "$root" checkout -- package/network/services/hostapd package/network/config/wifi-scripts 2>/dev/null || true
      # also drop leftovers from a previous main-overlay (untracked files can
      # make the next feeds-update pull fail with "would be overwritten")
      git -C "$root" clean -fdq package/network/services/hostapd package/network/config/wifi-scripts 2>/dev/null || true
      # JIDU leftovers (aarch64): restore PKG_RELEASE bumps + BDF overwrites;
      # the tracked-file checkout drops the sed bumps AND restores any upstream
      # patches, git clean drops our untracked patch copies. (NO pattern rm here:
      # upstream ath11k patches are all NNN-wifi-ath11k-*.patch — a glob rm would
      # nuke them and only the checkout same-line would save them.)
      if [ "${JIDU_STAGE:-0}" = 1 ]; then
        git -C "$root" checkout -- package/kernel/mac80211 package/firmware/ipq-wifi 2>/dev/null || true
        git -C "$root" clean -fdq package/kernel/mac80211 package/firmware/ipq-wifi 2>/dev/null || true
      fi
    fi
    # main-overlay replaced these whole dirs (all files untracked after rm -rf
    # + extract); remove leftovers git may not track, so feeds install is clean
    rm -rf "$root"/package/network/config/wifi-scripts 2>/dev/null || true
  }

  sanitize
  echo "--- feeds update (fetches current upstream hostapd tree) ---"
  ./scripts/feeds update -a 2>&1 | tail -2
  ./scripts/feeds install -a 2>&1 | tail -2

  HOSTAPD_DIR=$(find_hostapd)
  [ -n "$HOSTAPD_DIR" ] && [ -d "$(dirname "$HOSTAPD_DIR")" ] || { echo "ERROR: hostapd feed dir not found"; exit 1; }
  echo "hostapd dir: $HOSTAPD_DIR"

  # The SDK feed revisions are PINNED to the SDK build date (stale by
  # weeks). Replace the hostapd package dir with the current openwrt/main copy
  # (host-side-fetched tarball, "$MAIN_TGZ_HOST") so we build the CURRENT
  # upstream patch set and auto-detect the CURRENT release.
  # NOTE: do NOT sanitize() (git-restore) after this — it would undo the overlay.
  echo "--- overlay hostapd package dir from openwrt/main (SDK feed is revision-pinned) ---"
  rm -rf "$HOSTAPD_DIR"
  mkdir -p "$HOSTAPD_DIR"
  tar -xzf "$MAIN_TGZ_HOST" --wildcards --strip-components=5 -C "$HOSTAPD_DIR" "*/package/network/services/hostapd/*" \
    || { echo "ERROR: hostapd extract from main tarball failed"; exit 1; }
  [ -f "$HOSTAPD_DIR/Makefile" ] || { echo "ERROR: overlay from openwrt main incomplete (no Makefile)"; exit 1; }

  # ---- wifi-scripts companion RETIRED (2026-12-25, user decision) --------------
  # hostapd.uc/wpa_supplicant.uc (shipped by wpad-openssl, built from live main)
  # import functions from common.uc (shipped by wifi-scripts). Until now we
  # shipped a local companion at PKG_RELEASE+1 because upstream changed content
  # WITHOUT bumping PKG_RELEASE (the 2026-12-09 dead-radio flash). Upstream now
  # bumps per content change (r7→r12 in 3 days), so wifi-scripts comes from the
  # distfeed — and the host-side feed-pairing guard (Step 0.5) verifies the
  # distfeed window still satisfies every ucode import of our overlay before
  # every build.

  CUR=$(sed -n "s/^PKG_RELEASE:=\([0-9][0-9]*\)$/\1/p" "$HOSTAPD_DIR/Makefile" | head -1)
  [ -n "$CUR" ] || { echo "ERROR: could not read upstream PKG_RELEASE from $HOSTAPD_DIR/Makefile"; exit 1; }
  echo "upstream PKG_RELEASE: $CUR"

  if [ "$NEW_RELEASE" = "auto" ]; then
    NEW_RELEASE_NUM=$((CUR + 1))
  else
    NEW_RELEASE_NUM=$(printf %s "$NEW_RELEASE" | sed "s/^r//")
  fi
  case "$NEW_RELEASE_NUM" in ""|*[!0-9]*) echo "ERROR: bad NEW_RELEASE: $NEW_RELEASE"; exit 1;; esac
  if [ "$NEW_RELEASE_NUM" -le "$CUR" ]; then
    echo "ERROR: target r$NEW_RELEASE_NUM is NOT newer than upstream r$CUR — an apk at or below upstream gets shadowed; pick a higher release"
    exit 1
  fi

  echo "--- apply FT patch + bump release to r$NEW_RELEASE_NUM ---"
  cp "$PATCH_FILE" "$HOSTAPD_DIR"/patches/
  sed -i "s/^PKG_RELEASE:=[0-9]*/PKG_RELEASE:=$NEW_RELEASE_NUM/" "$HOSTAPD_DIR"/Makefile
  grep "^PKG_RELEASE" "$HOSTAPD_DIR"/Makefile

  # ---- JIDU overlay (aarch64 stage; JIDU_STAGE = 1) -----------------------------
  # Staged BEFORE any compile. wpad is USERSPACE — it does NOT build the kmod
  # family; the mac80211 dir-level compile below is what builds it. Sources stay
  # SDK-PINNED via feeds update (kmods bind the SDK kernel exactly; the Step-0
  # fresh bootstrap is what keeps those current — the live-main overlay is
  # deliberately NOT used here: a live tree can also carry kernel-API changes
  # the SDK-pinned kernel headers do not export yet). Slot guard: upstream
  # patches/ath11k ends at 956 today; a collision means upstream grew into our
  # slots and the JIDU patches need renumbering (hostapd-9999 lesson).
  if [ "${JIDU_STAGE:-0}" = 1 ]; then
    JIDU_MAC=feeds/base_root/package/kernel/mac80211
    [ -d "$JIDU_MAC" ] || JIDU_MAC=$(find feeds -maxdepth 7 -type d -name mac80211 -path "*kernel*" | head -1)
    # feeds/base is a SYMLINK to feeds/base_root/package (modern --root=package
    # feed layout); both paths are the same inode, so sanitize git paths (which
    # use base_root/package/...) stay valid for edits made via feeds/base/...
    JIDU_WIFI=feeds/base/firmware/ipq-wifi
    [ -d "$JIDU_WIFI" ] || JIDU_WIFI=$(find feeds -maxdepth 7 -type d -name ipq-wifi -path "*firmware*" | head -1)
    [ -n "$JIDU_MAC" ] && [ -f "$JIDU_MAC/Makefile" ] || { echo "ERROR: mac80211 package dir not found"; exit 1; }
    [ -n "$JIDU_WIFI" ] && [ -f "$JIDU_WIFI/Makefile" ] || { echo "ERROR: ipq-wifi package dir not found"; exit 1; }
    [ -d "$JIDU_MAC/patches/ath11k" ] || { echo "ERROR: mac80211 patches/ath11k subdir missing"; exit 1; }
    # upstream ipq-wifi is Makefile-ONLY in the openwrt tree: board files come
    # from the qca-wireless.git PKG_SOURCE. The local override hook is the
    # package dir src/ (Build/Prepare/Default copies ./src/. over the unpacked
    # source — include/package-defaults.mk; the Makefile comment claiming files/
    # is STALE). src/ does NOT exist upstream — we CREATE it.
    grep -q "jiorouter_ax6000-jidu6811" "$JIDU_WIFI/Makefile" \
      || { echo "ERROR: ipq-wifi Makefile lacks the jidu6811 board entry (feed not current?)"; exit 1; }
    echo "mac80211: $JIDU_MAC"
    echo "ipq-wifi: $JIDU_WIFI"

    JIDU_NPATCH=0
    for p in "$BUILD_DIR"/jidu/patches-ath11k/*.patch; do
      b=$(basename "$p")
      if [ -e "$JIDU_MAC/patches/ath11k/$b" ]; then
        echo "ERROR: slot collision — upstream already owns patches/ath11k/$b (renumber the JIDU patches)"
        exit 1
      fi
      cp "$p" "$JIDU_MAC/patches/ath11k/" && JIDU_NPATCH=$((JIDU_NPATCH + 1))
    done
    echo "JIDU ath11k patches staged: $JIDU_NPATCH"
    mkdir -p "$JIDU_WIFI/src"
    cp "$BUILD_DIR/jidu/bdf/board-jiorouter_ax6000-jidu6811.ipq9574" "$JIDU_WIFI/src/"
    cp "$BUILD_DIR/jidu/bdf/board-jiorouter_ax6000-jidu6811.qcn9074" "$JIDU_WIFI/src/"
    echo "JIDU 6811 BDFs staged into ipq-wifi/src/ (override of qca-wireless stock boards)"

    JMAC_CUR=$(sed -n "s/^PKG_RELEASE:=\([0-9][0-9]*\)$/\1/p" "$JIDU_MAC/Makefile" | head -1)
    JWIFI_CUR=$(sed -n "s/^PKG_RELEASE:=\([0-9][0-9]*\)$/\1/p" "$JIDU_WIFI/Makefile" | head -1)
    [ -n "$JMAC_CUR" ] || { echo "ERROR: no PKG_RELEASE in mac80211 Makefile"; exit 1; }
    [ -n "$JWIFI_CUR" ] || { echo "ERROR: no PKG_RELEASE in ipq-wifi Makefile"; exit 1; }
    [ "$JMAC_CUR" -gt "$JIDU_DIST_KMOD_REL" ] && JIDU_MAC_R=$JMAC_CUR || JIDU_MAC_R=$JIDU_DIST_KMOD_REL
    JIDU_MAC_R=$((JIDU_MAC_R + 1))
    [ "$JWIFI_CUR" -gt "$JIDU_DIST_IPQWIFI_REL" ] && JIDU_WIFI_R=$JWIFI_CUR || JIDU_WIFI_R=$JIDU_DIST_IPQWIFI_REL
    JIDU_WIFI_R=$((JIDU_WIFI_R + 1))
    sed -i "s/^PKG_RELEASE:=[0-9]*/PKG_RELEASE:=$JIDU_MAC_R/" "$JIDU_MAC/Makefile"
    sed -i "s/^PKG_RELEASE:=[0-9]*/PKG_RELEASE:=$JIDU_WIFI_R/" "$JIDU_WIFI/Makefile"
    grep -H "^PKG_RELEASE" "$JIDU_MAC/Makefile" "$JIDU_WIFI/Makefile"
    [ -e package/feeds/base/mac80211 ] || { echo "ERROR: package/feeds/base/mac80211 build path missing"; exit 1; }
    [ -e package/feeds/base/ipq-wifi ] || { echo "ERROR: package/feeds/base/ipq-wifi build path missing"; exit 1; }
    echo "JIDU targets: mac80211 r$JIDU_MAC_R (distfeed r$JIDU_DIST_KMOD_REL), ipq-wifi r$JIDU_WIFI_R (distfeed r$JIDU_DIST_IPQWIFI_REL)"
  fi

  # DIR-level compile (2026-12-25 live lesson: the variant-only subtarget
  # `package/feeds/base/hostapd/wpad-openssl/compile` DOES NOT EXIST in this
  # SDK — "No rule to make target" — so the dir-level target is the proven
  # form; the variant trim below keeps it cheap).
  BUILD_TARGETS="package/feeds/base/hostapd/compile"
  echo "--- building: $BUILD_TARGETS ---"

  for p in wpad-openssl; do
    grep -q "^CONFIG_PACKAGE_$p=" .config 2>/dev/null || echo "CONFIG_PACKAGE_$p=m" >> .config
  done
  # JIDU family (aarch64 stage): the five mac80211-family kmods + the jidu6811
  # ipq-wifi device apk. defconfig keeps them (kmods are target defaults anyway;
  # the ipq-wifi device symbol must survive defconfig or the apk never builds).
  if [ "${JIDU_STAGE:-0}" = 1 ]; then
    for p in $JIDU_KMODS ipq-wifi-jiorouter_ax6000-jidu6811; do
      grep -q "^CONFIG_PACKAGE_$p=" .config 2>/dev/null || echo "CONFIG_PACKAGE_$p=m" >> .config
    done
  fi

  # Variant trim (CPU fix 2026-12-25): the dir-level compile builds EVERY
  # enabled hostapd-family variant SERIALLY inside one make target — observed
  # flat ~1 of 16 cores with toplevel -j16 (aarch64 first build ran 20+ min
  # on a single core) because variants are sibling apks we never collect, and
  # the SDK defconfig defaults enable ~20 of them (wpad-basic-mbedtls even as
  # =y from the target defaults; supplicant-full-mbedtls, wpad-mesh-*, plain
  # hostapd, ...). Disable the WHOLE family in .config except our pair, then
  # re-run defconfig so the trims stick and the wpad-openssl dependency
  # re-enables hostapd-common. Collected output is UNCHANGED; only the sibling
  # sweep disappears (with 2 packages left, toplevel -j can also overlap
  # hostapd-common + wpad-openssl instead of queueing 20 serial compiles).
  sed -i -E "s/^(CONFIG_PACKAGE_(hostapd|wpa-supplicant|wpad)[a-z0-9_-]*)=(y|m)/# \1 is not set/" .config
  echo "CONFIG_PACKAGE_wpad-openssl=m" >> .config
  echo "CONFIG_PACKAGE_hostapd-common=m" >> .config

  # ---- ccache (2026-12-30, user decision) --------------------------------------
  # CONFIG_CCACHE routes target compiles through the (apt) ccache symlinked
  # into staging_dir/host/bin in Step 0. CCACHE_DIR is OUTSIDE the SDK tree
  # (own workflow cache key, re-saved every run — the tree cache is immutable
  # per key, so a ccache inside it could never grow between runs). The
  # mandatory hostapd clean below then costs a cache-hit recompile instead of
  # the full 7-9 min rebuild; a changed FT patch/toolchain correctly misses.
  sed -i -E "s/^CONFIG_CCACHE=(y|m)/# CONFIG_CCACHE is not set/" .config 2>/dev/null || true
  echo "CONFIG_CCACHE=y" >> .config
  printf 'CONFIG_CCACHE_DIR="%s"\n' "$CCACHE_DIR" >> .config

  make defconfig 2>&1 | tail -1
  echo "--- hostapd-family config after trim (expect ONLY wpad-openssl + hostapd-common) ---"
  grep -E "^CONFIG_PACKAGE_(hostapd|wpa-supplicant|wpad)" .config || echo "(defconfig re-enabled neither — CHECK wpad-openssl dependency resolution)"
  grep -E "^CONFIG_CCACHE" .config || echo "(no CONFIG_CCACHE in .config — CHECK)"
  if [ "${JIDU_STAGE:-0}" = 1 ]; then
    echo "--- JIDU family config after defconfig (expect all six present) ---"
    JIDU_CFG_MISS=""
    for p in $JIDU_KMODS ipq-wifi-jiorouter_ax6000-jidu6811; do
      grep -qE "^CONFIG_PACKAGE_$p=(y|m)" .config || JIDU_CFG_MISS="$JIDU_CFG_MISS $p"
    done
    [ -z "$JIDU_CFG_MISS" ] || { echo "ERROR: JIDU packages missing from config:$JIDU_CFG_MISS"; exit 1; }
    grep -E "^CONFIG_PACKAGE_(kmod-mac80211|kmod-cfg80211|kmod-ath11k|ipq-wifi-jiorouter)" .config
  fi

  # The clean is REQUIRED every run (the FT patch re-copy + PKG_RELEASE bump
  # must re-quilt + recompile) — with ccache it no longer costs the full
  # rebuild, because the quilt-patched preprocessed sources hash-hit in the
  # object cache when the patch content is unchanged.
  make package/hostapd/clean V=s 2>&1 | tail -2
  make $BUILD_TARGETS V=sc -j"$(nproc)" 2>&1 | tee /tmp/c.log | tail -3 \
    || { echo "COMPILE FAILED — last 40 log lines:"; tail -40 /tmp/c.log; exit 1; }

  echo "--- patch application confirmation ---"
  APPLIED=$(grep -cE "Applying .*ft-defer-PTK-installation" /tmp/c.log || true)
  if [ "${APPLIED:-0}" -lt 1 ]; then echo "PATCH NOT APPLIED — ABORT"; exit 1; fi
  echo "FT patch applied ($APPLIED patch-application log lines)"

  echo "$NEW_RELEASE_NUM" > "$APKS_DIR/.newest_release"

  echo "--- collect apks (STRICT — abort before host-side prune if missing) ---"
  N=0; NOWPAD=0; NOCOMMON=0
  for f in $(find bin -name "wpad-openssl-*-r$NEW_RELEASE_NUM.apk" -o -name "hostapd-common-*-r$NEW_RELEASE_NUM.apk"); do
    cp -v "$f" "$APKS_DIR/" && N=$((N + 1))
    case "$f" in *wpad-openssl*) NOWPAD=$((NOWPAD + 1));; *hostapd-common*) NOCOMMON=$((NOCOMMON + 1));; esac
  done
  [ "$NOWPAD" -ge 1 ] && [ "$NOCOMMON" -ge 1 ] || { echo "ERROR: expected BOTH wpad-openssl AND hostapd-common r$NEW_RELEASE_NUM apks (collected wpad=$NOWPAD common=$NOCOMMON) — NOT pruning/keeping anything"; find bin -name "wpad-openssl*" -o -name "hostapd-common*" | tail -10; exit 1; }

  # ---- JIDU compile + strict collect (aarch64 stage) ----------------------------
  # mac80211 dir-level compile (variant subtargets do not exist — same lesson as
  # hostapd; the family was already staged as the hostapd hard dep above, so on
  # a warm ccache this mostly finishes stamps). Quilt apply failures abort the
  # build; the marker greps then prove the patch CONTENT is in the
  # actually-built backport source (stale-stamp paranoia — quilt prepare
  # stamps hash the patches, so a patch set change forces a re-prepare).
  if [ "${JIDU_STAGE:-0}" = 1 ]; then
    echo "--- clean + build mac80211 + ipq-wifi (JIDU) ---"
    # clean FIRST (same pattern as the hostapd flow): a previous run leaves the
    # quilt-prepared backport tree patched+stamped in build_dir; re-running
    # compile over it would quilt-fail on our re-copied patches. Wipe the stamps
    # so the patch set re-applies from scratch every run.
    make package/feeds/base/mac80211/clean V=s 2>&1 | tail -2
    make package/feeds/base/ipq-wifi/clean V=s 2>&1 | tail -2
    make package/feeds/base/mac80211/compile V=sc -j"$(nproc)" 2>&1 | tee /tmp/c2.log | tail -2 \
      || { echo "MAC80211 COMPILE FAILED — last 40 log lines:"; tail -40 /tmp/c2.log; exit 1; }
    make package/feeds/base/ipq-wifi/compile V=sc -j"$(nproc)" 2>&1 | tee /tmp/c3.log | tail -2 \
      || { echo "IPQ-WIFI COMPILE FAILED — last 40 log lines:"; tail -40 /tmp/c3.log; exit 1; }

    echo "--- patch-landing markers in the BUILT ath11k.ko ---"
    # kernel-package builds AUTOREMOVE the backport source tree post-build
    # (.autoremove stamp — the failed first run hunted for drivers/net/wireless
    # sources that no longer exist); the shipped content lives on in
    # .pkgdir/<kmod>/lib/modules/<kver>/<mod>.ko, so verify the actual module.
    # Static symbols survive in module symtab (verified live 2026-12-28).
    JIDU_KO=$(find build_dir -path "*mac80211-regular*" -name ath11k.ko 2>/dev/null | head -1)
    [ -n "$JIDU_KO" ] || JIDU_KO=$(find build_dir -name ath11k.ko 2>/dev/null | grep "/.pkgdir/kmod-ath11k/" | head -1)
    [ -n "$JIDU_KO" ] || { echo "ERROR: built ath11k.ko not found for marker check"; exit 1; }
    echo "  ko: $JIDU_KO"
    # pipefail trap (live 2026-12-28): grep -q exits at first match -> strings
    # (5MB) takes SIGPIPE -> pipeline 141 -> "marker missing" FALSE FAILURE on a
    # good build. grep -c reads ALL input (no early exit, no SIGPIPE), and its
    # zero-match exit 1 is masked by || true — the count is the test.
    for m in ath11k_dp_rx_alloc_skb ath11k_dp_rxdma_mon_buf_ring_setup ath11k_dp_profile; do
      n=$(strings "$JIDU_KO" | grep -c "$m" || true)
      [ "$n" -ge 1 ] || { echo "ERROR: JIDU marker $m NOT in built ath11k.ko — patch content missing"; exit 1; }
      echo "  marker OK: $m ($n occurrence(s))"
    done
    echo "  (quilt apply log lines for 95x: $(grep -cE "Applying .*95[0-9]-wifi-ath11k" /tmp/c2.log || true))"

    echo "--- modded-BDF content check in built ipq-wifi apk ---"
    # apk-tools v3 packages are ADB containers (ADBd magic — NOT tar; the
    # tar-based first check was unfixable). Inspect via the SDK apk adbdump:
    # per-file entries nest as dir.name + files[].name "board-2.bin" with a
    # sha256 content hash — parse the JSON and compare with our modded inputs.
    APKV3="$SDK_ROOT/staging_dir/host/bin/apk"
    WIFI_APK=$(find bin -name "ipq-wifi-jiorouter_ax6000-jidu6811-*-r$JIDU_WIFI_R.apk" | head -1)
    [ -n "$WIFI_APK" ] || { echo "ERROR: built ipq-wifi jidu6811 apk r$JIDU_WIFI_R not found for BDF check"; exit 1; }
    WIFI_DUMP=$(mktemp)
    "$APKV3" adbdump --format json "$WIFI_APK" > "$WIFI_DUMP" 2>/dev/null
    [ -s "$WIFI_DUMP" ] || { echo "ERROR: adbdump of $WIFI_APK failed"; exit 1; }
    for chk in "IPQ9574/hw1.0:board-jiorouter_ax6000-jidu6811.ipq9574" "QCN9074/hw1.0:board-jiorouter_ax6000-jidu6811.qcn9074"; do
      sub=${chk%%:*}; inp=${chk##*:}
      want=$(sha256sum "$BUILD_DIR/jidu/bdf/$inp" | cut -d" " -f1)
      BDFOK=$(python3 "$BUILD_DIR/scripts/bdf-hash-check.py" "$WIFI_DUMP" "$sub" "$want")
      case "$BDFOK" in
        Y) echo "  BDF OK: ath11k/$sub/board-2.bin sha256 == $inp ($want)" ;;
        N:*) echo "ERROR: apk ath11k/$sub/board-2.bin sha256 (${BDFOK#N:}) != modded BDF input — STOCK board shipped, src/ override did not land"; exit 1 ;;
        *) echo "ERROR: BDF check failed for ath11k/$sub ($BDFOK)"; exit 1 ;;
      esac
    done
    rm -f "$WIFI_DUMP"

    echo "--- collect JIDU apks (STRICT: version base MUST equal distfeed anchor) ---"
    JN=0; JMISS=""
    for p in $JIDU_KMODS; do
      f=$(find bin -name "$p-$JIDU_DIST_KMOD_VER_BASE-r$JIDU_MAC_R.apk" | head -1)
      if [ -n "$f" ]; then cp -v "$f" "$APKS_DIR/" && JN=$((JN + 1)); else JMISS="$JMISS $p"; fi
    done
    f=$(find bin -name "ipq-wifi-jiorouter_ax6000-jidu6811-$JIDU_DIST_IPQWIFI_VER_BASE-r$JIDU_WIFI_R.apk" | head -1)
    if [ -n "$f" ]; then cp -v "$f" "$APKS_DIR/" && JN=$((JN + 1)); else JMISS="$JMISS ipq-wifi-jidu6811"; fi
    if [ -n "$JMISS" ]; then
      echo "ERROR: JIDU apk set incomplete (missing:$JMISS) — version base mismatch vs distfeed anchor means the SDK sits on ANOTHER snapshot; refuse everything"
      echo "  wanted: kmods $JIDU_DIST_KMOD_VER_BASE-r$JIDU_MAC_R, ipq-wifi $JIDU_DIST_IPQWIFI_VER_BASE-r$JIDU_WIFI_R"
      echo "  built instead:"
      find bin -name "kmod-ath11k-ahb-*" -o -name "kmod-mac80211-*" -o -name "ipq-wifi-jiorouter_ax6000-jidu6811-*" | grep -v sha256sums | tail -15
      exit 1
    fi
    echo "$JIDU_MAC_R" > "$APKS_DIR/.jidu_kmod_release"
    echo "$JIDU_WIFI_R" > "$APKS_DIR/.jidu_ipqwifi_release"
    echo "JIDU collected $JN apks (mac80211 r$JIDU_MAC_R, ipq-wifi r$JIDU_WIFI_R)"
  fi
)

echo "--- ccache stats (post-build) ---"
ccache -s 2>/dev/null | head -6 || true

# prune superseded apk releases from apks/ (keep only the freshly built rN) —
# only when the new-release apk actually exists (guard: a failed build must
# never wipe the previous good set)
NEW_R=$(cat $APKS_DIR/.newest_release 2>/dev/null || true)
rm -f $APKS_DIR/.newest_release
if [ -n "$NEW_R" ]; then
  for p in wpad-openssl hostapd-common; do
    if ! ls $APKS_DIR/$p-*-r$NEW_R.apk >/dev/null 2>&1; then
      echo "ERROR: r$NEW_R $p apk incomplete in $APKS_DIR — refusing to prune older releases"
      exit 1
    fi
    for old in $APKS_DIR/$p-*.apk; do
      [ -e "$old" ] || continue
      case "$old" in
        *"-r$NEW_R.apk") ;;
        *) echo "pruning superseded: $old"; rm -f "$old" ;;
      esac
    done
  done
fi

# ---- JIDU set pruning (aarch64 stage): keep only the freshly built releases ---
# Same fail-safe as the wpad prune: the COMPLETE fresh set (all five kmod apks
# + the ipq-wifi device apk) must exist before any JIDU apk is pruned; a failed
# JIDU stage (no markers) keeps the previous good set untouched.
JMAC_R=$(cat $APKS_DIR/.jidu_kmod_release 2>/dev/null || true)
JWIFI_R=$(cat $APKS_DIR/.jidu_ipqwifi_release 2>/dev/null || true)
rm -f $APKS_DIR/.jidu_kmod_release $APKS_DIR/.jidu_ipqwifi_release
if [ "$ARCH" = aarch64_cortex-a53 ] && [ "$JIDU_STAGE" = 1 ] && [ -n "$JMAC_R" ] && [ -n "$JWIFI_R" ]; then
  jok=1
  for p in $JIDU_KMODS; do
    ls $APKS_DIR/$p-*-r$JMAC_R.apk >/dev/null 2>&1 || { jok=0; echo "ERROR: fresh $p r$JMAC_R apk missing — refusing to prune JIDU"; }
  done
  ls $APKS_DIR/ipq-wifi-jiorouter_ax6000-jidu6811-*-r$JWIFI_R.apk >/dev/null 2>&1 \
    || { jok=0; echo "ERROR: fresh ipq-wifi r$JWIFI_R apk missing — refusing to prune JIDU"; }
  if [ "$jok" = 1 ]; then
    for p in $JIDU_KMODS ipq-wifi-jiorouter_ax6000-jidu6811; do
      for old in $APKS_DIR/$p-*.apk; do
        [ -e "$old" ] || continue
        case "$old" in
          *"-r$JMAC_R.apk"|*"-r$JWIFI_R.apk") ;;
          *) echo "pruning superseded: $old"; rm -f "$old" ;;
        esac
      done
    done
  fi
fi

# retire wifi-scripts leftovers from apks/ (2026-12-25: wifi-scripts is
# DISTFEED-ONLY — a stale copy published to the feed would outrank distfeed
# progress forever; wpad depends on it UNPINNED). hostapd-common is
# NO LONGER retired here: it must ship with wpad as a matched pair (exact
# same-source dep pin — see Step 0.5 notes).
# Only after a verified fresh pair exists (same fail-safe as the prune).
if [ -n "$NEW_R" ] && ls $APKS_DIR/wpad-openssl-*-r$NEW_R.apk >/dev/null 2>&1; then
  for p in wifi-scripts; do
    for old in $APKS_DIR/$p-*.apk; do
      [ -e "$old" ] || continue
      echo "retiring from apks/ (distfeed supplies it now): $old"
      rm -f "$old"
    done
  done
fi

echo
echo "=== DONE; FT-fix apks in $APKS_DIR: ==="
ls -la $APKS_DIR/*.apk 2>/dev/null
