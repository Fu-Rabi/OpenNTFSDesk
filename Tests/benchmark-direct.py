#!/usr/bin/env python3
"""Paired NTFS controls on private disk images. Run with python3 Tests/benchmark-direct.py."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import shutil
import statistics
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from benchmark import MIB, ROOT, TOOLS, digest


def command(args, folder, log, **opts):
    return subprocess.run(args, cwd=folder, stderr=log, timeout=180, check=True, **opts)


def format_image(folder, mib, log):
    image = folder / "volume.img"
    with image.open("xb") as output:
        output.truncate(mib * MIB)
    command([TOOLS / "mkntfs", "-F", "-Q", "-L", "DeskDirect", image], folder, log, stdout=log)


def probe(helper, mode, folder, log):
    return json.loads(command([helper, mode], folder, log, stdout=subprocess.PIPE).stdout)


def checksum(file):
    with file.open("rb") as source:
        return digest(source)


def independent(folder, log, dirty=False):
    image = folder / "volume.img"
    # ntfscat -f still opens read-only. Permit reading our intentionally dirty fixture only.
    flags = ["-f"] if dirty else []
    with tempfile.TemporaryFile(dir=folder) as sink:
        command([TOOLS / "ntfscat", *flags, image, "/bulk.bin"], folder, log, stdout=sink)
        sink.seek(0)
        return digest(sink)


def fixtures(folder, args, iteration):
    # Match Tests/benchmark.py's mounted workload byte-for-byte, including repeated offsets.
    seed = f"DeskBenchmark-v1-{iteration}".encode()
    with (folder / "original.bin").open("xb") as output:
        for i in range(args.size_mib):
            output.write(hashlib.shake_256(seed + i.to_bytes(4, "little")).digest(MIB))
    (folder / "small").mkdir()
    for i in range(args.small_files):
        name = f"sample-{i:04d}"
        (folder / "small" / name).write_bytes(hashlib.shake_256(seed + name.encode()).digest(4096))
    rng = random.Random(iteration)
    offsets = [4096 * rng.randrange(args.size_mib * MIB // 4096) for _ in range(args.random_ops)]
    (folder / "offsets.json").write_text(json.dumps(offsets))
    patched = folder / "patched.bin"
    shutil.copyfile(folder / "original.bin", patched)
    with patched.open("r+b") as output:
        for offset in offsets:
            output.seek(offset)
            output.write(hashlib.shake_256(seed + str(offset).encode()).digest(4096))
    return checksum(patched)


def one_round(folder, args, iteration, helper, log):
    expected = fixtures(folder, args, iteration)
    format_image(folder, max(128, 3 * args.size_mib + (args.small_files + 63) // 64), log)
    seed = probe(helper, "seed", folder, log)
    image = folder / "volume.img"
    base = folder / "seed.img"
    image.rename(base)
    records = {"iteration": iteration, "sha256": expected, "seed": seed}
    for mode in (("offset", "staged") if iteration % 2 else ("staged", "offset")):
        # Both variants start from identical disk bytes and see the same patched content.
        shutil.copyfile(base, image)
        result = probe(helper, mode, folder, log)
        inspect = probe(helper, "inspect", folder, log)
        if checksum(folder / "export.bin") != expected or independent(folder, log) != expected:
            raise RuntimeError(f"{mode} bytes differ after close/reopen")
        command([TOOLS / "ntfsfix", "-n", image], folder, log, stdout=log)
        records[mode] = {"mutation": result, "reopened": inspect, "verified": True}
        image.unlink()
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--size-mib", type=int, default=128)
    parser.add_argument("--small-files", type=int, default=64)
    parser.add_argument("--random-ops", type=int, default=128)
    args = parser.parse_args()
    if min(vars(args).values()) < 1:
        parser.error("Workload parameters must be positive.")
    os.umask(0o077)
    target = ROOT / "build/benchmarks"
    target.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix="direct-", dir=target))
    print("Results:", folder, flush=True)
    helper = folder / "worker"
    results = {"schema": 1, "configuration": vars(args), "macos": platform.mac_ver()[0],
               "arch": platform.machine(), "rounds": [], "status": "failed"}
    try:
        with (folder / "private.log").open("wb") as log:
            command([ROOT / "Engine/build.sh"], ROOT, log, stdout=log)
            sources = ["Tests/benchmark-direct.swift", "Sources/NTFSSession.swift", "Sources/VolumeService.swift",
                       "Sources/DiskClaim.swift", "Sources/DeviceAccess.swift", "Finder/FinderShare.swift"]
            inputs = [*sources, "Engine/DeskEngine.c", "Engine/DeskEngine.h",
                      "Engine/build/libdesk.a", "Engine/build/libntfs-3g.a", "Tests/benchmark-direct.py"]
            results["build_inputs_sha256"] = {name: checksum(ROOT / name) for name in inputs}
            results["swift_version"] = subprocess.check_output(["swiftc", "--version"], text=True).splitlines()[0]
            cache = ROOT / "build/swiftcache"
            cache.mkdir(exist_ok=True)
            command(["swiftc", "-O", "-module-cache-path", cache, "-import-objc-header", "Engine/DeskEngine.h",
                     *sources, "Engine/build/libdesk.a", "Engine/build/libntfs-3g.a",
                     "-framework", "DiskArbitration", "-framework", "CoreFoundation", "-framework", "IOKit",
                     "-o", helper], ROOT, log, stdout=log)
            for i in range(1, args.rounds + 1):
                fixture = folder / f"round-{i}"
                fixture.mkdir()
                record = one_round(fixture, args, i, helper, log)
                results["rounds"].append(record)
                shutil.rmtree(fixture)
                print(f"Verified {i}/{args.rounds}", flush=True)
            recovery = folder / "recovery"
            recovery.mkdir()
            format_image(recovery, 32, log)
            (recovery / "original.bin").write_bytes(b"Preserve original\n")
            with (recovery / "too-large.bin").open("xb") as oversized:
                oversized.truncate(48 * MIB)
            results["recovery"] = probe(helper, "enospc", recovery, log)
            dirty_image = checksum(recovery / "volume.img")
            if independent(recovery, log, dirty=True) != checksum(recovery / "original.bin"):
                raise RuntimeError("Independent readback of original data failed after ENOSPC.")
            if checksum(recovery / "volume.img") != dirty_image:
                raise RuntimeError("Forensic readback modified the dirty fixture.")
            results["recovery"]["independent_old_bytes"] = True
            results["recovery"]["forensic_read_preserved_image"] = True
            shutil.rmtree(recovery)
            helper.unlink()
        results["status"] = "passed"
    finally:
        (folder / "summary.json").write_text(json.dumps(results, indent=2) + "\n")
    for mode in ("staged", "offset"):
        measured = [r[mode]["mutation"]["timing_ms"] for r in results["rounds"]]
        print(mode, "median edit ms", statistics.median(m["edit"] for m in measured),
              "median edit + close ms", statistics.median(m["edit"] + m["close"] for m in measured))


if __name__ == "__main__":
    main()
