#!/bin/sh
# Offline smoke check for scripts/install.sh.
#
# Builds a synthetic release (stub binary, tarball, checksum, releases JSON) in a
# temporary directory and points the installer at it over file:// using the
# PENNY_DOWNLOAD_BASE_URL, PENNY_RELEASES_API and PENNY_LATEST_RELEASE_API hooks.
# Nothing is downloaded and no release has to be published, so this runs in CI on
# every push and locally before a release.
#
# Usage:
#   sh tests/installer/smoke.sh
#
# Requires: sh, curl, tar, mktemp, and shasum or sha256sum.

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/../.." && pwd)"
INSTALLER="${REPO_ROOT}/scripts/install.sh"

STUB_VERSION_STRING="pennyprompt 0.0.0-smoke"
FAILURES=0
CASES=0

WORK_ROOT="$(mktemp -d)"
trap 'rm -rf "$WORK_ROOT"' EXIT INT TERM

pass() {
  CASES=$((CASES + 1))
  echo "ok   - $1"
}

fail() {
  CASES=$((CASES + 1))
  FAILURES=$((FAILURES + 1))
  echo "FAIL - $1" >&2
  [ $# -gt 1 ] && echo "       $2" >&2
  return 0
}

# Mirror the installer's own target detection so asset names line up.
detect_target() {
  case "$(uname -s)" in
    Linux) os="unknown-linux-gnu" ;;
    Darwin) os="apple-darwin" ;;
    *) echo "unsupported OS: $(uname -s)" >&2; exit 1 ;;
  esac
  case "$(uname -m)" in
    x86_64 | amd64) arch="x86_64" ;;
    arm64 | aarch64) arch="aarch64" ;;
    *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;;
  esac
  echo "${arch}-${os}"
}

write_checksum() {
  # $1 = directory, $2 = asset file name
  (
    cd "$1"
    if command -v shasum >/dev/null 2>&1; then
      shasum -a 256 "$2" > "${2%.tar.gz}.sha256"
    else
      sha256sum "$2" > "${2%.tar.gz}.sha256"
    fi
  )
}

# Build a release directory holding <bin>-<version>-<target>.tar.gz plus its
# .sha256, packaged exactly the way .github/workflows/release.yml packages a real
# one. The payload is a stub script rather than a compiled binary: this checks the
# installer, not the product, and keeps the test toolchain-free.
make_release() {
  # $1 = downloads root, $2 = version, $3 = target, $4 = binary name
  downloads="$1"; version="$2"; target="$3"; bin="$4"
  stage="${WORK_ROOT}/stage-${version}-${bin}"
  outdir="${downloads}/${version}"
  mkdir -p "$stage" "$outdir"

  cat > "${stage}/${bin}" <<EOF
#!/bin/sh
echo "${STUB_VERSION_STRING} (${version})"
EOF
  chmod 755 "${stage}/${bin}"

  asset="${bin}-${version}-${target}.tar.gz"
  tar -C "$stage" -czf "${outdir}/${asset}" "$bin"
  write_checksum "$outdir" "$asset"
}

# Minimal stand-in for a GitHub releases list payload: newest first, all
# prereleases, which is what this repo's API actually returns today.
write_releases_list() {
  # $1 = destination file, then one or more tags newest-first
  dest="$1"; shift
  {
    echo "["
    sep=""
    for tag in "$@"; do
      printf '%s  {"tag_name": "%s", "prerelease": true}\n' "$sep" "$tag"
      sep=","
    done
    echo "]"
  } > "$dest"
}

# Run the installer with every PENNY_* input cleared and only the ones passed as
# arguments set, e.g.:
#
#   run_installer PENNY_VERSION=v1.2.3 PENNY_INSTALL_DIR="$dir"
#
# Configuration is passed through `env` rather than as a `VAR=x run_installer`
# prefix on purpose. Prefix assignments on a *function* call persist in the
# caller's environment in some POSIX shells (macOS /bin/sh does this; dash does
# not), which would let a PENNY_VERSION from one case bleed into the next — and a
# leaked PENNY_VERSION makes the version-resolution cases pass without ever
# exercising resolution. Clearing explicitly makes that failure mode impossible
# rather than merely unobserved.
run_installer() {
  # Refuse to run without both redirections. Because this function clears the
  # environment, a case that forgets to pass them would not fail — it would
  # silently install the real published release into the real default directory.
  case "$*" in
    *PENNY_DOWNLOAD_BASE_URL=*) ;;
    *)
      echo "internal error: run_installer needs PENNY_DOWNLOAD_BASE_URL (refusing to hit the network)" >&2
      return 2
      ;;
  esac
  case "$*" in
    *PENNY_INSTALL_DIR=*) ;;
    *)
      echo "internal error: run_installer needs PENNY_INSTALL_DIR (refusing to write outside the temp dir)" >&2
      return 2
      ;;
  esac

  env -u PENNY_VERSION -u PENNY_RELEASES_API -u PENNY_DOWNLOAD_BASE_URL \
      -u PENNY_INSTALL_DIR -u PENNY_REPO -u PENNY_LATEST_RELEASE_API \
      "$@" sh "$INSTALLER" > "${WORK_ROOT}/last-output" 2>&1
}

