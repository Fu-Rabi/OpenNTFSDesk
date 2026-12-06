#!/usr/bin/env python3
"""Exercise the shipping 60-second inactivity timer on a private smoke share."""
from pathlib import Path
import select
import socket
import subprocess
import tempfile
import time
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]


def upload(url, name, size):
    client = socket.create_connection((url.hostname, url.port), timeout=10)
    request = (f"PUT {url.path}{name} HTTP/1.1\r\nHost: {url.netloc}\r\n"
               f"Content-Length: {size}\r\nConnection: close\r\n\r\n")
    client.sendall(request.encode("ascii") + b"x")
    return client


def main():
    with tempfile.TemporaryDirectory() as temporary:
        folder = Path(temporary)
        data = folder / "files"
        data.mkdir()
        (data / "idle").write_bytes(b"old")
        binary = folder / "smoke"
        subprocess.run(["swiftc", "-O", "-module-cache-path", ROOT / "build/swiftcache",
                        ROOT / "Finder/FinderShare.swift", ROOT / "Finder/FinderShareSmoke.swift",
                        "-o", binary], check=True)
        server = subprocess.Popen([binary, data], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            if not select.select([server.stdout], [], [], 10)[0]:
                raise RuntimeError("Private test listener timed out.")
            url = urlsplit(server.stdout.readline().decode().strip())
            if url.hostname != "127.0.0.1":
                raise RuntimeError("Private test listener failed to start.")
            with upload(url, "idle", 7) as idle, upload(url, "active", 7) as active:
                for _ in range(6):
                    time.sleep(12)
                    active.sendall(b"x")
                status = active.makefile("rb").readline().split()
                if status[1:2] != [b"201"] or idle.recv(1) != b"":
                    raise RuntimeError("A progressing upload expired or a stalled upload stayed open.")
            if (data / "active").read_bytes() != b"x" * 7 or (data / "idle").read_bytes() != b"old":
                raise RuntimeError("Timeout or completion changed the wrong bytes.")
        finally:
            server.terminate()
            server.wait(timeout=10)
        print("PASS idle timeout, active deadline renewal and verified contents")


if __name__ == "__main__":
    main()
