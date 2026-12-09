# FFmpeg Builder

Builds a **shared, LGPL FFmpeg** for the Coral player and packages it as a drop-in directory for
Windows (MSYS2/MinGW-w64), Linux (WSL/Ubuntu) and macOS (arm64/x86_64). The libraries are built with
FFmpeg's own native decoders; AV1 links a statically built libdav1d because FFmpeg 9's native AV1
decoder is hardware-only. No GPL or nonfree libraries are linked.

The scripts are also run by GitHub Actions (`.github/workflows/build.yml`) on `windows-latest`,
`ubuntu-24.04` and `macos-14`, and the packages are uploaded as workflow artifacts. The source tarball is not
committed: the scripts download `https://ffmpeg.org/releases/ffmpeg-<version>.tar.xz` when it is
missing, or use `FFMPEG_TARBALL` when a local tarball is provided.

## Package layout

```text
ffmpeg-<version>-windows-x64/
  windows/x64/*.dll         runtime DLLs (ship next to the executable or on PATH)
  windows/x64/*.dll.a       import libraries
  windows/x64/include       FFmpeg headers (including the generated avconfig.h)
  cmake/FFmpegConfig.cmake  imported FFmpeg::ffmpeg target
  LICENSES/                 LGPL texts and the FFmpeg license
  BUILD_INFO.txt            version, source, compiler, configure flags
  configure-flags.txt

ffmpeg-<version>-linux-x86_64/
  linux/x86_64/libav*.so*   versioned libraries and linker symlinks
  linux/x86_64/include
  cmake/FFmpegConfig.cmake
  LICENSES/ BUILD_INFO.txt configure-flags.txt

ffmpeg-<version>-macos-<arch>/
  apple/<arch>/libav*.dylib versioned libraries with @rpath install names
  apple/<arch>/include
  cmake/FFmpegConfig.cmake
  LICENSES/ BUILD_INFO.txt configure-flags.txt
```

## Windows (MSYS2, MINGW64)

Install the toolchain once:

```bash
pacman -S --needed mingw-w64-x86_64-gcc mingw-w64-x86_64-make \
  mingw-w64-x86_64-nasm mingw-w64-x86_64-pkgconf diffutils
```

From a **MINGW64** shell:

```bash
./scripts/build-windows-msys2.sh
```

From PowerShell, without opening a shell:

```powershell
C:\msys64\msys2_shell.cmd -mingw64 -defterm -no-start -here -c "bash scripts/build-windows-msys2.sh"
```

## macOS

The macOS package targets `MACOSX_DEPLOYMENT_TARGET=13.3` (the player's deployment target) and uses
`@rpath` install names, so the app bundle resolves the dylibs through
`@executable_path/../Frameworks`. AV1 is decoded by a static libdav1d built from source with the same
deployment target; the Homebrew bottle is not linked because it is built for the host OS and would
raise the package's minimum macOS version.

```bash
# Xcode Command Line Tools + pkg-config are enough; meson/ninja build dav1d.
brew install pkgconf meson ninja
./scripts/build-macos.sh                 # native architecture (arm64 on Apple Silicon)
ARCH=x86_64 ./scripts/build-macos.sh     # Intel package
```

The first run downloads `dav1d-1.5.5.tar.gz` unless it is already at the repository root (or
`DAV1D_TARBALL` names another copy). The package lands in `dist/ffmpeg-<version>-macos-<arch>/`.

`scripts/common.sh` uses the bash-3.2-safe `${array[@]+"${array[@]}"}` expansion for its optional
dav1d/hwaccel flag arrays. On Linux/Windows (bash 4+) the expanded arguments are unchanged; the form
only prevents an empty array from aborting the function under `set -u` on macOS's `/bin/bash`.

## Linux / WSL

Inside WSL (WSLg is only needed for a GUI, not for the build):

```bash
sudo apt-get update
sudo apt-get install -y build-essential nasm yasm pkg-config libdav1d-dev
./scripts/build-linux.sh
```

Artifacts land in `dist/`.

## Replacing the shared libraries

The player links FFmpeg dynamically. A user may replace the DLLs/SOs with another build that keeps
the same ABI major version (the number in `avcodec-XX.dll` / `libavcodec.so.XX`):

- **Windows**: replace the `*.dll` files next to the application (or earlier on `PATH`); the import
  libraries are only needed when rebuilding the application.
- **Linux**: put the replacement directory first on `LD_LIBRARY_PATH` (or install the files
  system-wide). The `libav*.so` symlinks are what the linker records; the versioned files are what
  the loader resolves at runtime.
- No absolute paths or rpaths are baked into the libraries, and the package does not conflate static
  libraries with the dynamic ones.

This is also the LGPL-compatible arrangement: the application does not statically link FFmpeg, and
the package ships the LGPL license texts and records the exact source and configure flags in
`BUILD_INFO.txt`.

## Licensing

FFmpeg is built with `--disable-gpl --disable-nonfree --disable-version3`, i.e. LGPL-2.1-or-later.
The package includes `COPYING.LGPLv2.1`, `COPYING.LGPLv3` and `LICENSE.md` from the FFmpeg source.
When redistributing, keep those files and make the corresponding source (the version and URL are in
`BUILD_INFO.txt`) available as the LGPL requires.

## Hardware decoding

`scripts/common.sh` enables the accelerators the player asks FFmpeg for at run time:

- `--enable-vaapi` when `libva` is found with pkg-config (Intel/AMD on Linux). `libavcodec` then
  links `libva`, so a Linux package depends on `libva2` at run time.
- `--enable-ffnvcodec --enable-cuda-llvm --enable-nvdec` when the ffnvcodec headers are available;
  `scripts/build-linux.sh` installs them into the build directory from
  <https://github.com/FFmpeg/nv-codec-headers> (cached, header-only, LGPL-compatible). NVDEC loads
  `libcuda` with `dlopen`, so no CUDA installation is needed at build or run time of the player.

Set `FFMPEG_DISABLE_VAAPI=1` or `FFMPEG_DISABLE_NVDEC=1` to build without them.

## glibc baseline

The Linux package must be built on the oldest distribution that is still supported: a newer build
machine links newer glibc symbols and the package then fails to load elsewhere (the `v9.1.1` asset
needed `GLIBC_2.43`, which Debian 13 and Ubuntu 24.04 do not provide). The CI job is pinned to
`ubuntu-24.04` (glibc 2.39) for that reason, and `BUILD_INFO.txt` records the toolchain and the
highest symbol version of a local build.

## Options

| Variable | Default | Meaning |
| --- | --- | --- |
| `FFMPEG_VERSION` | `9.1` | Version in the tarball name and URL |
| `FFMPEG_TARBALL` | `./ffmpeg-<version>.tar.xz` | Local source tarball |
| `FFMPEG_URL` | `https://ffmpeg.org/releases/...` | Download URL when the tarball is absent |
| `BUILD_DIR` | `./.build` | Build and prefix trees |
| `DIST_DIR` | `./dist` | Packages and checksums |

## CI

`.github/workflows/build.yml` builds both platforms on push, pull request and manual dispatch, and
uploads `dist/` as artifacts. A `v*` tag additionally publishes the packages in a GitHub release.
