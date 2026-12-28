#!/bin/bash
# Builds QEMU, the engine that runs Windows virtual machines, from its own source, and puts what Sparehost needs of it in
# one folder: the program, the five small libraries it uses, its firmware, the Windows drivers and all their licences.
# Prints that folder. build.sh copies it into the app (Contents/Helpers/qemu) and signs it.
#   dir="$(bash qemu/build-qemu.sh)"
# The first run takes about 5 minutes and downloads about 1 GB (most of it the driver disc, read once and deleted), every
# file checked against the SHA-256 below. Later runs print the folder at once. Nothing is installed on this Mac.
#
# QEMU is free software under the GPL, version 2, and runs as a program of its own beside Sparehost (MIT): the two talk
# over a socket. Whoever gives this QEMU to others must give its source too, so this script also packs the exact source it
# built from (source.tar, next to the folder it prints); release.sh publishes it with every release.
#
# Our changes: keyboard-queue.patch (a longer keyboard queue, so nothing typed is lost while Windows is busy) and
# coreaudio-input.patch (this Mac's microphone; QEMU's own sound for the Mac can only play).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
VERSION=11.1.4
REVISION=4        # raise it when anything here changes what is built
MACOS=14.0        # the oldest macOS Sparehost runs on
VENDOR="${WORK:-$HOME/Library/Caches/sparehost-build}/vendor/qemu-$VERSION-$REVISION"
OUT="$VENDOR/out"
if [ -f "$OUT/complete" ]; then echo "$OUT"; exit 0; fi
say() { echo "$*" >&2; }

# Away from the home folder: QEMU's build can't have a space in its path, and its folder names end up in the programs.
B="${QEMU_BUILD_DIR:-/private/tmp/sparehost-qemu-$VERSION-$REVISION}"
SRC="$VENDOR/downloads"; P="$B/prefix"
mkdir -p "$SRC" "$B"

# name, address, SHA-256
FILES=(
  "qemu-11.1.4.tar.xz https://download.qemu.org/qemu-11.1.4.tar.xz 2ec793f6eb71425797906837e05f7539df2ba580810d5bcfcbb06f2dc9b07458"
  "glib-2.90.2.tar.xz https://download.gnome.org/sources/glib/2.90/glib-2.90.2.tar.xz edf473b4f5ee70a31d2410622ee605dc4a2c8c46dbc0ec53c9abbaf3960232fd"
  "pixman-0.46.4.tar.xz https://www.cairographics.org/releases/pixman-0.46.4.tar.xz a098c33924754ad43f981b740f6d576c70f9ed1006e12221b1845431ebce1239"
  "libslirp-v4.9.8.tar.gz https://gitlab.freedesktop.org/slirp/libslirp/-/archive/v4.9.8/libslirp-v4.9.8.tar.gz 8e6419aba575d9b35a188ae3c1f2c4ba5140469100823561122bd890e5b94bae"
  "pkgconf-3.0.11.tar.xz https://distfiles.ariadne.space/pkgconf/pkgconf-3.0.11.tar.xz d0cd841bc8e55b9da888106c00dc256d05b7d1d8e5a46f4be4eb4c5125bd2dc4"
  "virtio-win-0.1.302.iso https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win.iso 303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d"
)
matches() { [ -f "$1" ] && echo "$2  $1" | shasum -a 256 -c >/dev/null 2>&1; }
for entry in "${FILES[@]}"; do
  read -r name url sum <<<"$entry"
  matches "$SRC/$name" "$sum" && continue
  say "Downloading $name…"
  curl -fsSL --retry 3 -o "$SRC/$name.part" "$url"
  matches "$SRC/$name.part" "$sum" || { say "$name doesn't match its checksum; stopping."; exit 1; }
  mv "$SRC/$name.part" "$SRC/$name"
done

# meson and ninja, the build tools, in a folder of their own.
PYTHON="${PYTHON:-}"
if [ -z "$PYTHON" ]; then
  for p in python3.13 python3.12 python3.11 python3; do
    if command -v "$p" >/dev/null && "$p" -c 'import sys, tomllib; assert sys.version_info >= (3, 11)' 2>/dev/null; then PYTHON="$(command -v "$p")"; break; fi
  done
fi
[ -n "$PYTHON" ] || { say "Building QEMU needs Python 3.11 or later."; exit 1; }
if [ ! -x "$B/tools/bin/meson" ]; then
  "$PYTHON" -m venv "$B/tools"
  "$B/tools/bin/pip" install -q --disable-pip-version-check meson==1.12.1 ninja==1.13.2 packaging==26.4 >&2
fi

