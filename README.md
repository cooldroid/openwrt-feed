# openwrt-feed

Custom apk feed for the FT-fix `wpad-openssl` (openwrt PR #26652 — defer PTK
installation for unassociated AP clients), built and signed **on GitHub
runners** (no local Docker dependency) and published to **GitHub Pages**.

This is the CI successor of the Mac-side `sdk-build-apks.sh` +
`publish-ft-feed.sh` pipeline in `~/projects/develop/openwrt/router-upgrade/`
(moved 2026-12-29). The Mac scripts remain as a local fallback; the copies in
THIS repo are **dedicated to GitHub Actions Linux runners** (2026-12-30,
user decision) — docker-free, building the way a Linux box would (SDK tarball
from downloads.openwrt.org, `make` directly on the runner, ccache). Do not
run them on macOS: the SDK's host tools are Linux ELF binaries.

## Feed URLs

| arch | URL |
|---|---|
| mipsel_24kc (DIR-3040, Archer C6 v3) | `https://cooldroid.github.io/openwrt-feed/mipsel_24kc/` |
| aarch64_cortex-a53 (JIDU6811, ipq95xx) | `https://cooldroid.github.io/openwrt-feed/aarch64_cortex-a53/` |

Each dir serves `packages.adb` (signed), `index.json` (owut), and the apks.
A GitHub Pages deployment swaps as a unit — index and apks stay coherent
mid-publish. Only visibility can lag: the Pages CDN caches ~10 min, so a
router `apk update` right after a republish may briefly see the previous feed
(coherent, never truncated).

## How the workflow is structured (jobs = re-run granularity)

Three jobs per run (single *steps* inside a job cannot be re-run — jobs are the unit):

1. **`select`** — expands the `arch` input, including `all`, into the build matrix.
2. **`build (<arch>)`** — one job per arch with `fail-fast: false`, so one
   failing arch never cancels the other: **SDK-tree + ccache caches** (see
   below — a hit makes the run warm) → feed-pairing guard → SDK
   bootstrap-or-keep (snapshot stamp fail-closed) → dir-level compile of
   the FT pair (`wpad-openssl` + `hostapd-common`, matched `PKG_RELEASE` =
   upstream + 1, variant trim, ccache; FT patch at quilt slot **9999** —
   re-slot if main ever grows past 9999) → sign + index with the same run's
   SDK tree (`sign-feed.sh`) → uploads the `feed-<arch>` artifact → saves
   the caches. aarch64 runs also stage the JIDU6811 `ath11k` patches 957-959 +
   modded BDFs (see `jidu/`).
3. **`publish`** — merges every `feed-*` artifact that
   landed into `dist/`, commits **all arch dirs in one unit swap** to the
   `gh-pages` branch (other arch dirs preserved; a re-prepare/re-push retry
   loop closes the cross-arch race made possible by per-arch build
   concurrency), verifies each arch live.
   Runs even on *partial* build failure and publishes the arches that did
   build (per-arch feed dirs are independent consumers).

## Runner caches (SDK tree + ccache → warm builds)

What is cached, and why it is two separate caches with two opposite policies:

1. **SDK tree** (`sdk/` — SDK tree + feeds + `build_dir` stamps + `dl/`),
   under key **`sdkvol-<arch>-<BUILD STAMP>`**, where the build stamp is the
   content of **`version.buildinfo`** (18 bytes, e.g. `r39914-218fac3ebf`)
   — written by the same buildbot run that publishes the target's SDK
   tarball, so it moves **exactly when the SDK actually changes** (unlike
   `version_code`, which moves on every main commit even when this target
   hasn't rebuilt). THE KEY FORMAT IS FROZEN (user decision 2026-12-30) —
   what the entry *contains* is validated instead: a restore that yields
   anything other than a tree whose `.sdk_snapshot` stamp equals the live
   build stamp is discarded, AND the key is purged (`gh cache delete`) so
   the fresh tree is immediately re-savable (Actions caches are immutable —
   without the purge, a bad entry under a frozen key would dead-end the
   key). There is deliberately **no prefix/age fallback**: an older build
   stamp is the SDK-staleness class (2026-12-11 lesson — old mac80211
   headers vs live-main hostapd quilt patches). A miss (or purge) is the
   normal cold bootstrap: fetch `version.buildinfo` + the ~300KB directory
   index (SDK filename) + the SDK tarball — all from
   **`downloads.cdn.openwrt.org`** (the CDN endpoint the old docker SDK
   image used; the plain `downloads.openwrt.org` host is slow/flaky for big
   transfers from runner IPs), via small/medium resume-fetches plus an
   optional parallel-range mode for the tarball. No ~28MB `sha256sums`
   (which flaked from runner IPs twice); integrity is covered by TLS +
   resume-completion + zstd frame checksum + tar structure.
2. **ccache** (`.ccache/`, `CCACHE_MAXSIZE` 2 GB), under per-run keys
   `ccache-<arch>-<BUILD STAMP>-<run_number>.<run_attempt>` **with prefix
   restore-key fallback** (`ccache-<arch>-<stamp>-` then `ccache-<arch>-`).
   Prefix fallback is deliberately SAFE here and banned for the SDK tree:
   ccache is content-addressed and self-validating, so stale or
   cross-snapshot content can only degrade hit-rate, never artifact
   correctness. The unique save key means every run persists its grown
   cache (new FT-patch objects, new snapshot objects); generations age out
   via GitHub's 7-day-unused/LRU eviction. `CONFIG_CCACHE=y` + the apt
   ccache symlinked into the SDK host tools; `CCACHE_DIR` lives OUTSIDE the
   SDK tree precisely so it can re-save every run (the tree key cannot).

The mandatory per-run `make package/hostapd/clean` (the FT patch re-copy +
`PKG_RELEASE` bump must re-quilt + recompile) no longer costs the full
7-9 min rebuild: with an unchanged FT patch + same toolchain the recompile
is served from ccache; a changed patch or toolchain correctly misses and
rebuilds for real. The build log prints ccache stats at the end.

Honest hit window: the build stamp only moves when the buildbot actually
**republishes this target's SDK** — usually near-daily during active
development, but NOT on every main commit, so the SDK-tree cache hits
persist through days where main moved but the target didn't rebuild, and
**ccache survives stamp moves** as long as the toolchain doesn't (its
fallback keys deliberately reach back past the stamp). The private signing
key is never stored in any cache entry: the workflow strips `sdk/private-key.pem` before every save and re-seeds the
canonical pair into the restored tree on every hit (fresh bootstraps seed
in-script). Watch the 10 GB repo cache limit once
aarch64 joins (tree + ccache generations per arch); LRU eviction absorbs it.

