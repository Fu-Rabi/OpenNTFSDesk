# Finder performance and recovery results

December 5, 2026 · Apple M5, arm64, macOS 27.2.1 · NTFS-3G 2026.11.30

On disposable cached images, the development build listed a 1,000-file NTFS directory in roughly 32 ms and kept peak bridge memory near 21 MiB across 32–256 MiB transfers. Finder still uploads the entire file for a small edit. The physical tests below measure Open NTFS Desk on a USB HDD and an SSD.

## Baseline and candidate

These measurements compare the original Finder bridge with the optimized bridge included in this release. The optimized bridge reuses the HTTP date formatter, resolves requested properties once per listing, takes a single lease snapshot when needed and renders only requested values. Import uses one 256 KiB buffer and handles short transfers. Each connection reuses one inactivity timer.

The test order was reference, candidate, candidate, reference. Each listing block queried the same 1,000-entry folder ten times, using a fresh Finder mount each time. Each bulk block ran ten cycles with a 128 MiB file, 64 small files and the same 128 random 4 KiB edits. The table gives the two reference and two candidate blocks in chronological order within each column. The original final reference listing block failed at unmount and was repeated. Its failure is counted separately below.

| Workload | Reference blocks | Candidate blocks |
| --- | --- | --- |
| List 1,000 entries, median | 123.4 / 120.0 ms | 32.9 / 31.8 ms |
| List 1,000 entries, p95 | 126.1 / 124.4 ms | 33.8 / 33.5 ms |
| Create and close 4 KiB, median | 4.15 / 4.19 ms | 3.26 / 3.28 ms |
| Create and close 4 KiB, p95 | 4.63 / 4.71 ms | 3.75 / 3.76 ms |
| Buffered bulk write, aggregate | 1,118 / 1,062 MiB/s | 1,139 / 1,085 MiB/s |
| Reopened bulk read, aggregate | 3,564 / 2,990 MiB/s | 4,035 / 3,961 MiB/s |
| Edit and close 128 random blocks, median | 112 / 125 ms | 109 / 126 ms |
| Unmount after the write workload, median | 156 / 172 ms | 161 / 166 ms |

All forty bulk cycles passed remounted SHA-256, independent `ntfscat` readback and `ntfsfix -n`. Each of the ten round hashes also matched across all four NTFS blocks and the APFS control. A separate ten-cycle APFS image control measured 0.045 ms for creating a small file, 29.8 ms for the edit batch and 1,063 MiB/s for buffered writes. APFS retains a large latency advantage for small operations on this Mac. A separate WebDAV test compared the actual XML returned for all properties, names only and selected properties on 1,000 files. Its 144 timed requests showed median improvements of 79–83% and equivalent normalized responses.

## Where memory and edit time went

- On two baseline 256 MiB transfers, the process peak went from about 15 MiB before NTFS import to 272 MiB immediately afterward. A separate live allocation-stack capture during a 32 MiB import attributed 33.7 MB to Foundation file-handle reads. Replacing that loop alone reduced the 256 MiB write-session peak to 31.3 MiB.
- With the buffer change alone, bridge resident memory rose from 16 to 48 MiB across twenty verified 128 MiB overwrites on one mount. Reusing the connection timer brought the first and last samples to 13.2 and 14.1 MiB. The combined build's median peak was 20.6, 20.6 and 20.9 MiB for 32, 128 and 256 MiB payloads. Each size had at least three independent write sessions.
- In one traced 4 KiB create, client open took 2.03 ms and close took 1.51 ms. Finder created the empty file using PUT before locking the existing resource. The data PUT wrote 4,096 logical NTFS bytes, performed 31 name-index lookups and spent 0.016 ms copying and 0.083 ms promoting the staged file. The observed sequence gives little reason to optimize creation during an unmapped-resource LOCK for this workload.
- In the same round, editing 512 KiB in a 128 MiB file spent 0.44 ms issuing writes and 87.33 ms in client close. The resulting PUT staged and wrote 128 MiB, with 524 NTFS name-index lookups. Body receipt finished at 68.13 ms, including 20.54 ms spent writing host scratch. Copying into NTFS then took 16.69 ms and promotion took 0.12 ms. These are logical bytes. Device write amplification and time waiting inside the macOS client require separate measurements.
- Direct engine offset writes applied the same edits using 512 KiB. Across ten paired images, median edit plus engine close was 15.09 ms, versus 98.47 ms for a direct staged whole-file replacement. Both produced identical reopened contents. Direct Swift directory enumeration took about 0.09 ms at 64 entries and 1.46–3.21 ms over four reopened 1,000-entry samples. Direct offsets measure the potential of a different mount interface and have different interruption behavior. The Finder path continues to stage replacements.

