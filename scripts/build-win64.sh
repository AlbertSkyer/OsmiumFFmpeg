#!/usr/bin/env bash
set -euo pipefail

# Build trimmed LGPL-2.1 FFmpeg 8.1 shared libraries for Osmium (Windows x64).
# Expected environment: MSYS2 UCRT64 shell (or MINGW64).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Load pinned versions; allow environment overrides from workflow_dispatch inputs.
_ENV_OSMIUM_FFMPEG_RELEASE="${OSMIUM_FFMPEG_RELEASE:-}"
_ENV_FFMPEG_REF="${FFMPEG_REF:-}"
_ENV_NV_CODEC_HEADERS_REF="${NV_CODEC_HEADERS_REF:-}"

# shellcheck disable=SC1091
source "$ROOT_DIR/versions.env"

[ -n "$_ENV_OSMIUM_FFMPEG_RELEASE" ] && OSMIUM_FFMPEG_RELEASE="$_ENV_OSMIUM_FFMPEG_RELEASE"
[ -n "$_ENV_FFMPEG_REF" ] && FFMPEG_REF="$_ENV_FFMPEG_REF"
[ -n "$_ENV_NV_CODEC_HEADERS_REF" ] && NV_CODEC_HEADERS_REF="$_ENV_NV_CODEC_HEADERS_REF"

WORK_DIR="${WORK_DIR:-$ROOT_DIR/build-work}"
SRC_DIR="$WORK_DIR/src"
PREFIX="$WORK_DIR/prefix"
STAGE_DIR="$WORK_DIR/stage"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/dist/$ARCHIVE_BASENAME}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"

# Native Win32 tools (gcc, ld, cmake, meson, pkgconf) need Windows-style forward-slash
# paths when embedded inside flags like -I... / -L... or generated .pc files.
if command -v cygpath >/dev/null 2>&1; then
    PREFIX_WIN="$(cygpath -m "$PREFIX")"
else
    PREFIX_WIN="$PREFIX"
fi

# Ensure MSYS2 UCRT64/MINGW64 GNU toolchain is used consistently (never MSVC cl.exe).
export CC=gcc
export CXX=g++
export AR=ar
export RANLIB=ranlib
export NM=nm
export DLLTOOL=dlltool
export WINDRES=windres
export STRIP=strip
export PKG_CONFIG=pkg-config

# Isolate pkg-config strictly to our static dependency prefix so FFmpeg never
# links against random shared DLLs from the MSYS2 environment.
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig"
unset PKG_CONFIG_PATH

for tool in gcc g++ make cmake ninja meson nasm pkg-config git ar ranlib nm dlltool strip objdump; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: required tool '$tool' not found in PATH." >&2
        exit 1
    fi
done

echo "=== OsmiumFFmpeg Win64 LGPL Build ==="
echo "Release tag       : $OSMIUM_FFMPEG_RELEASE"
echo "MSYSTEM           : ${MSYSTEM:-unknown}"
echo "GCC               : $(gcc --version | head -n 1)"
echo "FFmpeg            : $FFMPEG_REF"
echo "nv-codec-headers  : $NV_CODEC_HEADERS_REF (NVIDIA Windows driver >= 531.61)"
echo "AMF               : $AMF_REF"
echo "libvpl            : $LIBVPL_REF"
echo "OpenH264          : $OPENH264_REF"
echo "SVT-AV1           : $SVT_AV1_REF"
echo "dav1d             : $DAV1D_REF"
echo "Jobs              : $JOBS"

rm -rf "$PREFIX" "$STAGE_DIR" "$OUT_DIR" \
       "$WORK_DIR/build-libvpl" \
       "$WORK_DIR/build-openh264" \
       "$WORK_DIR/build-svtav1" \
       "$WORK_DIR/build-dav1d" \
       "$WORK_DIR/build-ffmpeg"
mkdir -p "$SRC_DIR" "$PREFIX/include" "$PREFIX/lib/pkgconfig" "$STAGE_DIR" "$OUT_DIR"

