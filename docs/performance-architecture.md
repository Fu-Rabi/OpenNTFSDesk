# Finder performance and data integrity

**Proposed engineering decision · 5 December 2026.** Keep the existing Finder mount for the next iteration. Fund measurement, small-file operations and bounded transfer memory first. Defer a second mount implementation until a prototype demonstrates a user-visible advantage that justifies the additional macOS support and distribution work.

Measurements cover paired image benchmarks and timed Finder workloads on a USB HDD and SSD. Independent readback after remount checked the generated files against their SHA-256 manifests. [HDD results](finder-performance-results.md#physical-usb-hdd) · [SSD results](finder-performance-results.md#physical-usb-ssd)

### Follow-up from the physical HDD

The first 512 MiB Finder copy took 109.21 seconds through file close. All 129 generated files, including the edited bulk file, passed SHA-256 on a subsequent native macOS NTFS mount. The throughput gap warrants a test of each part of the write path. A full initial upload passes through the host scratch file and normally reaches the engine in 2,048 writes of 256 KiB. Each write looks up the staging path, opens the NTFS data attribute and closes the inode. Dirty inode metadata can generate extra device I/O on a rotating disk.

In both controlled 512 MiB copies, the Toshiba reported an average of 16 KiB per storage write. Instrument the staging copy at the NTFS device callback and compare its requested write sizes with the IOKit totals. Large requests at that callback alongside small device operations would point to splitting below the callback. Small requests at both boundaries would direct the investigation to the NTFS adapter or its caller.

For random edits, a separate one-worker control changed 512 KiB in a 512 MiB file. The storage driver reported 518.45 MiB written, and independent readback verified the edited file. For applications that edit large files in place, the proposed experiment is a mount interface that delivers write offsets and handles short writes, flush and recovery. Measure it with the same edit and clean-release workload. [Controlled tests](finder-performance-results.md#small-changes-to-a-large-file)

1. Compare Finder and direct import on byte-identical disposable images, first as regular files and then as attached block devices. Collect elapsed time for receiving the upload, writing the NTFS staging file, replacing the old file, closing the client file and unmounting. Count device writes and flushes without recording filenames, sector addresses or file contents.
2. If staging dominates, compare one reusable 256 KiB buffer with one 1 MiB buffer. Alternate order, repeat both sizes, check peak memory and verify the resulting bytes and metadata after remount. A persistent handle for a single staging file merits testing only if per-chunk metadata work still accounts for a significant part of elapsed time.
3. The same 512 KiB edit on the USB SSD produced 522.66 MiB of storage writes. Prioritize measuring offsets delivered by a native filesystem interface before changing the replacement and recovery contract. The two controlled SSD copies took 8.49 and 5.95 seconds through device release. Record individual samples, file-close time and clean release for every candidate. [SSD measurements](finder-performance-results.md#physical-usb-ssd)

### Where the write sizes change

On four pairs of fresh, byte-identical NTFS images, a test process imported 512 MiB in 2,048 chunks of 256 KiB using the release engine. One copy in each pair was a regular file. The other was an unmounted virtual block device opened with the same claimed-descriptor engine entry point used by the app. The run order was regular first, block first, block first, regular first. Every copy passed independent SHA-256 readback and `ntfsfix -n` after close. [Device probe](../Tests/benchmark-device-io.py) · [Per-run timings and request sizes](benchmarks/device-write-sizes-2026-12-05.json)

All eight imports produced the same request distribution at NTFS-3G’s positioned-write callback. Of 570,558,457 bytes, 536,813,568 bytes (94.09%) arrived in requests larger than 128 KiB. The engine also issued 8,241 requests between 513 and 4,096 bytes. Each engine close generated seven positioned writes and three library sync callbacks. Every request completed in full.

The physical HDD and SSD both averaged 16 KiB per storage-driver write on Open NTFS Desk’s sequential copy controls. The image measurements rule out a universal 16 KiB cap at the NTFS library callback. A physical volume can have a different allocation layout, and the storage-driver counters also include other clients. The next sequential-copy experiment is to correlate both boundaries during the same physical import. A larger Swift buffer would leave the observed full-file transfer for sparse edits in place.

### Finder write path on the tested Mac

Open NTFS Desk's Finder path goes through the macOS WebDAV client, a loopback HTTP server, a host staging file and NTFS-3G. The app imports a completed upload into a temporary NTFS file and promotes it to the destination. Session close flushes NTFS metadata and releases the claimed physical device. [Finder mount](../Sources/FinderMount.swift) · [Upload handling](../Finder/FinderShare.swift) · [NTFS import](../Sources/NTFSSession.swift) · [Device and close operations](../Engine/DeskEngine.c)

The product goal is dependable NTFS file management on external drives. For copying folders, elapsed time and recovered contents matter. For applications editing a large existing file, close latency, bytes rewritten and behavior after interruption matter. Treat those as separate acceptance cases.

## Evidence behind the decision

| Workload on an M5 Mac, macOS 27.2.1 | Observation | Design implication |
| --- | --- | --- |
| Buffered sequential write, 128 MiB | Open NTFS Desk 1,079 MiB/s, APFS 1,137 MiB/s. Reversing test order yielded 1,079 and 1,123 MiB/s. | Compare bulk-copy changes against both physical SSD controls. [SSD samples](finder-performance-results.md#ssd-sequential-copy-through-clean-release) |
| Create and close a 4 KiB file | Median 4.21 ms through Finder, 0.046 ms on APFS. A separate 1,000-file listing took 124 ms and 1.53 ms respectively, with one listing per backend. | Profile per-file protocol and metadata work. Repeat the large-directory measurement before setting a release threshold. |
| Edit 128 × 4 KiB within a 128 MiB file | In all ten instrumented cycles the edit produced a second 128 MiB import. Median NTFS import was 19.1 ms. Median end-to-end batch was 127.5 ms. | The adapter received 256 times the logical write volume. The remaining time needs attribution. Physical write volume requires separate measurement. |
| Peak bridge memory during write sessions | Median 53, 152 and 282 MiB for 32, 128 and 256 MiB payloads, with 64 small files. | Locate the allocation phase and repeat edits within one process to distinguish a transient peak from retained memory. |
| Stability and data integrity | Twenty image cycles passed 40 mount/unmount sessions. Independent readback verified all 164 files written by Open NTFS Desk on each physical drive. | Keep image regression tests and clean-remount checks. Windows validation and a broader drive sample are still needed. |

These observations come from disposable images with the OS cache enabled. A sequential read after remount can still benefit from host caching and prior random reads. The 64-client test measures client concurrency, which can differ from device queue depth. The benchmark instructions explain the workload and generated reports. [Benchmark instructions](../README.md#stability-and-speed-benchmark)

## The boundary that determines our options

```text
Finder / application
  → macOS WebDAV client
  → FinderShare: receive PUT into a temporary file on the Mac
  → NTFSSession: import into a temporary NTFS file, then replace the destination
  → DeskEngine: serialized NTFS operations → libntfs-3g → image or claimed device

In-app file browser → NTFSSession → same engine and ownership checks
```

The observed Finder client supplies a complete file on PUT. HTTP partial PUT requires support from both client and server. Adding an offset argument inside the adapter would leave that transfer intact. The C engine already supports offset I/O. Its Swift caller currently uses a staged replacement so a failed upload can leave the previous contents available. Replacement uses several filesystem operations and can leave recovery files after an interruption. A direct write to the visible destination would change that contract. [HTTP partial PUT semantics](https://www.rfc-editor.org/rfc/rfc9110.html#section-14.5) · [Finder protocol](../Finder/FinderShare.swift) · [Session operations](../Sources/NTFSSession.swift) · [Engine contract](../Engine/README.md)

## Implementation sequence

**1. Establish a reproducible reference.** First capture the current benchmark sources and mount seam in a reviewable revision. Record the exact source and dependency versions for baseline and candidate. Extend the existing collector with a direct Swift session control for import, export and directory operations. Time WebDAV receive, host staging, time waiting for service, NTFS import, replacement and close separately. Correlate a request with a workload phase using numeric IDs. Count actual transferred bytes at each boundary, engine lookup calls, and temporary-space high-water marks. Capture phase memory and allocation stacks separately from the low-overhead timing runs. Include close and unmount in an end-to-end metric alongside the individual timings.

Deliver one trace for a 4 KiB create and one for a 512 KiB edit. Record how much time tracing itself adds. Keep traces local and opt-in, with operation names, sizes and status codes. Exclude paths, request headers, volume IDs and Finder session URLs from shareable output. [Collector](../Tests/benchmark.py) · [Bridge probe](../Tests/benchmark-mount.swift)

For the reference run, use the command below on both revisions. Repeat with `--backend apfs` as a host control. For the directory test, use 1,000 small files. To compare concurrency, hold `--random-ops 4096` constant and vary `--random-workers` between 1 and 64.

```sh
python3 Tests/benchmark.py --backend open --rounds 10 --size-mib 128 --small-files 64 --random-ops 128
```

**2. Reduce small-file and listing costs on the existing mount.** Compare direct directory enumeration with depth-one PROPFIND at 64 and 1,000 entries. Start with the measured hot portion. Candidates in `FinderShare.properties` include reusing the HTTP date formatter on the serial queue, taking one lease snapshot per listing, and constructing only the requested property values. Check all-properties, property-names-only, explicit property requests, unsupported properties, lock expiry and escaped Unicode names. Preserve the engine's filtering of unsupported entries.

Trace an unmapped-resource LOCK separately. Today it creates an empty host file and runs a staged import to create an empty NTFS resource. If frequent and material, expose an exclusive empty-create through the existing adapter and `desk_create`. A successful LOCK must still leave a real empty file. Handle a racing create as a conflict and preserve lock refresh, expiry and read-only behavior. Benchmark each change independently. A cross-request metadata cache would introduce invalidation on rename, delete, case aliases and failed mutations. Reconsider one only if profiles still show repeated lookups dominate. [Finder request handling](../Finder/FinderShare.swift) · [Engine directory and create operations](../Engine/DeskEngine.c)

**3. Bound memory during uploads.** This can proceed alongside step 2 once the reference exists. Run the same 32, 128 and 256 MiB transfers through receive-only instrumentation, staged import and the full mount. Sample memory between receive, import, response and idle. Repeat 20 overwrites within one live session. Inspect retained Foundation buffers, import-loop allocation lifetime and outstanding network callbacks. Try a scoped autorelease pool or reusable bounded buffer only at the stage that exhibits growth. Preserve backpressure, upload limits, cleanup and short-write handling. Roll back a candidate that moves the peak into host scratch usage or worsens close latency without the intended benefit. [Transfer implementation](../Sources/NTFSSession.swift) · [Receiver](../Finder/FinderShare.swift)

**4. Decide whether large in-place edits warrant a native mount.** First use a disposable-image microbenchmark to compare direct `desk_write` offsets with the current full PUT using identical offsets, close timing and readback. It estimates potential savings for a different client interface. A server-side diff still receives the entire upload, reads the old contents and introduces partial-update and hard-link semantics. Defer that change and any write journal unless there is a demonstrated target workload and an explicit recovery design.

If random edits remain a product priority, time-box an FSKit feasibility prototype to one development week. Start read-only on a disposable image-backed device. Prove exclusive ownership, stable file identity across renames, device-resource reads and clean release. Only then exercise offset writes, short writes, truncate, flush and failure reporting. FSKit provides offset-based file callbacks. Its block resource owns device access and exposes read/write methods. Investigate an NTFS-3G device-operations adapter before assuming the existing path-based mount can be reused. Select APIs for the target SDK and check entitlement, signing, activation, supported OS versions and GPL distribution before estimating delivery. Keep WebDAV available for the current macOS 13.3 target. Select one owner before opening the volume and complete teardown before switching. [Apple file read/write handler](https://developer.apple.com/documentation/fskit/fsvolume/readwritehandler) · [Apple block device resource](https://developer.apple.com/documentation/fskit/fsblockdeviceresource) · [Apple FSKit API updates](https://developer.apple.com/documentation/updates/fskit)

## Proposed acceptance criteria

These proposed thresholds decide which prototypes merit further work. Confirm the baseline variation before adopting them.

| Change | Evidence required to proceed |
| --- | --- |
| Metadata improvements | At least 20% less elapsed time in the targeted create or listing workload in both run orders, with p95 no worse. Repeat each 1,000-entry listing at least ten times. |
| Memory improvement | Across 32 → 256 MiB transfers, reduce the increase in median peak bridge memory to 32 MiB or less, from the observed 229 MiB. Check end-of-cycle memory in the long-lived process as well. |
| Native write prototype | On the 512 KiB patch workload, demonstrate offset callbacks, at most 1 MiB of logical file data written by the adapter, and at least a twofold reduction in median end-to-end edit-and-close time versus WebDAV. Measure device I/O separately. |
| All candidates | Run unchanged and candidate builds in alternating order with identical seeds, cache sequence and hardware. Report per-round median and p95, failures, mount/close cost and bulk speed. Investigate a repeatable bulk-throughput regression over 5%. If baseline variation obscures the target, collect more paired runs before promoting the change. |

Every candidate must pass existing engine and app self-tests, checksum comparison after remount and `ntfsfix -n` on the fixture. Add failure injection at receive cancellation, scratch/target ENOSPC, short write, backup rename, promotion, backup cleanup and final flush as applicable. Verify the visible destination, recovery artifacts, returned error, dirty-volume refusal and writer exclusion at each point. Before promotion the old bytes must remain available under the current replacement design. After promotion, verify the new contents and report any surviving backup. A hard interruption can leave multiple names or a dirty filesystem. Never report clean completion for a failed flush. For a native path, specify behavior for aliases, existing handles, read-only/compressed files and unsupported metadata before enabling writes. Ship independent, reversible changes. Retain the last verified path when a candidate fails its gate.

## Product decision and hardware validation

Proceed with steps 1–3 for the existing app. The product decision after that is whether database-like editing of large files justifies an optional native mount and its installation/support cost. If the primary audience copies folders and media files, the next investment is physical-media validation of those workflows.

Use a dedicated, backed-up test drive, the same Mac, enclosure and port, and a Windows-formatted NTFS volume. Run candidate and reference builds sequentially on the same volume, using a fresh directory for each. Use a separate APFS test volume as a control. Include a many-file copy, transfers larger than available memory, one- and 64-client edits, clean eject, sleep/wake and interruption tests on disposable media. Record drive model, link speed, test size, free space, cache conditions, CPU, retries, file-close time and time through unmount. Check hashes on Windows and retain the Windows filesystem-check result.

The published benchmark tables include individual hardware samples and verification results. [Finder performance and recovery results](finder-performance-results.md)
