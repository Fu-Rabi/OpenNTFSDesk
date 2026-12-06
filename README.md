# Open NTFS Desk

Read and write external NTFS drives on macOS through Finder or the built-in file browser. Open NTFS Desk runs in user space and bundles the NTFS tools it needs. You can try the whole workflow with a disposable disk image before connecting a drive.

![Open NTFS Desk volume manager showing the disposable Fieldwork volume](docs/images/dashboard.png)

## Install and run

Download the Apple Silicon ZIP, extract it, move **Open NTFS Desk.app** to Applications, and open it. The download runs without an Apple Developer account, Xcode, or a separately installed filesystem driver. Each release includes the corresponding source and SHA-256 checksums. [Download the app and source](https://github.com/Fu-Rabi/OpenNTFSDesk/releases/latest)

The distributed app has an ad-hoc signature. Apple has not notarized it, so Gatekeeper may block a downloaded copy. You can build the same app locally with Apple's free Command Line Tools. [Build instructions](#build-and-test)

| Compatibility | Release coverage |
| --- | --- |
| Architecture | Apple Silicon (arm64). Intel builds are unverified. |
| macOS | Deployment target 13.3. Tested on macOS 27.2.1 on Apple Silicon. Earlier macOS versions have not been tested for this release. |
| Storage | External NTFS volumes and raw images that begin at the NTFS boot sector. Eject an attached image before opening its backing file. |
| Finder | Uses the macOS WebDAV client and a temporary server on IPv4 loopback. One NTFS session can be open at a time. |
| Permissions | If your account needs additional device access, macOS requests administrator authorization for the selected device and access mode. macOS may also ask for access to removable volumes. File operations run as your user. |

## Measured Finder performance

Open NTFS Desk 0.4.0 was tested on one 1 TB USB hard drive and one 480 GB USB SSD, each connected at 5 Gbit/s to an Apple M5 Mac running macOS 27.2.1. These measurements use the app’s writable Finder mount. Transfer rates are decimal MB/s with normal macOS caching.

| Workload | USB hard drive | USB SSD |
| --- | ---: | ---: |
| Copy three 128 MiB files, timed through file close | 25.57 MB/s | 204.35 MB/s |
| Copy one 512 MiB file, timed through clean unmount and device release, two runs | 14.81 and 10.08 MB/s | 63.22 and 90.26 MB/s |
| Read and calculate SHA-256 for a 512 MiB file after remount | 52.87 MB/s | 94.45 MB/s |
| Create and close 32 files of 4 KiB each | 0.75 s total | 0.16 s total |
| Edit 512 KiB within a 512 MiB file, timed through device release | 50.45 s | 11.69 s |

Finder uploads the whole file for an in-place edit. The 512 KiB edit produced **518.45 MiB of device writes on the HDD** and **522.66 MiB on the SSD**. Each drive passed independent SHA-256 readback after remount for all **164 generated files (940,179,456 bytes)**. The fixtures fit in the Mac’s 32 GiB of memory. Sustained transfers larger than memory, power-loss recovery and Windows `chkdsk` remain unverified. [HDD measurements](docs/finder-performance-results.md#physical-usb-hdd) · [SSD measurements](docs/finder-performance-results.md#physical-usb-ssd)

## Try it with an image

1. Choose **New image…** and save the default 128 MiB image under an unused filename.
2. Choose **Open in Finder** and copy a small file onto the volume.
3. Close its Finder window, choose **Unmount**, then select the image and choose **Mount**. Open the file to check the round trip.

Choose **Browse files…** to work in the app. This example shows files on a disposable NTFS image.

![Built-in file browser showing sample folders and field notes](docs/images/file-browser.png)

## Use an external drive

Back up important files and shut Windows down fully before writing to a Windows disk. Leave **Mount in read-only mode** unchecked for writing.

1. Select the drive under **NTFS volumes**. For an unmounted volume, choose **Mount**. If macOS mounted it read-only, close its open files and choose **Mount read/write**. Approve the macOS device prompt if it appears. The details panel shows **Access · Read and write** when the app has opened a writable session. If opening fails after displacing a read-only macOS mount, the app asks macOS to restore it and reports the outcome.
2. Choose **Open in Finder** to copy files. Choose **Browse files…** to disconnect Finder and work in the built-in browser. The pencil beside the volume name changes the on-disk label during a writable session.
3. Choose **Unmount** to flush writes and release the volume. The sidebar eject button ejects the entire disk. **Mount automatically when connected** works for volumes with a stable identifier while the app is running.

**Verify** checks NTFS metadata read-only. **Repair…** runs the limited NTFS-3G repair tool and may flag the volume for a Windows check. **Erase** quick-formats the selected partition and destroys its contents. Repair and erase require the partition identifier. Use Windows for a full filesystem repair.

## Filesystem limits

- Finder sees a WebDAV volume. Software that depends on POSIX or local-disk semantics may behave differently.
- File copies transfer the unnamed data stream. Windows ACL enforcement, alternate streams, Finder tags, extended attributes, encrypted files and reparse points are outside the supported feature set. Replacing a file may change its identity and metadata.
- Mounts refuse dirty or hibernated volumes. Moves and replacements can be interrupted by a sudden disconnect. Keep backups and unmount before unplugging.

The engine documentation covers supported operations, locks and metadata handling. [Engine details](Engine/README.md)

## Build and test

Install Apple's Command Line Tools (`xcode-select --install`) and run the commands below on a Mac. The build uses Swift, Clang and the Apple SDK. The release was built with Swift 5.8.1 and the macOS 13.3 SDK. The NTFS-3G source archive is included and verified by checksum during the build.

```sh
git clone https://github.com/Fu-Rabi/OpenNTFSDesk.git
cd OpenNTFSDesk
./build.sh
open './Open NTFS Desk.app'
```

Run the engine and app checks with disposable images. The last command also opens a Finder mount and attaches the generated image as a macOS disk device.

```sh
./Engine/verify.sh
'./Open NTFS Desk.app/Contents/MacOS/OpenNTFSDesk' --self-test
'./Open NTFS Desk.app/Contents/MacOS/OpenNTFSDesk' --self-test --finder --device
```

### Stability and speed benchmark

Run the benchmark from a source checkout on macOS with Python 3.9+ and the Command Line Tools. It builds a test client with the same optimized NTFS session and Finder bridge as the app. Each run creates a private, synthetic NTFS image under `build/benchmarks/`. Allow access to local Finder mounts when running the test.

```sh
python3 Tests/benchmark.py --rounds 5 --size-mib 32 --small-files 20
```

Each cycle writes a deterministic bulk file, changes random 4 KiB blocks inside it, creates and renames small files, then closes and reopens the volume. It verifies the patched blocks, full-file SHA-256, filenames and small-file contents. Later cycles overwrite the bulk file on the same image. The NTFS backends also verify the final bulk file with `ntfscat` after unmount and run `ntfsfix -n`.

The random test issues 4 KiB operations on an open file. It defaults to one client thread. `--random-workers 64` permits up to 64 concurrent client calls. Kernel caching and scheduling determine the queue depth that the underlying device sees. Each batch includes open and close, and uses the same seeded offset sequence across backends. Writes are buffered across the batch. Random reads run immediately after remount, before the second bulk read. Use `--random-ops` to set the batch size and `--timeout` for the per-cycle time budget in seconds.

The printed results folder contains the following files.

- `summary.json` with the workload, OS, CPU, source revision, pass count, median, p95, worst latency and aggregate throughput. Random batches also report operations per second.
- `events.jsonl` with individual operation starts, timings, integrity checks and the last unfinished phase on failure. Open NTFS Desk also records WebDAV method/status counts, bytes served, bulk upload sizes and NTFS import times, bridge-process CPU time and peak memory for each mounted session.
- `private.log` with local diagnostics that can contain filesystem paths. Failed runs retain their synthetic image for investigation. Successful runs remove the generated image and payloads.

Use `--backend apfs` for a disposable native macOS control. To test another installed NTFS driver, use `--backend external --external-mount-helper /absolute/path/to/helper --external-filesystem-type TYPE`. Supply the filesystem type reported by `diskutil` and a trusted helper that accepts the device and mount point as its two arguments. The harness checks the image, mounted device, mount point, filesystem type and write access before running the workload.

For a memory soak, add `--live-overwrites 20`. Each pass changes the source, overwrites the same file, verifies its checksum, and samples bridge memory while the mount is still live. For directory latency, use `--small-files 1000 --listing-repeats 10`. Each listing uses a fresh mount of the same directory.

Add `--trace` to a separate run to record request and client-close timings, scratch bytes, process memory, NTFS directory-index lookups, staging-copy time and replacement time. Traces use numeric request IDs and fixed categories for generated test files. Source hashes and the compiler version identify the tested build. For direct engine controls and failure tests, run these from the repository root.

```sh
python3 Tests/benchmark-direct.py --rounds 10 --size-mib 128
python3 Tests/benchmark-device-io.py --size-mib 128 --compare-block
python3 Tests/finder-properties.py --scratch-enospc
python3 Tests/finder-timeout.py
bash Tests/recovery.sh
```

The direct benchmark compares identical patches on two copies of a generated image, closes each, and verifies its contents using the app and a separate NTFS reader. The fault tests exercise interrupted uploads, disk-full conditions, inactivity timeouts, short writes and replacement recovery. The timeout test runs for just over a minute. [Finder performance results and hardware test protocol](docs/finder-performance-results.md)

The device I/O probe records NTFS library request sizes, completed bytes, short transfers, errors and sync calls separately for open, import and close. Run it after `./Engine/build.sh`. Its default mode creates a regular image. `--compare-block` measures a second identical copy attached as a macOS virtual block device. Use `--compare-block block-first` to reverse the order. Both copies undergo independent readback after close. On failure, the probe keeps the private image, available counters and a local log under `build/`. [Device request measurements](docs/performance-architecture.md#where-the-write-sizes-change)

For a comparison on your own test drive, prepare the reference once on the host. The example uses one 128 MiB file and 1,000 small files. Replace the destination with a new directory on the mounted test volume. The copy reports elapsed time through file close. Time eject separately. Use a different new directory for each driver and retain the original manifest off the drive.

```sh
python3 Tests/drive-fixture.py prepare host-fixture
python3 Tests/drive-fixture.py copy host-fixture "/Volumes/TestDrive/desk-run-1"
python3 Tests/drive-fixture.py verify host-fixture/manifest.json "/Volumes/TestDrive/desk-run-1"
```

After clean eject, use the same verification command on Windows with Python 3.9+, the independently transferred manifest, and the Windows path to the copied directory. The copy report separates large and small files, time spent closing the destination, and median and p95 time per file. Verification reports the manifest hash, file count, bytes checked and elapsed read-and-hash time. Increase `--bulk-files` and `--size-mib` at preparation time for a sustained copy. Record drive, port, driver, free space and cache conditions with each result.

For physical I/O, run `swift Tests/drive-counters.swift diskN` before the copy, at file close and after clean unmount. Replace `diskN` with the drive's BSD identifier from Disk Utility. Subtract snapshots from the same disk attachment. The JSON reports cumulative bytes, plus operation and error counts when the storage driver exposes them. Activity from other processes and partitions on the drive contributes to the totals. To investigate a pause, start `swift Tests/drive-counters.swift diskN --watch-seconds 120` before the transfer. It writes one JSON line per second with elapsed time and cumulative counters, and stops if the selected attachment changes.

The image benchmark times unmount separately and reports CPU and memory for the Open NTFS Desk bridge process. The physical drive results report elapsed time through file close and through clean release. [HDD measurements](docs/finder-performance-results.md#physical-usb-hdd) · [SSD measurements](docs/finder-performance-results.md#physical-usb-ssd)

The architecture plan records the measured bottlenecks, proposed experiments and acceptance criteria. [Performance and stability plan](docs/performance-architecture.md)

## Feedback and contributions

Bug reports and pull requests are welcome. For a bug, include the app version, macOS version, processor, whether you used an image or a physical drive, and steps to reproduce on disposable media. Remove personal paths, disk serials, volume names, and local Finder URLs from diagnostics before sharing. Use a private vulnerability report for security issues. [Issue tracker](https://github.com/Fu-Rabi/OpenNTFSDesk/issues) · [Private security reports](https://github.com/Fu-Rabi/OpenNTFSDesk/security/advisories/new)

## License

The original project code is MIT-licensed. The distributed executable links NTFS-3G and is distributed under GPL-2.0-or-later. Every release includes corresponding source and build scripts. [MIT license](LICENSE) · [Third-party notices](THIRD-PARTY.md)
