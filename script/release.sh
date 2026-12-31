#!/usr/bin/env bash
set -euo pipefail

# Build a distributable AgentsAloud.app and optionally publish it as a
# GitHub release.
#
# The app is ad-hoc signed but NOT notarized: notarizing requires the
# paid Apple Developer Program, so the first launch on another Mac is
# blocked by Gatekeeper until the user clears the quarantine flag (the
# Install section of README.md walks through it). An Apple Development
# cert is no help here -- it isn't a distribution identity -- so ad-hoc
# keeps the artifact reproducible and machine-independent.
#
# Usage:
#   script/release.sh [version]             build + sign + zip into
#                                            dist/release/
#   script/release.sh [version] --publish   also tag, push, and create
#                                            the GitHub release
# version defaults to 0.1.0.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script/stage_app.sh
source "$SCRIPT_DIR/stage_app.sh"

ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# Apart from the dev build in dist/: staging replaces the .app outright, which
# would pull it out from under a running dev app and swap its signature.
DIST_DIR="$ROOT_DIR/dist/release"
REPO_SLUG="malob/agents-aloud"

VERSION="0.1.0"
PUBLISH=0
for arg in "$@"; do
  case "$arg" in
    --publish) PUBLISH=1 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *) VERSION="$arg" ;;
  esac
done

TAG="v$VERSION"
ZIP="$DIST_DIR/$APP_NAME-$VERSION.zip"

# Everything that could stop a publish is checked before the build.
if [[ "$PUBLISH" -eq 1 ]]; then
  command -v gh >/dev/null || { echo "gh CLI not found." >&2; exit 1; }
  gh auth status >/dev/null 2>&1 || { echo "gh is not authenticated (run: gh auth login)." >&2; exit 1; }

  if [[ -n "$(git -C "$ROOT_DIR" status --porcelain)" ]]; then
    echo "Working tree is dirty; commit or stash before publishing." >&2
    exit 1
  fi

  # Pushing the tag publishes every commit behind it, so those have to be on
  # GitHub's master already.
  git -C "$ROOT_DIR" fetch --quiet --tags origin
  HEAD_COMMIT="$(git -C "$ROOT_DIR" rev-parse HEAD)"
  if [[ "$HEAD_COMMIT" != "$(git -C "$ROOT_DIR" rev-parse refs/remotes/origin/master)" ]]; then
    echo "HEAD is not origin/master; push (or check out) master before publishing." >&2
    exit 1
  fi

  # A tag left by an earlier attempt is reused if it marks this commit.
  if TAGGED_COMMIT="$(git -C "$ROOT_DIR" rev-parse -q --verify "refs/tags/$TAG^{commit}")" &&
    [[ "$TAGGED_COMMIT" != "$HEAD_COMMIT" ]]; then
    echo "Tag $TAG already exists on a different commit." >&2
    exit 1
  fi
  if gh release view "$TAG" --repo "$REPO_SLUG" >/dev/null 2>&1; then
    echo "Release $TAG already exists." >&2
    exit 1
  fi
fi

stage_app release "$DIST_DIR" "-" "$VERSION"

mkdir -p "$DIST_DIR"
rm -f "$ZIP"
# ditto keeps the bundle layout and symlinks that a plain `zip` mangles.
# Extended attributes stay out: they become `._*` files for anyone who
# unpacks with `unzip`, and stray files break the code signature.
ditto -c -k --norsrc --noextattr --keepParent "$STAGED_APP_BUNDLE" "$ZIP"

CHECK_DIR="$(mktemp -d)"
trap 'rm -rf "$CHECK_DIR"' EXIT
/usr/bin/unzip -q "$ZIP" -d "$CHECK_DIR"
codesign --verify --deep --strict "$CHECK_DIR/$APP_NAME.app"
echo "Packaged: $ZIP ($(du -h "$ZIP" | cut -f1))"

# Release notes. Quoted heredoc so the backticked code fences stay
# literal; no version interpolation needed (the asset is right below).
NOTES="$(cat <<'NOTES_EOF'
macOS app that reads your Claude Code and Codex sessions aloud.

## Install

Download the `.zip` below, unzip it, and move **AgentsAloud.app** into
your Applications folder.

The app is ad-hoc signed and **not notarized** (a free personal project
with no paid Apple Developer account), so macOS Gatekeeper blocks it on first
launch. Clear that block once, either way.

**Terminal (always works):**

```sh
xattr -dr com.apple.quarantine /Applications/AgentsAloud.app
open /Applications/AgentsAloud.app
```

**System Settings:** double-click the app and dismiss the warning, then
open System Settings → Privacy & Security, scroll to the Security
section, and click "Open Anyway" next to AgentsAloud. If macOS instead
says the app is "damaged," that button isn't offered for an unnotarized
app — use the Terminal command above.

Requires an Apple silicon Mac with macOS 26 (Tahoe) or later. Prefer to build it yourself? See the
README.
NOTES_EOF
)"

if [[ "$PUBLISH" -eq 0 ]]; then
  cat <<EOF

Built the release artifact only (not published).
To publish $TAG to github.com/$REPO_SLUG:

  script/release.sh $VERSION --publish

That creates a signed tag $TAG, pushes it, and runs \`gh release create\`
with the zip attached.
EOF
  exit 0
fi

# --- publish ---
# Signed annotated tag (lightweight tags are rejected by the user's git
# config); gh release create then reuses the pushed tag rather than
# minting a lightweight one.
if [[ -z "$TAGGED_COMMIT" ]]; then
  git -C "$ROOT_DIR" tag -a "$TAG" -m "Agents Aloud $TAG"
fi
git -C "$ROOT_DIR" push origin "$TAG"
gh release create "$TAG" "$ZIP" \
  --repo "$REPO_SLUG" \
  --title "Agents Aloud $TAG" \
  --notes "$NOTES"

echo "Published: https://github.com/$REPO_SLUG/releases/tag/$TAG"
