#!/bin/bash
# Rebuild the FT-fix wpad-openssl apk (openwrt PR #26652, patch file
# 9999-ft-defer-PTK-installation-for-unassociated-AP-clients.patch) against
# the CURRENT upstream hostapd feed tree, with PKG_RELEASE auto-set to ONE
# past upstream's so apk always treats our build as newer and the FT fix is
# never shadowed by an upstream release bump (gotcha from 2026-11: upstream
# bumped to r7 for an unrelated ucode fix and shadowed an identical-version
# local build; upstream has since moved to r9).
#
# FEED MODEL since 2026-12-25, revised same day: MATCHED PAIR of
# wpad-openssl + hostapd-common at one PKG_RELEASE (never wpad alone —
# apk pins same-source deps exactly, so a wpad-only feed can NEVER resolve
# when distfeed hostapd-common differs; proven live 2026-12-25: the ASU
# ImageBuilder died on "breaks: wpad-openssl-r6[hostapd-common=...r6]").
# wifi-scripts is NOT published (distfeed bumps it per content change) —
# see the Step 0.5 notes below for the rationale and the feed-pairing guard.
#
# Outputs to ./apks/ in this project folder (NOT /tmp) and prunes superseded
# apk releases there, so ib-build.sh can never pick up a stale one.
#
# Usage:
#   ./sdk-build-apks.sh                         # auto: release = upstream PKG_RELEASE + 1
#   NEW_RELEASE=r12 ./sdk-build-apks.sh         # manual override (must be > upstream's)
#   ARCH=aarch64_cortex-a53 ./sdk-build-apks.sh # qualcommbe/ipq95xx (Jio JIDU6811)
#
# The FT patch + the whole docker build block are arch-independent — only the
# SDK image / volume / bootstrap target differ per arch. Publish with
# publish-ft-feed.sh using the SAME ARCH env.
#
# JIDU EXTENSION (aarch64 only, 2026-12-28): the aarch64 run ALSO overlays the
# JIDU6811 Wi-Fi improvements from SahilB69/jidu6j11-openwrt as apks (inputs
# live in jidu/ next to this script):
#   - ath11k stability patches 957-959 (private RxDMA page-frag caches, lazy
#     monitor buffers, DP-ring scaling) into package/kernel/mac80211/patches/
#     ath11k/  -> kmod-mac80211/cfg80211/ath11k/ath11k-ahb/ath11k-pci family
#     at PKG_RELEASE+1. Built from the SDK-PINNED mac80211 tree, deliberately
#     NOT the live-main overlay: kmods must bind the SDK kernel EXACTLY, and
#     the Step-0 volume refresh is what keeps SDK == current snapshot. Upstream
#     patches/ath11k currently ends at 956; the stage aborts on slot collision
#     (renumber if upstream grows into 957+, hostapd-9999 lesson).
#   - modded 6811 BDFs staged as package-local src/ into package/firmware/
#     ipq-wifi (upstream board data now comes from the qca-wireless.git
#     PKG_SOURCE — the package git dir is Makefile-only; Build/Prepare/Default
#     copies ./src/. over the unpacked source, overriding the stock 6811
#     boards; the Makefile comment claiming a files/ dir is STALE) ->
#     ipq-wifi-jiorouter_ax6000-jidu6811 at PKG_RELEASE+1, apk-internal
#     board-2.bin md5-checked against our inputs.
#   - 960 (DFS-strip) / 961 (2.4G rule widening) are LOCAL-TEST-ONLY by their
#     own author and live in jidu/patches-ath11k-optional/ — opt in by moving
#     them into patches-ath11k/. Not applied by default.
# Version anchoring (fail closed): every aarch64 run fetches the CURRENT
# upstream snapshot indexes (target kmods + target packages feeds) and requires
# our build to reproduce the distfeed version bases EXACTLY (kernel string for
# kmods; date~hash for ipq-wifi) — a mismatch means the SDK volume sits on a
# different snapshot than live upstream, and a mismatched kmod in the feed
# would silently fall back to distfeed ones in the IB. The full 5-kmod family
# ships as one matched set (same source tree, one release).
set -e

