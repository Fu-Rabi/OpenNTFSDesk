#!/usr/bin/env python3
"""Prepare a synthetic transfer on the host, time a copy, or verify it after eject."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import sys
import time

MIB = 1 << 20


def details(spec):
    if spec.get("version") != 1:
        raise ValueError("Unknown fixture version.")
    for key in ("bulk_files", "size_mib", "small_files"):
        if type(spec[key]) is not int or spec[key] < 1:
            raise ValueError(f"Expected a positive integer for {key}.")
    # Use only generated relative names, including when reading a supplied manifest.
    for i in range(spec["bulk_files"]):
        yield f"bulk-{i:04d}.bin", spec["size_mib"] * MIB
    for i in range(spec["small_files"]):
        yield f"small/sample-{i:06d}.bin", 4096


def prepare(args):
    spec = dict(version=1, bulk_files=args.bulk_files, size_mib=args.size_mib, small_files=args.small_files)
    if min(args.bulk_files, args.size_mib, args.small_files) < 1:
        raise ValueError("Fixture sizes and counts must be positive.")
    args.folder.mkdir(mode=0o700)
    files = args.folder / "files"
    (files / "small").mkdir(parents=True)
    hashes = {}
    for name, size in details(spec):
        digest = hashlib.sha256()
        with (files / name).open("xb") as out:
            for offset in range(0, size, MIB):
                seed = f"OpenNTFSDesk-fixture-v1/{name}/{offset}".encode("ascii")
                chunk = hashlib.shake_256(seed).digest(min(MIB, size - offset))
                out.write(chunk)
                digest.update(chunk)
        hashes[name] = digest.hexdigest()
    # A complete manifest is written only after all files have been closed.
    spec["sha256"] = hashes
    with (args.folder / "manifest.json").open("x", encoding="utf-8") as out:
        json.dump(spec, out, indent=2, sort_keys=True)
        out.write("\n")
    return {"prepared_files": len(hashes)}


def read_manifest(path):
    raw = path.read_bytes()
    spec = json.loads(raw)
    if not isinstance(spec, dict) or not isinstance(spec.get("sha256"), dict):
        raise ValueError("Expected a fixture manifest containing a hash table.")
    hashes = spec["sha256"]
    if (type(spec.get("bulk_files")) is not int or type(spec.get("small_files")) is not int
            or len(hashes) != spec["bulk_files"] + spec["small_files"]):
        raise ValueError("Fixture file counts differ from the manifest.")
    entries = list(details(spec))
    if set(hashes) != {name for name, _ in entries} or any(
            not isinstance(h, str) or not re.fullmatch("[0-9a-f]{64}", h) for h in hashes.values()):
        raise ValueError("Manifest does not match the fixture layout.")
    return entries, hashes, hashlib.sha256(raw).hexdigest()


def copy(args):
    entries, _, manifest_hash = read_manifest(args.fixture / "manifest.json")
    source = (args.fixture / "files").resolve(strict=True)
    # The caller selects a new directory on an already-mounted test volume.
    # A failed copy leaves its partial directory intact for diagnosis.
    args.destination.mkdir(mode=0o700)
    (args.destination / "small").mkdir()
    stats = {group: {"bytes": 0, "files": 0, "seconds": 0.0, "destination_close_seconds": 0.0}
             for group in ("bulk", "small")}
    latencies = {"bulk": [], "small": []}
    for name, size in entries:
        group = "small" if name.startswith("small/") else "bulk"
        row = stats[group]
        if (source / name).stat().st_size != size:
            raise ValueError(f"Source length differs for {name}.")
        started = time.perf_counter()
        with (source / name).open("rb") as src:
            with (args.destination / name).open("xb") as dst:
                shutil.copyfileobj(src, dst, MIB)
                before_close = time.perf_counter()
            closed = time.perf_counter()
        elapsed = closed - started
        latencies[group].append(elapsed)
        row["seconds"] += elapsed
        row["destination_close_seconds"] += closed - before_close
        row["bytes"] += size
        row["files"] += 1
    for group, samples in latencies.items():
        samples.sort()
        stats[group]["file_median_seconds"] = statistics.median(samples)
        stats[group]["file_p95_seconds"] = samples[(95 * len(samples) + 99) // 100 - 1]
    return {"manifest_sha256": manifest_hash, "copy_through_file_close": stats}


def verify(args):
    entries, hashes, manifest_hash = read_manifest(args.manifest)
    started = time.perf_counter()
    for name, size in entries:
        digest = hashlib.sha256()
        with (args.destination / name).open("rb") as stream:
            if os.fstat(stream.fileno()).st_size != size:
                raise ValueError(f"Length differs for {name}.")
            for chunk in iter(lambda: stream.read(MIB), b""):
                digest.update(chunk)
        if digest.hexdigest() != hashes[name]:
            raise ValueError(f"SHA-256 differs for {name}.")
    return {"manifest_sha256": manifest_hash, "verified_files": len(entries),
            "verified_bytes": sum(size for _, size in entries), "read_and_hash_seconds": time.perf_counter() - started}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("prepare", help="Generate host reference data in a new folder.")
    create.add_argument("folder", type=Path)
    create.add_argument("--bulk-files", type=int, default=1)
    create.add_argument("--size-mib", type=int, default=128, help="MiB per bulk file")
    create.add_argument("--small-files", type=int, default=1000)
    transfer = commands.add_parser("copy", help="Time file copies into a new folder on a mounted volume.")
    transfer.add_argument("fixture", type=Path)
    transfer.add_argument("destination", type=Path)
    check = commands.add_parser("verify", help="Read and verify each file against an independent manifest.")
    check.add_argument("manifest", type=Path)
    check.add_argument("destination", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        result = {"prepare": prepare, "copy": copy, "verify": verify}[args.command](args)
    except OSError as exc:
        # Path strings may identify a user or volume. Share only the error class and errno.
        sys.exit(f"{args.command} failed: {type(exc).__name__} (errno {exc.errno})")
    except (KeyError, TypeError, ValueError) as exc:
        sys.exit(f"{args.command} failed: {exc}")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
