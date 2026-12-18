#!/bin/bash
# Build a Ghostty .deb for UOS 20 / Debian 10 (aarch64, glibc 2.28)
# This script runs as root inside a debian:buster container.
set -euo pipefail

ROOT=/work
BUILD=$ROOT/build
STAGE=$BUILD/stage
PREFIX=/usr/lib/ghostty
SRC=$BUILD/src
TOOLS=/opt/tools/bin
GHOSTTY_SRC=${GHOSTTY_SRC:-/work/work/ghostty}
NPROC=$(nproc)
export DEBIAN_FRONTEND=noninteractive

mkdir -p "$BUILD" "$STAGE" "$SRC" "$TOOLS" "$ROOT/out" "$BUILD/logs"
LOG=$BUILD/logs/build.log
exec > >(tee -a "$LOG") 2>&1

step() { echo; echo "========== $* ($(date -u +%T)) =========="; }
run() {
  local name=$1; shift
  echo ">>> $name"
  if ! "$@" >"$BUILD/logs/$name.log" 2>&1; then
    echo "FAILED: $name"
    tail -80 "$BUILD/logs/$name.log"
    exit 1
  fi
}
fetch() {
  local name=$1 url=$2
  if [ ! -f "$SRC/$name" ]; then
    curl -fsSL --retry 5 --retry-delay 2 -o "$SRC/$name" "$url"
  fi
}

step "apt setup (Debian 10 archive, glibc 2.28)"
rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*
cat > /etc/apt/sources.list <<'EOF'
deb http://archive.debian.org/debian buster main
deb http://archive.debian.org/debian-security buster/updates main
EOF
echo 'Acquire::Check-Valid-Until "false";' > /etc/apt/apt.conf.d/99archive
run apt-update apt-get update -qq
run apt-install apt-get install -y -qq --no-install-recommends \
  build-essential g++ make pkg-config gettext git \
  ca-certificates curl xz-utils bzip2 zstd \
  gperf xsltproc itstool libxslt1.1 python3 python3-libxml2 \
  sassc libsass1 \
  libffi-dev zlib1g-dev libpng-dev libbz2-dev libexpat1-dev libcurl4-openssl-dev \
  libx11-dev libxext-dev libxi-dev libxrandr-dev libxcursor-dev libxfixes-dev \
  libxinerama-dev libxdamage-dev libxrender-dev libxcomposite-dev libx11-xcb-dev \
  libxcb1-dev libxcb-render0-dev libxcb-shm0-dev libxcb-xfixes0-dev libxcb-shape0-dev \
  libxcb-randr0-dev \
  libxkbcommon-dev libepoxy-dev libdrm-dev \
  libegl1-mesa-dev libgl1-mesa-dev libgles2-mesa-dev

# Ghostty links `bzip2` (expecting libbzip2.so), Debian ships libbz2.so.
ln -sf /usr/lib/aarch64-linux-gnu/libbz2.so /usr/local/lib/libbzip2.so

step "python/meson/ninja/cmake/patchelf toolchain"
if ! command -v uv >/dev/null 2>&1; then
  curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh >/dev/null
fi
export UV_PYTHON_INSTALL_DIR=/opt/uv-python
run uv-python uv python install 3.11
run uv-venv uv venv /opt/py --python 3.11
run uv-pip uv pip install --python /opt/py/bin/python \
  "meson==1.12.1" "ninja==1.13.2" "patchelf==0.19.3.0" "cmake==3.31.6"

export PATH="$TOOLS:/opt/py/bin:$STAGE$PREFIX/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DESTDIR="$STAGE"
export LD_LIBRARY_PATH="$STAGE$PREFIX/lib:$STAGE/usr/lib"
export PKG_CONFIG_PATH="$STAGE$PREFIX/lib/pkgconfig:$STAGE$PREFIX/share/pkgconfig"

# Wrappers so system tools don't accidentally load our staged libraries
cat > "$TOOLS/msgfmt" <<'EOF'
#!/bin/bash
unset LD_LIBRARY_PATH
exec /usr/bin/msgfmt "$@"
EOF
cat > "$TOOLS/itstool" <<'EOF'
#!/bin/bash
unset LD_LIBRARY_PATH
exec /usr/bin/itstool "$@"
EOF
cat > "$TOOLS/xsltproc" <<'EOF'
#!/bin/bash
unset LD_LIBRARY_PATH
exec /usr/bin/xsltproc "$@"
EOF
cat > "$TOOLS/sassc" <<'EOF'
#!/bin/bash
export LD_LIBRARY_PATH=/work/build/src/libsass-3.6.6/lib
exec /usr/bin/sassc "$@"
EOF
cat > "$TOOLS/blueprint-compiler" <<'EOF'
#!/bin/bash
PRE=/work/prebuilt-ui
if [ "${1:-}" = "--version" ]; then
  echo "0.22.2"
  exit 0
