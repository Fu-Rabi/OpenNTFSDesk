#!/usr/bin/env python3
"""Check real WebDAV responses and optionally compare depth-one listings in ABBA order.

python3 Tests/finder-properties.py
python3 Tests/finder-properties.py --scratch-enospc
python3 Tests/finder-properties.py --baseline-ref 1b530fe --samples 12
"""
import argparse
from contextlib import contextmanager
from email.utils import formatdate, parsedate_to_datetime
import hashlib
import http.client
import json
import math
import os
import plistlib
from pathlib import Path
import select
import socket
import statistics
import shutil
import subprocess
import tempfile
import time
import unicodedata
from urllib.parse import quote, unquote, urlsplit
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
DAV = "{DAV:}"
NAMES = ("displayname", "getcontentlength", "getcontenttype", "getlastmodified",
         "lockdiscovery", "resourcetype", "supportedlock")
FIXED_TIME = 1_700_000_000
SPECIAL = 'Résumé & <A>.txt'
REQUESTS = {
    "allprop": b'<d:propfind xmlns:d="DAV:"><d:allprop/></d:propfind>',
    "propname": b'<d:propfind xmlns:d="DAV:"><d:propname/></d:propfind>',
    "selected": b'<d:propfind xmlns:d="DAV:" xmlns:x="urn:desk:test"><d:prop><d:displayname/>'
                b'<d:getcontentlength/><x:getcontentlength/></d:prop></d:propfind>',
}


