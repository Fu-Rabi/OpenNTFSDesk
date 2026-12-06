#!/bin/sh
set -eu
cd "$(dirname "$0")"
version=2026.11.30
archive=vendor/ntfs-3g_ntfsprogs-$version-desk1.tgz
expected=2f18e2b5e6ad400fd59bf35e1a28437d8ac84423650a6b2e184b1ecca6714557
actual=$(shasum -a 256 "$archive")
[ "${actual%% *}" = "$expected" ] || { echo 'Bundled source digest mismatch' >&2; exit 1; }
source="vendor/ntfs-3g-$version"
[ -d "$source" ] || tar xzf "$archive" -C vendor
upstream=build/ntfs-3g-$version
mkdir -p "$upstream" build/ntfsprogs
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-13.3}
if [ ! -f "$upstream/Makefile" ]; then
    (cd "$upstream" && CFLAGS="-O2 -g0" "../../$source/configure" --disable-ntfs-3g --disable-shared --enable-static --disable-plugins --disable-ldconfig --without-uuid > configure.log 2>&1)
fi
make -C "$upstream/libntfs-3g" -j4 > build/compile.log 2>&1
make -C "$upstream/ntfsprogs" -j4 mkntfs ntfsfix ntfscat > build/utilities.log 2>&1
cp "$upstream/libntfs-3g/.libs/libntfs-3g.a" build/libntfs-3g.a
for tool in mkntfs ntfsfix ntfscat; do
    cp "$upstream/ntfsprogs/$tool" build/ntfsprogs/
done
if [ "$#" -eq 2 ] && [ "$1" = "--benchmark-trace-object" ]; then
    clang -O2 -Wall -Wextra -DBENCHMARK_TRACE -I"$upstream" -I"$source/include" -c DeskEngine.c -o "$2"
    exit 0
fi
clang -O2 -Wall -Wextra -I"$upstream" -I"$source/include" -c DeskEngine.c -o build/DeskEngine.o
ar rcs build/libdesk.a build/DeskEngine.o
clang -O2 -Wall -Wextra -I. smoke.c build/libdesk.a build/libntfs-3g.a -framework CoreFoundation -o build/desk-engine-smoke
clang -O2 -Wall -Wextra -I. -I"$upstream" -I"$source/include" negative.c build/libdesk.a build/libntfs-3g.a -framework CoreFoundation -o build/desk-engine-negative
printf '%s\n' 'Built the NTFS engine and image verification tools.'
