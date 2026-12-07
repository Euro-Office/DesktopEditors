#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: Euro-Office contributors

# Stages a built desktop-sdk output tree for the Euro-Office-arm Xcode build.
#
# Mirrors the "overlay the common payload + generate fonts/theme thumbnails"
# portion of the Linux Docker stage (desktop-apps/.docker/desktop-apps.bake.Dockerfile)
# and Windows' build.ps1 (step 9/9b) - see build/macos/README.md for the full
# picture and what this script deliberately does NOT do (build desktop-sdk
# itself, or run xcodebuild).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

STAGE_DIR="${STAGE_DIR:-}"
PAYLOAD_DIR="${PAYLOAD_DIR:-${REPO_ROOT}/build/deploy/common}"
CORE_FONTS_DIR="${CORE_FONTS_DIR:-${REPO_ROOT}/core-fonts}"

usage() {
    cat <<EOF
Usage: $(basename "$0") --stage-dir <path> [options]

Required:
  --stage-dir <path>       The desktop-sdk CMake build directory (must already
                            contain converter/x2t, allfontsgen and allthemesgen -
                            build desktop-sdk first, see "The steps" (step 1) in
                            build/macos/README.md).

Optional:
  --payload-dir <path>     Extracted desktop-common web payload.
                            Default: ${REPO_ROOT}/build/deploy/common
  --core-fonts-dir <path>  The core-fonts submodule checkout.
                            Default: ${REPO_ROOT}/core-fonts

Env vars STAGE_DIR, PAYLOAD_DIR, CORE_FONTS_DIR work the same as the matching
flags.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --stage-dir) STAGE_DIR="$2"; shift 2 ;;
        --payload-dir) PAYLOAD_DIR="$2"; shift 2 ;;
        --core-fonts-dir) CORE_FONTS_DIR="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument: $1" 1>&2; usage 1>&2; exit 1 ;;
    esac
done

if [ -z "${STAGE_DIR}" ]; then
    echo "error: --stage-dir is required." 1>&2
    usage 1>&2
    exit 1
fi

# The generators must not ship, and Xcode copies all of converter/, so the end
# of this script moves them to GENERATORS_DIR. Put them back for this run,
# unless a desktop-sdk rebuild has already placed fresh ones in converter/.
GENERATORS_DIR="${STAGE_DIR}/stage-generators"
for tool in allfontsgen allthemesgen; do
    if [ ! -e "${STAGE_DIR}/converter/${tool}" ] && [ -x "${GENERATORS_DIR}/${tool}" ]; then
        mv "${GENERATORS_DIR}/${tool}" "${STAGE_DIR}/converter/${tool}"
    fi
done

for tool in x2t allfontsgen allthemesgen; do
    if [ ! -x "${STAGE_DIR}/converter/${tool}" ]; then
        echo "error: ${STAGE_DIR}/converter/${tool} not found - build desktop-sdk first" 1>&2
        echo "(see \"The steps\" (step 1) in build/macos/README.md). This" 1>&2
        echo "script only stages an already-built tree, it doesn't build" 1>&2
        echo "desktop-sdk itself." 1>&2
        exit 1
    fi
done

NOTICE_FILES="LICENSE LICENSE-CC.txt 3DPARTYLICENSE NOTICE MODIFICATIONS.txt"
for f in index.html editors fonts providers converter ${NOTICE_FILES}; do
    if [ ! -e "${PAYLOAD_DIR}/${f}" ]; then
        echo "error: ${PAYLOAD_DIR}/${f} not found - build/extract the desktop-common" 1>&2
        echo "web payload first (see Prerequisites in build/macos/README.md for the" 1>&2
        echo "docker buildx bake desktop-common command)." 1>&2
        exit 1
    fi
done

