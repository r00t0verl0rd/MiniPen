#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then echo 'Сборка приложения требует macOS.' >&2; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then echo 'Установите инструменты: xcode-select --install' >&2; exit 1; fi
if [[ -e MiniPen.app ]]; then echo 'MiniPen.app уже есть. Переместите старую сборку в другое место перед повторной сборкой.' >&2; exit 1; fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/minipen.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/MiniPen.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
xcrun clang -arch "$(uname -m)" -fobjc-arc -mmacosx-version-min=12.0 -O2 -Wall -Wextra MiniPen.m \
  -framework Cocoa -framework IOKit -framework ApplicationServices -Wl,-dead_strip \
  -o "$app/Contents/MacOS/MiniPen"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
mv "$app" ./MiniPen.app
printf '\nГотово: %s/MiniPen.app\n' "$PWD"
printf 'Переместите MiniPen.app в Applications или ~/Applications перед первым запуском.\n'
