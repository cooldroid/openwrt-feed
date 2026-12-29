#!/bin/bash
# sdk-volume-cache.sh (2026-12-29, cooldroid/openwrt-feed) — GitHub Actions
# cache adapter for the per-arch SDK docker volume (what the openwrt/sdk
# image BOOTSTRAPS: SDK tree + feeds + build stamps).
#
# WHY cache the volume: the volume carries build_dir stamps for everything
# the dir-level hostapd compile leans on (the ~1100-kmod mac80211 backport
# sweep, openssl, toolchain staging). A cache hit turns the next run into a
# WARM build — feeds incremental, only hostapd cleans + recompiles (measured
# cold split: compile 14.5 of 18 min, and the sweep is most of it). This buys
# back exactly the iteration pattern CI has been paying full price for (the
# 3-run failure ladders, FT patch sessions, aarch64 bring-up).
#
# CACHE POLICY (fail closed — the 2026-12-11 staleness lesson):
#   key = arch + upstream snapshot version_code (image id deliberately NOT
#   in the key: image ids move independently of version_code and Actions
#   caches are immutable — an image bump inside a key would leave an entry
#   that restores + wipes + cold-bootstraps every run until version_code
#   moves). The snapshot stamp pins everything IN the volume (SDK tree,
#   headers, build stamps) and is re-validated after unpack. A corrupted or
#   mislabeled tgz wipes into a cold bootstrap, never into a stale build.
#   There is deliberately NO restore-keys prefix/age fallback: anything
#   older than the current snapshot is the SDK-staleness class (old mac80211
#   staging headers vs live-main hostapd quilt patches). A miss costs the
#   normal cold bootstrap.
#   Honest hit window: openwrt main commits bump version_code roughly daily,
#   so this caches within-day iteration, not multi-day cadence. Bust a bad
#   cache with the workflow's `fresh: true` input (deletes the key, cold
#   bootstraps, re-saves).
#
# PRIVATE KEY IS NEVER CACHED: the volume's private-key.pem copy is stripped
# by tar --exclude at save time (Actions caches are an at-rest copy outside
# the repo); restore re-seeds it from FT_FIX_PRIVATE_KEY_FILE, and
# sdk-build-apks.sh Step 0.7 re-asserts both key checks on the volume anyway.
#
# Env:
#   ARCH                     mipsel_24kc | aarch64_cortex-a53
#   SDK_CACHE_ARCHIVE        workspace path of the tgz (default cache/sdkvol.tgz)
#   FT_FIX_PRIVATE_KEY_FILE  private key (restore re-seeding; CI: the staged secret)
#   SDK_EXPECT_SNAPSHOT      expected upstream version_code (restore validation)
#   GITHUB_OUTPUT            if set (Actions), mode restore writes restored=true/false
#
# Usage: ./sdk-volume-cache.sh key|save|restore
#   key      — pulls the image, fetches profiles.json, echoes the key (the
#              workflow needs it BEFORE actions/cache restore is attempted)
#   save     — packs the volume to $SDK_CACHE_ARCHIVE (private key excluded,
#              regenerable temp dirs pruned)
#   restore  — unpacks + validates + re-seeds into a fresh volume if the
#              archive exists; any failure wipes to an empty volume and
#              reports restored=false (build script cold-bootstraps)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PUBKEY="$ROOT/keys/ft-fix-public.pem"
ARCH=${ARCH:-mipsel_24kc}
SDK_CACHE_ARCHIVE=${SDK_CACHE_ARCHIVE:-$ROOT/cache/sdkvol.tgz}

case "$ARCH" in
  # keep in sync with sdk-build-apks.sh
  mipsel_24kc)        SDK_VOLUME=openwrt-mt7621-sdk;  SDK_IMAGE=openwrt/sdk:ramips-mt7621-SNAPSHOT;      SDK_TARGET=ramips/mt7621 ;;
  aarch64_cortex-a53) SDK_VOLUME=openwrt-ipq95xx-sdk; SDK_IMAGE=openwrt/sdk:qualcommbe-ipq95xx-SNAPSHOT; SDK_TARGET=qualcommbe/ipq95xx ;;
  *) echo "ERROR: unknown ARCH=$ARCH (supported: mipsel_24kc, aarch64_cortex-a53)"; exit 1 ;;
esac

mode=${1:-}
case "$mode" in
  key|save|restore) ;;
  *) echo "usage: sdk-volume-cache.sh key|save|restore"; exit 1 ;;
esac

out() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >> "$GITHUB_OUTPUT"; else echo "$1"; fi
}

if [ "$mode" = key ]; then
  docker pull -q "$SDK_IMAGE" || { echo "ERROR: docker pull failed for $SDK_IMAGE"; exit 1; }
  IMGID=$(docker image inspect -f '{{.Id}}' "$SDK_IMAGE")
  # upstream snapshot ground truth: profiles.json version_code moves with ANY
  # openwrt main commit — this is what keeps the cache key honesty-tight
  VCODE=$(curl -fsSL "https://downloads.openwrt.org/snapshots/targets/$SDK_TARGET/profiles.json" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["version_code"])') \
    || { echo "ERROR: could not fetch/parse profiles.json for $SDK_TARGET"; exit 1; }
  # image id is echoed for the log only — deliberately NOT in the key (see
  # the cache-policy block above)
  echo "image-id: $IMGID"
  echo "snapshot: $VCODE"
  echo "key: sdkvol-$ARCH-$VCODE"
  exit 0
fi

