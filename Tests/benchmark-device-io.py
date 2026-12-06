#!/usr/bin/env python3
"""Opt-in NTFS device-operation diagnostic on disposable generated images."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from benchmark import MIB, ROOT, TOOLS, digest, plist

VERSION = "2026.11.30"


def regular(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
        raise RuntimeError("Expected a private regular image with one link (no symlinks).")
    return info


def image_rows(capture):
    rows = plist(capture(["/usr/bin/hdiutil", "info", "-plist"]))["images"]
    if not isinstance(rows, list):
        raise RuntimeError("Invalid disk image inventory")
    return rows


def same_image(row, image):
    path = row.get("image-path")
    return isinstance(path, str) and Path(path).resolve() == image.resolve(strict=True)


def sole_node(record):
    entities = record.get("system-entities")
    if not isinstance(entities, list) or len(entities) != 1:
        raise RuntimeError("Expected exactly one image device")
    entry = entities[0]
    node = entry.get("dev-entry")
    if not isinstance(node, str) or not re.fullmatch(r"/dev/disk[0-9]+", node):
        raise RuntimeError("Expected a whole block-device node")
    if entry.get("mount-point") not in (None, ""):
        raise RuntimeError("Image device unexpectedly mounted")
    return node


def check_attachment(capture, image, node, identity):
    current = regular(image)
    if (current.st_dev, current.st_ino, current.st_size) != identity:
        raise RuntimeError("Private image identity changed")
    rows = image_rows(capture)
    matches = [row for row in rows if same_image(row, image)]
    references = [row for row in rows if any(
        entry.get("dev-entry") == node for entry in row.get("system-entities", []))]
    if len(matches) != 1 or len(references) != 1 or sole_node(matches[0]) != node:
        raise RuntimeError("Disk image attachment changed")
    info = plist(capture(["/usr/sbin/diskutil", "info", "-plist", node]))
    if (info.get("VirtualOrPhysical") != "Virtual" or
            info.get("MediaName") != "Disk Image" or info.get("BusProtocol") != "Disk Image" or
            info.get("Internal") is not False or info.get("WritableMedia") is not True or
            info.get("MountPoint") not in (None, "") or
            any(type(info.get(key)) is not int or info[key] != current.st_size
                for key in ("IOKitSize", "Size"))):
        raise RuntimeError("Device is not the expected unmounted writable disk image")
    mounts = capture(["/sbin/mount"])
    if any(line.split(b" on ", 1)[0] == os.fsencode(node) for line in mounts.splitlines()):
        raise RuntimeError("Disk image is mounted")
    device = os.lstat(node)
    if not stat.S_ISBLK(device.st_mode):
        raise RuntimeError("Expected a block device (no symlinks or raw devices)")
    return device


def attached_probe(run, capture, image, worker, size_mib, snapshot):
    before = image_rows(capture)
    if any(same_image(row, image) for row in before):
        raise RuntimeError("Private image already attached")
    old_nodes = {entry.get("dev-entry") for row in before
                 for entry in row.get("system-entities", [])}
    source = regular(image)
    identity = (source.st_dev, source.st_ino, source.st_size)
    reply = plist(capture(["/usr/bin/hdiutil", "attach", "-nomount", "-plist",
                           "-imagekey", "diskimage-class=CRawDiskImage", image]))
    node = sole_node(reply)
    if node in old_nodes:
        raise RuntimeError("Attachment did not return a fresh device")
    # Detach only after attachment ownership has been positively established.
    device = check_attachment(capture, image, node, identity)
    try:
        fd = os.open(node, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            opened = os.fstat(fd)
            if not stat.S_ISBLK(opened.st_mode) or opened.st_rdev != device.st_rdev:
                raise RuntimeError("Opened device differs from the attachment")
            current = check_attachment(capture, image, node, identity)
            if current.st_rdev != opened.st_rdev:
                raise RuntimeError("Attachment changed after device open")
            run([worker, size_mib, "--attached-block", node, fd], stdout=snapshot,
                cwd=image.parent, pass_fds=(fd,))
        finally:
            os.close(fd)
    finally:
        current = check_attachment(capture, image, node, identity)
        if current.st_rdev != device.st_rdev:
            raise RuntimeError("Attachment changed before detach")
        capture(["/usr/bin/hdiutil", "detach", node])
        if any(same_image(row, image) for row in image_rows(capture)):
            raise RuntimeError("Image remains attached after normal detach")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Run Engine/build.sh first. The probe creates a fresh regular image under build, "
        "imports a deterministic file in 256 KiB chunks, closes the engine, then checks the "
        "contents with ntfscat and the filesystem with ntfsfix -n. JSON groups device "
        "callbacks by phase and maximum requested size in bytes. Phase times include "
        "instrumentation overhead. The probe keeps the image, counters and private log "
        "on failure. Successful runs delete their scratch directory.")
    parser.add_argument("--size-mib", type=int, default=4, help="Payload MiB, 1–4096 (default: 4)")
    parser.add_argument("--compare-block", nargs="?", const="regular-first",
                        choices=("regular-first", "block-first"),
                        help="Compare fresh regular and attached block images; optionally choose arm order")
    args = parser.parse_args()
    if not 1 <= args.size_mib <= 4096:
        parser.error("--size-mib must be between 1 and 4096")
    if args.compare_block and (os.getuid() == 0 or os.geteuid() != os.getuid()):
        parser.error("--compare-block must run directly under your ordinary user account")
    os.umask(0o077)
    base = ROOT / "build"
    base.mkdir(exist_ok=True)
    if base.is_symlink() or not base.is_dir():
        raise RuntimeError("build must be a real directory")
    folder = Path(tempfile.mkdtemp(prefix="device-io-", dir=base))
    try:
        image = folder / "volume.img"
        worker = folder / "worker"
        with (folder / "private.log").open("xb") as log:
            def run(command, **kwargs):
                return subprocess.run([str(x) for x in command], cwd=kwargs.pop("cwd", folder),
                                      stderr=log, check=True, timeout=300, **kwargs)

            def capture(command):
                # Metadata can identify unrelated volumes and user paths.
                # Keep only a generic completion marker, never its stdout.
                label = Path(command[0]).name
                try:
                    output = run(command, stdout=subprocess.PIPE).stdout
                except BaseException:
                    log.write((label + ": failed\n").encode("ascii"))
                    log.flush()
                    raise
                log.write((label + ": completed\n").encode("ascii"))
                log.flush()
                return output

            run(["clang", "-O2", "-Wall", "-Wextra", "-Werror",
                 "-mmacosx-version-min=13.3",
                 "-I" + str(ROOT / f"Engine/build/ntfs-3g-{VERSION}"),
                 "-I" + str(ROOT / f"Engine/vendor/ntfs-3g-{VERSION}/include"),
                 ROOT / "Tests/device-io-probe.c", ROOT / "Engine/build/libdesk.a",
                 ROOT / "Engine/build/libntfs-3g.a", "-framework", "CoreFoundation",
                 "-o", worker], stdout=log)
            with image.open("xb") as stream:
                stream.truncate(max(64, args.size_mib * 2 + 32) * MIB)
            regular(image)
            run([TOOLS / "mkntfs", "-F", "-Q", image], stdout=log)
            regular(image)
            expected = hashlib.sha256()
            chunk = bytes(i % 251 for i in range(256 * 1024))
            for _ in range(args.size_mib * 4):
                expected.update(chunk)
            arms = {}
            if args.compare_block:
                with image.open("rb") as stream:
                    initial_hash = digest(stream)
            order = (("block", "regular") if args.compare_block == "block-first" else
                     ("regular", "block") if args.compare_block else ("regular",))
            for arm in order:
                target = image
                if args.compare_block:
                    arm_folder = folder / arm
                    arm_folder.mkdir(mode=0o700)
                    target = arm_folder / "volume.img"
                    shutil.copyfile(image, target)
                    regular(target)
                    with target.open("rb") as stream:
                        if digest(stream) != initial_hash:
                            raise RuntimeError("Fresh image copy differs from generated source")
                counters = target.parent / "counters.json"
                with counters.open("xb") as snapshot:
                    if arm == "block":
                        attached_probe(run, capture, target, worker, args.size_mib, snapshot)
                    else:
                        run([worker, args.size_mib], stdout=snapshot, cwd=target.parent)
                result = json.loads(counters.read_bytes())
                regular(target)
                # File-backed output keeps RAM bounded for the largest payload.
                with tempfile.TemporaryFile(dir=folder) as output:
                    run([TOOLS / "ntfscat", target, "/payload.bin"], stdout=output)
                    output.seek(0)
                    actual = digest(output)
                    if output.tell() != args.size_mib * MIB:
                        raise RuntimeError("Independent readback size mismatch")
                if actual != expected.hexdigest():
                    raise RuntimeError("Independent readback digest mismatch")
                regular(target)
                run([TOOLS / "ntfsfix", "-n", target], stdout=log)
                result["verified"] = {"ntfscat_sha256": True, "ntfsfix_no_action": True}
                arms[arm] = result
            report = ({"schema": 1, "initial_image_sha256": initial_hash,
                       "arm_order": list(order), "arms": arms}
                      if args.compare_block else arms["regular"])
            report["build_inputs_sha256"] = {
                path: hashlib.sha256((ROOT / path).read_bytes()).hexdigest()
                for path in ("Tests/device-io-probe.c", "Tests/benchmark-device-io.py",
                             "Engine/build/libdesk.a", "Engine/build/libntfs-3g.a")}
    except BaseException:
        print(f"Private diagnostic files retained at {folder}", file=sys.stderr)
        raise
    else:
        shutil.rmtree(folder)
        print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    main()