# Force static runtime resolution (libstdc++, libwinpthread): placing static archives
# in $PREFIX/lib (with no matching .dll.a) and passing -L$PREFIX_WIN/lib first ensures
# GNU ld resolves -lstdc++, -lpthread, and -lwinpthread statically even when pkg-config
# files (vpl.pc, openh264.pc) or GCC driver specs append them in dynamic mode.
WINPTHREAD_A="$(gcc -print-file-name=libwinpthread.a)"
if [ -f "$WINPTHREAD_A" ]; then
    cp -f "$WINPTHREAD_A" "$PREFIX/lib/libwinpthread.a"
    cp -f "$WINPTHREAD_A" "$PREFIX/lib/libpthread.a"
    echo "Staged static winpthread from: $WINPTHREAD_A"
else
    echo "WARN: libwinpthread.a not found via gcc -print-file-name"
fi

LIBSTDCXX_A="$(g++ -print-file-name=libstdc++.a)"
if [ -f "$LIBSTDCXX_A" ]; then
    cp -f "$LIBSTDCXX_A" "$PREFIX/lib/libstdc++.a"
    echo "Staged static libstdc++ from: $LIBSTDCXX_A"
else
    echo "WARN: libstdc++.a not found via g++ -print-file-name"
fi

clone_repo() {
    local repo="$1"
    local ref="$2"
    local dest="$3"
    if [ -d "$dest/.git" ]; then
        git -C "$dest" fetch --depth 1 origin "$ref" || git -C "$dest" fetch --depth 1 --tags origin
        git -C "$dest" checkout --force FETCH_HEAD 2>/dev/null || git -C "$dest" checkout --force "$ref"
        git -C "$dest" clean -fdx
    else
        rm -rf "$dest"
        git clone --depth 1 --branch "$ref" "$repo" "$dest"
    fi
}

ensure_pc_libstdcxx() {
    local pc_file="$1"
    if [ ! -f "$pc_file" ]; then
        return 0
    fi
    if ! grep -q -- "-lstdc++" "$pc_file"; then
        if grep -q "^Libs.private:" "$pc_file"; then
            sed -i 's|^Libs.private:.*|& -lstdc++|' "$pc_file"
        else
            echo "Libs.private: -lstdc++" >> "$pc_file"
        fi
    fi
}

echo ""
echo ">>> [1/7] Installing nv-codec-headers ($NV_CODEC_HEADERS_REF)"
clone_repo "$NV_CODEC_HEADERS_REPO" "$NV_CODEC_HEADERS_REF" "$SRC_DIR/nv-codec-headers"
make -C "$SRC_DIR/nv-codec-headers" PREFIX="$PREFIX" install
pkg-config --modversion ffnvcodec

echo ""
echo ">>> [2/7] Installing AMD AMF headers ($AMF_REF)"
if [ ! -d "$SRC_DIR/amf/.git" ]; then
    rm -rf "$SRC_DIR/amf"
    git clone --depth 1 --filter=blob:none --sparse --branch "$AMF_REF" "$AMF_REPO" "$SRC_DIR/amf"
    # Cone mode automatically keeps root-level files (including LICENSE.txt).
    git -C "$SRC_DIR/amf" sparse-checkout set amf/public/include
else
    git -C "$SRC_DIR/amf" fetch --depth 1 origin "refs/tags/$AMF_REF:refs/tags/$AMF_REF" || true
    git -C "$SRC_DIR/amf" checkout --force "$AMF_REF"
fi
rm -rf "$PREFIX/include/AMF"
cp -r "$SRC_DIR/amf/amf/public/include" "$PREFIX/include/AMF"