# CI port (2026-12-29, cooldroid/openwrt-feed): runs on GitHub Actions runners
# AND on the Mac. Differences from the router-upgrade original:
#   - BUILD_DIR = this repo root (self-locating, not the Mac path)
#   - signing private key comes from FT_FIX_PRIVATE_KEY_FILE (the workflow
#     writes the Actions secret FT_FIX_PRIVATE_KEY there); local fallback =
#     keys/ft-fix-private.pem (never committed — public repo)
#   - on CI every run bootstraps a FRESH SDK volume (runner volumes never
#     persist) — the SDK-volume-staleness failure class cannot occur in CI;
#     the Step-0 digest check naturally always refreshes there
#   - the aarch64 JIDU anchor dump runs on THIS run bootstrapped SDK volume
#     (Step 0 precedes Step 0.6 here), not a resident mt7621 volume
#   - md5sum everywhere (Linux host), never the macOS md5 -q form
BUILD_DIR="$(cd "$(dirname "$0")" && pwd)"
NEW_RELEASE=${NEW_RELEASE:-auto}               # 'auto' or manual rN (digits, 'r' optional)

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
    SDK_VOLUME=openwrt-mt7621-sdk
    SDK_IMAGE=openwrt/sdk:ramips-mt7621-SNAPSHOT
    SDK_TARGET=ramips/mt7621
    ;;
  aarch64_cortex-a53)
    SDK_VOLUME=openwrt-ipq95xx-sdk
    SDK_IMAGE=openwrt/sdk:qualcommbe-ipq95xx-SNAPSHOT
    SDK_TARGET=qualcommbe/ipq95xx
    ;;
  *)
    echo "ERROR: unknown ARCH=$ARCH (supported: mipsel_24kc, aarch64_cortex-a53)"
    exit 1
    ;;
esac
APKS_DIR=$BUILD_DIR/apks/$ARCH

mkdir -p $APKS_DIR
# CI (2026-12-29): the GitHub runner user is uid 1001 while the SDK container
# builds as buildbot uid 1000 — bind mounts apply REAL Linux perms (the Mac
# Docker Desktop VM relaxed them, so this never bit locally). The container
# WRITES the collected apks into /out, so the dir must be buildbot-writable.
chmod 777 $APKS_DIR 2>/dev/null || true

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
# block is docker-less and cheap, so the known pairing-drift failure mode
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
trap 'rm -f "$MAIN_TGZ_HOST"; rm -rf "${JIDU_DOCKER_TMP:-/nonexistent}"' EXIT
curl -fsSL https://codeload.github.com/openwrt/openwrt/tar.gz/refs/heads/main -o "$MAIN_TGZ_HOST" \
  || { echo "ERROR: could not fetch openwrt main tarball"; exit 1; }
# CI: mktemp creates 600 <runner-uid>; the build container reads /main.tgz as
# buildbot (uid 1000) — real Linux perms apply on runner bind mounts (Mac VM
# relaxed them invisibly for months).
chmod 644 "$MAIN_TGZ_HOST"
python3 "$BUILD_DIR/scripts/feed-pairing-guard.py" "$MAIN_TGZ_HOST" \
  || { echo "ERROR: feed-pairing guard FAILED — see above"; exit 1; }


# ---- Step 0: SDK volume bootstrap (2026-12-11; CI-positioned 2026-12-29) -------
# Runs BEFORE Step 0.6 here because CI has no pre-existing volumes: aarch64
# anchor dumps need this bootstrapped volume for the adbdump host binary.
# The openwrt/sdk docker IMAGE is only a BOOTSTRAPPER: the actual SDK lives in
# the per-arch SDK volume (openwrt-mt7621-sdk / openwrt-ipq95xx-sdk; the image
# downloads the CURRENT snapshot SDK from downloads.openwrt.org into the
# volume). A stale volume breaks hostapd builds: the overlaid live-main hostapd
# quilt patches can reference nl80211 UAPI enums that an older volume mac80211
# staging header does not export yet (2026-12-11: hostapd r4 patches use
# NL80211_CMD_BROADCAST_TWT_CREATED etc. — driver_nl80211_event.c failed on the
# 3-week-old volume; the toolchain has also moved gcc-14.4.0 -> gcc-15.3.0).
# Same lesson class as the wifi-scripts companion: overlaying live main
# REQUIRES the build env to keep up. On CI the volume starts EMPTY unless the
# workflow restored the Actions-cache volume (sdk-volume-cache.sh) — the
# decision logic below never keeps a volume whose image + snapshot stamps do
# not match the current ones (fail closed: cache miss = cold bootstrap).
if [ "${SDK_SKIP_PULL:-0}" = 1 ]; then
  echo "=== skipping docker pull (SDK_SKIP_PULL=1; image already pulled by cache restore) ==="
else
  echo "=== pulling latest SDK image: $SDK_IMAGE ==="
  docker pull -q "$SDK_IMAGE" || echo "WARNING: docker pull failed — using local image"
