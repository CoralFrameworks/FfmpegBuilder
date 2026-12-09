#!/usr/bin/env bash
# Shared helpers for the FFmpeg build scripts.
#
# The scripts in this directory build a shared, LGPL FFmpeg for the Coral player. The package they
# produce is deliberately a plain directory tree: an application can replace the shared libraries
# with another ABI-compatible build without rebuilding the player, which is also what the LGPL
# requires of the distributed binaries.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

FFMPEG_VERSION="${FFMPEG_VERSION:-9.1}"
FFMPEG_TARBALL="${FFMPEG_TARBALL:-${ROOT_DIR}/ffmpeg-${FFMPEG_VERSION}.tar.xz}"
FFMPEG_URL="${FFMPEG_URL:-https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz}"
BUILD_DIR="${BUILD_DIR:-${ROOT_DIR}/.build}"
SRC_DIR="${SRC_DIR:-${BUILD_DIR}/src/ffmpeg-${FFMPEG_VERSION}}"
DIST_DIR="${DIST_DIR:-${ROOT_DIR}/dist}"

log() {
  printf '\n==> %s\n' "$*"
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

ensure_source() {
  if [[ -d "${SRC_DIR}" ]]; then
    return
  fi
  mkdir -p "${BUILD_DIR}/src"
  if [[ ! -f "${FFMPEG_TARBALL}" ]]; then
    log "downloading ${FFMPEG_URL}"
    command -v curl >/dev/null 2>&1 || die "curl is required to download the FFmpeg source"
    curl -fL --retry 3 --retry-delay 2 -o "${FFMPEG_TARBALL}" "${FFMPEG_URL}"
  fi
  log "extracting ${FFMPEG_TARBALL}"
  tar -xf "${FFMPEG_TARBALL}" -C "${BUILD_DIR}/src"
  [[ -d "${SRC_DIR}" ]] || die "the tarball did not contain ${SRC_DIR}"
}

# The decoders, demuxers, parsers and bitstream filters the Coral player uses. FFmpeg's native
# decoders cover every format the WMF backend does not; the external GPL libraries are not needed.
# macOS /bin/bash is 3.2, where expanding an empty array under `set -u` aborts the function. The
# `${name[@]+...}` form used below is compatible with bash 3.2 and later and expands exactly the same
# non-empty arrays on Linux/Windows (bash 4+), so the platform flags are unchanged there.
ffmpeg_configure_flags() {
  local decoders="aac,ac3,alac,av1,dca,eac3,flac,h263,h264,hevc,mp2,mp3,mpeg2video,mpeg4,opus,pcm_alaw,pcm_f32le,pcm_mulaw,pcm_s16le,pcm_s24le,pcm_s32le,prores,theora,truehd,vorbis,vp8,vp9,wmav2"
  local dav1d=()
  # The Linux player asks FFmpeg for a hardware decoder at run time (see
  # CoralMedia's SimpleVideoDecoder), so the libraries have to be built with the accelerators the
  # host can provide. VAAPI needs libva headers; NVDEC needs the ffnvcodec headers and clang. Both
  # are detected, and the build scripts fetch the nv-codec-headers checkout when it is missing.
  local hwaccels=()
  if [[ "${FFMPEG_DISABLE_VAAPI:-0}" != "1" ]] && pkg-config --exists libva 2>/dev/null; then
    hwaccels+=(--enable-vaapi)
  fi
  if [[ "${FFMPEG_DISABLE_NVDEC:-0}" != "1" ]] &&
     [[ -f "${FFNVCODEC_DIR:-}/include/ffnvcodec/nvEncodeAPI.h" ]]; then
    hwaccels+=(--enable-ffnvcodec --enable-cuda-llvm --enable-nvdec)
  fi
  if [[ "${FFMPEG_DISABLE_LIBDAV1D:-0}" != "1" ]]; then
    decoders+=",libdav1d"
    dav1d+=(--enable-libdav1d)
  fi
  # The accelerators are enabled one by one in `hwaccels`; a blanket --disable-hwaccels would make
  # the player's runtime probe fall back to software on a machine that can decode in hardware.
  printf '%s\n' \
    --disable-static \
    --enable-shared \
    --disable-programs \
    --disable-doc \
    --disable-debug \
    --disable-network \
    --disable-autodetect \
    --disable-gpl \
    --disable-nonfree \
    --disable-version3 \
    --disable-avdevice \
    --disable-avfilter \
    --disable-devices \
    --disable-encoders \
    --disable-decoders \
    --disable-muxers \
    --disable-demuxers \
    --disable-parsers \
    --disable-bsfs \
    --disable-protocols \
    --disable-filters \
    --enable-protocol=file \
    --enable-decoder="${decoders}" \
    --enable-demuxer=aac,avi,flac,flv,matroska,mov,mp3,mpeg,mpegts,ogg,wav \
    --enable-parser=aac,ac3,av1,dca,flac,h264,hevc,mpeg4video,mpegaudio,mpegvideo,opus,vorbis,vp8,vp9 \
    ${dav1d[@]+"${dav1d[@]}"} \
    ${hwaccels[@]+"${hwaccels[@]}"} \
    --enable-bsf=aac_adtstoasc,h264_mp4toannexb,hevc_mp4toannexb
}

# Installs the ffnvcodec headers FFmpeg needs for the NVDEC/CUDA hwaccels. They are header-only and
# LGPL-compatible, and FFmpeg's configure looks them up with pkg-config (`ffnvcodec >= 12.1.14.0`),
# so the checkout is installed into a small prefix in the build directory instead of only being
# pointed at with -I.
ensure_nvcodec_headers() {
  if [[ "${FFMPEG_DISABLE_NVDEC:-0}" == "1" ]]; then
    return
  fi
  if [[ -n "${FFNVCODEC_DIR:-}" && -f "${FFNVCODEC_DIR}/lib/pkgconfig/ffnvcodec.pc" ]]; then
    return
  fi
  local checkout="${BUILD_DIR}/nv-codec-headers"
  local prefix="${BUILD_DIR}/nv-codec-headers-prefix"
  if [[ ! -f "${checkout}/include/ffnvcodec/nvEncodeAPI.h" ]]; then
    command -v git >/dev/null 2>&1 || {
      log "git is missing; the NVDEC hwaccel stays disabled"
      return
    }
    log "fetching the nv-codec-headers checkout"
    rm -rf "${checkout}"
    git clone --depth 1 https://github.com/FFmpeg/nv-codec-headers.git "${checkout}" ||
      { log "could not clone nv-codec-headers; the NVDEC hwaccel stays disabled"; return; }
  fi
  if [[ ! -f "${prefix}/lib/pkgconfig/ffnvcodec.pc" ]]; then
    rm -rf "${prefix}"
    log "installing the ffnvcodec headers into ${prefix}"
    make -C "${checkout}" install PREFIX="${prefix}" >/dev/null ||
      { log "could not install nv-codec-headers; the NVDEC hwaccel stays disabled"; return; }
  fi
  export FFNVCODEC_DIR="${prefix}"
  export PKG_CONFIG_PATH="${prefix}/lib/pkgconfig${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
}

copy_licenses() {
  local destination="$1"
  local license
  mkdir -p "${destination}"
  for license in COPYING.LGPLv2.1 COPYING.LGPLv3 LICENSE.md; do
    if [[ -f "${SRC_DIR}/${license}" ]]; then
      cp "${SRC_DIR}/${license}" "${destination}/"
    fi
  done
}

write_build_info() {
  local file="$1"
  local platform="$2"
  local toolchain="$3"
  local flags_file="$4"
  local sha256
  sha256="$(sha256sum "${FFMPEG_TARBALL}" 2>/dev/null | cut -d' ' -f1 || echo unknown)"
  {
    printf 'FFmpeg version:  %s\n' "${FFMPEG_VERSION}"
    printf 'Source:          %s\n' "${FFMPEG_URL}"
    printf 'Source sha256:   %s\n' "${sha256}"
    printf 'Platform:        %s\n' "${platform}"
    printf 'Toolchain:       %s\n' "${toolchain}"
    printf 'Built at:        %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'License:         LGPL-2.1-or-later (built without --enable-gpl/--enable-nonfree)\n'
    printf '\nConfigure:\n'
    sed 's/^/  /' "${flags_file}"
  } > "${file}"
}

# Writes the configure command line to a file so BUILD_INFO and the package record exactly what was
# built.
write_flags() {
  local file="$1"
  shift
  printf '%s\n' "$@" > "${file}"
}