echo "==> Merging web payload"
cp "${PAYLOAD_DIR}/index.html" "${STAGE_DIR}/index.html"
for f in ${NOTICE_FILES}; do cp "${PAYLOAD_DIR}/${f}" "${STAGE_DIR}/"; done
rm -rf "${STAGE_DIR}/editors" "${STAGE_DIR}/fonts" "${STAGE_DIR}/providers"
cp -R "${PAYLOAD_DIR}/editors" "${STAGE_DIR}/editors"
cp -R "${PAYLOAD_DIR}/fonts" "${STAGE_DIR}/fonts"
cp -R "${PAYLOAD_DIR}/providers" "${STAGE_DIR}/providers"
cp -R "${PAYLOAD_DIR}/converter/." "${STAGE_DIR}/converter/"

# allfontsgen/allthemesgen come with the core package (or the from-source core
# build) and are installed into converter/ next to x2t's dylibs.
echo "==> Generating fonts"
# allfontsgen caches: if converter/fonts.log matches what it just scanned AND
# converter/font_selection.bin (always that literal filename, regardless of
# --selection's value) already exists, it silently skips regeneration - exit
# 0, nothing written. Harmless on a first run, but breaks "safe to re-run" on
# a staging dir that's been staged before. Force a fresh run every time.
rm -f "${STAGE_DIR}/converter/fonts.log" "${STAGE_DIR}/converter/font_selection.bin"
"${STAGE_DIR}/converter/allfontsgen" \
    --use-system=1 \
    --input="${STAGE_DIR}/fonts" \
    --input="${CORE_FONTS_DIR}" \
    --allfonts="${STAGE_DIR}/converter/AllFonts.js" \
    --allfonts-web="${STAGE_DIR}/editors/sdkjs/common/AllFonts.js" \
    --output-web="${STAGE_DIR}/editors/fonts" \
    --selection="${STAGE_DIR}/converter/font_selection.bin"

# allfontsgen can exit 0 while writing effectively nothing (this bit us
# directly this session - it silently wrote an 8-byte font_selection.bin due
# to an unrelated bug in a dependency). Check real content, not just exit
# code or bare existence.
MIN_SELECTION_BYTES=1024
for f in "${STAGE_DIR}/converter/AllFonts.js" "${STAGE_DIR}/editors/sdkjs/common/AllFonts.js"; do
    if [ ! -s "$f" ]; then
        echo "error: allfontsgen did not produce $f" 1>&2
        exit 1
    fi
done
selection_size=$(stat -f %z "${STAGE_DIR}/converter/font_selection.bin" 2>/dev/null || echo 0)
if [ "${selection_size}" -lt "${MIN_SELECTION_BYTES}" ]; then
    echo "error: font_selection.bin is only ${selection_size} bytes (expected at least ${MIN_SELECTION_BYTES})" 1>&2
    echo "- allfontsgen likely exited 0 while finding no real fonts. Check its --input paths." 1>&2
    exit 1
fi

echo "==> Generating theme thumbnails"
"${STAGE_DIR}/converter/allthemesgen" \
    --converter-dir="${STAGE_DIR}/converter" \
    --src="${STAGE_DIR}/editors/sdkjs/slide/themes" \
    --allfonts="${STAGE_DIR}/converter/AllFonts.js" \
    --output="${STAGE_DIR}/editors/sdkjs/common/Images"

if [ -z "$(ls -A "${STAGE_DIR}/editors/sdkjs/common/Images" 2>/dev/null)" ]; then
    echo "error: allthemesgen did not populate editors/sdkjs/common/Images" 1>&2
    exit 1
fi

echo "==> Moving generator binaries out of converter/ (dev tools, not shipped)"
mkdir -p "${GENERATORS_DIR}"
mv -f "${STAGE_DIR}/converter/allfontsgen" "${STAGE_DIR}/converter/allthemesgen" "${GENERATORS_DIR}/"

echo ""
echo "Staging complete: ${STAGE_DIR}"
echo "Ready for: xcodebuild -project desktop-apps/macos/Euro-Office.xcodeproj -scheme Euro-Office-arm EO_MAC_STAGE_DIR=${STAGE_DIR} CONFIGURATION_BUILD_DIR=${REPO_ROOT}/build/macos/out build"
