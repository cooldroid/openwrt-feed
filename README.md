# openwrt-feed

Custom apk feed for the FT-fix `wpad-openssl` (openwrt PR #26652 — defer PTK
installation for unassociated AP clients), built and signed **on GitHub
runners** (no local Docker dependency) and published to **GitHub Pages**.

This is the CI successor of the Mac-side `sdk-build-apks.sh` +
`publish-ft-feed.sh` pipeline in `~/projects/develop/openwrt/router-upgrade/`
(moved 2026-12-29). The Mac scripts remain as a local fallback.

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
   failing arch never cancels the other: **SDK volume cache** (see below,
   a hit makes the run warm) → feed-pairing guard → dir-level compile of
   the FT pair (`wpad-openssl` + `hostapd-common`, matched `PKG_RELEASE` =
   upstream + 1, variant trim; FT patch at quilt slot **9999** — re-slot if
   main ever grows past 9999) → sign + index on the same run's SDK volume
   (`sign-feed.sh`) → uploads the `feed-<arch>` artifact → saves the volume
   cache. aarch64 runs also stage the JIDU6811 `ath11k` patches 957-959 +
   modded BDFs (see `jidu/`).
3. **`publish`** — docker-free by design: merges every `feed-*` artifact that
   landed into `dist/`, commits **all arch dirs in one unit swap** to the
   `gh-pages` branch (other arch dirs preserved), verifies each arch live.
   Runs even on *partial* build failure and publishes the arches that did
   build (per-arch feed dirs are independent consumers).

## Runner caches (SDK volume → warm builds)

What is cached: the **SDK docker volume** per arch (`sdk-volume-cache.sh`) —
the SDK tree + feeds + `build_dir` stamps. On a hit, the next run is *warm*:
feeds are incremental and only hostapd cleans + recompiles; the one-time
mac80211 backport sweep and openssl builds (measured: ~14.5 of the 18-minute
compile leg) are stamp-retained in the volume. That is also the answer to
"can builds be cached" — the build state lives in the volume, so the volume
cache IS the build cache (apk artifacts themselves are per-run, via the
`feed-<arch>` artifacts).

Cache key = `arch + upstream snapshot version_code` — the one stamp that
pins what is *in* the volume — re-validated after unpack, fail-closed (a
corrupted archive wipes into a cold bootstrap, never a stale build). There is
deliberately **no prefix/age fallback**: an older snapshot is the
SDK-staleness class (2026-12-11 lesson). The docker **image id is
deliberately not in the key**: image ids move independently of
`version_code` and Actions caches are immutable, so with the image id in the
key an image rebuild mid-snapshot would orphan the entry (restore →
validation fail → wipe → cold bootstrap → save skipped, every run until
`version_code` moves). Instead the build script treats the snapshot stamp as
authoritative on CI — an image-id change with the same snapshot is a logged
note, not a refresh (the Mac's resident-volume flow keeps its image-id
guard). The openwrt/sdk docker image itself and the IB tarball are NOT cached
here (pull ≈ 26 s, cheaper than any save/load dance; the ImageBuilder is
CT-106/ASU territory and already has its own cache).

Honest hit window: `version_code` bumps with essentially any openwrt main
commit (≈ daily), so this caches **within-day iteration** — FT patch
sessions, re-run ladders, aarch64 bring-up — not multi-day cadence. A miss
pays the normal cold bootstrap *plus* the pack (~2 min); a hit saves
~10+ min. The private signing key is never stored in the cache (stripped at
save, re-seeded at restore). Watch the 10 GB repo cache limit once aarch64
runs join (its volume is much larger); LRU eviction absorbs it.

Measured 2026-12-29 (mipsel, same snapshot, 4-core runner): **cold run
24m37s** (bootstrap 1m45, compile 14m33, pack+save ~2m) vs **warm run
12m13s** (cache restore ~75s, stamp validation + key re-seed, hostapd
clean+recompile 9m02) — 2× end-to-end, and the idempotent "nothing changed"
publish path was proven live in the same test.

Bust a bad cache: `gh workflow run build-feed.yml -R cooldroid/openwrt-feed
-f arch=mipsel_24kc -f fresh=true` (deletes the key, cold-bootstraps,
re-saves).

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
