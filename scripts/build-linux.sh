#!/usr/bin/env bash
# Builds the Linux x86_64 FFmpeg package. It runs natively in WSL (WSLg is only needed to open a
# window) or on an Ubuntu GitHub runner; the packaged .so files are the Linux half of the player's
# shared FFmpeg.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

if [[ "$(uname -s)" != "Linux" ]]; then
  die "run this script on Linux (WSL or the CI runner)"
fi
for tool in gcc make nasm; do
  command -v "${tool}" >/dev/null 2>&1 || die "${tool} is missing; install build-essential and nasm"
done

ensure_source
ensure_nvcodec_headers

WORK_DIR="${BUILD_DIR}/linux-x86_64"
PREFIX="${WORK_DIR}/prefix"
BUILD_PATH="${WORK_DIR}/build"
rm -rf "${WORK_DIR}"
mkdir -p "${PREFIX}" "${BUILD_PATH}"

mapfile -t FLAGS < <(ffmpeg_configure_flags)
FLAGS+=(
  --prefix="${PREFIX}"
  --arch=x86_64
  --target-os=linux
  --enable-pic
)
if [[ -n "${FFNVCODEC_DIR:-}" ]]; then
  # The ffnvcodec headers are not installed system-wide; point the compiler at the checkout.
  FLAGS+=(--extra-cflags="-I${FFNVCODEC_DIR}/include")
fi

log "configuring FFmpeg ${FFMPEG_VERSION} for Linux x86_64"
cd "${BUILD_PATH}"
"${SRC_DIR}/configure" "${FLAGS[@]}" | tee configure.log

log "building"
make -j"$(nproc)"

log "installing"
make install

PACKAGE="${DIST_DIR}/ffmpeg-${FFMPEG_VERSION}-linux-x86_64"
rm -rf "${PACKAGE}"
mkdir -p "${PACKAGE}/linux/x86_64" "${PACKAGE}/cmake" "${PACKAGE}/LICENSES"

# Keep the versioned libraries and the libav*.so symlinks: the symlink is what the linker records as
# the link name, the versioned file is what the dynamic loader resolves at runtime.
cp -a "${PREFIX}"/lib/libav*.so* "${PREFIX}"/lib/libsw*.so* "${PACKAGE}/linux/x86_64/"
cp -R "${PREFIX}/include" "${PACKAGE}/linux/x86_64/include"
cp "${ROOT_DIR}/cmake/FFmpegConfig.cmake" "${PACKAGE}/cmake/"
copy_licenses "${PACKAGE}/LICENSES"
write_flags "${PACKAGE}/configure-flags.txt" "${FLAGS[@]}"
write_build_info "${PACKAGE}/BUILD_INFO.txt" \
  "linux-x86_64 (shared)" \
  "$(gcc --version | head -1)" \
  "${PACKAGE}/configure-flags.txt"

cat > "${PACKAGE}/README.txt" <<'EOF'
FFmpeg shared libraries for the Coral player (Linux x86_64).

Layout:
  linux/x86_64/libav*.so*   versioned libraries and the linker symlinks
  linux/x86_64/include      headers
  cmake/FFmpegConfig.cmake

The build is LGPL-2.1-or-later, configured with --disable-gpl --disable-nonfree --disable-version3.

Replacing the libraries:
  Put a replacement directory first on LD_LIBRARY_PATH (or install the files system-wide) and keep
  the SONAME major version. The player links against the .so names, so an ABI-compatible build can
  be swapped in without rebuilding the application.
EOF

(
  cd "${DIST_DIR}"
  # The checksum names the archive, so `sha256sum -c` (and CoralMedia's fetch script) can verify the
  # download rather than individual files inside it.
  if command -v tar >/dev/null 2>&1; then
    tar -czf "ffmpeg-${FFMPEG_VERSION}-linux-x86_64.tar.gz" "ffmpeg-${FFMPEG_VERSION}-linux-x86_64"
    sha256sum "ffmpeg-${FFMPEG_VERSION}-linux-x86_64.tar.gz" > "ffmpeg-${FFMPEG_VERSION}-linux-x86_64.tar.gz.sha256"
  else
    sha256sum "ffmpeg-${FFMPEG_VERSION}-linux-x86_64/linux/x86_64/"lib*.so* > "ffmpeg-${FFMPEG_VERSION}-linux-x86_64.sha256"
  fi
)

log "package: ${PACKAGE}"
ls -1 "${PACKAGE}/linux/x86_64"