The optional collector records request phase times, process memory, engine bytes and name lookups. It also times a marker placed on the serial share queue after parsing the headers. That delay includes the remaining callback and queued work. It cannot isolate time spent in the socket or kernel before delivery. In the final five-cycle blocks, median write-session time through unmount was 1,049 / 1,028 ms with probes disabled and 950 / 926 ms with probes enabled. Variation exceeded the apparent overhead. Use untraced runs for performance comparisons. Exact build-input hashes and individual samples are in each generated results folder. [Benchmark commands](../README.md#stability-and-speed-benchmark)

## Integrity and recovery

A reference helper crashed during unmount while a directory-listing callback still held an unowned reference to its share. The candidate retains the share for the lifetime of an active connection and removes that connection on close. It passed 100 fresh 1,000-entry listings and all 101 associated unmounts in one run.

An interrupted upload and a full host staging volume both preserved the old contents, removed partial staging files and allowed the next upload. Exhausting NTFS space also preserved the old file, removed the staged name and surfaced a close error. The app refused both writable and read-only reopen of that dirty image. An independent forensic read recovered the original bytes without changing its image hash.

The recovery harness injects short writes, zero-byte writes, failed backup and promotion renames, failure to remove an old backup, and failures in each device sync during close. A successful short write must finish with exactly the expected bytes. A failed promotion must restore the old destination. After a backup-cleanup failure, the new file and the reported location of the old copy must both be readable. When the last sync failed after clearing the dirty flag, the reference could reopen the image as clean. The change attempts to restore and sync the dirty flag while the device is available and still reports the error. A physically disconnected device may prevent that final recovery write.

After the flush fix, both device-sync fault cases returned an error, refused subsequent writable and read-only mounts, and allowed an independent forensic reader to verify the expected file. Two further 128 MiB Finder cycles and two paired direct-engine cycles passed.

The engine and app tests also exercise conflicting writers, refusal of dirty and hibernated volumes, read-only behavior, Finder transfers and a disk-image device claimed through Disk Arbitration. These tests cover the injected software failures. Power interruption and external-media recovery remain hardware tests.

## Physical USB HDD

Open NTFS Desk took over a macOS read-only mount on a 1 TB Toshiba rotational HDD. The drive used a USB-A to USB-C adapter with a negotiated 5 Gbit/s link. The tests wrote only generated data into a new test directory. The first application workload used the 0.4.0 development build. The reopened session and controlled tests used the released binary.

Application timings include ordinary host caching and end at destination close. Throughput uses decimal MB/s. The copy tool uses buffered Python file I/O, so closing a 4 KiB file can include flushing its buffer. Random edits used ordinary positioned writes at deterministic offsets without requesting a sync per operation. Read timings include SHA-256 and allow caching. Each table entry covers one workload, including one edit batch at each worker count.

| Application-visible operation | Open NTFS Desk |
| --- | ---: |
| First 512 MiB copy through file close | 109.206 s, 4.92 MB/s |
| Three 128 MiB copies through file close, aggregate | 15.746 s, 25.57 MB/s |
| Read and SHA-256 of the edited 512 MiB file after remount | 10.155 s, 52.87 MB/s |
| Create and close 128 files of 4 KiB | 3.306 s |
| Create and close a second set of 32 files of 4 KiB | 0.754 s |
| Edit 128 random 4 KiB blocks and close, 1 worker | 19.668 s |
| Edit 128 random 4 KiB blocks and close, 64 workers sharing one file descriptor | 21.977 s |

After clean unmount and remount, independent readback checked all 164 generated files against the host-generated SHA-256 manifest. All 940,179,456 bytes matched, including the randomly edited file.

The first session's random-edit close times were 9.44 s with one worker and 9.48 s with 64 workers. Its first readback verified all 129 files. In the second session, closing the three 128 MiB destinations accounted for 15.65 s of the 15.75 s total. Median file time was 2.51 s and the slowest took 10.92 s. The 32 small files had a median of 15.6 ms and p95 of 50.8 ms. The first 128 small files averaged 25.8 ms each.

Three native macOS sequential reads of separate 128 MiB extents with uncached I/O requested measured 108.4–111.3 MB/s. Those samples describe the drive's read performance. The two write sessions used different file sizes and cache states. Quick Look held the first Finder mount busy at unmount. A graceful Disk Arbitration unmount succeeded and the app incorporated that retry.

### Sequential copy through clean release

Two fresh 512 MiB files used the same host reference, read into the host cache before each timed copy. Timing began at file open and continued through destination close, the collector's snapshot, a non-forced macOS unmount and device release. The collector also waited for the app to close the underlying NTFS device descriptor. The table preserves the order of the two Open NTFS Desk samples. Independent checksum readback after clean unmount and remount verified each file against the host source.

| Run | File copy through close | Copy through device release | Through release | Storage-driver writes | Mean bytes per write |
| --- | ---: | ---: | ---: | ---: | ---: |
| Open NTFS Desk 1 | 36.106 s | 36.262 s | 14.81 MB/s | 33,257 | 16.0 KiB |
| Open NTFS Desk 2 | 53.107 s | 53.275 s | 10.08 MB/s | 37,408 | 16.0 KiB |

The two copies wrote 519.64–584.50 MiB at the storage-driver boundary. IOKit counters covered the entire device, including filesystem metadata and any other clients. The roughly 16 KiB mean write requests are a target for investigation. These counters do not locate the layer that split the writes. Copy times varied across the two runs and differed from the application-visible workload above.

### Small changes to a large file

One worker reopened an independently verified 512 MiB control file, issued 128 deterministic 4 KiB writes and closed the file. The combined timer included clean unmount and device release. Independent full-file readback after remount verified the edited bytes against the host reference. This table contains one edit control.

| Result for 512 KiB of application edits | Open NTFS Desk |
| --- | ---: |
| Through file close | 50.277 s |
| Through device release | 50.448 s |
| Storage-driver bytes written through release | 518.45 MiB |
| Storage-driver write operations | 33,181 |
| Storage-driver bytes read through release | 539.30 MiB |

The measured device traffic is consistent with the whole-file upload observed in the WebDAV traces. A small application edit still transfers and replaces the entire file through the Finder bridge. The storage driver reported zero new read or write errors during the two sequential controls and the edit control.

Two ordered copies and one edit control on this HDD describe this Mac, drive and workload. One drive per medium and these small sample counts cannot establish long-term reliability, power-loss recovery, Windows filesystem health or performance above host-cache capacity. Power interruption and Windows chkdsk remain untested. [Individual HDD measurements](benchmarks/usb-hdd-2026-12-05.json) · [Architecture follow-up](performance-architecture.md#follow-up-from-the-physical-hdd)

## Physical USB SSD

The released Open NTFS Desk 0.4.0 executable handled every SSD transfer through its writable Finder mount on a 480 GB SSD-PLU3 with a negotiated 5 Gbit/s USB link. The Apple M5 Mac had 32 GiB of memory. The SSD used the same generated host fixtures as the HDD.

Application timings include ordinary host caching and end at destination close. Throughput uses decimal MB/s. The copy tool uses buffered Python file I/O, so closing a 4 KiB file can include flushing its buffer. Random edits used ordinary positioned writes at deterministic offsets without requesting a sync per operation. Read timings include SHA-256 and allow caching. Each table entry covers one workload, including one edit batch at each worker count.

| Application-visible operation | Open NTFS Desk |
| --- | ---: |
| First 512 MiB copy through file close | 2.983 s, 179.95 MB/s |
| Three 128 MiB copies through file close, aggregate | 1.970 s, 204.35 MB/s |
| Read and SHA-256 of the edited 512 MiB file after remount | 5.684 s, 94.45 MB/s |
| Create and close 128 files of 4 KiB | 1.020 s |
| Create and close a second set of 32 files of 4 KiB | 0.158 s |
| Edit 128 random 4 KiB blocks and close, 1 worker | 8.081 s |
| Edit 128 random 4 KiB blocks and close, 64 workers sharing one file descriptor | 60.534 s |

After clean unmount and remount, independent readback checked all 164 generated files against the host-generated SHA-256 manifest. All 940,179,456 bytes matched, including the randomly edited file.

### SSD sequential copy through clean release

Two fresh 512 MiB files used the same host reference, read into the host cache before each timed copy. Timing began at file open and continued through destination close, the collector's snapshot, a non-forced macOS unmount and device release. The collector also waited for the app to close the underlying NTFS device descriptor. The table preserves the order of the two Open NTFS Desk samples. Independent checksum readback after clean unmount and remount verified each file against the host source.

| Run | File copy through close | Copy through device release | Through release | Storage-driver writes | Mean bytes per write |
| --- | ---: | ---: | ---: | ---: | ---: |
| Open NTFS Desk 1 | 8.329 s | 8.493 s | 63.22 MB/s | 33,437 | 16.0 KiB |
| Open NTFS Desk 2 | 5.800 s | 5.948 s | 90.26 MB/s | 33,375 | 16.0 KiB |

The two copies wrote 521.48–522.45 MiB at the storage-driver boundary. IOKit counters covered the entire device, including filesystem metadata and any other clients. The roughly 16 KiB mean write requests are a target for investigation. These counters do not locate the layer that split the writes. Copy times varied across the two runs and differed from the application-visible workload above.

### SSD small changes to a large file

One worker reopened an independently verified 512 MiB control file, issued 128 deterministic 4 KiB writes and closed the file. The combined timer included clean unmount and device release. Independent full-file readback after remount verified the edited bytes against the host reference. This table contains one edit control.

| Result for 512 KiB of application edits | Open NTFS Desk |
| --- | ---: |
| Through file close | 11.541 s |
| Through device release | 11.693 s |
| Storage-driver bytes written through release | 522.66 MiB |
| Storage-driver write operations | 33,450 |
| Storage-driver bytes read through release | 540.08 MiB |

The measured device traffic is consistent with the whole-file upload observed in the WebDAV traces. A small application edit still transfers and replaces the entire file through the Finder bridge. The storage driver reported zero new read or write errors during the two sequential controls and the edit control.

Two ordered copies and one edit control on this SSD describe this Mac, drive and workload. One drive per medium and these small sample counts cannot establish long-term reliability, power-loss recovery, Windows filesystem health or performance above host-cache capacity. Power interruption and Windows chkdsk remain untested. [Individual SSD measurements](benchmarks/usb-ssd-2026-12-05.json)