@contextmanager
def running_server(binary, fixture, scratch=None):
    server = subprocess.Popen([binary, fixture], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              env={**os.environ, "DESK_TEST_SCRATCH": str(scratch or "")})
    try:
        if not select.select([server.stdout], [], [], 10)[0]:
            raise RuntimeError("The local WebDAV listener did not start within 10 seconds.")
        address = urlsplit(server.stdout.readline().decode().strip())
        if address.hostname != "127.0.0.1" or not address.port:
            raise RuntimeError("The local WebDAV listener failed to start.")
        yield address
    finally:
        server.terminate()
        try:
            server.wait(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()
        server.stdout.close()


def request(address, method, relative="", body=b"", **headers):
    conn = http.client.HTTPConnection(address.hostname, address.port, timeout=30)
    try:
        conn.request(method, address.path + relative, body, headers=headers)
        response = conn.getresponse()
        return response.status, response.getheaders(), response.read()
    finally:
        conn.close()


def listing(address, body, depth="1", relative=""):
    status, _, data = request(address, "PROPFIND", relative, body, Depth=depth)
    if status != 207:
        raise RuntimeError(f"Expected a multistatus reply, received {status}")
    return data


def properties(address, data):
    result = {}
    for response in ET.fromstring(data).findall(DAV + "response"):
        href = response.findtext(DAV + "href")
        assert href.startswith(address.path)
        relative = unicodedata.normalize("NFC", unquote(href[len(address.path):]))
        assert relative not in result
        groups = {}
        for group in response.findall(DAV + "propstat"):
            status = group.findtext(DAV + "status")
            assert status not in groups
            groups[status] = {e.tag: e for e in group.find(DAV + "prop")}
        result[relative] = groups
    return result


def validate(address):
    ok, missing = "HTTP/1.1 200 OK", "HTTP/1.1 404 Not Found"
    data = listing(address, REQUESTS["allprop"], relative="checks/")
    assert data == listing(address, b"", relative="checks/")
    values = properties(address, data)
    assert set(values) == {"checks/", "checks/folder/", "checks/" + SPECIAL}, sorted(values)
    file = values["checks/" + SPECIAL][ok]
    assert list(file) == [DAV + name for name in NAMES]
    assert unicodedata.normalize("NFC", file[DAV + "displayname"].text) == SPECIAL
    assert file[DAV + "getlastmodified"].text == formatdate(FIXED_TIME, usegmt=True)
    assert file[DAV + "getcontentlength"].text == "7"
    assert file[DAV + "getcontenttype"].text == "application/octet-stream"
    assert len(file[DAV + "resourcetype"]) == 0
    assert len(file[DAV + "lockdiscovery"]) == 0
    assert file[DAV + "supportedlock"].find(".//" + DAV + "exclusive") is not None
    folder = values["checks/folder/"][ok]
    assert folder[DAV + "resourcetype"].find(DAV + "collection") is not None
    assert folder[DAV + "getcontentlength"].text == "0"
    names = properties(address, listing(address, REQUESTS["propname"], "0", "checks/"))
    assert set(names) == {"checks/"}
    elements = names["checks/"][ok]
    assert list(elements) == [DAV + n for n in NAMES]
    assert all(e.text is None and not len(e) for e in elements.values())
    selected = properties(address, listing(address, REQUESTS["selected"], "0", "checks/"))
    assert list(selected["checks/"][ok]) == [DAV + "displayname", DAV + "getcontentlength"]
    assert list(selected["checks/"][missing]) == ["{urn:desk:test}getcontentlength"]
    assert request(address, "PROPFIND", "checks/", Depth="infinity")[0] == 403
    status, headers, payload = request(address, "GET", "checks/" + quote(SPECIAL))
    headers = dict((name.lower(), value) for name, value in headers)
    assert (status, payload) == (200, b"example")
    assert headers["last-modified"] == formatdate(FIXED_TIME, usegmt=True)
    assert headers["date"].endswith(" GMT") and parsedate_to_datetime(headers["date"]).utcoffset().total_seconds() == 0

    lock = (b'<d:lockinfo xmlns:d="DAV:"><d:lockscope><d:exclusive/></d:lockscope>'
            b'<d:locktype><d:write/></d:locktype><d:owner>A &amp; B</d:owner></d:lockinfo>')
    status, headers, _ = request(address, "LOCK", "checks/", lock, Depth="infinity", Timeout="Second-2")
    assert status == 200
    token = dict((k.lower(), v) for k, v in headers)["lock-token"].strip("<>")
    for groups in properties(address, listing(address, b"", relative="checks/")).values():
        active = groups[ok][DAV + "lockdiscovery"].find(DAV + "activelock")
        assert active is not None and active.findtext(DAV + "owner") == "A & B"
        assert active.findtext(DAV + "locktoken/" + DAV + "href") == token
    time.sleep(2.05)
    for groups in properties(address, listing(address, b"", relative="checks/")).values():
        assert len(groups[ok][DAV + "lockdiscovery"]) == 0


def wait_for(condition):
    deadline = time.monotonic() + 5
    while not condition():
        if time.monotonic() >= deadline:
            raise AssertionError("The staging file did not reach the expected state")
        time.sleep(0.01)


def incomplete_put(address, scratch):
    stages = lambda: list(scratch.glob("Desk-DAV-*/upload"))
    assert not stages()
    with socket.create_connection((address.hostname, address.port), timeout=5) as conn:
        headers = (f"PUT {address.path}original HTTP/1.1\r\nHost: 127.0.0.1:{address.port}\r\n"
                   "Content-Length: 65536\r\nConnection: close\r\n\r\n").encode()
        conn.sendall(headers + b"x" * 4096)
        wait_for(lambda: any(p.stat().st_size == 4096 for p in stages()))
    wait_for(lambda: not list(scratch.glob("Desk-DAV-*")))
    assert request(address, "GET", "original")[::2] == (200, b"original contents")


def build_server(source, folder, private_scratch=False):
    folder.mkdir()
    swift = folder / "FinderShare.swift"
    swift.write_bytes(source)
    binary = folder / "server"
    flags = ["-D", "TEST_SCRATCH_DIRECTORY"] if private_scratch else []
    subprocess.run(["swiftc", "-O", *flags, "-module-cache-path", ROOT / "build/swiftcache", swift,
                    ROOT / "Finder/FinderShareSmoke.swift", "-o", binary], check=True)
    return binary


def disk_info(path):
    return plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", path]))


def scratch_enospc(binary, fixture, work):
    # Only the HTTP receiver stages on this disposable filesystem. The destination
    # lives in the host fixture so a full scratch disk cannot fill the destination.
    scratch = work / "limited-scratch"
    scratch.mkdir()
    image = work / "scratch.dmg"
    subprocess.run(["hdiutil", "create", "-size", "24m", "-layout", "NONE", "-fs", "HFS+",
                    "-type", "UDIF", "-volname", "DeskScratch", image], check=True, stdout=subprocess.DEVNULL)
    reply = subprocess.check_output(["hdiutil", "attach", "-nobrowse", "-mountpoint", scratch, "-plist", image])
    entities = plistlib.loads(reply[:reply.index(b"</plist>") + 8])["system-entities"]
    device = entities[0]["dev-entry"]
    try:
        assert any(e.get("mount-point") == str(scratch) for e in entities)
        info = disk_info(scratch)
        assert info["MountPoint"] == str(scratch) and "/dev/" + info["DeviceIdentifier"] == device
        assert info["TotalSize"] <= 32 * 1024 * 1024
        with running_server(binary, fixture, scratch) as address:
            incomplete_put(address, scratch)  # Proves the test server stages on this scratch filesystem.
            free = shutil.disk_usage(scratch).free
            assert 0 < free < 32 * 1024 * 1024
            # Fill via the actual PUT body. A clean upload would require more
            # scratch than exists. Stay below the smoke server's 64 MiB cap.
            status, _, _ = request(address, "PUT", "original", b"x" * (free + 128 * 1024))
            assert status >= 500, f"Expected scratch write failure, got HTTP {status}"
            wait_for(lambda: not list(scratch.glob("Desk-DAV-*")))
            assert request(address, "GET", "original")[::2] == (200, b"original contents")
            assert request(address, "PUT", "original", b"new contents")[0] == 204
            assert request(address, "GET", "original")[::2] == (200, b"new contents")
            return {"http_status": status, "scratch_free_before_put": free, "passed": True}
    finally:
        subprocess.run(["hdiutil", "detach", device], check=True, stdout=subprocess.DEVNULL)


def compare_listings(address, samples):
    result = {}
    for name, body in REQUESTS.items():
        warm = listing(address, body, relative="entries/")
        assert len(properties(address, warm)) == 1001
        durations = []
        for _ in range(samples):
            start = time.perf_counter_ns()
            actual = listing(address, body, relative="entries/")
            durations.append((time.perf_counter_ns() - start) / 1e6)
            assert actual == warm  # The fixture is fixed and each session URL stays local.
        fingerprint = hashlib.sha256(warm.replace(address.path.encode(), b"/test-volume/")).hexdigest()
        result[name] = {"sample_ms": durations, "median_ms": statistics.median(durations),
                        "p95_ms": sorted(durations)[math.ceil(samples * 0.95) - 1],
                        "response_sha256": fingerprint}
    return result


def main():
    if not __debug__:
        raise SystemExit("Run this regression test with Python assertions enabled.")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-ref", help="Git revision with the reference Finder/FinderShare.swift")
    parser.add_argument("--candidate-source", type=Path, default=ROOT / "Finder/FinderShare.swift")
    parser.add_argument("--samples", type=int, default=12)
    parser.add_argument("--scratch-enospc", action="store_true", help="Also fill a disposable 24 MiB HFS+ staging volume")
    args = parser.parse_args()
    if args.samples < 10:
        parser.error("--samples must be at least 10")
    build = ROOT / "build"
    build.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=build) as tmp:
        work = Path(tmp)
        fixture = work / "fixture"
        checks = fixture / "checks"
        (checks / "folder").mkdir(parents=True)
        special = checks / SPECIAL
        special.write_bytes(b"example")
        os.utime(special, (FIXED_TIME, FIXED_TIME))
        (fixture / "original").write_bytes(b"original contents")
        scratch = work / "scratch"
        scratch.mkdir()
        entries = fixture / "entries"
        entries.mkdir()
        for i in range(1000):
            path = entries / f"entry-{i:04d}.txt"
            path.write_bytes(b"sample")
            os.utime(path, (FIXED_TIME, FIXED_TIME))
        os.utime(entries, (FIXED_TIME, FIXED_TIME))
        sources = {"candidate": args.candidate_source.read_bytes()}
        if args.baseline_ref:
            sources["baseline"] = subprocess.check_output(
                ["git", "show", args.baseline_ref + ":Finder/FinderShare.swift"], cwd=ROOT)
        report = {"backend": "directory smoke adapter over real local files, HTTP PROPFIND depth 1",
                  "entries": 1000, "samples_per_query_per_block": args.samples,
                  "source_sha256": {}, "blocks": []}
        for name, source in sources.items():
            build_server(source, work / name)
            report["source_sha256"][name] = hashlib.sha256(source).hexdigest()
        sequence = ["baseline", "candidate", "candidate", "baseline"] if args.baseline_ref else ["candidate"]
        fingerprints = None
        for name in sequence:
            with running_server(work / name / "server", fixture) as address:
                validate(address)
                if args.baseline_ref:
                    block = compare_listings(address, args.samples)
                    current = {k: v["response_sha256"] for k, v in block.items()}
                    assert fingerprints is None or current == fingerprints, "Listing semantics changed across builds"
                    fingerprints = current
                    report["blocks"].append({"build": name, "queries": block})
        report["semantic_checks"] = "passed"
        scratch_binary = build_server(sources["candidate"], work / "scratch-server", private_scratch=True)
        with running_server(scratch_binary, fixture, scratch) as address:
            incomplete_put(address, scratch)
        report["partial_put_disconnect"] = "passed (test-local staging root)"
        if args.scratch_enospc:
            report["scratch_enospc_and_recovery"] = scratch_enospc(scratch_binary, fixture, work)
        print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
