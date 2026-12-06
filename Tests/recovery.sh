#!/bin/bash
# Run an independently linked test binary; the shipping engine has no fault hooks.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
bash Engine/build.sh
fixture=$(mktemp -d "$root/Engine/build/recovery.XXXXXX")
cleanup() {
    if [[ $? == 0 ]]; then
        cd "$root"
        rm -rf -- "$fixture"
    else
        printf 'Failed fixture retained at %s\n' "$fixture" >&2
    fi
}
trap cleanup EXIT
cd "$fixture"
cat > Recovery.h <<HEADER
#include "$root/Engine/DeskEngine.h"
void arm_desk_fault(const char *mode);
HEADER
# Compile the same engine with four calls redirected for the forwarding shim.
upstream=("$root"/Engine/build/ntfs-3g-*/config.h)
upstream_dir=$(dirname "${upstream[0]}")
clang -O2 -Wall -Wextra -I"$upstream_dir" -I"$root/Engine/vendor/$(basename "$upstream_dir")/include" \
    -Ddesk_write=real_desk_write -Dntfs_device_sync=test_device_sync -Ddesk_rename=real_desk_rename \
    -Ddesk_unlink=real_desk_unlink -c "$root/Engine/DeskEngine.c" -o engine.o
clang -O2 -Wall -Wextra -c "$root/Tests/recovery-faults.c" -o faults.o
swiftc -O -module-cache-path "$fixture/cache" -import-objc-header Recovery.h "$root/Tests/recovery.swift" \
    "$root/Sources/NTFSSession.swift" "$root/Sources/VolumeService.swift" "$root/Sources/DiskClaim.swift" "$root/Sources/DeviceAccess.swift" \
    "$root/Finder/FinderShare.swift" engine.o faults.o "$root/Engine/build/libntfs-3g.a" \
    -framework DiskArbitration -framework IOKit -o check
mkfile -n 64m fixture.ntfs
"$root/Engine/build/ntfsprogs/mkntfs" -F -Q fixture.ntfs > format.log 2>&1
./check
"$root/Engine/build/ntfsprogs/ntfsfix" -n fixture.ntfs > verify.log
for fault in first-sync last-sync; do
    "$root/Engine/build/ntfsprogs/ntfscat" -f "$fault.ntfs" /flush-witness > recovered
    cmp payload recovered
done