export PATH="$B/tools/bin:$P/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG_PATH="$P/lib/pkgconfig" PKG_CONFIG_LIBDIR="$P/lib/pkgconfig"
export MACOSX_DEPLOYMENT_TARGET="$MACOS"
J=$(sysctl -n hw.ncpu)
unpack() { rm -rf "$B/$1"; mkdir -p "$B/$1"; tar -xf "$SRC/$2" -C "$B/$1" --strip-components 1; }
failed() { say "Building $1 failed ($B/$1.log):"; tail -30 "$B/$1.log" >&2; exit 1; }
# no_weak_imports: stops here when a library uses a function that only a newer macOS than $MACOS has; it would crash there.
# QEMU itself does use some, and checks for them first.
mesonbuild() {   # name, then extra meson options
  local n="$1"; shift
  say "Building $n…"
  (cd "$B/$n" && export LDFLAGS="-Wl,-no_weak_imports" && meson setup _b --prefix="$P" --libdir=lib --buildtype=release --default-library=shared "$@" \
     && meson compile -C _b -j "$J" && meson install -C _b) >"$B/$n.log" 2>&1 || failed "$n"
}
rm -rf "$P"
unpack pkgconf pkgconf-3.0.11.tar.xz; mesonbuild pkgconf; ln -sf pkgconf "$P/bin/pkg-config"
unpack glib glib-2.90.2.tar.xz
# pipe2 is new in macOS 27. Built with Xcode 27, glib would use it without checking, and QEMU crashed as it started on every
# older macOS (2026-12-29). Not looked for, glib uses pipe, as it always did here.
sed -i '' "/^ *'pipe2',\$/d" "$B/glib/meson.build"
mesonbuild glib -Dtests=false -Dintrospection=disabled -Dnls=disabled -Dman-pages=disabled -Ddocumentation=false \
  -Dsysprof=disabled -Dlibmount=disabled -Dselinux=disabled -Dxattr=false
unpack pixman pixman-0.46.4.tar.xz; mesonbuild pixman -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled
unpack libslirp libslirp-v4.9.8.tar.gz; mesonbuild libslirp
unpack qemu qemu-11.1.4.tar.xz
# Our two changes (see the top).
for change in keyboard-queue.patch coreaudio-input.patch; do
  (cd "$B/qemu" && patch -p1 --silent < "$HERE/$change") || { say "$change doesn't fit this QEMU."; exit 1; }
done
say "Building QEMU $VERSION…"
# Only what a Windows on Arm virtual machine uses: Apple's hypervisor, the network, the screen socket, sound.
(cd "$B/qemu" && ./configure --prefix="$P" --python="$B/tools/bin/python3" --target-list=aarch64-softmmu \
   --without-default-features --disable-werror --disable-docs \
   --enable-hvf --enable-slirp --enable-vnc --enable-pixman --enable-coreaudio --enable-fdt=internal \
   && make -j "$J" && make install) >"$B/qemu.log" 2>&1 || failed qemu

