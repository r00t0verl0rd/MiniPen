#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then echo 'Сборка приложения требует macOS.' >&2; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then echo 'Установите инструменты: xcode-select --install' >&2; exit 1; fi
# Rebuild in place, but never overwrite an unrelated file or application.
if [[ -e PenFlow.app || -L PenFlow.app ]]; then
  if [[ -L PenFlow.app || ! -d PenFlow.app ]] || [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' PenFlow.app/Contents/Info.plist 2>/dev/null || true)" != local.penflow.wacom ]]; then
    echo 'PenFlow.app не является ожидаемой сборкой PenFlow. Переместите его вручную.' >&2; exit 1
  fi
fi
# Stage on the same filesystem for a safe replacement after signing.
stage=$(mktemp -d "$PWD/.penflow-build.XXXXXXXX")
cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -d "$stage/previous.app" && ! -e PenFlow.app && ! -L PenFlow.app ]]; then
    if ! mv "$stage/previous.app" ./PenFlow.app; then
      echo "Не удалось восстановить старую сборку. Она сохранена в $stage/previous.app" >&2
      exit 1
    fi
  elif [[ -d "$stage/previous.app" && "$rc" != 0 ]]; then
    echo "Предыдущая сборка сохранена в $stage/previous.app" >&2
    exit "$rc"
  fi
  rm -rf "$stage"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
app="$stage/PenFlow.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# Build the native macOS icon before signing, with no runtime dependencies.
iconset="$stage/PenFlow.iconset"
mkdir -p "$iconset"
# Build one opaque, centered macOS icon shape rather than nesting a
# pre-rounded image inside the system's legacy-icon wrapper.
iconSource="$stage/AppIcon.png"
xcrun clang -std=c11 -O2 -Wall -Wextra -Werror Resources/prepare-icon.c \
  -framework CoreFoundation -framework CoreGraphics -framework ImageIO \
  -o "$stage/prepare-icon"
"$stage/prepare-icon" Resources/AppIcon.png "$iconSource"
for size in 16 32 128 256 512; do
  /usr/bin/sips -z "$size" "$size" "$iconSource" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  retina=$((size * 2))
  /usr/bin/sips -z "$retina" "$retina" "$iconSource" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp Info.plist "$app/Contents/Info.plist"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
# Validate the portable driver core before building the app.
xcrun clang -std=c11 -O2 -Wall -Wextra -Werror test_core.c -lm -o "$stage/test_core"
"$stage/test_core"
xcrun clang -arch "$(uname -m)" -fobjc-arc -mmacosx-version-min=12.0 -O2 -Wall -Wextra PenFlow.m \
  -framework Cocoa -framework IOKit -framework ApplicationServices -Wl,-dead_strip \
  -o "$app/Contents/MacOS/PenFlow"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
if [[ -e PenFlow.app ]]; then
  mv ./PenFlow.app "$stage/previous.app"
fi
mv "$app" ./PenFlow.app
touch ./PenFlow.app
printf '\nГотово: %s/PenFlow.app\n' "$PWD"
printf 'Переместите PenFlow.app в Applications или ~/Applications перед первым запуском.\n'
