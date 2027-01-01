#!/usr/bin/env bash
set -euo pipefail

# Build a distributable AgentsAloud.app and optionally publish it as a
# GitHub release.
#
# The app is signed with a Developer ID certificate and notarized by Apple,
# so it opens on other Macs without a Gatekeeper block. That takes two
# one-time steps on the Mac that makes the release:
#   1. Create a "Developer ID Application" certificate (Xcode > Settings >
#      Accounts > Manage Certificates). Needs the paid Developer Program.
#   2. Save a login for the notary service in the Keychain:
#        xcrun notarytool store-credentials agents-aloud --team-id <team>
# Without the certificate this still builds, ad-hoc signed, to test the
# packaging. Such a build can't be published.
#
# Usage:
#   script/release.sh [version]             build + sign + notarize + zip
#                                            into dist/release/
#   script/release.sh [version] --publish   also tag, push, and create
#                                            the GitHub release
# version defaults to 0.1.0. NOTARY_PROFILE names a login saved under
# another name.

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
NOTARY_PROFILE="${NOTARY_PROFILE:-agents-aloud}"

IDENTITY="$(
  security find-identity -p codesigning -v \
    | awk -F'"' '/"Developer ID Application:/ {print $2; exit}'
)"

# Everything that could stop a release is checked before the build.
if [[ -n "$IDENTITY" ]]; then
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null; then
    echo "Can't log in to Apple's notary service; see the top of this script." >&2
    exit 1
  fi
elif [[ "$PUBLISH" -eq 1 ]]; then
  echo "No Developer ID Application certificate; see the top of this script." >&2
  exit 1
else
  echo "Warning: no Developer ID Application certificate, so this build is ad-hoc" >&2
  echo "  signed and not notarized. Other Macs will refuse to open it." >&2
fi

# This version's section of the changelog, without its heading.
CHANGES="$(awk -v heading="## $VERSION" '/^## /{found = ($0 == heading); next} found' "$ROOT_DIR/CHANGELOG.md")"

if [[ "$PUBLISH" -eq 1 ]]; then
  if [[ -z "${CHANGES//[[:space:]]/}" ]]; then
    echo "CHANGELOG.md has no section \"## $VERSION\"." >&2
    exit 1
  fi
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

# ditto keeps the bundle layout and symlinks that a plain `zip` mangles.
# Extended attributes stay out: they become `._*` files for anyone who
# unpacks with `unzip`, and stray files break the code signature.
zip_app() {
  rm -f "$ZIP"
  ditto -c -k --norsrc --noextattr --keepParent "$STAGED_APP_BUNDLE" "$ZIP"
}

# Has Apple check the zipped app, then attaches the approval to the app itself
# so it also opens on a Mac that is offline.
notarize_app() {
  local result id status
  echo "Waiting for Apple to notarize the app (usually a few minutes)..."
  # The verdict is in the output: a rejected app is not a failed command.
  result="$(xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" \
    --wait --timeout 30m --output-format json)"
  id="$(plutil -extract id raw -o - - <<<"$result")"
  status="$(plutil -extract status raw -o - - <<<"$result")"
  if [[ "$status" != "Accepted" ]]; then
    echo "Not notarized; Apple answered: $status" >&2
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    return 1
  fi
  xcrun stapler staple -q "$STAGED_APP_BUNDLE"
}

mkdir -p "$DIST_DIR"
stage_app release "$DIST_DIR" "${IDENTITY:--}" "$VERSION"
zip_app
if [[ -n "$IDENTITY" ]]; then
  notarize_app
  zip_app
fi

# Check what people will actually get: the app as it comes out of the zip.
CHECK_DIR="$(mktemp -d)"
trap 'rm -rf "$CHECK_DIR"' EXIT
/usr/bin/unzip -q "$ZIP" -d "$CHECK_DIR"
codesign --verify --deep --strict "$CHECK_DIR/$APP_NAME.app"
if [[ -n "$IDENTITY" ]]; then
  xcrun stapler validate -q "$CHECK_DIR/$APP_NAME.app"
  spctl --assess --type execute "$CHECK_DIR/$APP_NAME.app"
  echo "Notarized, and accepted by Gatekeeper."
fi
echo "Packaged: $ZIP ($(du -h "$ZIP" | cut -f1))"

# What every release says, above its changes. Quoted heredoc so the backticks stay
# literal; no version interpolation needed (the asset is right below).
NOTES="$(cat <<'NOTES_EOF'
macOS app that reads your Claude Code and Codex sessions aloud.

## Install

Download the `.zip` below, unzip it, and move **AgentsAloud.app** into
your Applications folder. It is signed and notarized by Apple, so it opens
like any other app.

Requires an Apple silicon Mac with macOS 26 (Tahoe) or later. Prefer to
build it yourself? See the README.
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
  --notes "$NOTES"$'\n\n## What’s new\n'"$CHANGES"

echo "Published: https://github.com/$REPO_SLUG/releases/tag/$TAG"
