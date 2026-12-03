#!/usr/bin/env bash
# Builds a single shared libffmpeg.so per Android ABI from FFmpeg's static libraries.
#
# The CoralMedia package historically shipped one libffmpeg.so per ABI, so the script links the
# static archives into one .so instead of installing several libav*.so files.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
[[ -n "${NDK}" && -d "${NDK}" ]] || die "set ANDROID_NDK_HOME to an installed NDK"
[[ -d "${NDK}/toolchains/llvm/prebuilt" ]] ||
  die "${NDK} does not look like an NDK (no toolchains/llvm/prebuilt)"

API_LEVEL="${API_LEVEL:-21}"
# FFmpeg 9's native AV1 decoder is hardware-only and libdav1d is not cross-compiled for Android in
# this script, so the Android build exposes AV1 through the platform decoder instead.
export FFMPEG_DISABLE_LIBDAV1D=1
if [[ -n "${NDK_HOST_TAG:-}" ]]; then
  HOST_TAG="${NDK_HOST_TAG}"
else
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) HOST_TAG="windows-x86_64" ;;
    *) HOST_TAG="linux-x86_64" ;;
  esac
fi
TOOLCHAIN="${NDK}/toolchains/llvm/prebuilt/${HOST_TAG}"

ensure_source

build_abi() {
  local abi="$1"
  local arch="$2"
  local cpu="$3"
  local target="$4"

  local work="${BUILD_DIR}/android/${abi}"
  local prefix="${work}/prefix"
  local build="${work}/build"
  local cc="${TOOLCHAIN}/bin/${target}${API_LEVEL}-clang"
  local cxx="${TOOLCHAIN}/bin/${target}${API_LEVEL}-clang++"

  rm -rf "${work}"
  mkdir -p "${prefix}" "${build}"

  mapfile -t FLAGS < <(ffmpeg_configure_flags)
  FLAGS+=(
    --prefix="${prefix}"
    --target-os=android
    --arch="${arch}"
    --cpu="${cpu}"
    --enable-cross-compile
    --enable-pic
    --enable-static
    --disable-shared
    --disable-zlib
    --disable-bzlib
    --disable-lzma
    --disable-iconv
    # FFmpeg 9's aarch64 tx_float_neon.S uses non-PIC relocations that the whole-archive link
    # into libffmpeg.so rejects; the scalar path is still used by the player's codecs.
    --disable-neon
    --cc="${cc}"
    --cxx="${cxx}"
    --ar="${TOOLCHAIN}/bin/llvm-ar"
    --ranlib="${TOOLCHAIN}/bin/llvm-ranlib"
    --strip="${TOOLCHAIN}/bin/llvm-strip"
    --nm="${TOOLCHAIN}/bin/llvm-nm"
    # No --sysroot: the NDK's versioned clang wrapper already points at the sysroot of the API level
    # its name carries, and an explicit path only makes configure fail when a toolchain tree does not
    # match the layout assumed here.
  )

  # FFmpeg's first check compiles and links `int main(void){ return 0; }`, and when that fails it only
  # says "the compiler is unable to create an executable file" -- printing nothing about why. Running
  # the same check here first turns a broken or incomplete toolchain into an actionable error.
  log "checking the ${abi} toolchain"
  printf 'int main(void){ return 0; }\n' > "${build}/toolchain-probe.c"
  if ! "${cc}" -o "${build}/toolchain-probe" "${build}/toolchain-probe.c" 2> "${build}/toolchain-probe.log"; then
    cat "${build}/toolchain-probe.log" >&2
    ls -l "${cc}" >&2 || true
    die "the ${abi} compiler cannot link a trivial program (see the error above)"
  fi

  log "configuring FFmpeg ${FFMPEG_VERSION} for Android ${abi}"
  (
    cd "${build}"
    if ! "${SRC_DIR}/configure" "${FLAGS[@]}" | tee configure.log; then
      tail -40 "${build}/ffbuild/config.log" >&2 || true
      die "configure failed for Android ${abi}"
    fi
    make -j"$(nproc)"
    make install
  )

  # One shared library per ABI, as the player's package expects.
  "${cc}" -shared -o "${prefix}/libffmpeg.so" \
    -Wl,-soname,libffmpeg.so \
    -Wl,--whole-archive \
    "${prefix}/lib/libavformat.a" \
    "${prefix}/lib/libavcodec.a" \
    "${prefix}/lib/libswresample.a" \
    "${prefix}/lib/libswscale.a" \
    "${prefix}/lib/libavutil.a" \
    -Wl,--no-whole-archive \
    -lm -llog -landroid -latomic

  local package="${DIST_DIR}/ffmpeg-${FFMPEG_VERSION}-android"
  mkdir -p "${package}/android/${abi}"
  cp "${prefix}/libffmpeg.so" "${package}/android/${abi}/"
  cp -R "${prefix}/include" "${package}/android/${abi}/include"
  write_flags "${package}/configure-${abi}-flags.txt" "${FLAGS[@]}"
}

# arm64-v8a
build_abi "arm64-v8a" "aarch64" "armv8-a" "aarch64-linux-android"

# armeabi-v7a
build_abi "armeabi-v7a" "arm" "armv7-a" "armv7a-linux-androideabi"

PACKAGE="${DIST_DIR}/ffmpeg-${FFMPEG_VERSION}-android"
mkdir -p "${PACKAGE}/cmake" "${PACKAGE}/LICENSES"
cp "${ROOT_DIR}/cmake/FFmpegConfig.cmake" "${PACKAGE}/cmake/"
copy_licenses "${PACKAGE}/LICENSES"
write_build_info "${PACKAGE}/BUILD_INFO.txt" \
  "android (arm64-v8a, armeabi-v7a, shared libffmpeg.so)" \
  "Android NDK ${NDK} (clang $(basename "${TOOLCHAIN}"))" \
  "${PACKAGE}/configure-arm64-v8a-flags.txt"

(
  cd "${DIST_DIR}"
  # The checksum names the archive, so a download can be verified with `sha256sum -c`.
  tar -czf "ffmpeg-${FFMPEG_VERSION}-android.tar.gz" "ffmpeg-${FFMPEG_VERSION}-android"
  sha256sum "ffmpeg-${FFMPEG_VERSION}-android.tar.gz" > "ffmpeg-${FFMPEG_VERSION}-android.tar.gz.sha256"
)

log "package: ${PACKAGE}"
