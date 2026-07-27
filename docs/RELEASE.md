# Release Process (Alpha)

This document defines the repeatable process for alpha releases.

## Release Gates

- Generic alpha manual checklist: [`docs/ALPHA-MANUAL-CHECKLIST.md`](./ALPHA-MANUAL-CHECKLIST.md)
- Targeted gate for current cut: [`docs/RELEASE_GATE_v0.1.0-alpha.5.md`](./RELEASE_GATE_v0.1.0-alpha.5.md)
- Release notes for current cut: [`docs/release-notes/v0.1.0-alpha.5.md`](./release-notes/v0.1.0-alpha.5.md)
- Release history reconciliation note: [`docs/release-audit/2026-04-30-release-history-reconciliation.md`](./release-audit/2026-04-30-release-history-reconciliation.md)

## Scope

Current release automation builds and publishes `pennyprompt` binaries for:

- Linux `x86_64-unknown-linux-gnu`
- Linux `aarch64-unknown-linux-gnu`
- macOS `aarch64-apple-darwin`

When a release tag is pushed and the workflow succeeds, artifacts are published as `.tar.gz` plus SHA-256 checksums.

Intel macOS (`x86_64-apple-darwin`) is not part of the default CI release matrix because the `macos-13` runner has repeatedly blocked alpha publication. If an Intel-Mac artifact is required for a cut, use the local backfill procedure below and disclose the artifact provenance in the release notes.

## Workflow Trigger

Release workflow file:

```text
.github/workflows/release.yml
```

Trigger condition:

- push a tag that starts with `v` (example: `v0.1.0-alpha.3`)

Manual trigger is also available via `workflow_dispatch`.

## Cut a Release

1. Ensure `main` is green and synchronized.
2. Complete the active release gate checklist (`RELEASE_GATE_v0.1.0-alpha.5.md` for alpha.5).
3. Update `CHANGELOG.md` and finalize release notes.
4. Confirm release notes include resolved blocking issues and known limitations link.
5. Create and push a tag:

```bash
git switch main
git pull --ff-only origin main
git tag v0.1.0-alpha.3
git push origin v0.1.0-alpha.3
```

6. Wait for the `Release` workflow to finish.
7. Verify GitHub Release contains:
- 3 CI target archives (`pennyprompt-vX.Y.Z-<target>.tar.gz`)
- 3 checksum files (`.sha256`)
- `CHECKSUMS.txt`

If an Intel-Mac artifact is backfilled for the release, verify the Release contains 4 archives, 4 checksum files, and an updated `CHECKSUMS.txt`.

For other versions, replace the tag value and keep the same gate sequence.

## Artifact Verification

Download one artifact and verify:

```bash
shasum -a 256 -c pennyprompt-v0.1.0-alpha.3-x86_64-unknown-linux-gnu.sha256
```

If `shasum` is unavailable, use `sha256sum -c`.

## Installer Path

Installer script:

```text
scripts/install.sh
```

Supported env vars:

- `PENNY_VERSION` (example: `v0.1.0-alpha.3`)
- `PENNY_INSTALL_DIR` (default: `~/.local/bin`)
- `PENNY_REPO` (default: `manuelpenazuniga/PennyPrompt`)

Endpoint overrides, used by the smoke check to run the installer against a
synthetic local release (see below). Normal installs never set these:

- `PENNY_RELEASES_API` (default: `https://api.github.com/repos/${PENNY_REPO}/releases`)
- `PENNY_LATEST_RELEASE_API` (default: `${PENNY_RELEASES_API}/latest`)
- `PENNY_DOWNLOAD_BASE_URL` (default: `https://github.com/${PENNY_REPO}/releases/download`)

The list and latest endpoints are overridable independently so the smoke check can
make one reachable and the other not, and thereby assert which one the installer
preferred.

