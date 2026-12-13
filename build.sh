#!/bin/bash
# MetaFlow: сборка и запуск одной командой:  ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

APP="build/MetaFlow.app"
ET_VERSION="13.68"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)
echo "▸ MetaFlow ${VERSION}"

# 1. ExifTool (если его нет в Resources — скачается автоматически)
if [ ! -f Resources/exiftool/exiftool ]; then
    echo "→ Скачиваю ExifTool ${ET_VERSION}…"
    mkdir -p Resources
    curl -fsSL "https://codeload.github.com/exiftool/exiftool/tar.gz/refs/tags/${ET_VERSION}" -o /tmp/exiftool.tgz
    rm -rf Resources/exiftool "/tmp/exiftool-${ET_VERSION}"
    tar xzf /tmp/exiftool.tgz -C /tmp
    mv "/tmp/exiftool-${ET_VERSION}" Resources/exiftool
    rm -rf Resources/exiftool/{t,html,arg_files,build_geolocation,build_tag_lookup,config_files,fmt_files,validate}
fi

# 2. Сборка
echo "→ Собираю…"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/MetaFlow"

# 3. Упаковка в .app
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${BIN}" "${APP}/Contents/MacOS/MetaFlow"
cp Resources/Info.plist "${APP}/Contents/Info.plist"
cp -R Resources/exiftool "${APP}/Contents/Resources/exiftool"
chmod +x "${APP}/Contents/Resources/exiftool/exiftool"

# 4. Иконка из icon.png (квадратный PNG)
if [ -f icon.png ]; then
    ICONSET="build/AppIcon.iconset"
    rm -rf "${ICONSET}"; mkdir -p "${ICONSET}"
    for s in 16 32 128 256 512; do
        sips -z ${s} ${s} icon.png --out "${ICONSET}/icon_${s}x${s}.png" >/dev/null
        sips -z $((s*2)) $((s*2)) icon.png --out "${ICONSET}/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "${ICONSET}" -o "${APP}/Contents/Resources/AppIcon.icns"
    rm -rf "${ICONSET}"
fi

codesign --force --deep --sign - "${APP}" >/dev/null 2>&1 || true

echo "✓ Готово: ${APP}"
open "${APP}"