fi
SDK_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "$SDK_IMAGE" 2>/dev/null || echo "")
SDK_META=$(docker run --rm --user root --entrypoint bash -v "$SDK_VOLUME":/sdk:ro "$SDK_IMAGE" -c '
  if [ -f /sdk/rules.mk ]; then echo yes; else echo no; fi
  tr -d "\r\n" < /sdk/.build_image_id 2>/dev/null || true; echo
  tr -d "\r\n" < /sdk/.sdk_snapshot 2>/dev/null || true; echo
' 2>/dev/null || printf 'no\n\n\n')
SDK_INITED=$(printf '%s\n' "$SDK_META" | sed -n '1p')
SDK_VOL_IMAGE_ID=$(printf '%s\n' "$SDK_META" | sed -n '2p')
SDK_VOL_SNAP=$(printf '%s\n' "$SDK_META" | sed -n '3p')
# Decision precedence (2026-12-29, same-day revision): the .sdk_snapshot
# stamp is AUTHORITATIVE on CI (SDK_CURRENT_SNAPSHOT set) — it pins
# everything that is IN the volume (SDK tree, headers, build stamps follow
# the upstream snapshot); the docker IMAGE is only the bootstrapper/toolbox.
# An image rebuild with the same version_code is a KEEP, not a refresh:
# image ids move independently of version_code and Actions caches are
# immutable (same key never overwritten), so rating the image check ahead of
# the snapshot — or keying the cache on the image id — would leave an entry
# that restores + wipes + re-bootstraps on EVERY run until version_code
# moves. The Mac resident-volume flow (no SDK_CURRENT_SNAPSHOT) keeps the
# image-id guard — there it stands in for "the downloadable SDK may have
# moved" (the 2026-12-11 lesson, before the snapshot stamp existed).
if [ "$SDK_INITED" != "yes" ]; then
  echo "SDK volume not present on this machine — will bootstrap (normal on CI runners: volumes never persist between jobs)"
  VOL_ACTION=bootstrap
elif [ -n "${SDK_CURRENT_SNAPSHOT:-}" ]; then
  # CI: snapshot stamp is the sole authority
  if [ "$SDK_VOL_SNAP" != "$SDK_CURRENT_SNAPSHOT" ]; then
    echo "volume snapshot stamp ($SDK_VOL_SNAP) != current upstream snapshot ($SDK_CURRENT_SNAPSHOT) — will refresh"
    VOL_ACTION=refresh
  else
    echo "SDK volume current — keeping (snapshot stamp matches)"
    if [ -n "$SDK_IMAGE_ID" ] && [ "$SDK_VOL_IMAGE_ID" != "$SDK_IMAGE_ID" ]; then
      echo "  note: image id changed since bootstrap — informational only (image = bootstrapper/toolbox; volume contents are pinned by the snapshot stamp)"
    fi
    VOL_ACTION=keep
  fi
elif [ -n "$SDK_IMAGE_ID" ] && [ "$SDK_VOL_IMAGE_ID" != "$SDK_IMAGE_ID" ]; then
  echo "SDK image changed since the volume was bootstrapped — will refresh (Mac resident-volume guard, 2026-12-11)"
  VOL_ACTION=refresh
else
  echo "SDK volume current — keeping"
  VOL_ACTION=keep
fi
if [ "$VOL_ACTION" != "keep" ]; then
  echo "=== REFRESHING SDK volume (wipe + bootstrap current snapshot SDK) ==="
  docker volume rm -f $SDK_VOLUME >/dev/null 2>&1 || true
  docker volume create $SDK_VOLUME >/dev/null
  # seed bootstrapper bits (keys + setup.sh) into the volume, owned by uid
  # 1000 = buildbot (the image entrypoint gosu-drops to buildbot, so volume
  # files must be buildbot-writable). --entrypoint bash bypasses the gosu so
  # the seeding copy can run as root.
  # KEY UNIFICATION (2026-12-25, CI 2026-12-29): every per-volume SDK bootstrap
  # generates its OWN signing keypair (proven live: the fresh ipq95xx volume
  # built aarch64 apks that failed the mkndx verify with UNTRUSTED — the same
  # trap waits on any volume refresh or fresh CI volume). EVERY volume — any
  # arch, at seed time — is overwritten with the CANONICAL pair (public half
  # committed at keys/ft-fix-public.pem; private half from
  # FT_FIX_PRIVATE_KEY_FILE = Actions secret or local keyring), so one
  # deployed trust root (ft-fix.pem) covers every arch forever.
  docker run --rm --user root --entrypoint bash -v $SDK_VOLUME:/vol -v $BUILD_DIR:/cust:ro \
    -v "$FT_FIX_PRIVATE_KEY_FILE":/priv.pem:ro \
    -e SDK_IMAGE_ID="$SDK_IMAGE_ID" $SDK_IMAGE \
    -c 'cp -a /builder/. /vol/ && printf "%s" "$SDK_IMAGE_ID" > /vol/.build_image_id; cp /priv.pem /vol/private-key.pem; cp -a /cust/keys/ft-fix-public.pem /vol/public-key.pem; chown -R 1000:1000 /vol'
  # bootstrap: download + verify + unpack the current snapshot SDK (runs via
  # the image entrypoint as buildbot)
  docker run --rm -e TARGET=$SDK_TARGET -e VERSION_PATH=snapshots \
    -e DOWNLOAD_FILE='openwrt-sdk-.*x86_64\.tar\.zst' \
    -v $SDK_VOLUME:/builder $SDK_IMAGE \
    bash -ec 'cd /builder; bash setup.sh >/tmp/su.log 2>&1 || { echo "SDK BOOTSTRAP FAILED"; tail -20 /tmp/su.log; exit 1; }; tail -3 /tmp/su.log'
  echo "  (any \"removed 'sha256sums…'\" lines above are setup.sh deleting the downloaded"
  echo "   SDK tarball + its checksum files after verify+unpack — expected post-unpack"
  echo "   cleanup, NOT data loss)"
  # snapshot stamp (Actions-cache id, 2026-12-29): the workflow keys the SDK
  # volume cache on the upstream snapshot version_code (image id deliberately
  # NOT in the key — it moves independently of version_code and Actions
  # caches are immutable) and validates restored volumes against this stamp;
  # it is written here so a bootstrapped volume can be cached and later
  # verified. CI only — unset on local Mac runs (image-digest logic alone
  # applies there, as before).
  if [ -n "${SDK_CURRENT_SNAPSHOT:-}" ]; then
    docker run --rm --user root --entrypoint bash -e SNAP="$SDK_CURRENT_SNAPSHOT" -v "$SDK_VOLUME":/b "$SDK_IMAGE" \
      -c 'printf "%s" "$SNAP" > /b/.sdk_snapshot'
  fi
  echo "=== SDK volume refreshed (current snapshot SDK in place) ==="
fi

# ---- Step 0.6 (aarch64 only, 2026-12-28): JIDU inputs + upstream anchors ------
# For the JIDU aarch64 run: verify the overlay inputs exist, then anchor the
# CURRENT upstream snapshot state so the in-docker build can (a) target a
# release one past the distfeed and (b) fail closed unless the SDK reproduces
# the live distfeed version bases (stale-volume guard — a mismatched kmod
# version base would silently fall back to distfeed kmods inside the IB).
# The anchor dump runs on THIS run bootstrapped SDK volume (any volume apk
# works; adbdump is arch-agnostic — same model as publish-feed.sh signing;
# CI-positioned 2026-12-29: Step 0 always precedes this on runners).
JIDU_STAGE=0
JIDU_DOCKER_TMP=""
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
  for f in "$JIDU_DIR"/patches-ath11k/*.patch; do
    head -1 "$f" | grep -q "^From " || { echo "ERROR: $f looks malformed (no From header)"; exit 1; }
  done
  if ls "$JIDU_DIR"/patches-ath11k-optional/*.patch >/dev/null 2>&1; then
    echo "NOTE: opt-in JIDU patches NOT applied (LOCAL-TEST-ONLY regulatory hacks; move into patches-ath11k/ to include):"
    ls "$JIDU_DIR"/patches-ath11k-optional/
  fi

  JIDU_DOCKER_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ft-jidu.XXXXXX")
  # CI: mktemp -d is 700 <runner-uid>; the adbdump container runs as buildbot
  # (uid 1000) and must traverse + read /anchors (real perms on Linux mounts).
  chmod 755 "$JIDU_DOCKER_TMP"
  echo "=== JIDU anchors: current upstream snapshot state ==="
  curl -fsSL "https://downloads.openwrt.org/snapshots/targets/qualcommbe/ipq95xx/profiles.json" \
    -o "$JIDU_DOCKER_TMP/profiles.json" || { echo "ERROR: could not fetch qualcommbe profiles.json"; exit 1; }
  JIDU_KMETA=$(python3 - "$JIDU_DOCKER_TMP/profiles.json" <<'PYEOF'
import json, sys
k = json.load(open(sys.argv[1]))["linux_kernel"]
print(k["release"]); print(k["version"]); print(k["vermagic"])
PYEOF
)
  JIDU_KREL=$(printf %s\\n "$JIDU_KMETA" | sed -n 1p)
  JIDU_KVER=$(printf %s\\n "$JIDU_KMETA" | sed -n 2p)
  JIDU_VERMAGIC=$(printf %s\\n "$JIDU_KMETA" | sed -n 3p)
  [ -n "$JIDU_VERMAGIC" ] || { echo "ERROR: could not read kernel vermagic from profiles.json"; exit 1; }
  JIDU_KMODS_URL="https://downloads.openwrt.org/snapshots/targets/qualcommbe/ipq95xx/kmods/$JIDU_KVER-$JIDU_KREL-$JIDU_VERMAGIC/packages.adb"
  JIDU_TGT_URL="https://downloads.openwrt.org/snapshots/targets/qualcommbe/ipq95xx/packages/packages.adb"
  curl -fsSL "$JIDU_KMODS_URL" -o "$JIDU_DOCKER_TMP/kmods.adb" || { echo "ERROR: kmods index fetch failed: $JIDU_KMODS_URL"; exit 1; }
  curl -fsSL "$JIDU_TGT_URL" -o "$JIDU_DOCKER_TMP/target.adb" || { echo "ERROR: target feed index fetch failed"; exit 1; }
  docker run --rm --user root --entrypoint bash \
    -v "$SDK_VOLUME":/builder:ro -v "$JIDU_DOCKER_TMP":/anchors \
    "$SDK_IMAGE" -ec '
      /builder/staging_dir/host/bin/apk adbdump --format json /anchors/kmods.adb > /anchors/kmods.json 2>/dev/null
      /builder/staging_dir/host/bin/apk adbdump --format json /anchors/target.adb > /anchors/target.json 2>/dev/null
    ' || { echo "ERROR: adbdump of kmods/target index failed"; exit 1; }
  JIDU_ANCHORS=$(python3 - "$JIDU_DOCKER_TMP/kmods.json" "$JIDU_DOCKER_TMP/target.json" "$JIDU_KMODS" <<'PYEOF'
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
  JIDU_VERSION_CODE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version_code"])' "$JIDU_DOCKER_TMP/profiles.json" 2>/dev/null || true)
  echo "ASU pin (hard constraint — kmods anchor this exact snapshot): version_code=${JIDU_VERSION_CODE:-unknown}"
fi




# ---- Step 0.7: signing-key asserts (2026-12-25; assert-only since 2026-12-29) ---
# The seed step places the canonical pair (FT_FIX_PRIVATE_KEY_FILE +
# keys/ft-fix-public.pem) into every volume at seed time; on CI the volume is
# ALWAYS fresh, so this step only ASSERTS the two proven failure modes instead
# of re-copying: (a) buildbot (uid 1000) can read the private key (perm trap
# from sdk-build-dec25-5: root-owned 600 pems -> "Failed to load signing key:
# Permission denied" ~40 min into a build), and (b) the volume public key
# equals the canonical public key (drift = apks signed with a per-volume
# keypair = UNTRUSTED on routers + ASU).
VOL_PUB_LINE=$(docker run --rm --user 1000:1000 --entrypoint bash -v "$SDK_VOLUME":/vol:ro "$SDK_IMAGE" -ec '
  cat /vol/private-key.pem > /dev/null
  md5sum /vol/public-key.pem
') \
  || { echo "ERROR: key check: buildbot (uid 1000) cannot read the volume private-key.pem or public-key.pem — fix perms"; exit 1; }
VOL_PUB_MD5=$(printf '%s\n' "$VOL_PUB_LINE" | cut -d" " -f1)
[ -n "$VOL_PUB_MD5" ] && [ "$VOL_PUB_MD5" = "$(md5sum "$BUILD_DIR/keys/ft-fix-public.pem" | cut -d" " -f1)" ] \
  || { echo "ERROR: key check failed (volume public key != keys/ft-fix-public.pem)"; exit 1; }
echo "signing keys verified: buildbot-readable, volume public key == keys/ft-fix-public.pem"

echo "=== building FT apks (release: $NEW_RELEASE) in SDK volume ==="
docker run --rm \
  -e NEW_RELEASE=$NEW_RELEASE \
  -e VOL_ACTION=$VOL_ACTION \
  -e PATCH_NAME=$(basename "$PATCH_FILE") \
  -e JIDU_STAGE=$JIDU_STAGE \
  -e "JIDU_KMODS=$JIDU_KMODS" \
  -e "JIDU_DIST_KMOD_VER_BASE=$JIDU_DIST_KMOD_VER_BASE" \
  -e JIDU_DIST_KMOD_REL=${JIDU_DIST_KMOD_REL:-0} \
  -e "JIDU_DIST_IPQWIFI_VER_BASE=$JIDU_DIST_IPQWIFI_VER_BASE" \
  -e JIDU_DIST_IPQWIFI_REL=${JIDU_DIST_IPQWIFI_REL:-0} \
  -v $SDK_VOLUME:/builder \
  -v $BUILD_DIR:/cust:ro \
  -v "$MAIN_TGZ_HOST":/main.tgz:ro \
  -v $APKS_DIR:/out \
  $SDK_IMAGE \
  bash -ec '
cd /builder
set -o pipefail

find_hostapd() {
  local d=feeds/base_root/package/network/services/hostapd
  [ -d "$d" ] || d=$(find feeds -maxdepth 6 -type d -name hostapd -path "*network/services*" | head -1)
  echo "$d"
}

# Undo any local edits left by a previous run BEFORE feeds update, so the git
# pull never trips over a dirty PKG_RELEASE Makefile, and again after, so we
# always read pristine upstream state.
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
}

sanitize
# Only the base feed carries hostapd, mac80211, ipq-wifi, and their deps.
# On a warm cache hit (VOL_ACTION=keep) with base already installed, skip
# feeds update/install altogether — hostapd is overwritten from /main.tgz
# below, and mac80211/ipq-wifi must remain pinned to the snapshot commit.
NEED_FEEDS=1
if [ "${VOL_ACTION:-}" = keep ] && [ -e package/feeds/base/hostapd ]; then
  if [ "${JIDU_STAGE:-0}" != 1 ] || { [ -e package/feeds/base/mac80211 ] && [ -e package/feeds/base/ipq-wifi ]; }; then
    NEED_FEEDS=0
  fi
fi
if [ "$NEED_FEEDS" = 1 ]; then
  echo "--- feeds update + install (base feed only) ---"
  ./scripts/feeds update base 2>&1 | tail -2
  ./scripts/feeds install -a -p base 2>&1 | tail -2
else
  echo "--- feeds update skipped (warm volume already has base feed installed) ---"
fi

HOSTAPD_DIR=$(find_hostapd)
[ -n "$HOSTAPD_DIR" ] && [ -d "$(dirname "$HOSTAPD_DIR")" ] || { echo "ERROR: hostapd feed dir not found"; exit 1; }
echo "hostapd dir: $HOSTAPD_DIR"

# The SDK feed revisions are PINNED to the SDK image build date (stale by
# weeks). Replace the hostapd package dir with the current openwrt/main copy
# (host-side-fetched tarball, mounted at /main.tgz by Step 0.5) so we build
# the CURRENT upstream patch set and auto-detect the CURRENT release.
# NOTE: do NOT sanitize() (git-restore) after this — it would undo the overlay.
MAIN_TGZ=/main.tgz

echo "--- overlay hostapd package dir from openwrt/main (SDK feed is revision-pinned) ---"
rm -rf "$HOSTAPD_DIR"
mkdir -p "$HOSTAPD_DIR"
tar -xzf "$MAIN_TGZ" --wildcards --strip-components=5 -C "$HOSTAPD_DIR" "*/package/network/services/hostapd/*" \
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
# Companion resurrection path: sdk-build-apks.sh.trio-20261225 backup +
# memory wifi-scripts-companion-requirement.

CUR=$(sed -n "s/^PKG_RELEASE:=\([0-9][0-9]*\)\$/\1/p" "$HOSTAPD_DIR/Makefile" | head -1)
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
cp "/cust/$PATCH_NAME" "$HOSTAPD_DIR"/patches/
sed -i "s/^PKG_RELEASE:=[0-9]*/PKG_RELEASE:=$NEW_RELEASE_NUM/" "$HOSTAPD_DIR"/Makefile
grep "^PKG_RELEASE" "$HOSTAPD_DIR"/Makefile

# ---- JIDU overlay (aarch64 stage; JIDU_STAGE env = 1) --------------------------
# Staged BEFORE any compile. wpad is USERSPACE — it does NOT build the kmod
# family; the mac80211 dir-level compile below is what builds it. Sources stay
# SDK-PINNED via feeds update (kmods bind the SDK kernel exactly; the Step-0
# volume refresh is what keeps those current — the live-main overlay is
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
  for p in /cust/jidu/patches-ath11k/*.patch; do
    b=$(basename "$p")
    if [ -e "$JIDU_MAC/patches/ath11k/$b" ]; then
      echo "ERROR: slot collision — upstream already owns patches/ath11k/$b (renumber the JIDU patches)"
      exit 1
    fi
    cp "$p" "$JIDU_MAC/patches/ath11k/" && JIDU_NPATCH=$((JIDU_NPATCH + 1))
  done
  echo "JIDU ath11k patches staged: $JIDU_NPATCH"
  mkdir -p "$JIDU_WIFI/src"
  cp /cust/jidu/bdf/board-jiorouter_ax6000-jidu6811.ipq9574 "$JIDU_WIFI/src/"
  cp /cust/jidu/bdf/board-jiorouter_ax6000-jidu6811.qcn9074 "$JIDU_WIFI/src/"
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
# SDK — "No rule to make target" (the old comment about variant subtargets
# was wrong for hostapd). The dir-level compile is the only proven path.
# Sibling variants are NOT compiled anymore though: the variant trim above
# config-disables the whole hostapd family except wpad-openssl +
# hostapd-common (the serial sibling sweep was the flat-1-core CPU bottleneck
# observed live 2026-12-25 — see the trim comment for details). As long as
# the FT patch is correctly slotted (9999), siblings quilt fine when the
# trim is ever lifted (2026-12-09 lesson).
# Do NOT probe targets with make -n (always exits nonzero on the SDK stamp
# bookkeeping — 2026-12-09 lesson).
BUILD_TARGETS="package/feeds/base/hostapd/compile"
echo "--- building: $BUILD_TARGETS ---"

# Fresh SDK volume has no .config (the SDK tarball ships none): the toplevel
# .config rule would try to launch menuconfig non-interactively and die with
# Error 2 (2026-12-11). Ensure a defconfig with our package selections first.
if [ ! -f .config ] || ! grep -q "^CONFIG_HAVE_DOT_CONFIG=y" .config; then
  make defconfig >/dev/null 2>&1 || true
fi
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
sed -i -E "s/^(CONFIG_PACKAGE_(hostapd|wpa-supplicant|wpad|wpa-cli|eapol-test)[a-z0-9_-]*)=(y|m)/# \1 is not set/" .config
for p in hostapd-utils wpa-cli eapol-test eapol-test-openssl eapol-test-wolfssl eapol-test-mbedtls; do
  grep -q "^# CONFIG_PACKAGE_${p} is not set" .config || echo "# CONFIG_PACKAGE_${p} is not set" >> .config
done
# JIDU trim (aarch64): drop smallbuffers (ath10k-only second mac80211 backport
# build), virtual hwsim, and the five non-6811 ipq-wifi board packages.
if [ "${JIDU_STAGE:-0}" = 1 ]; then
  for p in kmod-ath10k-smallbuffers kmod-mac80211-hwsim \
           ipq-wifi-jiorouter_ax6000-jidu6111 ipq-wifi-jiorouter_ax6000-jidu6411 \
           ipq-wifi-jiorouter_ax6000-jidu6611 ipq-wifi-jiorouter_ax6000-jidu6711 \
           ipq-wifi-jiorouter_ax6000-jidu6911; do
    sed -i -E "s/^CONFIG_PACKAGE_${p}=(y|m)/# CONFIG_PACKAGE_${p} is not set/" .config
    grep -q "^# CONFIG_PACKAGE_${p} is not set" .config || echo "# CONFIG_PACKAGE_${p} is not set" >> .config
  done
fi
echo "CONFIG_PACKAGE_wpad-openssl=m" >> .config
echo "CONFIG_PACKAGE_hostapd-common=m" >> .config
make defconfig 2>&1 | tail -1
echo "--- hostapd-family config after trim (expect ONLY wpad-openssl + hostapd-common) ---"
grep -E "^CONFIG_PACKAGE_(hostapd|wpa-supplicant|wpad|wpa-cli|eapol-test)" .config || echo "(defconfig re-enabled neither — CHECK wpad-openssl dependency resolution)"
if [ "${JIDU_STAGE:-0}" = 1 ]; then
  echo "--- JIDU family config after defconfig (expect all six present, no smallbuffers/hwsim/extra boards) ---"
  JIDU_CFG_MISS=""
  for p in $JIDU_KMODS ipq-wifi-jiorouter_ax6000-jidu6811; do
    grep -qE "^CONFIG_PACKAGE_$p=(y|m)" .config || JIDU_CFG_MISS="$JIDU_CFG_MISS $p"
  done
  [ -z "$JIDU_CFG_MISS" ] || { echo "ERROR: JIDU packages missing from config:$JIDU_CFG_MISS"; exit 1; }
  grep -E "^CONFIG_PACKAGE_(kmod-mac80211|kmod-cfg80211|kmod-ath11k|kmod-ath10k-smallbuffers|ipq-wifi-jiorouter)" .config
fi

# Build mac80211 BEFORE hostapd on aarch64: hostapd declares
# PKG_BUILD_DEPENDS:=mac80211, so building patched mac80211 once up front
# ensures hostapd reuses its staging headers + stamps instead of building
# mac80211 and then cleaning/rebuilding it a second time.
if [ "${JIDU_STAGE:-0}" = 1 ]; then
  echo "--- clean + build mac80211 (JIDU; runs before hostapd so it builds once) ---"
  make package/feeds/base/mac80211/clean V=s 2>&1 | tail -2
  make package/feeds/base/mac80211/compile V=sc -j"$(nproc)" 2>&1 | tee /tmp/c2.log | tail -3 \
    || { echo "MAC80211 COMPILE FAILED — last 40 log lines:"; tail -40 /tmp/c2.log; exit 1; }
  echo "--- mac80211 build timings ---"
  grep "^time: " /tmp/c2.log || true
fi

make package/hostapd/clean V=s 2>&1 | tail -2
make $BUILD_TARGETS V=sc -j"$(nproc)" 2>&1 | tee /tmp/c.log | tail -3 \
  || { echo "COMPILE FAILED — last 40 log lines:"; tail -40 /tmp/c.log; exit 1; }
echo "--- hostapd build timings ---"
grep "^time: " /tmp/c.log || true

echo "--- patch application confirmation ---"
APPLIED=$(grep -cE "Applying .*ft-defer-PTK-installation" /tmp/c.log || true)
if [ "${APPLIED:-0}" -lt 1 ]; then echo "PATCH NOT APPLIED — ABORT"; exit 1; fi
echo "FT patch applied ($APPLIED patch-application log lines)"

echo "$NEW_RELEASE_NUM" > /out/.newest_release

echo "--- collect apks (STRICT — abort before host-side prune if missing) ---"
N=0; NOWPAD=0; NOCOMMON=0
for f in $(find bin -name "wpad-openssl-*-r$NEW_RELEASE_NUM.apk" -o -name "hostapd-common-*-r$NEW_RELEASE_NUM.apk"); do
  cp -v "$f" /out/ && N=$((N + 1))
  case "$f" in *wpad-openssl*) NOWPAD=$((NOWPAD + 1));; *hostapd-common*) NOCOMMON=$((NOCOMMON + 1));; esac
done
[ "$NOWPAD" -ge 1 ] && [ "$NOCOMMON" -ge 1 ] || { echo "ERROR: expected BOTH wpad-openssl AND hostapd-common r$NEW_RELEASE_NUM apks (collected wpad=$NOWPAD common=$NOCOMMON) — NOT pruning/keeping anything"; find bin -name "wpad-openssl*" -o -name "hostapd-common*" | tail -10; exit 1; }

# ---- JIDU ipq-wifi compile + verify + strict collect (aarch64 stage) ----------
# mac80211 was already cleaned + built once above (before hostapd/compile).
if [ "${JIDU_STAGE:-0}" = 1 ]; then
  echo "--- clean + build ipq-wifi (JIDU) ---"
  make package/feeds/base/ipq-wifi/clean V=s 2>&1 | tail -2
  make package/feeds/base/ipq-wifi/compile V=sc -j"$(nproc)" 2>&1 | tee /tmp/c3.log | tail -3 \
    || { echo "IPQ-WIFI COMPILE FAILED — last 40 log lines:"; tail -40 /tmp/c3.log; exit 1; }
  echo "--- ipq-wifi build timings ---"
  grep "^time: " /tmp/c3.log || true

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
  APKV3=/builder/staging_dir/host/bin/apk
  WIFI_APK=$(find bin -name "ipq-wifi-jiorouter_ax6000-jidu6811-*-r$JIDU_WIFI_R.apk" | head -1)
  [ -n "$WIFI_APK" ] || { echo "ERROR: built ipq-wifi jidu6811 apk r$JIDU_WIFI_R not found for BDF check"; exit 1; }
  WIFI_DUMP=$(mktemp)
  $APKV3 adbdump --format json "$WIFI_APK" > "$WIFI_DUMP" 2>/dev/null
  [ -s "$WIFI_DUMP" ] || { echo "ERROR: adbdump of $WIFI_APK failed"; exit 1; }
  for chk in "IPQ9574/hw1.0:board-jiorouter_ax6000-jidu6811.ipq9574" "QCN9074/hw1.0:board-jiorouter_ax6000-jidu6811.qcn9074"; do
    sub=${chk%%:*}; inp=${chk##*:}
    want=$(sha256sum "/cust/jidu/bdf/$inp" | cut -d" " -f1)
    # checker as a MOUNTED file (scripts/ ships with /cust) — heredocs bring
    # quoting hazards into this single-quoted docker block (apostrophe trap)
    BDFOK=$(python3 /cust/scripts/bdf-hash-check.py "$WIFI_DUMP" "$sub" "$want")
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
    if [ -n "$f" ]; then cp -v "$f" /out/ && JN=$((JN + 1)); else JMISS="$JMISS $p"; fi
  done
  f=$(find bin -name "ipq-wifi-jiorouter_ax6000-jidu6811-$JIDU_DIST_IPQWIFI_VER_BASE-r$JIDU_WIFI_R.apk" | head -1)
  if [ -n "$f" ]; then cp -v "$f" /out/ && JN=$((JN + 1)); else JMISS="$JMISS ipq-wifi-jidu6811"; fi
  if [ -n "$JMISS" ]; then
    echo "ERROR: JIDU apk set incomplete (missing:$JMISS) — version base mismatch vs distfeed anchor means the SDK volume sits on ANOTHER snapshot; refuse everything"
    echo "  wanted: kmods $JIDU_DIST_KMOD_VER_BASE-r$JIDU_MAC_R, ipq-wifi $JIDU_DIST_IPQWIFI_VER_BASE-r$JIDU_WIFI_R"
    echo "  built instead:"
    find bin -name "kmod-ath11k-ahb-*" -o -name "kmod-mac80211-*" -o -name "ipq-wifi-jiorouter_ax6000-jidu6811-*" | grep -v sha256sums | tail -15
    exit 1
  fi
  echo "$JIDU_MAC_R" > /out/.jidu_kmod_release
  echo "$JIDU_WIFI_R" > /out/.jidu_ipqwifi_release
  echo "JIDU collected $JN apks (mac80211 r$JIDU_MAC_R, ipq-wifi r$JIDU_WIFI_R)"
fi
'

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
# DISTFEED-ONLY — a stale copy published to the CT-106 feed would outrank
# distfeed progress forever; wpad depends on it UNPINNED). hostapd-common is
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

chown -R $(id -u):$(id -g) $APKS_DIR 2>/dev/null || true
echo
echo "=== DONE; FT-fix apks in $APKS_DIR: ==="
ls -la $APKS_DIR/*.apk 2>/dev/null
