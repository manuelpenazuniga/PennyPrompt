#!/bin/sh
# Live smoke check for scripts/install.sh against a published GitHub release.
#
# Unlike tests/installer/smoke.sh (offline, synthetic), this runs the real user
# path end to end: resolve a tag from the GitHub API, download the artifact for
# this host's target, verify its checksum, install it, and run it.
#
# It is deliberately unauthenticated so it exercises what `curl ... | sh` does for
# an anonymous user, and it publishes nothing — it only reads existing releases.
#
# Usage:
#   sh tests/installer/live-check.sh                  # newest published release
#   PENNY_VERSION=v0.1.0-alpha.5 sh tests/installer/live-check.sh
#
# Requires network access. Use the offline smoke check for hermetic runs.

set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/../.." && pwd)"
INSTALLER="${REPO_ROOT}/scripts/install.sh"

WORK_DIR="$(mktemp -d)"
INSTALL_DIR="${WORK_DIR}/bin"
trap 'rm -rf "$WORK_DIR"' EXIT INT TERM

echo "live installer check: ${PENNY_VERSION:-<newest published release>}"

if ! PENNY_INSTALL_DIR="$INSTALL_DIR" sh "$INSTALLER"; then
  echo "FAIL - installer exited non-zero" >&2
  exit 1
fi

# Releases at or before the rename ship `penny-cli`; newer ones ship
# `pennyprompt` plus a `penny-cli` compatibility symlink. Accept either, since
# which one appears depends on the tag being installed.
if [ -x "${INSTALL_DIR}/pennyprompt" ]; then
  installed="${INSTALL_DIR}/pennyprompt"
elif [ -x "${INSTALL_DIR}/penny-cli" ]; then
  installed="${INSTALL_DIR}/penny-cli"
  echo "note: installed the legacy penny-cli asset (pre-rename tag)"
else
  echo "FAIL - no runnable binary found in ${INSTALL_DIR}" >&2
  ls -la "$INSTALL_DIR" >&2 || true
  exit 1
fi

version_output="$("$installed" --version)"
echo "installed binary reports: ${version_output}"

case "$version_output" in
  pennyprompt\ *) ;;
  *)
    echo "FAIL - unexpected --version output: ${version_output}" >&2
    exit 1
    ;;
esac

echo "ok - live installer check passed"