fi
if [ "${1:-}" = "compile" ]; then
  shift
  out=""
  inp=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --output|-o)
        out="$2"
        shift 2
        ;;
      --*)
        shift
        ;;
      *)
        inp="$1"
        shift
        ;;
    esac
  done
  rel=$(printf '%s' "$inp" | sed -E 's#.*/([^/]+/[^/]+)\.blp$#\1.ui#')
  if [ ! -f "$PRE/$rel" ]; then
    echo "prebuilt blueprint UI missing: $rel (input: $inp)" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$out")"
  cp "$PRE/$rel" "$out"
  exit 0
fi
echo "unsupported blueprint-compiler invocation: $*" >&2
exit 1
EOF
chmod +x "$TOOLS/msgfmt" "$TOOLS/itstool" "$TOOLS/xsltproc" "$TOOLS/sassc" "$TOOLS/blueprint-compiler"

fixpc() {
  local pc
  for pc in "$STAGE$PREFIX"/lib/pkgconfig/*.pc "$STAGE$PREFIX"/share/pkgconfig/*.pc; do
    [ -f "$pc" ] || continue
    sed -i -E "s#^prefix=.*#prefix=$STAGE$PREFIX#; s#(^|[ =])/usr/lib/ghostty#\1$STAGE$PREFIX#g" "$pc"
  done
}

meson_build() {
  local name=$1 dir=$2; shift 2
  cd "$SRC/$dir"
  rm -rf build
  run "$name-setup" meson setup build --prefix="$PREFIX" --libdir=lib --buildtype=release "$@"
  run "$name-build" ninja -C build -j"$NPROC"
  run "$name-install" env DESTDIR="$STAGE" meson install -C build --no-rebuild
  fixpc
  rm -rf build
  echo "$name done"
}

step "download sources"
fetch pcre2-10.45.tar.gz        https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.45/pcre2-10.45.tar.gz
fetch glib-2.84.4.tar.xz        https://download.gnome.org/sources/glib/2.84/glib-2.84.4.tar.xz
fetch pixman-0.46.2.tar.xz      https://www.cairographics.org/releases/pixman-0.46.2.tar.xz
fetch freetype-2.13.3.tar.xz    https://download.savannah.gnu.org/releases/freetype/freetype-2.13.3.tar.xz
fetch fontconfig-2.16.0.tar.xz  https://www.freedesktop.org/software/fontconfig/release/fontconfig-2.16.0.tar.xz
fetch fribidi-1.0.16.tar.xz     https://github.com/fribidi/fribidi/releases/download/v1.0.16/fribidi-1.0.16.tar.xz
fetch harfbuzz-11.2.1.tar.xz    https://github.com/harfbuzz/harfbuzz/releases/download/11.2.1/harfbuzz-11.2.1.tar.xz
fetch cairo-1.18.4.tar.xz       https://www.cairographics.org/releases/cairo-1.18.4.tar.xz
fetch wayland-1.23.1.tar.xz     https://gitlab.freedesktop.org/wayland/wayland/-/releases/1.23.1/downloads/wayland-1.23.1.tar.xz
fetch wayland-protocols-1.41.tar.xz https://gitlab.freedesktop.org/wayland/wayland-protocols/-/releases/1.41/downloads/wayland-protocols-1.41.tar.xz
fetch libjpeg-turbo-3.1.0.tar.gz https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.1.0/libjpeg-turbo-3.1.0.tar.gz
fetch tiff-4.7.0.tar.gz         https://download.osgeo.org/libtiff/tiff-4.7.0.tar.gz
fetch libxml2-2.13.8.tar.xz     https://download.gnome.org/sources/libxml2/2.13/libxml2-2.13.8.tar.xz
fetch yaml-0.2.5.tar.gz         https://www.pyyaml.org/download/libyaml/yaml-0.2.5.tar.gz
fetch libxmlb-0.3.22.tar.xz     https://github.com/hughsie/libxmlb/releases/download/0.3.22/libxmlb-0.3.22.tar.xz
fetch AppStream-1.0.5.tar.xz    https://www.freedesktop.org/software/appstream/releases/AppStream-1.0.5.tar.xz
fetch libsass.tar.gz            https://github.com/sass/libsass/archive/refs/tags/3.6.6.tar.gz
fetch gdk-pixbuf-2.42.12.tar.xz https://download.gnome.org/sources/gdk-pixbuf/2.42/gdk-pixbuf-2.42.12.tar.xz
fetch graphene-1.10.8.tar.xz    https://download.gnome.org/sources/graphene/1.10/graphene-1.10.8.tar.xz
fetch pango-1.56.4.tar.xz       https://download.gnome.org/sources/pango/1.56/pango-1.56.4.tar.xz
fetch gtk-4.18.6.tar.xz         https://download.gnome.org/sources/gtk/4.18/gtk-4.18.6.tar.xz
fetch libadwaita-1.7.9.tar.xz   https://download.gnome.org/sources/libadwaita/1.7/libadwaita-1.7.9.tar.xz
fetch zig-aarch64-linux-0.17.1.tar.xz https://ziglang.org/download/0.17.1/zig-aarch64-linux-0.17.1.tar.xz
echo 'a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795  '"$SRC/zig-aarch64-linux-0.17.1.tar.xz" | sha256sum -c -

for f in "$SRC"/*.tar.*; do
  case "$f" in
    *zig-aarch64-linux-0.17.1.tar.xz) continue ;;
    *.tar.xz) tar -xJf "$f" -C "$SRC" && rm -f "$f" ;;
    *.tar.gz|*.tgz) tar -xzf "$f" -C "$SRC" && rm -f "$f" ;;
  esac
done
# libsass archive extracts as libsass-3.6.6
[ -d "$SRC/libsass-3.6.6" ] || { echo "libsass missing"; exit 1; }
mkdir -p "$BUILD/toolchain"
tar -xJf "$SRC/zig-aarch64-linux-0.17.1.tar.xz" -C "$BUILD/toolchain"
rm -f "$SRC/zig-aarch64-linux-0.17.1.tar.xz"

step "pcre2"
cd "$SRC/pcre2-10.45"
rm -rf build && run pcre2-cfg cmake -B build -G "Unix Makefiles" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
  -DPCRE2_BUILD_PCRE2_8=ON -DPCRE2_BUILD_PCRE2_16=OFF -DPCRE2_BUILD_PCRE2_32=OFF \
  -DPCRE2_BUILD_PCRE2GREP=OFF -DPCRE2_BUILD_TESTS=OFF
run pcre2-build cmake --build build -j"$NPROC"
run pcre2-install env DESTDIR="$STAGE" cmake --install build
fixpc
rm -rf build

step "glib"
meson_build glib glib-2.84.4 \
  -Dtests=false -Dintrospection=disabled -Dnls=disabled -Dman-pages=disabled \
  -Ddocumentation=false -Dglib_debug=disabled -Dselinux=disabled -Dlibmount=disabled \
  -Dlibelf=disabled -Dsysprof=disabled -Dxattr=false -Dglib_assert=false -Dglib_checks=true

step "pixman"
meson_build pixman pixman-0.46.2 -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled -Dopenmp=disabled

step "freetype"
meson_build freetype freetype-2.13.3 -Dtests=disabled -Dharfbuzz=disabled -Dbrotli=disabled -Dbzip2=disabled -Dpng=disabled

step "fontconfig"
meson_build fontconfig fontconfig-2.16.0 --sysconfdir=/etc -Dtests=disabled -Ddoc=disabled -Dtools=disabled -Dnls=disabled

step "fribidi"
meson_build fribidi fribidi-1.0.16 -Ddocs=false -Dtests=false -Dbin=false

step "harfbuzz"
meson_build harfbuzz harfbuzz-11.2.1 -Dtests=disabled -Ddocs=disabled -Dintrospection=disabled \
  -Dglib=enabled -Dgobject=enabled -Dcairo=disabled -Dicu=disabled -Dgraphite=disabled -Dgraphite2=disabled \
  -Dfreetype=enabled -Dutilities=disabled -Dbenchmark=disabled

step "cairo"
meson_build cairo cairo-1.18.4 -Dtests=disabled -Dspectre=disabled -Dsymbol-lookup=disabled -Dgtk_doc=false \
  -Dgtk2-utils=disabled -Dtee=disabled -Dxlib=enabled -Dxcb=enabled -Dpng=enabled \
  -Dfreetype=enabled -Dfontconfig=enabled -Dglib=enabled

step "wayland"
meson_build wayland wayland-1.23.1 -Ddocumentation=false -Dtests=false -Ddtd_validation=false

step "wayland-protocols"
meson_build wayland-protocols wayland-protocols-1.41 -Dtests=false

step "libjpeg-turbo"
cd "$SRC/libjpeg-turbo-3.1.0"
rm -rf build && run jpeg-cfg cmake -B build -G "Unix Makefiles" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_SHARED=ON -DENABLE_STATIC=OFF -DWITH_TURBOJPEG=ON -DWITH_TESTS=OFF -DWITH_TOOLS=OFF
run jpeg-build cmake --build build -j"$NPROC"
run jpeg-install env DESTDIR="$STAGE" cmake --install build
fixpc
rm -rf build

step "libtiff"
cd "$SRC/tiff-4.7.0"
rm -rf _build && run tiff-cfg cmake -B _build -G "Unix Makefiles" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="$STAGE$PREFIX" -DBUILD_SHARED_LIBS=ON \
  -Dtiff-tools=OFF -Dtiff-tests=OFF -Dtiff-contrib=OFF -Dtiff-docs=OFF \
  -Dzlib=ON -Djpeg=ON -Dwebp=OFF -Dlzma=OFF -Dzstd=OFF -Dlerc=OFF -Djbig=OFF -Dlibdeflate=OFF
run tiff-build cmake --build _build -j"$NPROC"
run tiff-install env DESTDIR="$STAGE" cmake --install _build
fixpc
rm -rf _build

step "libxml2"
meson_build libxml2 libxml2-2.13.8 -Dpython=false -Dlzma=disabled -Dicu=disabled -Dreadline=false \
  -Dzlib=enabled -Dthreads=enabled -Dhttp=false -Dftp=false -Dsax1=true -Dlegacy=true -Dminimum=false
sed -i 's|^Cflags: -I${includedir}$|Cflags: -I${includedir}/libxml2|' "$STAGE$PREFIX/lib/pkgconfig/libxml-2.0.pc"

step "libyaml"
cd "$SRC/yaml-0.2.5"
run yaml-cfg ./configure --prefix="$PREFIX" --libdir="$PREFIX/lib" --disable-static --enable-shared
run yaml-build make -j"$NPROC"
run yaml-install env DESTDIR="$STAGE" make install
mkdir -p "$STAGE$PREFIX/lib/pkgconfig"
cat > "$STAGE$PREFIX/lib/pkgconfig/yaml-0.1.pc" <<PC
prefix=$STAGE$PREFIX
exec_prefix=\${prefix}
includedir=\${prefix}/include
libdir=\${prefix}/lib

Name: LibYAML
Description: Library to parse and emit YAML
Version: 0.2.5
Libs: -L\${libdir} -lyaml
Cflags: -I\${includedir}
PC
fixpc

step "libxmlb"
meson_build libxmlb libxmlb-0.3.22 -Dgtkdoc=false -Dintrospection=false -Dtests=false -Dstemmer=false \
  -Dcli=false -Dlzma=disabled -Dzstd=disabled

step "libsass 3.6.6 (for libadwaita SCSS)"
cd "$SRC/libsass-3.6.6"
run libsass-build make -j"$NPROC" BUILD=shared
ln -sf libsass.so lib/libsass.so.1
# trim object files, keep libsass.so
find "$SRC/libsass-3.6.6" -name '*.o' -delete

step "AppStream"
cd "$SRC/AppStream-1.0.5"
sed -i "s|^subdir('docs/')|# subdir('docs/')|" meson.build
meson_build appstream AppStream-1.0.5 -Dstemming=false -Dsystemd=false -Dvapi=false -Dqt=false \
  -Dcompose=false -Dapt-support=false -Dgir=false -Dsvg-support=false -Dzstd-support=false \
  -Ddocs=false -Dapidocs=false -Dinstall-docs=false -Dmaintainer=false -Dstatic-analysis=false

step "gdk-pixbuf"
meson_build gdk-pixbuf gdk-pixbuf-2.42.12 -Dpng=enabled -Djpeg=enabled -Dtiff=enabled -Dgif=enabled \
  -Dothers=disabled -Dbuiltin_loaders=all -Dgtk_doc=false -Ddocs=false -Dintrospection=disabled \
  -Dman=false -Dtests=false -Dinstalled_tests=false -Drelocatable=false -Dgio_sniffing=false

step "graphene"
meson_build graphene graphene-1.10.8 -Dtests=false -Dinstalled_tests=false -Dgtk_doc=false \
  -Dintrospection=disabled -Dgobject_types=true

step "pango"
meson_build pango pango-1.56.4 -Ddocumentation=false -Dgtk_doc=false -Dman-pages=false \
  -Dintrospection=disabled -Dbuild-testsuite=false -Dbuild-examples=false -Dsysprof=disabled \
  -Dlibthai=disabled -Dxft=disabled -Dfontconfig=enabled -Dcairo=enabled -Dfreetype=enabled

step "gtk"
meson_build gtk gtk-4.18.6 -Dx11-backend=true -Dwayland-backend=true -Dbroadway-backend=false \
  -Dwin32-backend=false -Dmacos-backend=false -Dandroid-backend=false \
  -Dmedia-gstreamer=disabled -Dprint-cpdb=disabled -Dprint-cups=disabled -Dvulkan=disabled \
  -Dcloudproviders=disabled -Dsysprof=disabled -Dtracker=disabled -Dcolord=disabled -Df16c=disabled \
  -Daccesskit=disabled -Dintrospection=disabled -Ddocumentation=false -Dscreenshots=false \
  -Dman-pages=false -Dbuild-demos=false -Dbuild-testsuite=false -Dbuild-examples=false -Dbuild-tests=false

step "libadwaita"
meson_build libadwaita libadwaita-1.7.9 -Dintrospection=disabled -Dvapi=false \
  -Ddocumentation=false -Dgtk_doc=false -Dtests=false -Dexamples=false -Dprofiling=false

step "verify pkg-config"
for p in gtk4 libadwaita-1 gdk-pixbuf-2.0 pango cairo harfbuzz fontconfig freetype2 wayland-client; do
  echo "$p $(pkg-config --modversion "$p")"
done

step "fetch Zig dependencies"
run zig-deps /opt/py/bin/python /work/scripts/fetch-zig-deps.py "$GHOSTTY_SRC" "$BUILD/zig-cache/p" "$BUILD/zig-downloads"

step "build ghostty"
ZIG="$BUILD/toolchain/zig-aarch64-linux-0.17.1/zig"
[ -x "$ZIG" ] || { echo "zig missing"; exit 1; }

# Patch: only attempt dma-buf export when the EGL driver actually advertises
# EGL_MESA_image_dma_buf_export. Software drivers (Mesa swrast) lack the
# driver hook and crash inside eglCreateImage; letting exportDmabuf fail lets
# Ghostty use its built-in CPU readback presentation fallback.
/opt/py/bin/python - <<'PY'
import os, pathlib
p = pathlib.Path(os.environ["GHOSTTY_SRC"]) / "src/renderer/opengl/Target.zig"
s = p.read_text()
old = """pub fn exportDmabuf(
    self: *const Self,
    display: *egl.Display,
    context: *egl.Context,
) !Dmabuf {
    try self.blitToExport();"""
new = """pub fn exportDmabuf(
    self: *const Self,
    display: *egl.Display,
    context: *egl.Context,
) !Dmabuf {
    {
        const ext_ptr = egl.c.eglQueryString(display, egl.c.EGL_EXTENSIONS) orelse return error.DmabufUnsupported;
        if (std.mem.indexOf(u8, std.mem.span(ext_ptr), "EGL_MESA_image_dma_buf_export") == null) return error.DmabufUnsupported;
    }
    try self.blitToExport();"""
if old not in s:
    raise SystemExit("Target.zig patch context not found")
p.write_text(s.replace(old, new, 1))
PY

cd "$GHOSTTY_SRC"
export ZIG_GLOBAL_CACHE_DIR="$BUILD/zig-build-cache"
mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
# Build natively inside the Debian 10 container (glibc 2.28). Do NOT pass
# -Dtarget here: an explicit target disables native system include paths
# (e.g. /usr/include for X11 headers in translate-c).
run ghostty-build "$ZIG" build -j3 \
  --prefix /usr \
  --cache-dir "$BUILD/ghostty-cache" \
  --system "$BUILD/zig-cache/p" \
  -Doptimize=ReleaseFast \
  -Dcpu=baseline \
  -Demit-docs=false \
  -Dinstalled-exe-path=/usr/bin/ghostty \
  -fno-sys=gtk4-layer-shell \
  -fno-sys=oniguruma
ls -la "$STAGE/usr/bin/ghostty"

step "install bundled EGL/GBM helper libraries"
cp /work/third_party/uos-libegl/libEGL.so.1 "$STAGE$PREFIX/lib/libEGL.so.1"
cp /work/third_party/uos-libgbm/libgbm.so.1 "$STAGE$PREFIX/lib/libgbm.so.1"

step "compile GSettings schemas"
if [ -x "$STAGE$PREFIX/bin/glib-compile-schemas" ]; then
  "$STAGE$PREFIX/bin/glib-compile-schemas" "$STAGE$PREFIX/share/glib-2.0/schemas"
fi

step "package deb"
bash /work/scripts/make-deb.sh "$STAGE" "$GHOSTTY_SRC" "$ROOT/out"
chmod -R a+rX "$ROOT/out" "$LOG"
echo "DONE"
