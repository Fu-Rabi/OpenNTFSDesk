#!/bin/sh
set -eu
cd "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
./build.sh
# mktemp makes a private fixture directory; engine smoke uses O_EXCL for its image.
fixtures=$(mktemp -d "$PWD/build/verify.XXXXXX")
build/desk-engine-smoke "$fixtures/clean.ntfs" "$PWD/build/ntfsprogs/mkntfs" > "$fixtures/smoke.log" 2>&1
build/ntfsprogs/ntfscat "$fixtures/clean.ntfs" /Verified.txt > "$fixtures/independent-read.txt"
printf 'Original Desk NTFS engine\n' > "$fixtures/expected.txt"
cmp "$fixtures/expected.txt" "$fixtures/independent-read.txt"
build/ntfsprogs/ntfsfix -n "$fixtures/clean.ntfs" > "$fixtures/ntfsfix-readonly.log" 2>&1
cp "$fixtures/clean.ntfs" "$fixtures/dirty.ntfs"
cp "$fixtures/clean.ntfs" "$fixtures/hibernated.ntfs"
build/desk-engine-negative dirty "$fixtures/dirty.ntfs" > "$fixtures/negative.log"
build/desk-engine-negative hibernate "$fixtures/hibernated.ntfs" >> "$fixtures/negative.log"
cp "$fixtures/clean.ntfs" "$fixtures/readonly.ntfs"
build/desk-engine-negative readonly "$fixtures/readonly.ntfs" >> "$fixtures/negative.log"
build/desk-engine-negative locking "$fixtures/clean.ntfs" >> "$fixtures/negative.log"
cat "$fixtures/smoke.log" "$fixtures/negative.log"
printf 'Independent ntfscat bytes and read-only ntfsfix checks passed. Evidence: %s\n' "$fixtures"
