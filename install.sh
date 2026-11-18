#!/usr/bin/env bash
# iPhone Audio Bridge installer for macOS 13+. No Xcode needed.
#
#   curl -fsSL https://raw.githubusercontent.com/nikhilbaisoya43/iphone-audio-bridge/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/nikhilbaisoya43/iphone-audio-bridge/main/install.sh | bash -s -- --uninstall
#
# Options (environment variables):
#   IAB_VERSION=v0.2.0     install this release tag instead of the latest one
#   IAB_PKG=/path/x.pkg    install a local .pkg (no download)
#   DRY_RUN=1              do everything except the sudo installer step
#
# Run it as your normal user. It asks for your password (sudo) when it needs it.
set -euo pipefail

REPO="nikhilbaisoya43/iphone-audio-bridge"
RAW_URL="https://raw.githubusercontent.com/$REPO/main"
API_URL="https://api.github.com/repos/$REPO/releases"
DRY_RUN="${DRY_RUN:-0}"

say() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || die "this installer is for macOS only."
[[ "$(id -u)" -ne 0 ]] || die "run it as your normal user, not with sudo. It asks for your password when needed."
command -v curl >/dev/null 2>&1 || die "curl not found."

major="$(sw_vers -productVersion | cut -d. -f1)"
if (( major < 13 )); then
    die "macOS 13 or later is required (this Mac runs $(sw_vers -productVersion))."
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --uninstall: fetch the repo's uninstall.sh. It asks for confirmation before deleting.
if [[ "${1:-}" == "--uninstall" ]]; then
    say "Downloading the uninstaller"
    curl -fsSL "$RAW_URL/installer/uninstall.sh" -o "$WORK/uninstall.sh" \
        || die "could not download uninstall.sh from $RAW_URL"
    # Read the prompt from the terminal: this script itself may arrive on stdin through a pipe.
    # The redirect applies to the sudo'd bash, which is what we want (sudo's password prompt uses the tty anyway).
    # shellcheck disable=SC2024
    sudo bash "$WORK/uninstall.sh" </dev/tty
    exit 0
fi

if [[ -n "${IAB_PKG:-}" ]]; then
    PKG="$IAB_PKG"
    [[ -f "$PKG" ]] || die "IAB_PKG not found: $PKG"
    say "Using local package: $PKG"
else
    if [[ -n "${IAB_VERSION:-}" ]]; then
        api="$API_URL/tags/$IAB_VERSION"
        what="release $IAB_VERSION"
    else
        api="$API_URL/latest"
        what="latest release"
    fi

    say "Looking up the $what on GitHub"
    status="$(curl -sSL -o "$WORK/release.json" -w '%{http_code}' \
        -H 'Accept: application/vnd.github+json' "$api")" \
        || die "could not reach api.github.com. Check your internet connection."
    case "$status" in
        200) ;;
        404) die "no $what found for $REPO. Nothing is published yet, or the tag is wrong. You can also set IAB_PKG=/path/to/iPhoneAudioBridge-x.y.z.pkg." ;;
        403) die "GitHub API refused the request (HTTP 403). It may be rate-limited; try again later." ;;
        *)   die "GitHub API returned HTTP $status for $api" ;;
    esac

    pkg_url="$(grep -o '"browser_download_url": *"[^"]*iPhoneAudioBridge-[^"]*\.pkg"' "$WORK/release.json" \
        | head -n 1 | sed -E 's/.*"(https[^"]*)"$/\1/' || true)"
    [[ -n "$pkg_url" ]] || die "the $what has no iPhoneAudioBridge-*.pkg asset."

    PKG="$WORK/$(basename "$pkg_url")"
    say "Downloading $(basename "$pkg_url")"
    curl -fSL --progress-bar -o "$PKG" "$pkg_url" || die "download failed: $pkg_url"
fi

say "Checking the package"
# The package is ad-hoc signed (no paid Developer ID), so it is not "signed" in the pkgutil sense.
# Check the payload instead.
if ! pkgutil --expand-full "$PKG" "$WORK/full" >/dev/null 2>&1; then
    die "not a valid .pkg: $PKG"
fi
[[ -d "$WORK/full/driver.pkg/Payload/iPhoneAudio.driver" ]] \
    || die "package is missing iPhoneAudio.driver"
[[ -d "$WORK/full/helper.pkg/Payload/MacAudioBridge.app" ]] \
    || die "package is missing MacAudioBridge.app"
say "Package OK: contains iPhoneAudio.driver and MacAudioBridge.app"

cat <<EOF

This will install:
  iPhoneAudio.driver   -> /Library/Audio/Plug-Ins/HAL/   (the "iPhone Speaker & Mic" audio device)
  MacAudioBridge.app   -> /Applications/                  (menu bar app)
Then Core Audio restarts and the app opens.

EOF

if [[ "$DRY_RUN" == "1" ]]; then
    say "DRY_RUN=1: stopping before the install. Would run:"
    echo "    sudo installer -pkg \"$PKG\" -target /"
    exit 0
fi

say "Installing (sudo asks for your Mac password)"
sudo installer -pkg "$PKG" -target /

cat <<EOF

Installed. Next steps:
  1. Allow Microphone and Local Network for MacAudioBridge when macOS asks.
     (System Settings -> Privacy & Security)
  2. Install the iPhone app. See the iPhone section of:
     https://github.com/$REPO#iphone
  3. Open Audio Bridge on the iPhone, then choose "iPhone Speaker & Mic"
     in System Settings -> Sound (or in your meeting app).

To remove it later:
  curl -fsSL $RAW_URL/install.sh | bash -s -- --uninstall
EOF
