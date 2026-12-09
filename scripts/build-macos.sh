#!/usr/bin/env bash
# Builds the macOS FFmpeg package (arm64 or x86_64) for the Coral player.
#
# The player uses the platform VideoToolbox/AVFoundation path for the containers and codecs that
# AVFoundation knows (MP4/MOV/TS, H.264/HEVC/ProRes) and falls back to these FFmpeg libraries for the
# ones it does not (Matroska/WebM, VP8/VP9/AV1, Ogg/Opus/Vorbis, MPEG-PS). The libraries are built
# with FFmpeg's native decoders only, without GPL or nonfree components, so the package stays
# LGPL-2.1-or-later.
#
# Usage:
#   ./scripts/build-macos.sh
#   ARCH=x86_64 ./scripts/build-macos.sh     # Intel package
#
# The resulting tree is dist/ffmpeg-<version>-macos-<arch>/:
#   apple/<arch>/libav*.dylib   shared libraries (install names @rpath/...)
#   apple/<arch>/include        public headers
#   cmake/FFmpegConfig.cmake    imported FFmpeg::ffmpeg target
#   LICENSES/ BUILD_INFO.txt    LGPL texts and the exact configure flags

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

if [[ "$(uname -s)" != "Darwin" ]]; then
  die "run this script on macOS"
fi
for tool in clang make; do
  command -v "${tool}" >/dev/null 2>&1 || die "${tool} is missing; install the Xcode Command Line Tools"
done

ARCH="${ARCH:-$(uname -m)}"
case "${ARCH}" in
  arm64|x86_64) ;;
  *) die "unsupported ARCH '${ARCH}' (expected arm64 or x86_64)" ;;
esac

# The application targets macOS 13.3 (see README), so the package must not require a newer runtime.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.3}"
ensure_source

WORK_DIR="${BUILD_DIR}/macos-${ARCH}"
PREFIX="${WORK_DIR}/prefix"
BUILD_PATH="${WORK_DIR}/build"
rm -rf "${WORK_DIR}"
mkdir -p "${PREFIX}" "${BUILD_PATH}"

# FFmpeg 9's native AV1 decoder is hardware-only (`av1` has the `dr1` capability), so an AV1 file on
# a Mac whose VideoToolbox session cannot be created has no software path. Build libdav1d from source
# as a static library: the Homebrew bottle is built for the host OS and would raise the package's
# minimum macOS version, while a static build keeps the FFmpeg package self-contained and the
# deployment target at 13.3.
DAV1D_DISABLE="${FFMPEG_DISABLE_LIBDAV1D:-0}"
DAV1D_VERSION="${DAV1D_VERSION:-1.5.5}"
DAV1D_TARBALL="${DAV1D_TARBALL:-${ROOT_DIR}/dav1d-${DAV1D_VERSION}.tar.gz}"
DAV1D_URL="${DAV1D_URL:-https://code.videolan.org/videolan/dav1d/-/archive/${DAV1D_VERSION}/dav1d-${DAV1D_VERSION}.tar.gz}"
DAV1D_PREFIX="${WORK_DIR}/dav1d-prefix"
if [[ "${DAV1D_DISABLE}" != "1" ]]; then
  MESON_BIN="$(command -v meson || true)"
  NINJA_BIN="$(command -v ninja || true)"
  if [[ -z "${MESON_BIN}" && -x "${HOME}/Library/Python/3.9/bin/meson" ]]; then
    MESON_BIN="${HOME}/Library/Python/3.9/bin/meson"
    export PATH="${HOME}/Library/Python/3.9/bin:${PATH}"
  fi
  if [[ -z "${NINJA_BIN}" && -x "${HOME}/Library/Python/3.9/bin/ninja" ]]; then
    NINJA_BIN="${HOME}/Library/Python/3.9/bin/ninja"
  fi
  if [[ -n "${MESON_BIN}" && -n "${NINJA_BIN}" ]]; then
    if [[ ! -f "${DAV1D_TARBALL}" ]]; then
      log "downloading dav1d ${DAV1D_VERSION}"
      curl -fL --retry 3 -o "${DAV1D_TARBALL}" "${DAV1D_URL}"
    fi
    DAV1D_SRC="${WORK_DIR}/dav1d-src"
    rm -rf "${DAV1D_SRC}"
    mkdir -p "${DAV1D_SRC}"
    tar -xf "${DAV1D_TARBALL}" -C "${DAV1D_SRC}" --strip-components=1
    log "building dav1d ${DAV1D_VERSION} (static, macOS ${MACOSX_DEPLOYMENT_TARGET})"
    (
      cd "${DAV1D_SRC}"
      "${MESON_BIN}" setup build --prefix="${DAV1D_PREFIX}" --libdir=lib \
        --default-library=static -Db_staticpic=true -Denable_tools=false -Denable_tests=false \
        --buildtype=release -Dc_args="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}" \
        -Denable_asm=true
      "${NINJA_BIN}" -C build
      "${NINJA_BIN}" -C build install
    )
    export PKG_CONFIG_PATH="${DAV1D_PREFIX}/lib/pkgconfig${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
    export FFMPEG_DISABLE_LIBDAV1D=0
    log "using static libdav1d ${DAV1D_VERSION} from ${DAV1D_PREFIX}"
  else
    log "meson/ninja are missing (python3 -m pip install --user meson ninja); AV1 stays on the hardware-only native decoder"
    export FFMPEG_DISABLE_LIBDAV1D=1
  fi
