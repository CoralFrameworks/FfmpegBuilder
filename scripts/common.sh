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
# The nv-codec-headers tag whose NVENC API the package is built against. Building against master is
# tempting but the API version is checked by the driver at open time: a header newer than the
# installed driver makes every NVENC encoder fail with "driver does not support the required nvenc
# API version". The default is an SDK released for a widely installed driver baseline (NVENC API
# 12.2, driver 535+); a release can override it when its supported-driver matrix moves.
NV_CODEC_HEADERS_REF="${NV_CODEC_HEADERS_REF:-n12.2.72.0}"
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

# Prints a note to stderr: the configure flags are read from this file's stdout
# (`mapfile -t FLAGS < <(ffmpeg_configure_flags)`), so discovery messages must not join the list.
note() {
  printf '==> %s\n' "$*" >&2
}

# Whether pkg-config can see the module (and version constraint). QSV requires pkg-config because
# FFmpeg's `--enable-libvpl` uses check_pkg_config; the other backends also work without it.
pkg_module_exists() {
  command -v pkg-config >/dev/null 2>&1 && pkg-config --exists "$1"
}

# Compiles and links a small C program with the current CPATH/CFLAGS/LDFLAGS. A sysroot build (the
# Linux verification tree) exports those variables instead of putting pkg-config on PATH, so this is
# the fallback that keeps VAAPI detection working there.
compiler_can_build() {
  local source="$1"
  shift
  printf '%s\n' "${source}" | "${CC:-cc}" -x c - -o /dev/null "$@" >/dev/null 2>&1
}

