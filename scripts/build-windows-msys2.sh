#!/usr/bin/env bash
# Builds the Windows x64 FFmpeg package inside an MSYS2 MINGW64 shell.
#
# The output is a shared (DLL) build: applications link the import libraries (*.dll.a) and ship the
# DLLs next to the executable. Keeping FFmpeg shared is what lets a user replace the DLLs with a
# compatible build, and it keeps the LGPL obligations to a dynamic link.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

if [[ "${MSYSTEM:-}" != "MINGW64" ]]; then
  die "run this script from an MSYS2 MINGW64 shell (msys2_shell.cmd -mingw64)"
fi
for tool in gcc make nasm; do
  command -v "${tool}" >/dev/null 2>&1 || die "${tool} is missing; install the mingw-w64-x86_64 toolchain"
done

ensure_source

WORK_DIR="${BUILD_DIR}/windows-x64"
PREFIX="${WORK_DIR}/prefix"
BUILD_PATH="${WORK_DIR}/build"
rm -rf "${WORK_DIR}"
mkdir -p "${PREFIX}" "${BUILD_PATH}"

mapfile -t FLAGS < <(ffmpeg_configure_flags)
FLAGS+=(
  --prefix="${PREFIX}"
  --arch=x86_64
  --target-os=mingw32
  --extra-cflags="-O2"
  --extra-ldflags="-Wl,--dynamicbase -Wl,--nxcompat"
)

log "configuring FFmpeg ${FFMPEG_VERSION} for Windows x64 (MSYS2/MinGW)"
cd "${BUILD_PATH}"
"${SRC_DIR}/configure" "${FLAGS[@]}" | tee configure.log

log "building"
make -j"$(nproc)"

log "installing"
make install

PACKAGE="${DIST_DIR}/ffmpeg-${FFMPEG_VERSION}-windows-x64"
rm -rf "${PACKAGE}"
mkdir -p "${PACKAGE}/windows/x64" "${PACKAGE}/cmake" "${PACKAGE}/LICENSES"

cp "${PREFIX}"/bin/*.dll "${PACKAGE}/windows/x64/"
cp "${PREFIX}"/lib/*.dll.a "${PACKAGE}/windows/x64/"
# The MinGW runtime DLLs the FFmpeg DLLs import. Shipping them keeps the package self-contained for
# an application that only drops windows/x64 next to its executable.
for runtime in libwinpthread-1.dll libgcc_s_seh-1.dll; do
  if [[ -f "/mingw64/bin/${runtime}" ]]; then
    cp "/mingw64/bin/${runtime}" "${PACKAGE}/windows/x64/"
  fi
done
cp /mingw64/bin/libdav1d-*.dll "${PACKAGE}/windows/x64/" 2>/dev/null || true
cp -R "${PREFIX}/include" "${PACKAGE}/windows/x64/include"
cp "${ROOT_DIR}/cmake/FFmpegConfig.cmake" "${PACKAGE}/cmake/"
copy_licenses "${PACKAGE}/LICENSES"
if [[ -f /mingw64/share/licenses/dav1d/COPYING ]]; then
  cp /mingw64/share/licenses/dav1d/COPYING "${PACKAGE}/LICENSES/dav1d-COPYING"
fi
write_flags "${PACKAGE}/configure-flags.txt" "${FLAGS[@]}"
write_build_info "${PACKAGE}/BUILD_INFO.txt" \
  "windows-x64 (MSYS2/MinGW-w64, shared)" \
  "$(gcc --version | head -1)" \
  "${PACKAGE}/configure-flags.txt"

cat > "${PACKAGE}/README.txt" <<'EOF'
FFmpeg shared libraries for the Coral player (Windows x64).

Layout:
  windows/x64/*.dll      runtime libraries (place these next to the application executable or on PATH)
  windows/x64/*.dll.a    import libraries for the linker
  windows/x64/include    headers
  cmake/FFmpegConfig.cmake

The build is LGPL-2.1-or-later, configured with --disable-gpl --disable-nonfree --disable-version3.

Replacing the libraries:
  The DLL names carry FFmpeg's ABI major version (avcodec-62.dll, ...). A user may replace these
  DLLs with another build that has the same ABI major version; the application does not need to be
  rebuilt. Keep the import libraries in sync when rebuilding the application.
EOF

(
  cd "${DIST_DIR}"
  # The checksum names the archive, so a download can be verified with `sha256sum -c`.
  if command -v zip >/dev/null 2>&1; then
    zip -qr "ffmpeg-${FFMPEG_VERSION}-windows-x64.zip" "ffmpeg-${FFMPEG_VERSION}-windows-x64"
    sha256sum "ffmpeg-${FFMPEG_VERSION}-windows-x64.zip" > "ffmpeg-${FFMPEG_VERSION}-windows-x64.zip.sha256"
  else
    sha256sum "ffmpeg-${FFMPEG_VERSION}-windows-x64/windows/x64/"*.dll > "ffmpeg-${FFMPEG_VERSION}-windows-x64.sha256"
  fi
)

log "package: ${PACKAGE}"
ls -1 "${PACKAGE}/windows/x64"
