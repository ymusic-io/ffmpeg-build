#!/usr/bin/env bash
#
# Android, one ABI at a time.
#
#   scripts/build-android.sh <abi> [pack_output_dir]  abi: arm64-v8a | armeabi-v7a | x86 | x86_64
#
# Needs ANDROID_NDK_ROOT and patchelf (SONAME flatten: libavcodec.so.N → libavcodec.so;
# Android only extracts filenames that end in ".so"). Always installs shared libav + headers to
#   $ROOT/out/android-<abi>/{include,lib,bin,pack}
# pack/ is the relocatable flat set (libffmpeg.so + the same unversioned libav*.so MSE loads).
# The CLI is named libffmpeg.so on purpose: Android only extracts and grants exec permission to
# files under lib/<abi>/ that look like native libraries.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/deps-video.sh"

# --- the Android feature set -------------------------------------------------------------------
#
# The app plays local files with ExoPlayer, so this ffmpeg only demuxes YouTube streams and decodes
# their audio (MSE), muxes downloads, and probes local files. Everything here has a user:
#   demuxers  mov, matroska: YouTube streams. webvtt, image2: a download's captions and cover.
#             The rest: local files the scanner probes.
#   muxers    downloads; image2 also writes an extracted cover.
#   decoders  aac, opus: playback, and MP3 downloads with ac3, eac3. webvtt: captions. mjpeg: a
#             download's cover is opened with it, for its size. flac, aac_latm: only so that a probe of
#             FLAC in Ogg, or of LATM in MPEG-TS, reports the channels and sample rate.
#   parsers   opus: packet durations, without which the Ogg granules are wrong. h264, hevc,
#             mpegvideo, mpeg4video: the frame size of a video in MPEG-TS, which has it nowhere else.
#   network   the ymix protocol waits on its socket with it.
# Adding a component is adding it here; ffmpeg's configure adds what it depends on. An app change
# that needs one more libav function adds it to android-mse-symbols.txt.
FF_OPTS="
$FF_LINK_SHARED
--enable-ffmpeg --disable-ffplay --disable-ffprobe --disable-doc --disable-symver
--disable-autodetect --disable-avdevice --disable-iamf --disable-faan --enable-small
--disable-encoders --disable-decoders --disable-muxers --disable-demuxers --disable-parsers
--disable-hwaccels --disable-protocols --disable-bsfs --disable-devices --disable-filters
--enable-protocol=file,pipe,ymix
--enable-demuxer=mov,matroska,webvtt,image2,mp3,ogg,flac,wav,aac,mpegts
--enable-muxer=mp3,ipod,mp4,webm,opus,image2
--enable-encoder=libmp3lame,movtext,webvtt
--enable-decoder=aac,aac_latm,opus,ac3,eac3,flac,mjpeg,webvtt
--enable-parser=aac,ac3,flac,mpegaudio,opus,vorbis,vp9,h264,hevc,mpegvideo,mpeg4video
--enable-filter=aresample
--enable-libmp3lame
"
# Software video, ~480 KB of an apk. MSE on Android decodes in MediaCodec only and never opens it, but
# libvpx has a second job: its decoder is what gives a VP9 WebM its pixel format, and without that a VP9
# download to MP4 gets an empty vpcC box and does not open.
FF_OPTS="$FF_OPTS --enable-swscale --enable-decoder=h264 $(video_vpx_only_ff_opts)"

command -v patchelf >/dev/null || {
  echo "FATAL: patchelf is required (Android SONAME flatten). brew install patchelf / apt install patchelf" >&2
  exit 1
}

