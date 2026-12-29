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

## What each run does

`sdk-build-apks.sh` → `publish-feed.sh`, one workflow, one runner:

1. **Fresh SDK volume bootstrap** every run (runner volumes never persist) —
   the SDK-volume-staleness failure class cannot occur in CI. The canonical
   signing keypair is seeded into the volume (public half committed at
   `keys/ft-fix-public.pem`, private half from the `FT_FIX_PRIVATE_KEY`
   secret).
2. **Feed-pairing guard**: the distfeed `wifi-scripts` release window must
   still export every symbol our `wpad-openssl` build imports — build fails
   closed otherwise (dead-radio boot class).
3. **Build** the FT pair (`wpad-openssl` + `hostapd-common`, matched
   `PKG_RELEASE` = upstream + 1) via dir-level compile with the variant trim.
   FT patch at quilt slot **9999**; re-slot if openwrt main ever grows past
   9999. aarch64 runs also stage the JIDU6811 `ath11k` patches 957-959 +
   modded BDFs (see `jidu/`).
4. **Sign + index** (`mkndx` with the canonical key) and commit to the
   `gh-pages` branch under `<arch>/` (other arch dirs preserved).
5. **Verify** the live Pages feed answers.

## Manual dispatch (no schedule, by decision 2026-12-29)

```sh
gh workflow run build-feed.yml -R cooldroid/openwrt-feed -f arch=mipsel_24kc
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
ARCH=mipsel_24kc ./sdk-build-apks.sh && ARCH=mipsel_24kc ./publish-feed.sh
```

Publishing against gh-pages from a local clone also works
(`GH_PAGES_BRANCH`/`FEED_BASE_URL` env overridable) — fetch/push of the
`gh-pages` branch must be permitted for the local clone remote.
