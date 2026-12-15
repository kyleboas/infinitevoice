#!/bin/sh
# Installs (or updates) InfiniteVoice:
#
#   curl -fsSL https://raw.githubusercontent.com/kyleboas/infinitevoice/main/install.sh | sh
#
# Downloads the latest release from GitHub, checks it against the release's published SHA-256,
# puts InfiniteVoice.app in /Applications (or ~/Applications), and
# links the infinitevoice command into ~/.local/bin. Running it again updates in place.
# Building from source instead: see install-from-source.sh.
set -eu

REPO=kyleboas/infinitevoice
BUNDLE=com.kyleboas.infinitevoice

say() { printf '%s\n' "$*"; }
fail() { printf 'InfiniteVoice: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || fail "this is a Mac app."
[ "$(uname -m)" = arm64 ] || fail "needs a Mac with Apple silicon (M1 or later)."
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 14 ] || fail "needs macOS 14 or later."

# Where it goes: an existing copy's folder, else /Applications if writable, else ~/Applications.
# (Only a copy of this app counts; a build from source has a different bundle id and is left alone.)
ours() { [ "$(defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null)" = "$BUNDLE" ]; }
if ours /Applications/InfiniteVoice.app; then dir=/Applications
elif ours "$HOME/Applications/InfiniteVoice.app"; then dir=$HOME/Applications
elif [ -w /Applications ] && [ ! -e /Applications/InfiniteVoice.app ]; then dir=/Applications
elif [ ! -e "$HOME/Applications/InfiniteVoice.app" ]; then dir=$HOME/Applications; mkdir -p "$dir"
else fail "another InfiniteVoice.app (a build from source?) is already in Applications; remove it first."
fi
app=$dir/InfiniteVoice.app

tag=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$REPO/releases/latest" |
  sed -n 's/^  "tag_name": "\([^"]*\)".*/\1/p' | head -n 1)
[ -n "$tag" ] || fail "couldn't find the latest release on GitHub."
want=${tag#v}
have=$(defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)
if [ "$have" = "$want" ]; then
  say "InfiniteVoice $have is already the latest version."
  exit 0
fi
[ -n "$have" ] && say "Updating InfiniteVoice $have → $want" || say "Installing InfiniteVoice $want"

tmp=$(mktemp -d)
mnt=$tmp/mnt
cleanup() { hdiutil detach -quiet "$mnt" 2>/dev/null || true; rm -rf "$tmp"; }
trap cleanup EXIT INT TERM

curl -fL --progress-bar -o "$tmp/InfiniteVoice.dmg" \
  "https://github.com/$REPO/releases/download/$tag/InfiniteVoice.dmg" ||
  fail "couldn't download InfiniteVoice $want from GitHub."

# Only install the exact file that was published: its SHA-256 must match the release's checksum.
curl -fsSL -o "$tmp/InfiniteVoice.dmg.sha256" \
  "https://github.com/$REPO/releases/download/$tag/InfiniteVoice.dmg.sha256" ||
  fail "couldn't download the checksum for InfiniteVoice $want."
expected=$(cut -d' ' -f1 < "$tmp/InfiniteVoice.dmg.sha256")
actual=$(shasum -a 256 "$tmp/InfiniteVoice.dmg" | cut -d' ' -f1)
[ -n "$expected" ] && [ "$expected" = "$actual" ] ||
  fail "the download doesn't match its published checksum; not installing it."
mkdir "$mnt"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mnt" "$tmp/InfiniteVoice.dmg"
codesign --verify --deep --strict "$mnt/InfiniteVoice.app" ||
  fail "the app inside the download is damaged; not installing it."
ditto "$mnt/InfiniteVoice.app" "$tmp/InfiniteVoice.app"

# Swap it in (quitting the old copy first, which also stops its voice server).
osascript -e "tell application id \"$BUNDLE\" to quit" >/dev/null 2>&1 || true
sleep 2
rm -rf "$app.old"
[ -d "$app" ] && mv "$app" "$app.old"
mv "$tmp/InfiniteVoice.app" "$app" || { [ -d "$app.old" ] && mv "$app.old" "$app"; fail "couldn't write to $dir."; }
rm -rf "$app.old"

# The infinitevoice command.
mkdir -p "$HOME/.local/bin"
ln -sf "$app/Contents/Resources/bin/infinitevoice" "$HOME/.local/bin/infinitevoice"

open "$app"
say "InfiniteVoice $want is installed in $dir."
[ -z "$have" ] && say "Allow Screen Recording when macOS asks, then open Infinite Flight and set its ATC volume to 0."
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) say "To use the infinitevoice command, add ~/.local/bin to your PATH (e.g. in ~/.zshrc: export PATH=\"\$HOME/.local/bin:\$PATH\")." ;;
esac