ABI="${1:?usage: build-android.sh <abi> [out]}"
OUT="${2:-}"
# Resolved before anything cd's: the copy at the end runs from src/ffmpeg, so a relative path would
# deposit the binary inside the source tree instead of where the caller asked for it.
[ -n "$OUT" ] && { mkdir -p "$(dirname "$OUT")"; OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"; }
: "${ANDROID_NDK_ROOT:?set ANDROID_NDK_ROOT to an NDK r27+}"

# API 24 (Android 7) is the app's minSdk. armeabi-v7a is built WITH NEON — every v7a device since
# ~2012 has it, so the plain-ARM variant is wasted time.
API=24
# ffmpeg's --arch names are not the ABI names. 32-bit x86 additionally cannot use the hand-written
# assembly: it needs text relocations, which ld.lld rejects for a PIE, and Android requires PIE.
case "$ABI" in
  arm64-v8a)   TRIPLE=aarch64-linux-android;    ARCH=aarch64; CPU=armv8-a ;;
  armeabi-v7a) TRIPLE=armv7a-linux-androideabi; ARCH=armv7;   CPU=armv7-a
               EXTRA_CFLAGS="-mfpu=neon -mfloat-abi=softfp" ;;
  x86)         TRIPLE=i686-linux-android;       ARCH=i686;    CPU=i686
               ASM_OPT="--disable-asm" ;;
  x86_64)      TRIPLE=x86_64-linux-android;     ARCH=x86_64;  CPU=x86-64 ;;
  *) echo "unknown ABI: $ABI" >&2; exit 1 ;;
esac

TC="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64"
[ -d "$TC" ] || { echo "no NDK toolchain at $TC" >&2; exit 1; }
# The toolchain goes on PATH and the tools are named bare, because ffmpeg records --cc/--ar/... in
# the configure line it compiles into the binary. Absolute paths there would publish the NDK
# location, which on a developer machine is under $HOME.
export PATH="$TC/bin:$PATH"
export CC="${TRIPLE}${API}-clang"
export AR=llvm-ar NM=llvm-nm RANLIB=llvm-ranlib STRIP=llvm-strip
command -v "$CC" >/dev/null || { echo "no $CC in $TC/bin" >&2; exit 1; }

DEPS="$ROOT/.deps-android-$ABI"
DEPS_REL="../../.deps-android-$ABI"
# 16 KB page alignment: required by Android 15+ devices that use 16 KB pages, and harmless on the
# 4 KB ones, so a single binary covers both.
LDFLAGS_ALIGN="-Wl,-z,max-page-size=16384"
# Android's packed relocations, which its loader reads since API 23.
LDFLAGS_RELOCS="-Wl,--pack-dyn-relocs=android"
# Single-quoted so ffmpeg's configure test does not expand $ORIGIN to empty (ld then
# drops `main`). pack_ffmpeg_shared also sets rpath via patchelf.
RPATH_LDFLAGS='-Wl,-rpath,\$ORIGIN'
# -fPIC is required: lame/libvpx stay static inside libavcodec.so. ffmpeg itself is PIC
# via --enable-pic; lame is autotools and needs the flag on CFLAGS plus --with-pic.
DEP_CFLAGS="$DEP_STD $FF_OPTFLAGS $FF_SIZE_CFLAGS -fPIC ${EXTRA_CFLAGS:-}"

build_dep() {
  local src="$1" name="$2"; shift 2
  local bdir="$DEPS/.build/$name"
  [ -f "$src/configure" ] || { echo "no configure in $src — wrong path, or the tree needs bootstrapping" >&2; return 1; }
  rm -rf "$bdir"; mkdir -p "$bdir"; cp -R "$src/." "$bdir/"
  ( cd "$bdir"
    make distclean >/dev/null 2>&1 || true
    ./configure --host="$TRIPLE" --prefix="$DEPS" --disable-shared --enable-static --with-pic \
      CC="$CC" AR="$AR" RANLIB="$RANLIB" CFLAGS="$DEP_CFLAGS" "$@" >/dev/null
    make -j"$JOBS" >/dev/null && make install >/dev/null )
}

# Relink libav and the CLI until every DSO exports only what another DSO, the CLI or the app's MSE
# library (android-mse-symbols.txt) imports. --gc-sections then drops the rest of the public API.
trim_exports() {
  local used="" before so lib
  while :; do
    before="$used"
    used="$({ cat "$ROOT/scripts/android-mse-symbols.txt"
      for so in ffmpeg_g lib*/lib*.so.[0-9]*; do "$NM" -D --undefined-only "$so"; done
    } | awk '{print $NF}' | sed 's/@.*//' | grep -E '^(av|sw)' | LC_ALL=C sort -u)"
    [ "$used" != "$before" ] || break
    for so in lib*/lib*.so.[0-9]*; do
      lib="${so%%.so.*}"
      {
        echo "{ global:"
        "$NM" -D --defined-only "$so" | awk '{print $NF}' | sed 's/@.*//' | LC_ALL=C sort -u |
          LC_ALL=C comm -12 - <(echo "$used") | sed 's/$/;/'
        echo "local: *; };"
      } > "$lib.ver.new"
      mv "$lib.ver.new" "$lib.ver"
    done
    rm -f ffmpeg_g lib*/lib*.so.[0-9]*
    make -j"$JOBS"
  done
  echo "[trim] $(echo "$used" | wc -l | tr -d ' ') libav symbols stay exported"
}

