#!/usr/bin/env python3
"""Measure mounted filesystem operations on a private synthetic disk image."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import json
import math
import multiprocessing
import os
from pathlib import Path
import platform
import plistlib
import random
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "Engine/build/ntfsprogs"
MIB = 1 << 20


def command(args):
    return subprocess.run(args, capture_output=True, check=True).stdout


def plist(data):
    # Some hdiutil versions append a deprecation advisory after the XML.
    end = data.index(b"</plist>") + len(b"</plist>")
    return plistlib.loads(data[:end])


def attachment(image):
    for row in plist(command(["hdiutil", "info", "-plist"]))["images"]:
        if Path(row["image-path"]).resolve() == image.resolve():
            return row["system-entities"][0]["dev-entry"]
    return None


def detach_image(folder, image, device, iteration):
    for attempt in range(3):
        if attachment(image) != device:
            raise RuntimeError("Attachment changed before detach.")
        try:
            command(["hdiutil", "detach", device])
            return
        except subprocess.CalledProcessError as error:
            if error.returncode != 16 or attempt == 2:
                raise
            emit(folder, event="detach_busy", iteration=iteration, attempt=attempt + 1)
            time.sleep(0.25 * (attempt + 1))


def emit(folder, **fields):
    with (folder / "events.jsonl").open("a") as stream:
        print(json.dumps({"monotonic_ns": time.monotonic_ns(), **fields}, sort_keys=True), file=stream, flush=True)


@contextmanager
def measure(folder, iteration, phase, size=None, operations=None):
    emit(folder, event="start", iteration=iteration, phase=phase)
    start = time.perf_counter_ns()
    yield
    elapsed = (time.perf_counter_ns() - start) / 1e9
    row = dict(event="ok", iteration=iteration, phase=phase, seconds=elapsed)
    if size is not None:
        row["bytes"] = size
    if operations is not None:
        row["operations"] = operations
    emit(folder, **row)


def digest(stream):
    value = hashlib.sha256()
    for data in iter(lambda: stream.read(MIB), b""):
        value.update(data)
    return value.hexdigest()


def copy_file(source, destination):
    # Identical user-space copy loop on both mounted filesystems.
    with source.open("rb") as src, destination.open("wb") as dst:
        shutil.copyfileobj(src, dst, MIB)


@contextmanager
def traced_client_file(folder, iteration, name, path, mode, enabled, buffering=0):
    if not enabled:
        with path.open(mode, buffering=buffering) as stream:
            yield stream
        return
    started = time.monotonic_ns()
    stream = path.open(mode, buffering=buffering)
    opened = time.monotonic_ns()
    try:
        yield stream
    finally:
        closing = time.monotonic_ns()
        stream.close()
        closed = time.monotonic_ns()
        emit(folder, event="client_trace", iteration=iteration, workload=name,
             start_ns=started, open_ns=opened - started, io_ns=closing - opened,
             close_ns=closed - closing, end_ns=closed)


@contextmanager
def mount(folder, iteration, backend, image, phase, external_helper=None, external_filesystem_type=None):
    helper = None
    device = None
    try:
        with measure(folder, iteration, phase):
            if backend == "open":
                with open_log(folder) as log:
                    helper = subprocess.Popen([folder / "mount-helper", image], stdin=subprocess.PIPE,
                                              stdout=subprocess.PIPE, stderr=log)
                ready = helper.stdout.readline()
                if not ready:
                    raise RuntimeError("Open NTFS Desk mount helper failed. See private.log.")
                point = Path(json.loads(ready)["mount"])
                if point.resolve().parent != (folder / "tmp").resolve() or not point.is_mount():
                    raise RuntimeError("Unexpected test mountpoint.")
            elif backend == "apfs":
                point = folder / "mnt"
                point.mkdir(exist_ok=True)
                reply = command(["hdiutil", "attach", "-nobrowse", "-plist", "-mountpoint", point, image])
                entities = plist(reply)["system-entities"]
                device = attachment(image)
                info = plist(command(["diskutil", "info", "-plist", point]))
                if (not device or info.get("FilesystemType") != "apfs" or not info.get("WritableVolume")
                        or not any(e.get("dev-entry") == "/dev/" + info["DeviceIdentifier"]
                                   and Path(e.get("mount-point", "/")).resolve() == point for e in entities)):
                    raise RuntimeError("A writable APFS mount of the test image was not confirmed.")
            else:
                point = folder / "mnt"
                point.mkdir(exist_ok=True)
                data = command(["hdiutil", "attach", "-nomount", "-plist", "-imagekey",
                                "diskimage-class=CRawDiskImage", image])
                device = plist(data)["system-entities"][0]["dev-entry"]
                if attachment(image) != device:
                    raise RuntimeError("Test image device identity mismatch.")
                command([external_helper, device, point])
                info = plist(command(["diskutil", "info", "-plist", point]))
                if (info.get("FilesystemType", "").lower() != external_filesystem_type
                        or attachment(image) != device
                        or not info.get("WritableVolume")
                        or "/dev/" + info.get("DeviceIdentifier", "") != device
                        or Path(info.get("MountPoint", "/")).resolve() != point.resolve()):
                    raise RuntimeError("A writable external mount of the test image was not confirmed.")
        yield point, helper.pid if helper is not None else None
    finally:
        if helper is not None:
            with measure(folder, iteration, "unmount_open"):
                try:
                    helper.stdin.close()
                except BrokenPipeError:
                    pass
                report = helper.stdout.read()
                if helper.wait() == 0:
                    emit(folder, event="resources", iteration=iteration, session=phase, **json.loads(report))
                elif sys.exc_info()[0] is None:
                    raise RuntimeError("Open NTFS Desk failed to close. See private.log.")
        if device is not None:
            with measure(folder, iteration, "unmount_" + backend):
                detach_image(folder, image, device, iteration)


def open_log(folder):
    return (folder / "private.log").open("ab", buffering=0)


def random_batch(file, offsets, patches, workers, write):
    def operation(offset):
        if write:
            if os.pwrite(file.fileno(), patches[offset], offset) != 4096:
                raise ValueError("Short random write.")
        elif os.pread(file.fileno(), 4096, offset) != patches[offset]:
            raise ValueError("Random block differs after remount.")

    if workers == 1:
        for offset in offsets:
            operation(offset)
    else:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for _ in pool.map(operation, offsets):
                pass


def repeated_overwrites(folder, iteration, payload, bulk, size, count, helper_pid):
    # Keep the same bridge alive. Change one block in the source before each
    # full overwrite so a stale read cannot pass the checksum.
    for sample in range(1, count + 1):
        marker = hashlib.shake_256(f"{iteration}/{sample}".encode()).digest(4096)
        with payload.open("r+b") as source:
            source.write(marker)
            source.seek(0)
            expected = digest(source)
        with measure(folder, iteration, "live_overwrite", size):
            copy_file(payload, bulk)
        with bulk.open("rb") as result:
            if digest(result) != expected:
                raise ValueError("Live overwrite checksum mismatch.")
        if helper_pid is not None:
            rss_kib = int(command(["/bin/ps", "-o", "rss=", "-p", str(helper_pid)]))
            emit(folder, event="live_memory", iteration=iteration, sample=sample,
                 resident_bytes=rss_kib * 1024)


def verify_listing(folder, iteration, batch, expected):
    with measure(folder, iteration, "list"):
        listed = {entry.name for entry in batch.iterdir()}
    if listed != expected:
        raise ValueError("Directory listing differs from the expected names.")


def workload(folder, iteration, args):
    image = folder / ("volume.dmg" if args.backend == "apfs" else "volume.img")
    payload = folder / "input.bin"
    output = folder / "output.bin"
    size = args.size_mib * MIB
    names = [f"sample-{i:04d}" for i in range(args.small_files)]
    seed = f"DeskBenchmark-v1-{iteration}".encode()
    small = {name: hashlib.shake_256(seed + name.encode()).digest(4096) for name in names}
    with payload.open("wb") as writer:
        for block in range(args.size_mib):
            writer.write(hashlib.shake_256(seed + block.to_bytes(4, "little")).digest(MIB))
    with payload.open("rb") as stream:
        expected = digest(stream)
    rng = random.Random(iteration)
    offsets = [4096 * rng.randrange(size // 4096) for _ in range(args.random_ops)]
    patches = {offset: hashlib.shake_256(seed + str(offset).encode()).digest(4096) for offset in offsets}
    session_start = time.perf_counter_ns()
    with mount(folder, iteration, args.backend, image, "mount",
               args.external_mount_helper, args.external_filesystem_type) as (point, helper_pid):
        bulk = point / "bulk.bin"
        with measure(folder, iteration, "bulk_write", size):
            copy_file(payload, bulk)
        with measure(folder, iteration, "bulk_read", size):
            copy_file(bulk, output)
        with output.open("rb") as stream:
            if digest(stream) != expected:
                raise ValueError("Mounted readback checksum mismatch.")
        repeated_overwrites(folder, iteration, payload, bulk, size, args.live_overwrites, helper_pid)
        with measure(folder, iteration, "random_4k_write_batch", args.random_ops * 4096, args.random_ops):
            with traced_client_file(folder, iteration, "bulk_edit", bulk, "r+b", args.trace) as target:
                random_batch(target, offsets, patches, args.random_workers, write=True)
        with payload.open("r+b", buffering=0) as reference:
            for offset, data in patches.items():
                if os.pwrite(reference.fileno(), data, offset) != 4096:
                    raise ValueError("Short reference write.")
            expected = digest(reference)
        batch = point / "Small"
        batch.mkdir()
        for name in names:
            with measure(folder, iteration, "small_write", len(small[name])):
                if args.trace and name == names[0]:
                    with traced_client_file(folder, iteration, "first_create", batch / name, "wb", True, buffering=-1) as target:
                        if target.write(small[name]) != len(small[name]):
                            raise ValueError("Short small-file write.")
                else:
                    (batch / name).write_bytes(small[name])
        for name in names:
            with measure(folder, iteration, "small_rename"):
                (batch / name).rename(batch / (name + ".bin"))
    emit(folder, event="ok", iteration=iteration, phase="write_session_through_unmount",
         seconds=(time.perf_counter_ns() - session_start) / 1e9)
    expected_names = {name + ".bin" for name in names}
    for _ in range(1, args.listing_repeats):
        with mount(folder, iteration, args.backend, image, "listing_mount",
                   args.external_mount_helper, args.external_filesystem_type) as (point, _pid):
            verify_listing(folder, iteration, point / "Small", expected_names)
    with mount(folder, iteration, args.backend, image, "remount",
               args.external_mount_helper, args.external_filesystem_type) as (point, _):
        bulk = point / "bulk.bin"
        batch = point / "Small"
        rng.shuffle(offsets)
        with measure(folder, iteration, "random_4k_read_batch", args.random_ops * 4096, args.random_ops):
            with bulk.open("rb", buffering=0) as target:
                random_batch(target, offsets, patches, args.random_workers, write=False)
        with measure(folder, iteration, "bulk_read_reopened", size):
            copy_file(bulk, output)
        with output.open("rb") as stream:
            if digest(stream) != expected:
                raise ValueError("Remounted readback checksum mismatch.")
        verify_listing(folder, iteration, batch, expected_names)
        for name in names:
            with measure(folder, iteration, "small_read", len(small[name])):
                data = (batch / (name + ".bin")).read_bytes()
            if data != small[name]:
                raise ValueError("Small file content mismatch.")
            with measure(folder, iteration, "small_delete"):
                (batch / (name + ".bin")).unlink()
        batch.rmdir()
    if args.backend != "apfs":
        with measure(folder, iteration, "independent_readback", size):
            with open_log(folder) as log, subprocess.Popen([TOOLS / "ntfscat", image, "/bulk.bin"],
                                                          stdout=subprocess.PIPE, stderr=log) as reader:
                actual = digest(reader.stdout)
                if reader.wait() or actual != expected:
                    raise ValueError("Independent readback after unmount failed.")
        with measure(folder, iteration, "ntfsfix_read_only"):
            command([TOOLS / "ntfsfix", "-n", image])
    emit(folder, event="verified", iteration=iteration, sha256=expected)


def worker(folder, iteration, args):
    os.setsid()
    try:
        workload(folder, iteration, args)
    except Exception as error:
        if isinstance(error, subprocess.CalledProcessError):
            name = ("external mount helper" if args.backend == "external"
                    and Path(error.cmd[0]) == args.external_mount_helper else Path(error.cmd[0]).name)
            detail = f"{name} exited {error.returncode}"
            with open_log(folder) as log:
                log.write((error.stdout or b"") + (error.stderr or b""))
        else:
            detail = type(error).__name__
        with open_log(folder) as log:
            log.write((str(error) + "\n").encode())
        emit(folder, event="failure", iteration=iteration, reason=detail)
        sys.exit(1)


def summarize(folder, info, status):
    rows = []
    for line in (folder / "events.jsonl").read_text().splitlines(keepends=True):
        if line.endswith("\n"):  # A killed worker may leave one partial trailing record.
            rows.append(json.loads(line))
    groups = {}
    for row in rows:
        if row["event"] == "ok":
            groups.setdefault(row["phase"], []).append(row)
    metrics = {}
    for phase, samples in groups.items():
        timings = sorted(r["seconds"] for r in samples)
        entry = {"samples": len(samples), "median_ms": statistics.median(timings) * 1000,
                 "p95_ms": timings[math.ceil(len(timings) * .95) - 1] * 1000,
                 "max_ms": timings[-1] * 1000}
        if "bytes" in samples[0]:
            entry["aggregate_MiB_s"] = sum(r["bytes"] for r in samples) / MIB / sum(timings)
        if "operations" in samples[0]:
            entry["aggregate_IOPS"] = sum(r["operations"] for r in samples) / sum(timings)
        metrics[phase] = entry
    # Preserve the first unfinished operation even if cleanup phases succeeded.
    pending = {}
    for row in rows:
        key = (row.get("iteration"), row.get("phase"))
        if row["event"] == "start":
            pending[key] = True
        elif row["event"] == "ok":
            pending.pop(key, None)
    summary = {**info, "status": status, "verified_rounds": sum(r["event"] == "verified" for r in rows),
               "unfinished_phases": list(pending), "metrics": metrics,
               "failures": [r for r in rows if r["event"] in ("failure", "worker_exit")],
               "detach_busy_retries": sum(r["event"] == "detach_busy" for r in rows),
               "bridge_resources": [r for r in rows if r["event"] == "resources"]}
    (folder / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


def cleanup_mounts(folder, image, backend):
    # A terminated worker can leave a mount behind. Only recover this run's fixtures.
    if backend in ("apfs", "external"):
        device = attachment(image)
        if device:
            detach_image(folder, image, device, None)
    else:
        for point in (folder / "tmp").iterdir():
            if re.fullmatch(r"Open NTFS Desk [0-9A-Fa-f-]{36}", point.name):
                # Mount output can contain a session URL. Inspect it in memory only.
                mounted = command(["/sbin/mount"])
                if b" on " + os.fsencode(point) + b" (" in mounted:
                    command(["/sbin/umount", point])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backend", choices=["open", "apfs", "external"], default="open")
    parser.add_argument("--external-mount-helper", type=Path, metavar="ABSOLUTE_PATH",
                        help="Opt in with --backend external: executable NTFS mount helper called as HELPER DEVICE MOUNTPOINT")
    parser.add_argument("--external-filesystem-type", metavar="TYPE",
                        help="Required with --backend external: expected diskutil FilesystemType (case insensitive)")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--size-mib", type=int, default=32)
    parser.add_argument("--small-files", type=int, default=20)
    parser.add_argument("--random-ops", type=int, default=128, help="4 KiB operations per random batch")
    parser.add_argument("--random-workers", type=int, default=1, help="Concurrent random I/O client threads (1–64)")
    parser.add_argument("--timeout", type=int, default=300, help="Seconds allowed per round")
    parser.add_argument("--trace", action="store_true", help="Build the Open NTFS Desk bridge with per-request phase probes")
    parser.add_argument("--live-overwrites", type=int, default=0, help="Extra verified full overwrites per live mount")
    parser.add_argument("--listing-repeats", type=int, default=1, help="Number of independent mounted directory listings per round")
    args = parser.parse_args()
    if min(args.size_mib, args.rounds, args.small_files, args.random_ops, args.timeout, args.listing_repeats) < 1:
        parser.error("Each numeric argument must be positive.")
    if not 1 <= args.random_workers <= 64:
        parser.error("--random-workers must be 1–64.")
    if args.live_overwrites < 0 or (args.trace and args.backend != "open"):
        parser.error("Live overwrites must be nonnegative. Request tracing requires --backend open.")
    if args.backend == "external":
        helper = args.external_mount_helper
        if (helper is None or not helper.is_absolute() or not helper.is_file()
                or not os.access(helper, os.X_OK)):
            parser.error("--backend external requires --external-mount-helper pointing to an absolute executable file.")
        if not args.external_filesystem_type or not re.fullmatch(r"[A-Za-z0-9_-]+", args.external_filesystem_type):
            parser.error("--backend external requires --external-filesystem-type with a diskutil filesystem type.")
        args.external_mount_helper = helper.resolve()
        args.external_filesystem_type = args.external_filesystem_type.lower()
    elif args.external_mount_helper is not None or args.external_filesystem_type is not None:
        parser.error("External mount options require --backend external.")
    os.umask(0o077)
    root = ROOT / "build/benchmarks"
    root.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix=args.backend + "-", dir=root))
    print("Results:", folder, flush=True)
    (folder / "tmp").mkdir()
    (folder / "mnt").mkdir()
    image = folder / ("volume.dmg" if args.backend == "apfs" else "volume.img")
    revision = subprocess.run(["git", "-C", ROOT, "rev-parse", "--verify", "HEAD"], capture_output=True)
    cpu = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True)
    public_args = {key: value for key, value in vars(args).items() if key != "external_mount_helper"}
    info = {**public_args, "schema": 3, "macos": platform.mac_ver()[0], "arch": platform.machine(),
            "started_utc": datetime.now(timezone.utc).isoformat(),
            "cpu": cpu.stdout.decode().strip() or None,
            "git_revision": revision.stdout.decode().strip() or None,
            "harness_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
            "bridge_probe_sha256": hashlib.sha256((ROOT / "Tests/benchmark-mount.swift").read_bytes()).hexdigest(),
            "working_tree_dirty": bool(command(["git", "-C", ROOT, "status", "--porcelain"])) if revision.returncode == 0 else None,
            "image_mib": max(128, args.size_mib * 3 + math.ceil(args.small_files / 64)),
            "cache": "OS cache enabled; immediate and remounted reads measured separately"}
    if args.backend == "external":
        info["external_helper_sha256"] = hashlib.sha256(args.external_mount_helper.read_bytes()).hexdigest()
        for parent in args.external_mount_helper.parents:
            if parent.name == "Contents" and (parent / "Info.plist").is_file():
                try:
                    with (parent / "Info.plist").open("rb") as fp:
                        bundle = plistlib.load(fp)
                    version = bundle.get("CFBundleShortVersionString") if isinstance(bundle, dict) else None
                    if isinstance(version, str):
                        info["driver_bundle_version"] = version
                except (OSError, plistlib.InvalidFileException):
                    pass  # Optional bundle metadata must not prevent a benchmark.
                break
    status = "failed"
    emit(folder, event="setup")
    try:
        desk_library = ROOT / "Engine/build/libdesk.a"
        if args.backend != "apfs":
            build = [ROOT / "Engine/build.sh"]
            if args.trace:
                desk_library = folder / "DeskEngine-trace.o"
                build.extend(["--benchmark-trace-object", desk_library])
            command(build)
        if args.backend == "open":
            sources = ["Tests/benchmark-mount.swift", "Sources/NTFSSession.swift", "Sources/FinderMount.swift",
                       "Sources/VolumeService.swift", "Sources/DiskClaim.swift", "Sources/DeviceAccess.swift", "Finder/FinderShare.swift"]
            inputs = sources + ["Engine/DeskEngine.c", "Engine/DeskEngine.h", "Engine/build.sh"]
            info["build_inputs_sha256"] = {name: hashlib.sha256((ROOT / name).read_bytes()).hexdigest()
                                           for name in inputs}
            info["swift_version"] = command(["swiftc", "--version"]).decode().splitlines()[0]
            cache = ROOT / "build/swiftcache"
            cache.mkdir(exist_ok=True)
            flags = ["-D", "BENCHMARK_TRACE", "-Xcc", "-DBENCHMARK_TRACE"] if args.trace else []
            command(["swiftc", "-O", *flags, "-module-cache-path", cache, "-import-objc-header", ROOT / "Engine/DeskEngine.h",
                     *[ROOT / file for file in sources], desk_library, ROOT / "Engine/build/libntfs-3g.a",
                     "-framework", "DiskArbitration", "-framework", "CoreFoundation", "-framework", "IOKit",
                     "-o", folder / "mount-helper"])
        if args.backend == "apfs":
            command(["hdiutil", "create", "-size", f"{info['image_mib']}m", "-fs", "APFS", "-volname",
                     "DeskBenchmark", "-type", "UDIF", image])
        else:
            with image.open("xb") as out:
                out.truncate(info["image_mib"] * MIB)
            command([TOOLS / "mkntfs", "-F", "-Q", "-L", "DeskBenchmark", image])
        for iteration in range(1, args.rounds + 1):
            child = multiprocessing.get_context("spawn").Process(target=worker, args=(folder, iteration, args))
            child.start()
            interrupted = False
            try:
                child.join(args.timeout)
            except KeyboardInterrupt:
                interrupted = True
            if child.is_alive():
                try:
                    if os.getpgid(child.pid) == child.pid:
                        os.killpg(child.pid, signal.SIGKILL)
                    else:
                        child.kill()
                except ProcessLookupError:
                    pass
                child.join()
                reason = "interrupted" if interrupted else "round timeout"
                emit(folder, event="failure", iteration=iteration, reason=reason)
            if child.exitcode:
                emit(folder, event="worker_exit", iteration=iteration, exit_code=child.exitcode)
                cleanup_mounts(folder, image, args.backend)
                return 1
            print(f"Verified {iteration}/{args.rounds}", flush=True)
        for name in (image.name, "input.bin", "output.bin", "mount-helper", "DeskEngine-trace.o"):
            (folder / name).unlink(missing_ok=True)
        status = "passed"
        return 0
    except (OSError, subprocess.CalledProcessError) as error:
        with open_log(folder) as log:
            log.write((str(error) + "\n").encode())
            log.write(getattr(error, "stderr", None) or b"")
        emit(folder, event="failure", reason="setup or cleanup failed; see private.log")
        return 1
    finally:
        summarize(folder, info, status)


if __name__ == "__main__":
    sys.exit(main())