TARGET="$(detect_target)"

# ---------------------------------------------------------------------------
# Case 1: a pinned version installs, is executable, and the legacy symlink is
# created for the current asset name.
# ---------------------------------------------------------------------------
case_pinned_version_installs() {
  name="pinned version installs a runnable binary and legacy symlink"
  downloads="${WORK_ROOT}/c1/downloads"
  installdir="${WORK_ROOT}/c1/bin"
  make_release "$downloads" "v9.9.9-smoke" "$TARGET" "pennyprompt"

  if ! run_installer \
       PENNY_VERSION="v9.9.9-smoke" \
       PENNY_INSTALL_DIR="$installdir" \
       PENNY_DOWNLOAD_BASE_URL="file://${downloads}"; then
    fail "$name" "installer exited non-zero: $(cat "${WORK_ROOT}/last-output")"
    return
  fi

  if [ ! -x "${installdir}/pennyprompt" ]; then
    fail "$name" "pennyprompt not installed or not executable"
    return
  fi

  actual="$("${installdir}/pennyprompt")"
  case "$actual" in
    "${STUB_VERSION_STRING}"*) ;;
    *) fail "$name" "installed binary printed: ${actual}"; return ;;
  esac

  if [ ! -L "${installdir}/penny-cli" ]; then
    fail "$name" "legacy penny-cli symlink was not created"
    return
  fi

  if ! "${installdir}/penny-cli" >/dev/null 2>&1; then
    fail "$name" "legacy penny-cli symlink does not resolve to a runnable binary"
    return
  fi

  pass "$name"
}

# ---------------------------------------------------------------------------
# Case 2: regression guard. `GET /releases/latest` 404s while the repo publishes
# only prereleases; the installer must fall back to the releases list instead of
# aborting. This is the exact failure the unpinned README one-liner hit.
# ---------------------------------------------------------------------------
case_resolves_latest_prerelease() {
  name="resolves newest prerelease when releases/latest is absent (404)"
  downloads="${WORK_ROOT}/c2/downloads"
  installdir="${WORK_ROOT}/c2/bin"
  api="${WORK_ROOT}/c2/api"
  mkdir -p "$api"

  # No `${api}/latest` file is created, so curl fails on it exactly the way the
  # real API 404s for a prerelease-only repo.
  write_releases_list "${api}/list" "v9.9.9-smoke" "v9.9.8-smoke"
  make_release "$downloads" "v9.9.9-smoke" "$TARGET" "pennyprompt"
  make_release "$downloads" "v9.9.8-smoke" "$TARGET" "pennyprompt"

  if ! run_installer \
       PENNY_INSTALL_DIR="$installdir" \
       PENNY_RELEASES_API="file://${api}/list" \
       PENNY_LATEST_RELEASE_API="file://${api}/latest" \
       PENNY_DOWNLOAD_BASE_URL="file://${downloads}"; then
    fail "$name" "installer exited non-zero: $(cat "${WORK_ROOT}/last-output")"
    return
  fi

  actual="$("${installdir}/pennyprompt")"
  case "$actual" in
    *"v9.9.9-smoke"*) pass "$name" ;;
    *) fail "$name" "expected newest tag v9.9.9-smoke, binary printed: ${actual}" ;;
  esac
}