# The decoders, encoders, muxers and hardware accelerators the Coral applications use. FFmpeg's
# native components cover everything the platform backends (Media Foundation, VideoToolbox) do not,
# and all of them are LGPL; the GPL libraries (x264/x265, ...) are deliberately not linked.
#
# Hardware support is detected per backend and enabled only when its development files are present:
#   VAAPI  Intel/AMD on Linux; decode and encode through libva
#   QSV    Intel oneVPL; encode through libvpl
#   NVDEC  NVIDIA decoding; the ffnvcodec headers are fetched into the build directory
#   NVENC  NVIDIA encoding; the same ffnvcodec headers plus --enable-nvenc
#
# macOS /bin/bash is 3.2, where expanding an empty array under `set -u` aborts the function. The
# `${name[@]+...}` form used below is compatible with bash 3.2 and later and expands exactly the same
# non-empty arrays on Linux/Windows (bash 4+), so the platform flags are unchanged there.
ffmpeg_configure_flags() {
  local decoders="aac,ac3,alac,av1,dca,eac3,flac,h263,h264,hevc,mp2,mp3,mpeg2video,mpeg4,opus,pcm_alaw,pcm_f32le,pcm_mulaw,pcm_s16le,pcm_s24le,pcm_s32le,prores,theora,truehd,vorbis,vp8,vp9,wmav2"
  # Software fallbacks for the containers the platform writers cannot produce on Linux. H.264 and
  # HEVC have no LGPL software encoder in FFmpeg (x264/x265 are GPL); their hardware encoders are
  # added below when a GPU backend is available.
  local encoders="aac,ac3,alac,flac,h263,mpeg2video,mpeg4,pcm_s16le,pcm_s24le,prores,vorbis"
  # The muxers the FFmpeg media writer uses: MP4/MOV/3GP, WebM/Matroska, MPEG-TS, AVI, Ogg/Opus,
  # FLAC, WAV and the raw H.263/H.264 elementary streams.
  local muxers="3gp,avi,flac,h263,h264,ipod,matroska,mov,mp3,mp4,mpegts,ogg,opus,wav,webm"
  local dav1d=()
  local hwaccels=()
  local backends=()

  # VAAPI: Intel and AMD on Linux. The encoder list is the one FFmpeg 9 actually implements; there
  # is no mpeg4_vaapi/h263_vaapi encoder, so those codecs stay on the software path.
  if [[ "${FFMPEG_DISABLE_VAAPI:-0}" != "1" ]] &&
     { pkg_module_exists libva || compiler_can_build '#include <va/va.h>
int main(void) { return 0; }' -lva; }; then
    hwaccels+=(--enable-vaapi)
    encoders+=",av1_vaapi,h264_vaapi,hevc_vaapi,mpeg2_vaapi,vp8_vaapi,vp9_vaapi"
    backends+=(VAAPI)
  fi

  # QSV: Intel oneVPL. FFmpeg's --enable-libvpl check is pkg-config-only ("vpl >= 2.6"), so this
  # backend has no compiler fallback; a distribution without libvpl-dev simply builds without it.
  if [[ "${FFMPEG_DISABLE_QSV:-0}" != "1" ]] && pkg_module_exists "vpl >= 2.6"; then
    hwaccels+=(--enable-libvpl)
    encoders+=",av1_qsv,h264_qsv,hevc_qsv,mpeg2_qsv,vp9_qsv"
    backends+=(QSV)
  fi

  # NVDEC/NVENC: the ffnvcodec headers are shared by both. NVDEC is the decoder, NVENC the encoder;
  # either can be disabled independently, and --enable-nvenc is what adds the encoder components.
  if [[ -f "${FFNVCODEC_DIR:-}/include/ffnvcodec/nvEncodeAPI.h" ]]; then
    local nvdec=0
    local nvenc=0
    [[ "${FFMPEG_DISABLE_NVDEC:-0}" != "1" ]] && nvdec=1
    [[ "${FFMPEG_DISABLE_NVENC:-0}" != "1" ]] && nvenc=1
    if [[ "${nvdec}" == "1" || "${nvenc}" == "1" ]]; then
      hwaccels+=(--enable-ffnvcodec --enable-cuda-llvm)
    fi
    if [[ "${nvdec}" == "1" ]]; then
      hwaccels+=(--enable-nvdec)
      backends+=(NVDEC)
    fi
    if [[ "${nvenc}" == "1" ]]; then
      hwaccels+=(--enable-nvenc)
      encoders+=",av1_nvenc,h264_nvenc,hevc_nvenc"
      backends+=(NVENC)
    fi
  fi

  if [[ "${FFMPEG_DISABLE_LIBDAV1D:-0}" != "1" ]]; then
    decoders+=",libdav1d"
    dav1d+=(--enable-libdav1d)
  fi

  if [[ ${#backends[@]} -gt 0 ]]; then
    note "hardware accelerators: ${backends[*]}"
  else
    note "hardware accelerators: none detected; building the software codecs only"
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
    --enable-encoder="${encoders}" \
    --enable-demuxer=aac,avi,flac,flv,matroska,mov,mp3,mpeg,mpegts,ogg,wav \
    --enable-muxer="${muxers}" \
    --enable-parser=aac,ac3,av1,dca,flac,h264,hevc,mpeg4video,mpegaudio,mpegvideo,opus,vorbis,vp8,vp9 \
    ${dav1d[@]+"${dav1d[@]}"} \
    ${hwaccels[@]+"${hwaccels[@]}"} \
    --enable-bsf=aac_adtstoasc,h264_mp4toannexb,hevc_mp4toannexb
}

# Installs the ffnvcodec headers FFmpeg needs for the NVDEC/NVENC (CUDA) code. They are header-only
# and LGPL-compatible, and FFmpeg's configure looks them up with pkg-config (`ffnvcodec >=
# 12.1.14.0`), so the checkout is installed into a small prefix in the build directory instead of only
# being pointed at with -I. NVDEC and NVENC share the checkout; fetching it is skipped only when both
# are disabled.
ensure_nvcodec_headers() {
  if [[ "${FFMPEG_DISABLE_NVDEC:-0}" == "1" && "${FFMPEG_DISABLE_NVENC:-0}" == "1" ]]; then
    return
  fi
  if [[ -n "${FFNVCODEC_DIR:-}" && -f "${FFNVCODEC_DIR}/lib/pkgconfig/ffnvcodec.pc" ]]; then
    return
  fi
  local checkout="${BUILD_DIR}/nv-codec-headers"
  local prefix="${BUILD_DIR}/nv-codec-headers-prefix"
  local marker="${prefix}/.nv-codec-headers-ref"
  local wanted="${NV_CODEC_HEADERS_REF}"
  if [[ -f "${marker}" && "$(cat "${marker}")" == "${wanted}" &&
        -f "${prefix}/lib/pkgconfig/ffnvcodec.pc" ]]; then
    export FFNVCODEC_DIR="${prefix}"
    export PKG_CONFIG_PATH="${prefix}/lib/pkgconfig${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
    return
  fi

  command -v git >/dev/null 2>&1 || {
    log "git is missing; the NVDEC/NVENC code stays disabled"
    return
  }

  # A different tag than the installed one (or a first run): a stale checkout would silently keep
  # the old NVENC API version, so both the checkout and the installed prefix are rebuilt.
  rm -rf "${checkout}" "${prefix}"
  log "fetching nv-codec-headers ${wanted}"
  if ! git clone --depth 1 --branch "${wanted}" \
      https://github.com/FFmpeg/nv-codec-headers.git "${checkout}"; then
    log "nv-codec-headers tag ${wanted} is unavailable; falling back to the default branch"
    log "the resulting NVENC build may require a newer driver than the release baseline"
    rm -rf "${checkout}"
    git clone --depth 1 https://github.com/FFmpeg/nv-codec-headers.git "${checkout}" ||
      { log "could not clone nv-codec-headers; the NVDEC/NVENC code stays disabled"; return; }
    wanted="default"
  fi
  log "installing the ffnvcodec headers into ${prefix}"
  make -C "${checkout}" install PREFIX="${prefix}" >/dev/null ||
    { log "could not install nv-codec-headers; the NVDEC/NVENC code stays disabled"; return; }
  printf '%s\n' "${wanted}" > "${marker}"
  local api
  api="$(sed -n 's/^#define NVENCAPI_MAJOR_VERSION \([0-9]*\)/\1/p' \
      "${checkout}/include/ffnvcodec/nvEncodeAPI.h")"
  local api_minor
  api_minor="$(sed -n 's/^#define NVENCAPI_MINOR_VERSION \([0-9]*\)/\1/p' \
      "${checkout}/include/ffnvcodec/nvEncodeAPI.h")"
  note "ffnvcodec: ${wanted} (NVENC API ${api:-?}.${api_minor:-?})"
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
