#!/bin/sh
# Install the official native ktfmt build to ~/.local/bin.
# To update: change the version and checksums from the GitHub release.
set -eu

version=0.65.1
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)
        platform=linux-x86_64
        sum=3793d49fd547cc83c78722167f515ee63b46b5cff5bccd48b50a8aa9502b9e2a ;;
    Darwin-arm64)
        platform=macos-aarch64
        sum=693acc38e0f922e74560f2fde43b5b2af9ff7a9070fcc79401cd49c5cce9fa66 ;;
    *)
        echo "No native ktfmt for $(uname -s)-$(uname -m)" >&2
        exit 1 ;;
esac

name=ktfmt-$platform-$version
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

curl -sSfLo "$tmp/$name.tar.gz" "https://github.com/facebook/ktfmt/releases/download/v$version/$name.tar.gz"
if command -v sha256sum >/dev/null; then check=sha256sum; else check="shasum -a 256"; fi
echo "$sum  $tmp/$name.tar.gz" | $check -c - >/dev/null
tar -xzf "$tmp/$name.tar.gz" -C "$tmp"

mkdir -p "$HOME/.local/bin"
mv "$tmp/$name/ktfmt" "$HOME/.local/bin/ktfmt"
"$HOME/.local/bin/ktfmt" --version
