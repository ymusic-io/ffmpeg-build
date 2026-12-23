# ffmpeg-build

The FFmpeg source and build scripts YMusic builds against: Android, macOS, Linux, Windows and iOS.
Source only — nothing is prebuilt or released here. YMusicV4 expects this repository checked out
as a sibling (`../ffmpeg-build`) and packs whatever `out/<slug>/pack` holds into the app.

## What gets built

A trimmed ffmpeg. Desktop and Android are **shared libav**: the `ffmpeg` CLI and YMusic's MSE
JNI both load the same packed `libav*` / `libsw*` DSOs. Rpath is baked (`@loader_path` /
`$ORIGIN`) so the CLI runs with an empty environment — do not paste `LD_LIBRARY_PATH`.
LAME, shine, dav1d and libvpx stay static *inside* libav (Android: LAME only). iOS stays
static (no CLI, no dylibs).

The desktop and iOS feature set lives in `scripts/common.sh`; video software (dav1d, libvpx) and
hardware plugins (VideoToolbox) are per-target in `build-*.sh` + `deps-video.sh`. Android has a
smaller feature set of its own, see [Android](#android).

| target | how |
| --- | --- |
| `macos-x86_64`, `macos-arm64` | native, on a host of that architecture (no cross-compile) |
| `linux-x86_64`, `linux-arm64` | native |
| `windows-x86_64` | native, MSYS2 MINGW64 |
| `windows-arm64` | native, MSYS2 CLANGARM64 |
| `android-{arm64-v8a,armeabi-v7a,x86,x86_64}` | NDK r27+, API 24, 16 KB page aligned |
| `ios-arm64`, `ios-simulator-arm64` | Xcode clang, static libav for MSE (`scripts/build-ios.sh`) |

## Building locally

```bash
git clone --recursive --shallow-submodules <this repo> && cd ffmpeg-build
scripts/build-desktop.sh                         # out/<slug>/{include,lib,bin,pack}
scripts/build-android.sh arm64-v8a               # needs ANDROID_NDK_ROOT + patchelf
scripts/build-ios.sh                             # out/ios-*/{include,lib}, static
```

Build one Android ABI per invocation (`arm64-v8a`, `armeabi-v7a`, `x86`, `x86_64`); YMusicV4
needs `arm64-v8a`, `x86` and `x86_64`.

Each desktop/Android build writes:

| path | what |
| --- | --- |
| `out/<slug>/include`, `lib` | headers + shared libav (MSE `FFMPEG_ROOT`) |
| `out/<slug>/pack` | relocatable flat set: CLI + the same DSOs. This is what YMusicV4 packs. |

Android pack names the CLI `libffmpeg.so` and **unversions** SONAMEs (`libavcodec.so`, not
`libavcodec.so.61`) because the installer only extracts filenames that end in `.so`.

iOS (`scripts/build-ios.sh`) also builds dav1d + libvpx into `out/ios-*/lib` for MSE software
fallback; VideoToolbox is the hardware path. Static only.

`--shallow-submodules` fetches 21 MB instead of 654 MB. Each script applies the patches it needs from
`patches/` to the ffmpeg submodule first; re-running is safe.

## Android

The app plays local files with ExoPlayer and decodes video with MediaCodec, so its ffmpeg demuxes
YouTube streams, decodes their audio, muxes downloads and probes local files. `scripts/build-android.sh`
lists what that takes and what each part is for; a format the app starts to use is added there.

What the apk is billed for is the deflated size, and four more things keep it down:

- **Exports**: every DSO is relinked to export only what another DSO, the CLI or the app's MSE library
  imports; the linker then drops the rest of the public API. The MSE library's list is
  `scripts/android-mse-symbols.txt`: **an app change that calls one more libav function adds it there**,
  otherwise the app does not link.
- **Unused halves**: `patches/0003-android-size.patch` compiles out the double and int32 transforms and
  the CLI's graph printing.
- **No video decoder**: an mp4 needs a VP9 stream's pixel format, which ffmpeg takes from a decoder, so
  `patches/0004-vp9-parser-pixel-format.patch` has the parser read it from the keyframe.
- **No platform libraries** beyond libc, libm and libdl: the scanner starts the CLI once per file, and
  libmediandk alone makes a start ten times slower. The build fails when one comes back.

## The `ymix` protocol

`ymix:<socket_path>` — reads and writes a file through a helper process over a Unix socket, for
Android's `content://` documents that FFmpeg cannot open directly.

Kept as a patch against the upstream commit in `patches/UPSTREAM_BASE`, so moving to a newer FFmpeg
is re-applying one file. Excluded from the Windows build: `ymix.c` needs `<sys/un.h>`.

## Licence

Output is **LGPL-2.1-or-later** (FFmpeg), with LGPL-2.0-or-later LAME and, except on Android, Shine
statically linked in. Components and sources: [NOTICE.md](NOTICE.md).