apply_ymix_patch
apply_android_size_patch

[ -f "$DEPS/lib/libmp3lame.a" ] || { echo "[deps] lame"; build_dep "$SRC/lame/lame" lame --disable-frontend --disable-gtktest --disable-decoder; }
fetch_video_srcs
build_libvpx "$DEPS" "$CC" "$DEP_CFLAGS" "$AR"

# Relative to src/ffmpeg so the recorded configure line has no /Users/... path.
PREFIX="$ROOT/out/android-$ABI"
PREFIX_REL="../../out/android-$ABI"
rm -rf "$PREFIX"
mkdir -p "$PREFIX"

echo "[build] ffmpeg for android/$ABI (API $API)"
cd "$SRC/ffmpeg"
make distclean >/dev/null 2>&1 || true
# shellcheck disable=SC2086
PKG_CONFIG_PATH="$DEPS/lib/pkgconfig:$DEPS/lib64/pkgconfig" ./configure \
  --prefix="$PREFIX_REL" \
  --target-os=android --arch="$ARCH" --cpu="$CPU" --enable-cross-compile ${ASM_OPT:-} \
  --cc="$CC" --ar="$AR" --nm="$NM" --ranlib="$RANLIB" --strip="$STRIP" \
  --optflags="$FF_OPTFLAGS" \
  --extra-cflags="-I$DEPS_REL/include $FF_SIZE_CFLAGS -DFF_TX_FLOAT_ONLY -DFF_NO_PRINT_GRAPHS ${EXTRA_CFLAGS:-}" \
  --extra-ldflags="-L$DEPS_REL/lib -Wl,--gc-sections $LDFLAGS_ALIGN $LDFLAGS_RELOCS $RPATH_LDFLAGS" \
  $FF_OPTS
# Only the CLI process runs fftools and libavfilter, and no crash reporter unwinds it.
cat >> ffbuild/config.mak <<'EOF'
libavformat/%.o: CFLAGS += -Oz
fftools/%.o libavfilter/%.o: CFLAGS += -fno-unwind-tables -fno-asynchronous-unwind-tables
EOF
make -j"$JOBS"
trim_exports
make install

# Case-insensitive; bionic + our unversioned libav/libsw. Each platform library more is loaded on
# every CLI start, and the scanner starts one per file: libmediandk alone makes that ten times slower.
ALLOWED_DEPS='^(libc|libm|libdl|ld-android)\.so|^lib(av|sw)'

PACK="$PREFIX/pack"
pack_ffmpeg_shared "$PACK" "$PREFIX" "libffmpeg.so" "$ALLOWED_DEPS"
# MSE CMake links $PREFIX/lib. Replace versioned SONAMEs with the flattened copies the apk ships
# so DT_NEEDED is libavcodec.so, not libavcodec.so.61.
rm -f "$PREFIX/lib"/libav*.so.* "$PREFIX/lib"/libsw*.so.*
cp -a "$PACK"/libav*.so "$PACK"/libsw*.so "$PREFIX/lib/"

echo "[verify]"
file "$PACK/libffmpeg.so"
for lib in "$PACK"/*.so; do
  assert_anonymous "$lib"
  "$TC/bin/llvm-readelf" -lW "$lib" | awk '$1 == "LOAD" && $NF !~ /^0x(4000|10000)$/ { bad = 1 } END { exit bad }' ||
    { echo "FATAL: $lib is not 16 KB page aligned" >&2; exit 1; }
done
echo "  16 KB page aligned"
ls "$PACK"/libavcodec.so >/dev/null
echo "  installed $PREFIX (shared libav + headers); pack/ is the relocatable CLI+DSOs"

if [ -n "$OUT" ]; then
  mkdir -p "$OUT"
  cp -a "$PACK"/. "$OUT/"
  echo "[out] $OUT ($(du -sh "$OUT" | cut -f1))"
fi
echo "[android/$ABI] BUILD_OK"
