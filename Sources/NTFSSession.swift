import Foundation
import Darwin

private func failure(_ code: Int32 = errno) -> Error {
    switch code {
    case ENOENT: return FinderShareError.notFound
    case EACCES, EPERM, EROFS: return FinderShareError.forbidden
    case EEXIST, ENOTEMPTY, EBUSY, ENOTDIR, EISDIR: return FinderShareError.conflict
    case ENOTSUP: return FinderShareError.unsupported
    default: return FinderShareError.io(String(cString: strerror(code)))
    }
}

private func check(_ value: Int32) throws {
    if value < 0 { throw failure() }
}

func childPath(_ parent: String, _ name: String) throws -> String {
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
        throw DeskError("Enter a single file or folder name.")
    }
    return parent == "/" ? "/" + name : parent + "/" + name
}

private func item(_ name: String, _ entry: DeskStat) -> FinderShareItem {
    FinderShareItem(name: name, isDirectory: (entry.mode & UInt32(S_IFMT)) == UInt32(S_IFDIR), size: UInt64(max(0, entry.size)),
                    modificationDate: Date(timeIntervalSince1970: Double(entry.mtime)))
}

final class NTFSSession: FinderShareVolume {
    private var engine: OpaquePointer?
    private var claim: DiskClaim?
    private let lock = NSRecursiveLock()
    #if BENCHMARK_TRACE
    var benchmarkImportPhase: ((String) -> Void)?
    var benchmarkCounters: DeskTraceCounters {
        lock.lock()
        defer { lock.unlock() }
        return engine.map { desk_trace_counters($0) } ?? DeskTraceCounters()
    }
    #endif
    let isReadOnly: Bool
    let source: String

    init(volume: Volume, readOnly: Bool) throws {
        let original = try VolumeService.same(volume)
        guard readOnly || original.mediumWritable == true else { throw DeskError("The selected media is write-protected or its write capability is unknown.") }
        guard original.mountPoint == nil || original.writable == false else {
            throw DeskError("Close files and unmount the existing writable volume before opening it in Open NTFS Desk.")
        }
        isReadOnly = readOnly
        source = "/dev/" + original.id
        // Request the per-device right while macOS still has its original mount.
        let access = try DeviceAccess(original, readOnly: readOnly)
        var displaced: Volume?
        do {
            displaced = try VolumeService.unmountForOpen(original)
            claim = try DiskClaim(original)
            let fd = try access.openDescriptor()
            do {
                guard try VolumeService.same(original).mountPoint == nil else { throw DeskError("Another process mounted the selected device.") }
            } catch { Darwin.close(fd); throw error }
            var code: Int32 = 0
            engine = desk_open_device(source, fd, readOnly ? 1 : 0, &code)
            guard engine != nil else {
                throw DeskError("The device opened, but the NTFS engine could not start a \(readOnly ? "read-only" : "read/write") session (\(String(cString: strerror(code)))). Check the filesystem and fully shut down Windows before retrying.")
            }
        } catch {
            claim = nil
            try VolumeService.restoreAfterFailedOpen(displaced, cause: error)
        }
    }