# (save/restore both operate on a workspace archive path; cache/ does NOT
# exist on a fresh checkout — create it BEFORE resolving the absolute path,
# or the cd below fails — live CI lesson 2026-12-29, run 52517056935)
mkdir -p "$(dirname "$SDK_CACHE_ARCHIVE")"
OUTDIR="$(cd "$(dirname "$SDK_CACHE_ARCHIVE")" && pwd)"
OUTNAME="$(basename "$SDK_CACHE_ARCHIVE")"

if [ "$mode" = save ]; then
  [ -f "$PUBKEY" ] || { echo "ERROR: $PUBKEY missing"; exit 1; }
  docker run --rm -v $SDK_VOLUME:/sdk:ro alpine test -f /sdk/rules.mk 2>/dev/null \
    || { echo "ERROR: $SDK_VOLUME is not a bootstrapped SDK volume — refusing to cache"; exit 1; }
  echo "packing SDK volume $SDK_VOLUME -> $SDK_CACHE_ARCHIVE"
  # prune regenerable build temp dirs (re-created on demand); keep bin/ (apk
  # restaging is incremental) and dl/ (warm source tarballs)
  docker run --rm -v $SDK_VOLUME:/sdk alpine \
    sh -c 'rm -rf /sdk/build_dir/*/tmp /sdk/tmp /sdk/logs 2>/dev/null || true'
  mkdir -p "$OUTDIR"
  rm -f "$SDK_CACHE_ARCHIVE.part" "$SDK_CACHE_ARCHIVE"
  # gzip -1: save-window time matters more than size (10GB repo cache limit +
  # LRU eviction absorb size). .part + rename: a failed/interrupted pack must
  # never leave a plausible-looking archive for the next restore.
  if ! docker run --rm -v $SDK_VOLUME:/sdk:ro -v "$OUTDIR":/out -e OUT="$OUTNAME" alpine \
      sh -c 'cd /sdk && tar -c --exclude=./private-key.pem -f - . | gzip -1 > "/out/$OUT.part" && mv "/out/$OUT.part" "/out/$OUT"'; then
    rm -f "$SDK_CACHE_ARCHIVE.part"
    { echo "ERROR: volume pack failed"; exit 1; }
  fi
  echo "packed: $(ls -la "$SDK_CACHE_ARCHIVE")"
  echo "(next run on the same upstream snapshot restores this and goes warm)"
  exit 0
fi

# ---- restore -------------------------------------------------------------------
restored=true
if [ ! -s "$SDK_CACHE_ARCHIVE" ]; then
  echo "no cached volume archive at $SDK_CACHE_ARCHIVE (cache miss) — build script will cold-bootstrap"
  out "restored=false"
  exit 0
fi
echo "unpacking $SDK_CACHE_ARCHIVE into $SDK_VOLUME"
docker volume rm -f $SDK_VOLUME >/dev/null 2>&1 || true
docker volume create $SDK_VOLUME >/dev/null
docker run --rm -v $SDK_VOLUME:/sdk -v "$OUTDIR":/src:ro -e IN="$OUTNAME" alpine \
  sh -c 'tar -xzf "/src/$IN" -C /sdk' || restored=false

# validation (fail closed): bootstrapped SDK + snapshot stamp. The image id
# is deliberately NOT validated against the live image: the volume may well
# have been bootstrapped by a slightly older bootstrapper image (rebuilt
# mid-snapshot), which is fine — the snapshot stamp pins the volume's
# contents. A corrupted or mislabeled archive wipes into an empty volume
# (cold bootstrap), never a stale build. Note the tgz ALSO cannot contain
# the private key (stripped at save); seeding below restores it explicitly.
if [ "$restored" = true ]; then
  docker run --rm -v $SDK_VOLUME:/sdk:ro alpine test -f /sdk/rules.mk 2>/dev/null || restored=false
fi
if [ "$restored" = true ] && [ -n "${SDK_EXPECT_SNAPSHOT:-}" ]; then
  GOT=$(docker run --rm -v $SDK_VOLUME:/sdk:ro alpine cat /sdk/.sdk_snapshot 2>/dev/null || echo "")
  [ "$GOT" = "$SDK_EXPECT_SNAPSHOT" ] \
    || { echo "cache snapshot stamp mismatch: archive has '$GOT', expected '$SDK_EXPECT_SNAPSHOT'"; restored=false; }
fi

if [ "$restored" != true ]; then
  docker volume rm -f $SDK_VOLUME >/dev/null 2>&1 || true
  echo "cache INVALID — wiped; the build script will cold-bootstrap"
  echo "(if this key keeps failing: re-dispatch with fresh=true to delete + rebuild it)"
  out "restored=false"
  exit 0
fi

# re-seed the canonical keypair (stripped at save) — same copy the Step-0
# seed performs; container-root via --entrypoint (bypasses gosu), then chown
# to buildbot uid 1000. A missing private-key file is a HARD failure here:
# the cold-bootstrap path needs it too.
if [ -z "${FT_FIX_PRIVATE_KEY_FILE:-}" ] || [ ! -s "$FT_FIX_PRIVATE_KEY_FILE" ]; then
  echo "ERROR: FT_FIX_PRIVATE_KEY_FILE missing/empty — restored volume needs it for key re-seeding"
  exit 1
fi
docker run --rm --user root --entrypoint bash \
  -v $SDK_VOLUME:/vol -v "$ROOT":/cust:ro -v "$FT_FIX_PRIVATE_KEY_FILE":/priv.pem:ro \
  $SDK_IMAGE \
  -c 'cp /priv.pem /vol/private-key.pem; cp -a /cust/keys/ft-fix-public.pem /vol/public-key.pem; chown 1000:1000 /vol/private-key.pem /vol/public-key.pem' \
  || { echo "ERROR: key re-seed of restored volume failed"; exit 1; }

echo "SDK volume restored (cache HIT: snapshot stamp validated, keys re-seeded)"
out "restored=true"