# What ships: bin/, lib/ (found next to the program, wherever the app is), share/, drivers/, licenses/.
NEW="$VENDOR/out.new"; rm -rf "$NEW" "$OUT"
mkdir -p "$NEW/bin" "$NEW/lib" "$NEW/share/keymaps" "$NEW/drivers" "$NEW/licenses"
cp "$P/bin/qemu-system-aarch64" "$NEW/bin/"
ours() { otool -L "$1" | awk 'NR>1 {print $1}' | grep "^$P/" || true; }
todo=("$NEW/bin/qemu-system-aarch64")
while [ ${#todo[@]} -gt 0 ]; do
  file="${todo[0]}"; todo=("${todo[@]:1}")
  for dep in $(ours "$file"); do
    base="${dep##*/}"
    [ "$file" = "$NEW/lib/$base" ] && continue
    if [ ! -f "$NEW/lib/$base" ]; then cp -L "$dep" "$NEW/lib/$base"; chmod u+w "$NEW/lib/$base"; todo+=("$NEW/lib/$base"); fi
    case "$file" in */bin/*) to="@loader_path/../lib/$base" ;; *) to="@loader_path/$base" ;; esac
    install_name_tool -change "$dep" "$to" "$file" 2>/dev/null
  done
  case "$file" in */lib/*) install_name_tool -id "@loader_path/${file##*/}" "$file" 2>/dev/null ;; esac
  strip -S -x "$file" 2>/dev/null
  codesign --force --sign - --timestamp=none "$file" 2>/dev/null   # build.sh signs it again with Sparehost's certificate
done
# The firmware files are 64 MB each, nearly all zeroes; QEMU wants the full size. They ship cut short and Sparehost
# stretches them back as it starts a machine (WindowsEngine.swift).
"$B/tools/bin/python3" - "$P/share/qemu" "$NEW/share" <<'PY'
import sys, os
for source, name in [("edk2-aarch64-code.fd", "firmware-code.bin"), ("edk2-arm-vars.fd", "firmware-vars.bin")]:
    data = open(os.path.join(sys.argv[1], source), "rb").read()
    assert len(data) == 64 << 20, source
    cut = (len(data.rstrip(b"\0")) + 4095) // 4096 * 4096
    open(os.path.join(sys.argv[2], name), "wb").write(data[:cut])
PY
cp "$P/share/qemu/keymaps/en-us" "$NEW/share/keymaps/"

# The three Windows drivers it needs (network, screen, and the line to Sparehost Companion), signed by their makers, from the virtio-win disc.
MNT="$B/virtio-win"; mkdir -p "$MNT"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$MNT" "$SRC/virtio-win-0.1.302.iso"
for d in NetKVM viogpudo vioserial; do
  mkdir -p "$NEW/drivers/$d"
  find "$MNT/$d/w11/ARM64" -type f ! -name '*.pdb' ! -name '*.md' -exec cp {} "$NEW/drivers/$d/" \;
done
cp "$MNT/virtio-win_license.txt" "$NEW/licenses/virtio-win.txt"
hdiutil detach -quiet "$MNT"
chmod -R u+w "$NEW"

cp "$B/qemu/COPYING" "$NEW/licenses/QEMU (GPL 2).txt"
cp "$B/qemu/LICENSE" "$NEW/licenses/QEMU parts.txt"
cp "$B/qemu/pc-bios/edk2-licenses.txt" "$NEW/licenses/edk2 firmware.txt"
cp "$B/glib/LICENSES/LGPL-2.1-or-later.txt" "$NEW/licenses/glib (LGPL 2.1).txt"
cp "$B/pixman/COPYING" "$NEW/licenses/pixman.txt"
cp "$B/libslirp/COPYRIGHT" "$NEW/licenses/libslirp.txt"
cp "$B/glib/subprojects/pcre2-10.46/LICENCE.md" "$NEW/licenses/pcre2.txt"
cp "$B/glib/subprojects/proxy-libintl-0.5/COPYING" "$NEW/licenses/proxy-libintl (LGPL 2).txt"

# Checks: it runs, nothing in it points outside the app, and it is built for the oldest macOS Sparehost supports.
"$NEW/bin/qemu-system-aarch64" --version >&2
for file in "$NEW"/bin/* "$NEW"/lib/*; do
  if otool -L "$file" | awk 'NR>1 {print $1}' | grep -qvE '^(/System/|/usr/lib/|@loader_path/)'; then say "${file##*/} uses a library from outside the app:"; otool -L "$file" >&2; exit 1; fi
  vtool -show-build "$file" | grep -q "minos $MACOS\$" || { say "${file##*/} isn't built for macOS $MACOS."; exit 1; }
  if LC_ALL=C grep -aqF "$HOME" "$file"; then say "${file##*/} holds this Mac's home folder path."; exit 1; fi
done

# The source, as the GPL asks: every file it was built from, with this script.
S="$B/source/Sparehost-qemu-$VERSION-$REVISION-source"; rm -rf "$B/source"; mkdir -p "$S/glib-subprojects"
for n in qemu-11.1.4.tar.xz glib-2.90.2.tar.xz pixman-0.46.4.tar.xz libslirp-v4.9.8.tar.gz; do cp "$SRC/$n" "$S/"; done
cp "$B"/glib/subprojects/packagecache/* "$S/glib-subprojects/"
cp "$HERE/build-qemu.sh" "$HERE/keyboard-queue.patch" "$HERE/coreaudio-input.patch" "$S/"
cat > "$S/README.txt" <<TXT
The source of the QEMU inside Sparehost (Contents/Helpers/qemu), exactly as it was built, with the libraries it uses.
build-qemu.sh, here, is the script that built it. QEMU is under the GNU GPL, version 2. Two things in it were
changed, with the patches here: keyboard-queue.patch, on 2026-12-17, makes the virtual keyboard's queue longer;
coreaudio-input.patch, on 2026-12-29, lets a virtual machine hear the Mac's microphone.
TXT
# No owner in it: tar writes the user name of the Mac it runs on, and this file is public.
tar --uid 0 --gid 0 --uname "" --gname "" -cf "$VENDOR/source.tar" -C "$B/source" "${S##*/}"
touch "$NEW/complete"
mv "$NEW" "$OUT"
[ -n "${QEMU_BUILD_DIR:-}" ] || rm -rf "$B"   # 2 GB nobody needs again
say "QEMU is ready: $(du -sh "$OUT" | cut -f1 | tr -d ' '), its source $(du -sh "$VENDOR/source.tar" | cut -f1 | tr -d ' ')."
echo "$OUT"
