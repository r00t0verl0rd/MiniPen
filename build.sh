#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then echo 'Сборка приложения требует macOS.' >&2; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then echo 'Установите инструменты: xcode-select --install' >&2; exit 1; fi
if [[ -e MiniPen.app ]]; then echo 'MiniPen.app уже есть. Переместите старую сборку в другое место перед повторной сборкой.' >&2; exit 1; fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/minipen.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/MiniPen.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# Build the native macOS icon before signing, with no runtime dependencies.
iconset="$stage/MiniPen.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  /usr/bin/sips -z "$size" "$size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  retina=$((size * 2))
  /usr/bin/sips -z "$retina" "$retina" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp Info.plist "$app/Contents/Info.plist"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
# Validate the portable driver core before building the app.
xcrun clang -std=c11 -O2 -Wall -Wextra -Werror test_core.c -lm -o "$stage/test_core"
"$stage/test_core"
xcrun clang -arch "$(uname -m)" -fobjc-arc -mmacosx-version-min=12.0 -O2 -Wall -Wextra MiniPen.m \
  -framework Cocoa -framework IOKit -framework ApplicationServices -Wl,-dead_strip \
  -o "$app/Contents/MacOS/MiniPen"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
mv "$app" ./MiniPen.app
printf '\nГотово: %s/MiniPen.app\n' "$PWD"
printf 'Переместите MiniPen.app в Applications или ~/Applications перед первым запуском.\n'