# ---------------------------------------------------------------------------
# Case 3: when a full release exists, `releases/latest` wins over the list, so
# promoting a stable cut keeps working. The list deliberately advertises a *newer*
# prerelease than `latest` — otherwise both sources agree and the case would prove
# only that resolution happened, not which source was preferred.
# ---------------------------------------------------------------------------
case_prefers_releases_latest() {
  name="prefers releases/latest over a newer prerelease in the list"
  downloads="${WORK_ROOT}/c3/downloads"
  installdir="${WORK_ROOT}/c3/bin"
  api="${WORK_ROOT}/c3/api"
  mkdir -p "$api"

  printf '{"tag_name": "v9.9.7-smoke", "prerelease": false}\n' > "${api}/latest"
  write_releases_list "${api}/list" "v9.9.9-smoke" "v9.9.7-smoke"
  make_release "$downloads" "v9.9.7-smoke" "$TARGET" "pennyprompt"
  make_release "$downloads" "v9.9.9-smoke" "$TARGET" "pennyprompt"

  if ! run_installer \
       PENNY_INSTALL_DIR="$installdir" \
       PENNY_RELEASES_API="file://${api}/list" \
       PENNY_LATEST_RELEASE_API="file://${api}/latest" \
       PENNY_DOWNLOAD_BASE_URL="file://${downloads}"; then
    fail "$name" "installer exited non-zero: $(cat "${WORK_ROOT}/last-output")"
    return
  fi

  actual="$("${installdir}/pennyprompt")"
  case "$actual" in
    *"v9.9.7-smoke"*) pass "$name" ;;
    *"v9.9.9-smoke"*) fail "$name" "took the newer prerelease from the list instead of releases/latest" ;;
    *) fail "$name" "expected v9.9.7-smoke, binary printed: ${actual}" ;;
  esac
}

# ---------------------------------------------------------------------------
# Case 4: a tampered archive must fail the checksum and install nothing. This is
# the security-relevant assertion — a silently-installed corrupt binary is worse
# than a failed install.
# ---------------------------------------------------------------------------
case_rejects_tampered_archive() {
  name="rejects an archive whose checksum does not match"
  downloads="${WORK_ROOT}/c4/downloads"
  installdir="${WORK_ROOT}/c4/bin"
  make_release "$downloads" "v9.9.6-smoke" "$TARGET" "pennyprompt"

  # Corrupt the archive after the checksum file was written.
  printf 'tampered' >> "${downloads}/v9.9.6-smoke/pennyprompt-v9.9.6-smoke-${TARGET}.tar.gz"

  if run_installer \
     PENNY_VERSION="v9.9.6-smoke" \
     PENNY_INSTALL_DIR="$installdir" \
     PENNY_DOWNLOAD_BASE_URL="file://${downloads}"; then
    fail "$name" "installer succeeded on a tampered archive"
    return
  fi

  if [ -e "${installdir}/pennyprompt" ]; then
    fail "$name" "installer left a binary behind after a checksum failure"
    return
  fi

  pass "$name"
}

# ---------------------------------------------------------------------------
# Case 5: releases at or before the rename only ship `penny-cli-*` assets. Pinning
# such a tag must fall back to the legacy asset and must not create a self-
# referential symlink.
# ---------------------------------------------------------------------------
case_legacy_asset_fallback() {
  name="falls back to the legacy penny-cli asset for pre-rename tags"
  downloads="${WORK_ROOT}/c5/downloads"
  installdir="${WORK_ROOT}/c5/bin"
  make_release "$downloads" "v0.0.1-legacy-smoke" "$TARGET" "penny-cli"

  if ! run_installer \
       PENNY_VERSION="v0.0.1-legacy-smoke" \
       PENNY_INSTALL_DIR="$installdir" \
       PENNY_DOWNLOAD_BASE_URL="file://${downloads}"; then
    fail "$name" "installer exited non-zero: $(cat "${WORK_ROOT}/last-output")"
    return
  fi

  if [ ! -x "${installdir}/penny-cli" ] || [ -L "${installdir}/penny-cli" ]; then
    fail "$name" "expected a real penny-cli binary, not a symlink"
    return
  fi

  if [ -e "${installdir}/pennyprompt" ]; then
    fail "$name" "legacy install should not produce a pennyprompt entry"
    return
  fi

  pass "$name"
}

echo "installer smoke check (target: ${TARGET})"

case_pinned_version_installs
case_resolves_latest_prerelease
case_prefers_releases_latest
case_rejects_tampered_archive
case_legacy_asset_fallback

echo "---"
echo "${CASES} case(s), ${FAILURES} failure(s)"

if [ "$FAILURES" -ne 0 ]; then
  exit 1
fi