echo ""
echo ">>> [3/7] Building static libvpl ($LIBVPL_REF)"
clone_repo "$LIBVPL_REPO" "$LIBVPL_REF" "$SRC_DIR/libvpl"
if [ -f "$SRC_DIR/libvpl/libvpl/src/windows/mfx_dispatcher_defs.h" ]; then
    sed -i 's/^#if _MSC_VER < 1400$/#if defined(_MSC_VER) \&\& _MSC_VER < 1400/' \
        "$SRC_DIR/libvpl/libvpl/src/windows/mfx_dispatcher_defs.h"
fi
cmake -S "$SRC_DIR/libvpl" -B "$WORK_DIR/build-libvpl" -G Ninja \
    -DCMAKE_C_COMPILER=gcc \
    -DCMAKE_CXX_COMPILER=g++ \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" \
    -DCMAKE_INSTALL_BINDIR=bin \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_DISPATCHER=ON \
    -DBUILD_DEV=ON \
    -DBUILD_PREVIEW=OFF \
    -DBUILD_TOOLS=OFF \
    -DBUILD_TOOLS_ONEVPL_EXPERIMENTAL=OFF \
    -DINSTALL_EXAMPLE_CODE=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTS=OFF
cmake --build "$WORK_DIR/build-libvpl" -j"$JOBS"
cmake --install "$WORK_DIR/build-libvpl"
ensure_pc_libstdcxx "$PREFIX/lib/pkgconfig/vpl.pc"
pkg-config --modversion --static vpl

echo ""
echo ">>> [4/7] Building static OpenH264 ($OPENH264_REF)"
clone_repo "$OPENH264_REPO" "$OPENH264_REF" "$SRC_DIR/openh264"
meson setup "$WORK_DIR/build-openh264" "$SRC_DIR/openh264" \
    --prefix="$PREFIX_WIN" \
    --libdir=lib \
    --buildtype=release \
    --default-library=static \
    -Dtests=disabled
ninja -C "$WORK_DIR/build-openh264" -j"$JOBS"
ninja -C "$WORK_DIR/build-openh264" install
ensure_pc_libstdcxx "$PREFIX/lib/pkgconfig/openh264.pc"
pkg-config --modversion --static openh264

echo ""
echo ">>> [5/7] Building static SVT-AV1 ($SVT_AV1_REF)"
clone_repo "$SVT_AV1_REPO" "$SVT_AV1_REF" "$SRC_DIR/svt-av1"
cmake -S "$SRC_DIR/svt-av1" -B "$WORK_DIR/build-svtav1" -G Ninja \
    -DCMAKE_C_COMPILER=gcc \
    -DCMAKE_CXX_COMPILER=g++ \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$PREFIX_WIN" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTING=OFF \
    -DBUILD_APPS=OFF \
    -DSVT_AV1_LTO=OFF
cmake --build "$WORK_DIR/build-svtav1" -j"$JOBS"
cmake --install "$WORK_DIR/build-svtav1"
pkg-config --modversion --static SvtAv1Enc

echo ""
echo ">>> [6/7] Building static dav1d ($DAV1D_REF)"
clone_repo "$DAV1D_REPO" "$DAV1D_REF" "$SRC_DIR/dav1d"
meson setup "$WORK_DIR/build-dav1d" "$SRC_DIR/dav1d" \
    --prefix="$PREFIX_WIN" \
    --libdir=lib \
    --buildtype=release \
    --default-library=static \
    -Denable_tools=false \
    -Denable_tests=false \
    -Denable_examples=false \
    -Denable_docs=false
ninja -C "$WORK_DIR/build-dav1d" -j"$JOBS"
ninja -C "$WORK_DIR/build-dav1d" install
pkg-config --modversion --static dav1d

echo ""
echo ">>> [7/7] Configuring and building trimmed FFmpeg ($FFMPEG_REF)"
clone_repo "$FFMPEG_REPO" "$FFMPEG_REF" "$SRC_DIR/ffmpeg"
mkdir -p "$WORK_DIR/build-ffmpeg"
cd "$WORK_DIR/build-ffmpeg"