fi

# macOS ships bash 3.2, which has no `mapfile`; collect the shared flags line by line instead.
FLAGS=()
while IFS= read -r flag; do
  [[ -n "${flag}" ]] && FLAGS+=("${flag}")
done < <(ffmpeg_configure_flags)
FLAGS+=(
  --prefix="${PREFIX}"
  --arch="${ARCH}"
  --target-os=darwin
  # Every consumer resolves the dylibs through its own @rpath; the CoralPlayer bundle adds
  # @executable_path/../Frameworks, so a copied app works from the build tree, a DMG and /Applications.
  --install-name-dir=@rpath
  --enable-pic
  # The macOS platform decoder is VideoToolbox, but the FFmpeg fallback can also request it for the
  # codecs the platform extractor does not expose. It needs no external library.
  --enable-videotoolbox
  --extra-cflags="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}"
  --extra-ldflags="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}"
)

log "configuring FFmpeg ${FFMPEG_VERSION} for macOS ${ARCH}"
cd "${BUILD_PATH}"
"${SRC_DIR}/configure" "${FLAGS[@]}" | tee configure.log

log "building"
make -j"$(sysctl -n hw.ncpu)"

log "installing"
make install

PACKAGE="${DIST_DIR}/ffmpeg-${FFMPEG_VERSION}-macos-${ARCH}"
rm -rf "${PACKAGE}"
mkdir -p "${PACKAGE}/apple/${ARCH}" "${PACKAGE}/cmake" "${PACKAGE}/LICENSES"

# Keep the versioned dylibs and the libav*.dylib symlinks. The linker records the symlink name;
# dyld resolves the versioned file. Both install names point at @rpath.
cp -a "${PREFIX}"/lib/libav*.dylib "${PREFIX}"/lib/libsw*.dylib "${PACKAGE}/apple/${ARCH}/"
cp -R "${PREFIX}/include" "${PACKAGE}/apple/${ARCH}/include"
cp "${ROOT_DIR}/cmake/FFmpegConfig.cmake" "${PACKAGE}/cmake/"
copy_licenses "${PACKAGE}/LICENSES"
if [[ -n "${DAV1D_SRC:-}" && -f "${DAV1D_SRC}/COPYING" ]]; then
  cp "${DAV1D_SRC}/COPYING" "${PACKAGE}/LICENSES/dav1d-COPYING"
fi
write_flags "${PACKAGE}/configure-flags.txt" "${FLAGS[@]}"
write_build_info "${PACKAGE}/BUILD_INFO.txt" \
  "macos-${ARCH} (shared)" \
  "$(clang --version | head -1)" \
  "${PACKAGE}/configure-flags.txt"

cat > "${PACKAGE}/README.txt" <<'PACKAGE_README'
FFmpeg shared libraries for the Coral player (macOS).

Layout:
  apple/<arch>/libav*.dylib   versioned libraries and linker symlinks
  apple/<arch>/include        headers
  cmake/FFmpegConfig.cmake    imported FFmpeg::ffmpeg target
  BUILD_INFO.txt              version, source and configure flags
  LICENSES/                   LGPL texts

The build is LGPL-2.1-or-later, configured with --disable-gpl --disable-nonfree --disable-version3.
The install names are @rpath/libav*.dylib, so an application resolves them through its own rpath
(the CoralPlayer bundle uses @executable_path/../Frameworks). libdav1d is linked statically for AV1,
so the package has no separate dav1d dylib.
PACKAGE_README

(
  cd "${DIST_DIR}"
  if command -v shasum >/dev/null 2>&1; then
    tar -czf "ffmpeg-${FFMPEG_VERSION}-macos-${ARCH}.tar.gz" "ffmpeg-${FFMPEG_VERSION}-macos-${ARCH}"
    shasum -a 256 "ffmpeg-${FFMPEG_VERSION}-macos-${ARCH}.tar.gz" \
      > "ffmpeg-${FFMPEG_VERSION}-macos-${ARCH}.tar.gz.sha256"
  else
    shasum -a 256 "ffmpeg-${FFMPEG_VERSION}-macos-${ARCH}/apple/${ARCH}/"lib*.dylib \
      > "ffmpeg-${FFMPEG_VERSION}-macos-${ARCH}.sha256"
  fi
)

log "package: ${PACKAGE}"
ls -1 "${PACKAGE}/apple/${ARCH}"
