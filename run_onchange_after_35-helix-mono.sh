#!/bin/bash
# Installs Helix Mono (https://helixdb.github.io/helix-mono/, OFL 1.1) and sets
# it as Rex's terminal font. It has no Homebrew cask, so this downloads the
# pinned release and checks its hash. Runs again whenever this file changes.
set -euo pipefail

version=1.0
sha256=f163b110b1d9fd87fcf5fed69fd20491b8b46170bffd93d4e1db0df5548fdb80
url="https://github.com/HelixDB/helix-mono/releases/download/v$version/HelixMono-$version.zip"
fonts="$HOME/Library/Fonts"

# Always install all files: chezmoi reruns this after a failure, and a
# half-finished earlier run must not count as installed.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/font.zip" "$url"
echo "$sha256  $tmp/font.zip" | shasum -a 256 -c --quiet
mkdir -p "$fonts"
bsdtar -xf "$tmp/font.zip" -C "$fonts" --strip-components 2 'HelixMono/ttf/*.ttf'

# Rex keeps its font in its preferences; it reads them when it starts.
defaults write com.superlogical.rex Workspace.terminalFontName -string "Helix Mono"