Measured baseline (docker era, mipsel, same snapshot, 4-core runner):
**cold 24m37s / warm 12m13s** — the docker-free + ccache rework is expected
to beat both (no image pull/volume bootstrap, direct zstd tarball, cached
recompiles); first post-review runs will establish the new baseline.
(Worst case overall: cold aarch64 26 min — `timeout-minutes: 75` ≈ 3×.)

Other throughput/perf hardening: build-job **concurrency is
per-arch** (`feed-build-<arch>`) so a long aarch64 build never queues an
urgent mipsel re-run (same-arch dispatches still serialize; the possible
cross-arch gh-pages push race is handled by a re-prepare/re-push retry loop
in `publish-feed.sh`), and each build leg **frees ~25 GB of preinstalled
runner junk** (Android SDK, dotnet, ghc, CodeQL) before the build.

Bust a bad cache: `gh workflow run build-feed.yml -R cooldroid/openwrt-feed
-f arch=mipsel_24kc -f fresh=true` (deletes the SDK key, cold-bootstraps
with an empty ccache, re-saves both).

**Failure recipe** (this is why the split exists):

```sh
gh run rerun <run-id> --failed          # failed build legs AND publish (dependent jobs re-run)
gh run rerun --job <job-id>             # a single job
```

- A **publish-side** failure re-runs only `publish` (~2 min, no rebuild —
  it consumes the run's artifacts; successful build jobs keep them across
  re-runs).
- A **failed build leg** re-runs only that arch's `build` job plus the
  dependent `publish` (GitHub re-runs dependent jobs with the re-run one);
  the successful legs' artifacts are still there, so the fixed arch joins
  them and everything publishes together.
- Re-runs are possible up to 30 days after the run, max 50 per run.

## Manual dispatch (no schedule, by decision 2026-12-29)

```sh
gh workflow run build-feed.yml -R cooldroid/openwrt-feed -f arch=mipsel_24kc
gh workflow run build-feed.yml -R cooldroid/openwrt-feed -f arch=aarch64_cortex-a53
gh workflow run build-feed.yml -R cooldroid/openwrt-feed -f arch=all   # both, in parallel
gh workflow run build-feed.yml -R cooldroid/openwrt-feed -f arch=mipsel_24kc -f fresh=true  # bust the volume cache
gh run watch -R cooldroid/openwrt-feed   # or watch from the Actions tab
```

Rebuild triggers (same standing heuristics as the Mac pipeline):

- upstream bumps the hostapd base (`2026.12.xx~<hash>`) → rebuild;
- upstream `wifi-scripts` reaches our release → **immediate** rebuild
  (silent same-version collision class);
- PR #26652 force-pushed → diff its head patch against
  `9999-ft-defer-PTK-installation-for-unassociated-AP-clients.patch` and
  refresh if the inner patch changed; merged upstream → decision point on
  retiring the custom wpad.

## Trust chain (unchanged by the CI move)

- Router: `apk` trusts `/etc/apk/keys/ft-fix.pem` (deployed; md5 `a42f1421…`).
- This repo: `keys/ft-fix-public.pem` is the same public key.
- The private key exists only as the `FT_FIX_PRIVATE_KEY` Actions secret (and
  the local Mac keyring, gitignored). If the canonical private is ever lost,
  extract it from the Mac `openwrt-mt7621-sdk` docker volume **before** any
  volume refresh wipes it.

If `FT_FIX_PRIVATE_KEY` is ever rotated, both routers need a new
`/etc/apk/keys/` entry and every feed consumer flips to the new digest —
prefer never rotating it.

## Consumers

- **Routers**: `customfeeds.list` entry
  `https://cooldroid.github.io/openwrt-feed/mipsel_24kc/` (requires
  `libustream-*` + `ca-bundle` on the router for HTTPS fetches).
- **CT-106 ASU** (`asu.toml`): `repository_allow_list` includes
  `https://cooldroid.github.io/openwrt-feed`; build requests use
  `repositories_mode: "append"` with `repositories: {"ft-fix":
  "https://cooldroid.github.io/openwrt-feed/mipsel_24kc/"}`.

## Local run (Mac fallback, Docker required)

```sh
cp .../ft-fix-private.pem keys/          # gitignored
ARCH=mipsel_24kc ./sdk-build-apks.sh
ARCH=mipsel_24kc ./sign-feed.sh
FEED_SRC=stage ./publish-feed.sh
```

Same job split as CI: sign-feed.sh needs the SDK volume sdk-build-apks.sh
just bootstrapped; publish-feed.sh is docker-free and consumes any dir of
`<arch>/` trees (`FEED_SRC`, default `dist/`).

Publishing against gh-pages from a local clone also works
(`GH_PAGES_BRANCH`/`FEED_BASE_URL` env overridable) — fetch/push of the
`gh-pages` branch must be permitted for the local clone remote.
