# NTFS engine

The C adapter in `DeskEngine.c` exposes the operations used by the Swift app. NTFS-3G provides the on-disk parser and writer. The adapter calls its C library directly.

## Build

Run `./Engine/build.sh` from the repository root. It verifies the SHA-256 digest of the bundled source, then builds the static libraries, the three utilities (`mkntfs`, `ntfsfix` and `ntfscat`), and two test programs in `Engine/build/`.

| NTFS-3G 2026.11.30 source archive | SHA-256 |
| --- | --- |
| Open NTFS Desk `desk1` archive used by the build | `2f18e2b5e6ad400fd59bf35e1a28437d8ac84423650a6b2e184b1ecca6714557` |
| Original upstream archive | `ef7162b8a94dc1a718d6e1e035345ae5ab96e8fa662b08ffccf06dd46baded43` |

The bundled archive changes two GNU platform-detection scripts. [Modification and distribution notices](../THIRD-PARTY.md) · [Upstream release](https://github.com/tuxera/ntfs-3g/releases/tag/2026.11.30)

## Session contract

One durable session is allowed per process, with calls serialised by a mutex. The session owns one open NTFS volume for its lifetime; file operations do not reopen the backing volume. Directory callbacks must not reenter the engine. Callers must serialize close against all other calls and never use a consumed handle.

`desk_open` requests read/write access. `desk_open_readonly` deliberately opens read-only. Neither falls back silently. Inputs must be explicitly selected regular partition images or unmounted block devices. Symlink target paths, character devices and other input types are rejected. The desktop adapter must establish external-device identity and a DiskArbitration claim before handing a block device to this engine. The engine checks the macOS mount table and matches a mounted device by device identity.

Physical sessions use `desk_open_device`. The app obtains a descriptor directly or through macOS Authorization Services and Apple's `authopen` broker. It rechecks the selected media identity under the claim. The engine verifies the descriptor's block-device identity and access mode, locks it, and consumes it on success or failure. NTFS-3G performs I/O on that descriptor for the lifetime of the session.

Regular images must be detached. The macOS mount table exposes device nodes, not the backing file of an hdiutil attachment; this engine cannot establish whether a regular image is attached to a mounted virtual disk. The desktop adapter must resolve/reject such attachments before opening images. POSIX whole-file advisory write/read locks remain held by upstream on the opened volume descriptor until close; the verification suite exercises conflict with a separate executable process. Advisory locks do not constrain programs that ignore them, and a DiskArbitration claim is still required for devices.

Mount uses upstream's forensic flag to suppress mount-time repairs. Before accepting even a read-only session it verifies the volume dirty flag, hibernation and logfile cleanliness, including rejection of Windows cached metadata logfile version 2. It never asks for force, journal recovery, hibernation removal or read-only fallback. An accepted write session marks the volume dirty, and clears its own dirty bit only after a clean flush on close. Failed mutations or inode flushes retain the dirty bit. `desk_close` always consumes its handle, including on error: upstream deallocates its volume on failed close too. Errors use errno; dirty/unclean media reports EIO on macOS, hibernation generally EPERM, active ownership EBUSY or lock EAGAIN/EACCES.

## File semantics and limits

Paths are absolute UTF-8 within the volume. Components are resolved once against NTFS names with case-insensitive lookup. Dot/dot-dot, empty components, backslashes, alternate-data-stream colon syntax and trailing slashes are rejected. NTFS names are bounded by their format's 255 UTF-16 units; the complete path is bounded to 32,767 bytes.

Operations cover normal files and directories: stat/list, exclusive create, mkdir, rename without replacement, unlink/rmdir, offset reads/writes and truncate. Reads/writes return actual byte counts; callers must loop for partial transfers. Non-empty directory removal is rejected by upstream. A destination's existing name, including a case-only collision, causes EEXIST. Directory moves into their own ancestry are rejected using inode identity, including case aliases.

Rename adds the destination link before removing the source. It is not a transaction or crash-atomic; if source removal fails, both names can remain. A staging-and-backup replacement sequence in the desktop adapter likewise needs honest error reporting; there is no atomic replace primitive. Read-only NTFS files cannot be written, truncated, deleted or renamed through this API, and a staging rename cannot replace any existing target. Read-only parent directories cannot be mutated.

NTFS system metadata and FILE_ATTR_SYSTEM nodes are inaccessible. Reparse points (including symlinks/junctions), encrypted files and their traversal are unsupported and omitted from directory listings. Interix special-file representations are system-flagged and rejected. Compressed files can be read through upstream but writes/truncate are refused. A directory listing is consequently a supported-entry view, not a complete raw NTFS namespace inventory.

Reported metadata includes inode, data size, normal-file/directory type, read-only mode, modified time and creation time (`ctime` field). The adapter copies unnamed stream bytes. Windows ACL enforcement, alternate streams, xattrs, resource forks, Finder tags, hardlink creation, symlinks, sparse allocation control, explicit timestamp setting and ownership changes are outside its API. The dependency is pinned to NTFS-3G 2026.11.30. Apple’s native NTFS reader verified the USB HDD fixtures. Independent readback after clean unmount verified the app’s generated files on the HDD and SSD. Windows `chkdsk` validation remains open. [HDD results](../docs/finder-performance-results.md#physical-usb-hdd) · [SSD results](../docs/finder-performance-results.md#physical-usb-ssd)

## Verification

From the repository root, run `./Engine/verify.sh`. It creates private, self-generated regular NTFS fixture images under `build/verify.*` and runs:

- 54 public engine checks including UTF-8 names, streaming offsets and zero gaps, truncate, listing/cancellation, directory moves, collision/ancestor safeguards, metadata refusal, read-only sessions and durable reopen.
- Independent upstream ntfscat byte comparison and ntfsfix read-only structural inspection.
- Separate dirty-volume and hibernation refusal checks.
- Read-only file write/truncate/delete/rename and staging-replacement refusal.
- A separate exec process proving the whole-session advisory write lock prevents a second writer.

The negative fixtures are intentionally dirty/hibernated; they are test images, not recovery candidates. No physical disk is changed by these scripts. Per-run logs are in the fixture directory printed at the end of verification; this suite establishes the tested image behavior, not arbitrary real-device, crash recovery, hostile-media or Windows interoperability correctness.
