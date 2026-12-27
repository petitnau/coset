#!/bin/bash
# Coset's separate pdfTeX-based helper. GPL-2.0-or-later.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
case "$(uname -s)" in
    Darwin) export MACOSX_DEPLOYMENT_TARGET=14.0; arch="-arch x86_64 -arch arm64"; compiler=clang ;;
    Linux)  arch=""; compiler=cc ;;
    *) echo "Unsupported worker platform" >&2; exit 1 ;;
esac
cd "$(dirname "$0")"
native="$PWD"
mkdir -p "${COSET_TEX_BUILD:-../.build/native}"
cd "${COSET_TEX_BUILD:-../.build/native}"
base="$PWD"
# The checkpoint worker has to read the format produced by the system
# pdfTeX. Ubuntu 24.04 and the Mac development kit use different formats.
year=2025
if [[ -f "$native/BUILD-SOURCE" ]]; then
    # A standalone source package rebuilds its exact worker offline.
    grep -Fxq -f "$native/BUILD-SOURCE" "$native/sources.txt" || exit 1
    read -r _ archive < "$native/BUILD-SOURCE"
    year="${archive:8:4}"
elif [[ "$(uname -s)" = Linux ]] && /usr/bin/pdftex --version 2>/dev/null | grep -q 'TeX Live 2023'; then
    year=2023
fi
year="${COSET_TEX_YEAR:-$year}"
name=
while read -r sha archive; do
    if [[ "$archive" = texlive-"$year"????-source.tar.xz ]]; then
        name="${archive%.tar.xz}"
        digest="$sha"
        break
    fi
done < "$native/sources.txt"
if [[ -z "$name" ]]; then echo "Unsupported worker source year" >&2; exit 1; fi
url="https://ftp.math.utah.edu/pub/tex/historic/systems/texlive/$year/$name.tar.xz"
if [[ ! -f "$name.tar.xz" ]]; then
    if [[ -f "$native/$name.tar.xz" ]]; then
        cp "$native/$name.tar.xz" .
    else
        curl --fail --location --retry 2 "$url" -o "$name.tar.xz.part"
        mv "$name.tar.xz.part" "$name.tar.xz"
    fi
fi
printf '%s  %s\n' "$digest" "$name.tar.xz" | shasum -a 512 -c -
if [[ ! -f "$name/configure" ]]; then tar -xf "$name.tar.xz"; fi
src="$base/$name"
build=universal-portable
if [[ "$year" != 2025 ]]; then build=portable-$year; fi
mkdir -p "$build"
cd "$build"
# Keep the checkout and extraction directory out of assertion strings.
# Give libtool a conservative command size even in a restricted build.
export lt_cv_sys_max_cmd_len=65536
flags="$arch -O3 -ffile-prefix-map=$base=. -ffile-prefix-map=$native=Native"
export CFLAGS="$flags -fno-common"
export CXXFLAGS="$flags"
if [[ ! -f texk/web2c/pdftex0.c || ! -f texk/web2c/pdftex ]]; then
    "$src/configure" --disable-all-pkgs --disable-shared --enable-static --enable-web2c \
        --disable-luatex --disable-luahbtex --disable-luajittex --disable-luajithbtex \
        --disable-xetex --disable-tex --disable-etex --disable-ptex --disable-uptex --disable-euptex \
        --disable-hitex --disable-aleph --disable-mp --disable-upmp --disable-pmp --disable-texprof \
        --disable-mf --disable-mflua --disable-mfluajit --disable-web-progs --enable-synctex \
        --disable-tie --disable-otangle --enable-pdftex --without-x --without-system-xpdf \
        --without-system-libpng --without-system-zlib --without-system-kpathsea --without-system-libpaper \
        --disable-missing --enable-silent-rules --prefix="$PWD/install"
    # Skip configuration of TeX Live components that are disabled above.
    for f in Makefile {libs,utils,texk}/Makefile; do
        sed 's/^CONF_SUBDIRS = .*/CONF_SUBDIRS = $(MAKE_SUBDIRS)/' "$f" > "$f.tmp"
        mv "$f.tmp" "$f"
    done
    make -j6
fi
python3 -B "$native/patch.py" "$src" "$PWD"
"$compiler" $CFLAGS -Wall -Wextra -c "$native/checkpoint.c" -o checkpoint.o
# LIBS is a link argument, not a dependency in the generated makefile.
touch texk/web2c/pdftexdir/pdftexextra.c
make -j6 -C texk/web2c pdftex LIBS="$PWD/checkpoint.o"
cp texk/web2c/pdftex "$base/coset-tex.new"
cd "$base"
strip -S coset-tex.new
if [[ "$(uname -s)" = Darwin ]]; then lipo coset-tex.new -verify_arch arm64 x86_64; fi
if grep -aFq -e "$HOME/" -e "$base/" -e "$native/" coset-tex.new; then
    echo 'Private path in native helper' >&2
    exit 1
fi
if [[ "$(uname -s)" = Darwin ]]; then codesign --force --sign - coset-tex.new; fi
mv coset-tex.new coset-tex
mkdir -p Notices
cp "$src/texk/web2c/pdftexdir/COPYINGv2" Notices/GPL-2.txt
cp "$src/texk/web2c/pdftexdir/README" Notices/pdfTeX.txt
cp "$src/texk/kpathsea/COPYING.LESSERv2" Notices/LGPL-2.1.txt
cp "$src/libs/libpng/libpng-src/LICENSE" Notices/libpng.txt
cp "$src/libs/zlib/zlib-src/LICENSE" Notices/zlib.txt
cp "$src/libs/xpdf/xpdf-src/README" Notices/Xpdf.txt
cp "$native/NOTICE.txt" Notices/Coset.txt
printf '%s  %s.tar.xz\n' "$digest" "$name" > Notices/Source.txt
./coset-tex --version
echo "$base/coset-tex"