FFMPEG_CONFIGURE_ARGS=(
    --prefix="$STAGE_DIR"
    --arch=x86_64
    --target-os=mingw32
    --pkg-config=pkg-config
    --pkg-config-flags=--static
    --cc=gcc
    --cxx=g++
    --ar=ar
    --ranlib=ranlib
    --nm=nm
    --extra-version="osmium-${OSMIUM_FFMPEG_RELEASE}"
    --extra-cflags="-I$PREFIX_WIN/include -O2 -pipe"
    --extra-cxxflags="-I$PREFIX_WIN/include -O2 -pipe"
    --extra-ldflags="-L$PREFIX_WIN/lib -static-libgcc -static-libstdc++"
    --extra-libs="-lwinpthread"

    --enable-shared
    --disable-static
    --disable-debug
    --enable-optimizations
    --enable-stripping
    --enable-runtime-cpudetect
    --disable-programs
    --disable-doc
    --disable-network
    --disable-autodetect
    --disable-avdevice
    --disable-avformat
    --disable-avfilter
    --enable-avutil
    --enable-avcodec
    --enable-swscale
    --enable-swresample

    --enable-w32threads
    --enable-d3d11va
    --enable-dxva2
    --enable-mediafoundation
    --enable-ffnvcodec
    --enable-cuda
    --enable-nvenc
    --enable-amf
    --enable-libvpl
    --enable-libopenh264
    --enable-libsvtav1
    --enable-libdav1d

    --disable-everything
    --enable-decoder=h264,hevc,av1,libdav1d
    --enable-hwaccel=h264_d3d11va,h264_d3d11va2,h264_dxva2,hevc_d3d11va,hevc_d3d11va2,hevc_dxva2,av1_d3d11va,av1_d3d11va2,av1_dxva2
    --enable-encoder=h264_nvenc,hevc_nvenc,av1_nvenc,h264_amf,hevc_amf,av1_amf,h264_qsv,hevc_qsv,av1_qsv,h264_mf,hevc_mf,av1_mf,libopenh264,libsvtav1
    --enable-parser=h264,hevc,av1
    --enable-bsf=h264_mp4toannexb,hevc_mp4toannexb,extract_extradata,av1_frame_merge,av1_frame_split
)

if ! "$SRC_DIR/ffmpeg/configure" "${FFMPEG_CONFIGURE_ARGS[@]}"; then
    echo "=== FFmpeg configure failed; tail of ffbuild/config.log ===" >&2
    tail -n 120 ffbuild/config.log >&2 || true
    exit 1
fi

make -j"$JOBS"
make install

echo ""
echo ">>> Staging output package in $OUT_DIR"
mkdir -p "$OUT_DIR/bin" "$OUT_DIR/lib/pkgconfig" "$OUT_DIR/include" "$OUT_DIR/licenses"

