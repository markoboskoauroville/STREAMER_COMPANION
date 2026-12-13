#!/bin/bash
# The stream engine: an LGPL ffmpeg with SRT, built on the GitHub runner only (never on the Mac). libsrt (MPL-2.0) static, without
# encryption (the relay takes the key in the streamid), ffmpeg 9.0.1 without --enable-gpl / --enable-nonfree, only macOS's own
# libraries and frameworks (VideoToolbox H.264, AudioToolbox, SecureTransport, zlib). Usage: tools/build_ffmpeg.sh <out dir>
set -euo pipefail
OUT="$(mkdir -p "$1" && cd "$1" && pwd)"
SRT=1.5.4; FF=9.0.1
W="$(mktemp -d)"; cd "$W"
curl -fsSL "https://github.com/Haivision/srt/archive/refs/tags/v$SRT.tar.gz" | tar xz
cmake -S "srt-$SRT" -B srtb -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DENABLE_ENCRYPTION=OFF -DENABLE_APPS=OFF -DENABLE_TESTING=OFF \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$W/prefix" -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 >/dev/null
cmake --build srtb -j"$(sysctl -n hw.ncpu)" >/dev/null && cmake --install srtb >/dev/null
curl -fsSL "https://ffmpeg.org/releases/ffmpeg-$FF.tar.xz" | tar xJ
cd "ffmpeg-$FF"
PKG_CONFIG_PATH="$W/prefix/lib/pkgconfig" ./configure --prefix="$W/ff" --disable-autodetect --disable-doc --disable-ffplay --disable-ffprobe \
  --disable-debug --enable-videotoolbox --enable-audiotoolbox --enable-securetransport --enable-zlib --enable-avfoundation --enable-libsrt \
  --pkg-config-flags=--static --extra-cflags="-mmacosx-version-min=14.0" --extra-ldflags="-mmacosx-version-min=14.0" --extra-libs="-lc++" \
  || { tail -40 ffbuild/config.log; exit 1; }
make -j"$(sysctl -n hw.ncpu)" >/dev/null
cp ffmpeg "$OUT/ffmpeg"
cp COPYING.LGPLv2.1 "$OUT/FFMPEG_LICENSE_LGPL2.1"; cp "$W/srt-$SRT/LICENSE" "$OUT/SRT_LICENSE_MPL2"
"$OUT/ffmpeg" -hide_banner -L | head -3
"$OUT/ffmpeg" -hide_banner -protocols | grep -qw srt || { echo "no srt"; exit 1; }
"$OUT/ffmpeg" -hide_banner -encoders | grep -q h264_videotoolbox || { echo "no videotoolbox"; exit 1; }
if otool -L "$OUT/ffmpeg" | tail -n +2 | grep -vE '^\s*(/usr/lib/|/System/Library/)'; then echo "a library outside macOS: stopped"; exit 1; fi
echo "ffmpeg $FF with srt $SRT ready"