    init(image: URL, readOnly: Bool) throws {
        let path = image.resolvingSymlinksInPath()
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw DeskError("Choose a raw NTFS partition image file.") }
        try VolumeService.ensureDetached(path)
        isReadOnly = readOnly
        source = path.path
        var code: Int32 = 0
        engine = readOnly ? desk_open_readonly(source, &code) : desk_open(source, &code)
        guard engine != nil else {
            throw DeskError("Could not open \(source) for \(readOnly ? "reading" : "writing") (\(String(cString: strerror(code)))). Check the image’s permissions and filesystem.")
        }
    }

    func close() throws {
        lock.lock()
        defer { lock.unlock() }
        if let engine = engine {
            self.engine = nil
            let result = desk_close(engine), code = errno
            claim = nil
            if result < 0 { throw DeskError("NTFS close reported \(String(cString: strerror(code))). Verify the filesystem before further writes.") }
        }
    }

    deinit { try? close() }

    private func withEngine<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let engine = engine else { throw FinderShareError.io("Volume closed.") }
        return try body(engine)
    }

    struct Details {
        let label: String
        let bytes: Int64
        let freeBytes: Int64?
    }

    func volumeDetails() throws -> Details {
        try withEngine { engine in
            var details = DeskVolumeDetails()
            try check(desk_volume_details(engine, &details))
            let label = withUnsafePointer(to: &details.label) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: 513) {
                    String(validatingUTF8: $0)
                }
            }
            guard let label = label else { throw FinderShareError.io("The volume label is not valid UTF-8.") }
            return Details(label: label, bytes: details.bytes,
                           freeBytes: details.free_bytes >= 0 ? details.free_bytes : nil)
        }
    }

    func renameVolume(to label: String) throws {
        guard !label.contains("\0"), label.utf16.count <= 32 else {
            throw DeskError("Enter a volume label of at most 32 UTF-16 characters, without a NUL character.")
        }
        try withEngine { engine in
            try check(desk_rename_volume(engine, label))
        }
    }

    func attributes(at path: String) throws -> FinderShareItem {
        try withEngine { engine in
            var stat = DeskStat()
            try check(desk_stat(engine, path, &stat))
            return item((path as NSString).lastPathComponent, stat)
        }
    }

    func contentsOfDirectory(at path: String) throws -> [FinderShareItem] {
        final class Collector { var found = [FinderShareItem]() }
        return try withEngine { engine in
            let result = Collector()
            let status = desk_list(engine, path, { context, name, stat in
                guard let context = context, let name = name, let stat = stat, let text = String(validatingUTF8: name) else { return 1 }
                if text != "." && text != ".." {
                    Unmanaged<Collector>.fromOpaque(context).takeUnretainedValue().found.append(item(text, stat.pointee))
                }
                return 0
            }, Unmanaged.passUnretained(result).toOpaque())
            try check(status)
            return result.found
        }
    }

    func readFile(at path: String, offset: UInt64, count: Int) throws -> Data {
        try withEngine { engine in
            guard let offset = Int64(exactly: offset), count >= 0 else { throw FinderShareError.conflict }
            var data = Data(count: count)
            let n = data.withUnsafeMutableBytes { desk_read(engine, path, $0.baseAddress, count, offset) }
            guard n >= 0 else { throw failure() }
            data.count = n
            return data
        }
    }

    func createDirectory(at path: String) throws { try withEngine { try check(desk_mkdir($0, path)) } }

    func removeItem(at path: String) throws {
        try withEngine { engine in
            let target = try attributes(at: path)
            try check(desk_unlink(engine, path, target.isDirectory ? 1 : 0))
        }
    }

    func moveItem(at source: String, to destination: String, overwrite: Bool) throws {
        try withEngine { engine in
            if source == destination { _ = try attributes(at: source); return }
            if !overwrite { try check(desk_rename(engine, source, destination)); return }
            let old: FinderShareItem
            do { old = try attributes(at: destination) }
            catch FinderShareError.notFound { try check(desk_rename(engine, source, destination)); return }
            guard !old.isDirectory, !(try attributes(at: source)).isDirectory else { throw FinderShareError.conflict }
            let backup = try sibling(destination, kind: "previous")
            try check(desk_rename(engine, destination, backup))
            do { try check(desk_rename(engine, source, destination)) }
            catch {
                if desk_rename(engine, backup, destination) < 0 {
                    throw FinderShareError.io("Replace failed. Original content remains at \(backup).")
                }
                throw error
            }
            if desk_unlink(engine, backup, 0) < 0 { throw FinderShareError.io("File replaced. Earlier content remains at \(backup).") }
        }
    }

    private func sibling(_ path: String, kind: String) throws -> String {
        try childPath((path as NSString).deletingLastPathComponent, ".ntfsdesk-\(kind)-\(UUID().uuidString)")
    }

    func replaceFile(at path: String, stagedURL: URL) throws { try importFile(stagedURL, at: path, overwrite: true) }

    func importFile(_ url: URL, at destination: String, overwrite: Bool) throws {
        try withEngine { engine in
            let meta = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard meta.isRegularFile == true else { throw DeskError("Choose a regular file to import.") }
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            let stage = try sibling(destination, kind: "upload")
            try check(desk_create(engine, stage))
            do {
                var offset: Int64 = 0
                // The Finder queue can keep autoreleased FileHandle reads alive until
                // this entire import returns. Reuse one buffer for every chunk.
                let capacity = 256 * 1024
                let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
                defer { buffer.deallocate() }
                #if BENCHMARK_TRACE
                benchmarkImportPhase?("stage_copy_begin")
                #endif
                while true {
                    let count = Darwin.read(input.fileDescriptor, buffer, capacity)
                    if count < 0 && errno == EINTR { continue }
                    guard count >= 0 else { throw failure() }
                    if count == 0 { break }
                    var start = 0
                    while start < count {
                        let n = desk_write(engine, stage, buffer.advanced(by: start), count - start, offset)
                        guard n > 0 else { throw failure(n == 0 ? EIO : errno) }
                        start += n
                        offset += Int64(n)
                    }
                }
                #if BENCHMARK_TRACE
                benchmarkImportPhase?("promotion_begin")
                #endif
                try moveItem(at: stage, to: destination, overwrite: overwrite)
                #if BENCHMARK_TRACE
                benchmarkImportPhase?("promotion_end")
                #endif
            } catch {
                if desk_unlink(engine, stage, 0) < 0 && errno != ENOENT {
                    throw FinderShareError.io("Import failed. Incomplete upload remains at \(stage). \(error.localizedDescription)")
                }
                throw error
            }
        }
    }

    func exportFile(at path: String, to destination: URL) throws {
        try withEngine { _ in
            var current = Darwin.stat(), outputFile = Darwin.stat()
            if stat(source, &current) == 0 && stat(destination.path, &outputFile) == 0 &&
               current.st_dev == outputFile.st_dev && current.st_ino == outputFile.st_ino {
                throw DeskError("Choose a destination other than the active NTFS image.")
            }
            let stage = destination.deletingLastPathComponent().appendingPathComponent(".ntfsdesk-" + UUID().uuidString)
            let fd = Darwin.open(stage.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw failure() }
            defer { unlink(stage.path) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var offset: UInt64 = 0
            let size = try attributes(at: path).size
            while offset < size {
                let data = try readFile(at: path, offset: offset, count: Int(min(256 * 1024, size-offset)))
                guard !data.isEmpty else { throw FinderShareError.io("The file ended before its reported size.") }
                try output.write(contentsOf: data)
                offset += UInt64(data.count)
            }
            try output.synchronize()
            try output.close()
            // The save panel asks before replacing an existing destination.
            guard rename(stage.path, destination.path) == 0 else { throw failure() }
        }
    }
}