cp -f "$STAGE_DIR"/bin/*.dll "$OUT_DIR/bin/"
cp -f "$STAGE_DIR"/bin/*.lib "$OUT_DIR/lib/" 2>/dev/null || true
cp -f "$STAGE_DIR"/lib/*.lib "$OUT_DIR/lib/" 2>/dev/null || true
cp -f "$STAGE_DIR"/lib/*.def "$OUT_DIR/lib/" 2>/dev/null || true
cp -f "$STAGE_DIR"/bin/*.def "$OUT_DIR/lib/" 2>/dev/null || true
cp -f "$STAGE_DIR"/lib/*.dll.a "$OUT_DIR/lib/" 2>/dev/null || true
cp -a "$STAGE_DIR"/lib/pkgconfig/*.pc "$OUT_DIR/lib/pkgconfig/"
sed -i \
    -e 's|^prefix=.*|prefix=${pcfiledir}/../..|' \
    -e '/^Libs.private:/d' \
    "$OUT_DIR"/lib/pkgconfig/*.pc
cp -r "$STAGE_DIR"/include/* "$OUT_DIR/include/"

cp -f "$SRC_DIR/ffmpeg/COPYING.LGPLv2.1" "$OUT_DIR/LICENSE.txt"
cp -f "$SRC_DIR/ffmpeg/COPYING.LGPLv2.1" "$OUT_DIR/licenses/FFmpeg-LGPLv2.1.txt"
[ -f "$SRC_DIR/nv-codec-headers/README" ] && cp -f "$SRC_DIR/nv-codec-headers/README" "$OUT_DIR/licenses/nv-codec-headers-README.txt"
[ -f "$SRC_DIR/amf/LICENSE.txt" ] && cp -f "$SRC_DIR/amf/LICENSE.txt" "$OUT_DIR/licenses/AMF-LICENSE.txt"
[ -f "$SRC_DIR/libvpl/LICENSE" ] && cp -f "$SRC_DIR/libvpl/LICENSE" "$OUT_DIR/licenses/libvpl-LICENSE.txt"
[ -f "$SRC_DIR/openh264/LICENSE" ] && cp -f "$SRC_DIR/openh264/LICENSE" "$OUT_DIR/licenses/OpenH264-LICENSE.txt"
[ -f "$SRC_DIR/svt-av1/LICENSE.md" ] && cp -f "$SRC_DIR/svt-av1/LICENSE.md" "$OUT_DIR/licenses/SVT-AV1-LICENSE.md"
[ -f "$SRC_DIR/dav1d/COPYING" ] && cp -f "$SRC_DIR/dav1d/COPYING" "$OUT_DIR/licenses/dav1d-COPYING.txt"

cat > "$OUT_DIR/BUILD_INFO.txt" <<EOF
OsmiumFFmpeg Release: $OSMIUM_FFMPEG_RELEASE
Build Date (UTC)    : $(date -u +%Y-%m-%dT%H:%M:%SZ)
Target              : win64-lgpl-shared (LGPL-2.1, UCRT)
Compiler            : $(gcc --version | head -n 1)

Components:
  FFmpeg            : $FFMPEG_REF ($(git -C "$SRC_DIR/ffmpeg" rev-parse --short HEAD))
  nv-codec-headers  : $NV_CODEC_HEADERS_REF ($(git -C "$SRC_DIR/nv-codec-headers" rev-parse --short HEAD)) [NVIDIA Windows driver >= 531.61]
  AMF               : $AMF_REF ($(git -C "$SRC_DIR/amf" rev-parse --short HEAD))
  libvpl            : $LIBVPL_REF ($(git -C "$SRC_DIR/libvpl" rev-parse --short HEAD))
  OpenH264          : $OPENH264_REF ($(git -C "$SRC_DIR/openh264" rev-parse --short HEAD))
  SVT-AV1           : $SVT_AV1_REF ($(git -C "$SRC_DIR/svt-av1" rev-parse --short HEAD))
  dav1d             : $DAV1D_REF ($(git -C "$SRC_DIR/dav1d" rev-parse --short HEAD))

Configure Flags:
  ${FFMPEG_CONFIGURE_ARGS[*]}
EOF

echo ""
echo ">>> Quick PE import check (objdump)"
FORBIDDEN_REGEX='^(libgcc|libstdc\+\+|libwinpthread|libpthread|libssp|libgomp|libiconv|zlib|libbz2|liblzma|libzstd|msys-)'
BAD_FOUND=0
for dll in "$OUT_DIR"/bin/*.dll; do
    echo "--- $(basename "$dll") ($(stat -c%s "$dll") bytes) ---"
    IMPORTS="$(objdump -p "$dll" | awk '/DLL Name:/ { print $3 }')"
    echo "$IMPORTS" | sed 's/^/    /'
    if echo "$IMPORTS" | grep -iEq "$FORBIDDEN_REGEX"; then
        echo "ERROR: Forbidden non-system runtime DLL dependency found in $(basename "$dll")!" >&2
        BAD_FOUND=1
    fi
done

if [ "$BAD_FOUND" -ne 0 ]; then
    exit 1
fi

echo ""
echo ">>> Build completed cleanly: $OUT_DIR"
ls -lh "$OUT_DIR/bin"
