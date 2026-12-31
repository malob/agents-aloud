#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script/stage_app.sh
source "$SCRIPT_DIR/stage_app.sh"

ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"

# Sign with a stable identity so the Keychain ACL stays valid across
# rebuilds (see stage_app.sh / KeychainStorage.swift). Override via
# CODESIGN_IDENTITY; the default picks any Apple Development identity
# present on this machine.
if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
  CODESIGN_IDENTITY="$(
    security find-identity -p codesigning -v 2>/dev/null \
      | awk -F'"' '/Apple Development:/ {print $2; exit}'
  )"
fi

pkill -x "$APP_NAME" >/dev/null 2>&1 || true

if [[ -n "$CODESIGN_IDENTITY" ]]; then
  stage_app debug "$DIST_DIR" "$CODESIGN_IDENTITY"
else
  echo "Warning: no Apple Development identity found; using ad-hoc signature." >&2
  echo "  You will get Keychain prompts on every rebuild." >&2
  stage_app debug "$DIST_DIR" "-"
fi

APP_BUNDLE="$STAGED_APP_BUNDLE"
APP_BINARY="$STAGED_APP_BINARY"

open_app() {
  /usr/bin/open -n "$APP_BUNDLE"
}

case "$MODE" in
  run)
    open_app
    ;;
  --debug|debug)
    lldb -- "$APP_BINARY"
    ;;
  --logs|logs)
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
    ;;
  --telemetry|telemetry)
    open_app
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
    ;;
  --verify|verify)
    open_app
    sleep 1
    pgrep -x "$APP_NAME" >/dev/null
    ;;
  *)
    echo "usage: $0 [run|--debug|--logs|--telemetry|--verify]" >&2
    exit 2
    ;;
esac
