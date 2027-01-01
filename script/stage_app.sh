#!/usr/bin/env bash
# Shared .app staging for build_and_run.sh (dev loop) and release.sh
# (distribution). This file is SOURCED, not executed directly.
#
# SwiftPM emits a bare executable plus per-target *.bundle resource
# bundles, and it never runs actool. stage_app assembles a real .app:
# it copies the binary, stages the SPM resource bundles into
# Contents/Resources, compiles the asset catalog (custom SF Symbols,
# loaded via Bundle.module) and the Liquid Glass app icon with actool,
# writes Info.plist, and codesigns. macOS requires at least an ad-hoc
# signature for an arm64 bundle to launch at all; a real identity
# additionally yields a stable designated requirement so the Keychain
# ACL survives rebuilds (see KeychainStorage.swift).

APP_NAME="AgentsAloud"
BUNDLE_ID="me.malob.agentsaloud"
MIN_SYSTEM_VERSION="26.0"

# stage_app <config> <dist_dir> <identity> [version]
#   config   : debug | release   -> swift build -c <config>
#   dist_dir : output dir; "$dist_dir/$APP_NAME.app" is (re)created
#   identity : codesign identity; "-" for an ad-hoc signature
#   version  : optional marketing version stamped into Info.plist
# On return, STAGED_APP_BUNDLE / STAGED_APP_BINARY point at the result.
stage_app() {
  local config="$1"
  local dist_dir="$2"
  local identity="$3"
  local version="${4:-}"

  local root_dir
  root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

  local app_bundle="$dist_dir/$APP_NAME.app"
  local app_contents="$app_bundle/Contents"
  local app_macos="$app_contents/MacOS"
  local app_binary="$app_macos/$APP_NAME"
  local app_resources="$app_contents/Resources"
  local info_plist="$app_contents/Info.plist"

  # This checkout, wherever the script is called from.
  swift build --package-path "$root_dir" -c "$config"
  local bin_dir
  bin_dir="$(swift build --package-path "$root_dir" -c "$config" --show-bin-path)"

  rm -rf "$app_bundle"
  mkdir -p "$app_macos" "$app_resources"
  cp "$bin_dir/$APP_NAME" "$app_binary"
  chmod +x "$app_binary"

  # SPM per-target resource bundles -> Contents/Resources. A signed
  # macOS app can't carry arbitrary bundles at the .app root, so app
  # code resolves them from Bundle.main.resourceURL when running from
  # the staged app (Bundle.module is the build/test fallback).
  shopt -s nullglob
  local bundle
  for bundle in "$bin_dir"/*.bundle; do
    cp -R "$bundle" "$app_resources/"
  done
  shopt -u nullglob

  # Custom SF Symbols load via Bundle.module, so the compiled
  # Assets.car must live inside the SPM resource bundle.
  local package_resource_bundle="$app_resources/${APP_NAME}_${APP_NAME}.bundle"
  local asset_catalog="$root_dir/Sources/Resources/Assets.xcassets"
  if [[ -d "$asset_catalog" && -d "$package_resource_bundle" ]]; then
    xcrun actool "$asset_catalog" \
      --compile "$package_resource_bundle" \
      --platform macosx \
      --minimum-deployment-target "$MIN_SYSTEM_VERSION" \
      --target-device mac \
      --output-format human-readable-text
  fi

  # The app icon must live in the MAIN bundle: the system resolves
  # CFBundleIconName against Contents/Resources, not the nested SPM
  # bundle. actool emits Assets.car (Liquid Glass for macOS 26+) plus
  # an .icns fallback for earlier releases.
  local icon_file="$root_dir/icon/$APP_NAME.icon"
  if [[ -d "$icon_file" ]]; then
    xcrun actool "$icon_file" \
      --compile "$app_resources" \
      --app-icon "$APP_NAME" \
      --output-partial-info-plist "$dist_dir/actool-icon.plist" \
      --platform macosx \
      --minimum-deployment-target "$MIN_SYSTEM_VERSION" \
      --target-device mac \
      --output-format human-readable-text
  fi

  local version_keys=""
  if [[ -n "$version" ]]; then
    version_keys="
  <key>CFBundleShortVersionString</key>
  <string>$version</string>
  <key>CFBundleVersion</key>
  <string>$version</string>"
  fi

  cat >"$info_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleName</key>
  <string>Agents Aloud</string>
  <key>CFBundleDisplayName</key>
  <string>Agents Aloud</string>
  <key>CFBundleIconName</key>
  <string>$APP_NAME</string>
  <key>CFBundleIconFile</key>
  <string>$APP_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_SYSTEM_VERSION</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>$version_keys
</dict>
</plist>
PLIST

  # Notarization needs Apple's timestamp, which takes a round trip to their
  # server. Dev builds skip it so they can be made offline.
  local timestamp="--timestamp=none"
  if [[ "$identity" == "Developer ID Application:"* ]]; then
    timestamp="--timestamp"
  fi
  codesign --force --sign "$identity" "$timestamp" \
    --options=runtime "$app_bundle" >/dev/null
  if [[ "$identity" == "-" ]]; then
    echo "Signed: ad-hoc (no identity)"
  else
    echo "Signed with: $identity"
  fi

  # Consumed by the sourcing script (run modes / packaging).
  # shellcheck disable=SC2034
  STAGED_APP_BUNDLE="$app_bundle"
  # shellcheck disable=SC2034
  STAGED_APP_BINARY="$app_binary"
}
