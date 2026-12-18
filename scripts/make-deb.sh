#!/bin/bash
# Build a self-contained arm64 .deb from the staged Ghostty install.
# Usage: make-deb.sh <stage-dir> <ghostty-src-dir> <out-dir>
set -euo pipefail

STAGE=${1:?stage dir}
GHOSTTY_SRC=${2:?ghostty src dir}
OUT=${3:-/work/out}
PREFIX=/usr/lib/ghostty
command -v patchelf >/dev/null || { echo "patchelf not found"; exit 1; }

mkdir -p "$OUT"
DEBROOT=$(mktemp -d /tmp/ghostty-debroot.XXXXXX)
trap 'rm -rf "$DEBROOT"' EXIT

VERSION=$(grep -m1 '\.version = ' "$GHOSTTY_SRC/build.zig.zon" | sed -E 's/.*"([^"]+)".*/\1/')
SHORT=${GHOSTTY_SHORT:-$(git -C "$GHOSTTY_SRC" rev-parse --short=9 HEAD 2>/dev/null || echo unknown)}
BASE=${VERSION//-/\~}
DEBVER="${BASE}+git${SHORT}-1"
DEBNAME="ghostty_${DEBVER}_arm64.deb"

echo ">>> packaging $DEBNAME"

mkdir -p "$DEBROOT/usr/bin" "$DEBROOT$PREFIX/bin" "$DEBROOT$PREFIX/lib" "$DEBROOT$PREFIX/share/glib-2.0/schemas"
cp -a "$STAGE/usr/bin/ghostty" "$DEBROOT$PREFIX/bin/ghostty"
chmod 755 "$DEBROOT$PREFIX/bin/ghostty"

# Launcher: on UOS 20 systems whose EGL/GBM symlinks are redirected to the
# Mali GLES driver (EGL 1.4, no desktop OpenGL 4.3), use the bundled Mesa
# software EGL stack with Ghostty's CPU frame readback fallback.
cat > "$DEBROOT/usr/bin/ghostty" <<'WRAPPER'
#!/bin/sh
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
EXE="$SELF_DIR/../lib/ghostty/bin/ghostty"
if [ -e /etc/dpkg/dpkg.cfg.d/01-relink-mali ] || \
   readlink -f /usr/lib/aarch64-linux-gnu/libEGL.so.1 2>/dev/null | grep -q libmali; then
  : "${MESA_GL_VERSION_OVERRIDE:=4.3}"
  : "${MESA_GLSL_VERSION_OVERRIDE:=430}"
  : "${GSK_RENDERER:=cairo}"
  export MESA_GL_VERSION_OVERRIDE MESA_GLSL_VERSION_OVERRIDE GSK_RENDERER
fi
exec "$EXE" "$@"
WRAPPER
chmod 755 "$DEBROOT/usr/bin/ghostty"

# Ghostty's own resources (desktop file, metainfo, icons, terminfo, locates...)
if [ -d "$STAGE/usr/share" ]; then
  cp -a "$STAGE/usr/share/." "$DEBROOT/usr/share/"
fi

# Private shared libraries
cp -a "$STAGE$PREFIX"/lib/*.so* "$DEBROOT$PREFIX/lib/"

# GTK modules (print backend) and any gdk-pixbuf/gio modules if present
for moddir in gtk-4.0 gdk-pixbuf-2.0 gio; do
  if [ -d "$STAGE$PREFIX/lib/$moddir" ]; then
    mkdir -p "$DEBROOT$PREFIX/lib/$moddir"
    cp -a "$STAGE$PREFIX/lib/$moddir/." "$DEBROOT$PREFIX/lib/$moddir/"
  fi
done

# gtk4-layer-shell is installed by the Zig build into <prefix>/lib
if ls "$STAGE"/usr/lib/libgtk4-layer-shell.so* >/dev/null 2>&1; then
  cp -a "$STAGE"/usr/lib/libgtk4-layer-shell.so* "$DEBROOT$PREFIX/lib/"
fi

# Runtime data from the private prefix
if [ -d "$STAGE$PREFIX/share/glib-2.0/schemas" ]; then
  cp -a "$STAGE$PREFIX/share/glib-2.0/schemas/." "$DEBROOT$PREFIX/share/glib-2.0/schemas/"
fi
if [ -d "$STAGE$PREFIX/share/gtk-4.0" ]; then
  mkdir -p "$DEBROOT$PREFIX/share/gtk-4.0"
  cp -a "$STAGE$PREFIX/share/gtk-4.0/." "$DEBROOT$PREFIX/share/gtk-4.0/"
fi
if [ -d "$STAGE$PREFIX/share/appstream" ]; then
  mkdir -p "$DEBROOT$PREFIX/share/appstream"
  cp -a "$STAGE$PREFIX/share/appstream/." "$DEBROOT$PREFIX/share/appstream/"
fi

# Make sure the GSettings schema cache exists (GTK4 requires it at runtime)
SCHEMA_DIR="$DEBROOT$PREFIX/share/glib-2.0/schemas"
if [ ! -f "$SCHEMA_DIR/gschemas.compiled" ] && [ -x "$STAGE$PREFIX/bin/glib-compile-schemas" ]; then
  LD_LIBRARY_PATH="$STAGE$PREFIX/lib" "$STAGE$PREFIX/bin/glib-compile-schemas" "$SCHEMA_DIR"
fi

# Strip private libraries (ghostty is already stripped by the Zig build)
find "$DEBROOT$PREFIX/lib" -type f -name '*.so*' -exec strip --strip-unneeded {} + 2>/dev/null || true

# Set RUNPATH so the binary/libraries find the private libraries
patchelf --set-rpath "$PREFIX/lib" "$DEBROOT$PREFIX/bin/ghostty"
while IFS= read -r -d '' f; do
  patchelf --set-rpath "$PREFIX/lib" "$f" 2>/dev/null || true
done < <(find "$DEBROOT$PREFIX/lib" -type f -name '*.so*' -print0)

# Compute package dependencies from DT_NEEDED entries of all packaged ELF files
declare -A deps
scan_file() {
  local f=$1 so p real pkg
  while IFS= read -r so; do
    [ -z "$so" ] && continue
    if [ -e "$DEBROOT$PREFIX/lib/$so" ]; then
      continue # bundled privately
    fi
    p=$(ldconfig -p 2>/dev/null | awk -v s="$so" '$1 == s { print $NF; exit }')
    [ -z "$p" ] && continue
    real=$(readlink -f "$p" 2>/dev/null || echo "$p")
    pkg=$(dpkg -S "$real" 2>/dev/null | head -1 | cut -d: -f1 || true)
    if [ -z "$pkg" ]; then
      pkg=$(dpkg -S "$p" 2>/dev/null | head -1 | cut -d: -f1 || true)
    fi
    if [ -n "$pkg" ]; then
      deps["$pkg"]=1
    fi
  done < <(readelf -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*Shared library: \[\(.*\)\]/\1/p')
}

scan_file "$DEBROOT$PREFIX/bin/ghostty"
while IFS= read -r -d '' f; do
  scan_file "$f"
done < <(find "$DEBROOT$PREFIX/lib" -type f -name '*.so*' -print0)

# Fallback dependencies shared by Debian 10 (buster) and UOS 20
for pkg in libc6 libgcc1 libstdc++6 zlib1g libpng16-16 libcurl4 libexpat1 \
           libx11-6 libxext6 libxi6 libxrandr2 libxcursor1 libxfixes3 libxinerama1 \
           libxdamage1 libxrender1 libxcomposite1 libxkbcommon0 libepoxy0 libdrm2 \
           libegl1 libegl-mesa0 libgl1 libgl1-mesa-dri libglvnd0 fontconfig; do
  deps["$pkg"]=1
done
# libc6 requires glibc 2.28 (UOS 20 / Debian 10)
DEPS=$(for p in "${!deps[@]}"; do
  if [ "$p" = libc6 ]; then echo "libc6 (>= 2.28)"; else echo "$p"; fi
done | sort | paste -sd, - | sed 's/,/, /g')

mkdir -p "$DEBROOT/DEBIAN"
INSTALLED_SIZE=$(du -sk "$DEBROOT" | cut -f1)
cat > "$DEBROOT/DEBIAN/control" <<EOF
Package: ghostty
Version: $DEBVER
Architecture: arm64
Maintainer: klx1204 <klx1204@users.noreply.github.com>
Installed-Size: $INSTALLED_SIZE
Depends: $DEPS
Section: utils
Priority: optional
Homepage: https://ghostty.org
Description: Fast, native, feature-rich terminal emulator
 Ghostty is a terminal emulator that differentiates itself by being
 fast, native, feature-rich, and straightforward.
EOF
chmod 644 "$DEBROOT/DEBIAN/control"

(
  cd "$DEBROOT"
  find . -type f ! -path './DEBIAN/*' -print0 | sort -z | xargs -0 md5sum | sed 's|  \./|  |'
) > "$DEBROOT/DEBIAN/md5sums"
chmod 644 "$DEBROOT/DEBIAN/md5sums"

dpkg-deb --root-owner-group -Zxz --build "$DEBROOT" "$OUT/$DEBNAME" >/dev/null
chmod -R a+rX "$OUT"
chmod 644 "$OUT/$DEBNAME"
sha256sum "$OUT/$DEBNAME"
ls -lh "$OUT/$DEBNAME"