Version resolution, when `PENNY_VERSION` is not set: the installer tries
`GET /releases/latest` first and falls back to the newest entry in the releases
list. The fallback is required, not defensive — `releases/latest` ignores
prereleases and returns 404 while every published cut is an alpha (see "Release
Maturity Policy" below), so without it the unpinned one-liner fails outright.

Usage:

```bash
curl -fsSL https://raw.githubusercontent.com/manuelpenazuniga/PennyPrompt/main/scripts/install.sh | sh
```

Pinned version:

```bash
curl -fsSL https://raw.githubusercontent.com/manuelpenazuniga/PennyPrompt/main/scripts/install.sh | PENNY_VERSION=v0.1.0-alpha.3 sh
```

## Installer Smoke Checks

Two checks cover the installer path. Both are wired into CI and both are runnable
locally without publishing anything.

**Offline (hermetic).** Builds a synthetic release — stub binary, tarball, and
`.sha256` packaged exactly the way `release.yml` packages a real one — and points
the installer at it over `file://`. No network, no published release:

```bash
sh tests/installer/smoke.sh
```

Covers: a pinned version installs a runnable binary and the legacy symlink;
version resolution falls back to the releases list when `releases/latest` 404s;
`releases/latest` is preferred when a full release exists; a tampered archive
fails checksum verification and installs nothing; a pre-rename tag falls back to
the legacy `penny-cli` asset. Runs on Linux and macOS in CI, since target
detection and `shasum`/`sha256sum` selection are host-dependent.

**Live (network).** Runs the real anonymous user path against the newest
published release — resolve, download, verify checksum, install, execute:

```bash
sh tests/installer/live-check.sh
PENNY_VERSION=v0.1.0-alpha.5 sh tests/installer/live-check.sh   # pin a tag
```

This job runs on `main` and via `workflow_dispatch`, not on pull requests, so a
GitHub API or release hiccup cannot block an unrelated code change. Run it
against the new tag as part of the artifact verification gate after publishing.

## Release Maturity Policy

Alpha cuts are published as GitHub **Pre-release** by design. The `release.yml` workflow sets `prerelease: true` for the `softprops/action-gh-release` step, which means alpha tags do not receive the GitHub `Latest` badge and `GET /releases/latest` returns 404 until a non-alpha tag is published. This is intentional: the badge implies stability we do not yet claim. Promotion of a future stable cut to `Latest` will be handled either by removing the prerelease flag in `release.yml` for non-prerelease tags or by editing the published Release with `gh release edit <tag> --prerelease=false --latest`.

## Operational Fallback: Local Build + Upload

Intel macOS is intentionally outside the default release matrix. If the project needs an `x86_64-apple-darwin` artifact for a specific cut, it can be backfilled locally and uploaded to the same Release. Apple Silicon hosts can produce `x86_64-apple-darwin` natively because the Apple toolchain ships a multi-arch SDK; no `osxcross` or `cargo-zigbuild` is needed.

The procedure used for `v0.1.0-alpha.2` (#181) and `v0.1.0-alpha.3`:

```bash
# 1. Sync main, then check out the exact tag commit (so Cargo.lock and source match).
git switch main && git pull --ff-only origin main
git checkout v0.1.0-alpha.2

# 2. Add the target the first time.
rustup target add x86_64-apple-darwin

# 3. Build with --locked so the lockfile from the tag is enforced.
cargo build --release -p penny-cli --target x86_64-apple-darwin --locked

# 4. Package exactly as release.yml does.
VERSION=v0.1.0-alpha.2
TARGET=x86_64-apple-darwin
ASSET="pennyprompt-${VERSION}-${TARGET}"
mkdir -p dist
cp "target/${TARGET}/release/pennyprompt" "dist/pennyprompt"
tar -C dist -czf "dist/${ASSET}.tar.gz" pennyprompt
( cd dist && shasum -a 256 "${ASSET}.tar.gz" > "${ASSET}.sha256" )
rm -f dist/pennyprompt

# 5. Upload artifacts to the existing GitHub Release.
gh release upload "${VERSION}" --repo manuelpenazuniga/PennyPrompt \
  "dist/${ASSET}.tar.gz" "dist/${ASSET}.sha256"

# 6. Regenerate aggregated CHECKSUMS.txt (alphabetical-by-filename).
mkdir -p dist-checksums
gh release download "${VERSION}" --repo manuelpenazuniga/PennyPrompt \
  --pattern '*.sha256' --dir dist-checksums --clobber
( cd dist-checksums && cat *.sha256 > CHECKSUMS.txt )
gh release upload "${VERSION}" --repo manuelpenazuniga/PennyPrompt \
  --clobber dist-checksums/CHECKSUMS.txt

# 7. Verify end-to-end from a fresh temp dir.
VD=$(mktemp -d) && cd "$VD"
gh release download "${VERSION}" --repo manuelpenazuniga/PennyPrompt \
  --pattern "pennyprompt-${VERSION}-${TARGET}.*"
shasum -a 256 -c "pennyprompt-${VERSION}-${TARGET}.sha256"
```

Locally backfilled artifacts have a different host/SDK provenance from CI-built artifacts; this difference must be disclosed in the corresponding `docs/release-notes/<tag>.md` file under an `### Artifact provenance` section.
