import Darwin
import Foundation

// Invoked by benchmark-direct.py in its private fixture directory.
@main struct DirectControl {
    static let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    static let image = directory.appendingPathComponent("volume.img")
    static let bulk = "/bulk.bin"
    static var ms = [String: Double]()

    static func timed<T>(_ name: String, _ operation: () throws -> T) rethrows -> T {
        let start = DispatchTime.now().uptimeNanoseconds
        defer { ms[name] = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        return try operation()
    }

    static func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    static func run(_ mode: String) throws -> [String: Any] {
        if mode == "offset" {
            // Read patch bytes outside the timed storage operations.
            let offsets = try JSONDecoder().decode([Int64].self, from: Data(contentsOf: file("offsets.json")))
            let input = try FileHandle(forReadingFrom: file("patched.bin"))
            defer { try? input.close() }
            let chunks = try offsets.map { offset -> Data in
                try input.seek(toOffset: UInt64(offset))
                guard let data = try input.read(upToCount: 4096), data.count == 4096 else {
                    throw DeskError("Incomplete reference block.")
                }
                return data
            }
            // Use only the regular detached image generated in the worker's directory.
            let meta = try FileManager.default.attributesOfItem(atPath: image.path)
            guard meta[.type] as? FileAttributeType == .typeRegular else { throw DeskError("Expected regular image.") }
            try VolumeService.ensureDetached(image)
            var code: Int32 = 0
            guard let engine = timed("open", { desk_open(image.path, &code) }) else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            do {
                try timed("edit") {
                    for (offset, data) in zip(offsets, chunks) {
                        try data.withUnsafeBytes { buf in
                            var done = 0
                            while done < buf.count {
                                let n = desk_write(engine, bulk, buf.baseAddress!.advanced(by: done),
                                                   buf.count - done, offset + Int64(done))
                                guard n > 0 else { throw DeskError("Offset write failed (errno \(errno)).") }
                                done += n
                            }
                        }
                    }
                }
            } catch {
                _ = desk_close(engine)
                throw error
            }
            guard timed("close", { desk_close(engine) }) == 0 else { throw DeskError("Offset flush failed.") }
            return ["logical_write_bytes": offsets.count * 4096]
        }

        let session = try timed("open") { try NTFSSession(image: image, readOnly: mode == "inspect") }
        switch mode {
        case "seed":
            try timed("import") { try session.importFile(file("original.bin"), at: bulk, overwrite: false) }
            try session.createDirectory(at: "/Small")
            let files = try FileManager.default.contentsOfDirectory(atPath: file("small").path).sorted()
            for name in files { try session.importFile(file("small/" + name), at: "/Small/" + name, overwrite: false) }
        case "staged":
            try timed("edit") { try session.replaceFile(at: bulk, stagedURL: file("patched.bin")) }
        case "inspect":
            let names = try timed("list") { try session.contentsOfDirectory(at: "/Small").map(\.name) }
            let expected = try FileManager.default.contentsOfDirectory(atPath: file("small").path)
            guard names.sorted() == expected.sorted() else { throw DeskError("Directory entries changed.") }
            try timed("export") { try session.exportFile(at: bulk, to: file("export.bin")) }
        case "enospc":
            try session.importFile(file("original.bin"), at: bulk, overwrite: false)
            do {
                try session.replaceFile(at: bulk, stagedURL: file("too-large.bin"))
                throw DeskError("Oversized staged overwrite unexpectedly succeeded.")
            } catch FinderShareError.io(let message) {
                guard message == String(cString: strerror(ENOSPC)) else { throw FinderShareError.io(message) }
            }
            let original = try Data(contentsOf: file("original.bin"))
            guard try session.readFile(at: bulk, offset: 0, count: original.count) == original,
                  try session.contentsOfDirectory(at: "/").map(\.name) == ["bulk.bin"] else {
                throw DeskError("Original contents or staging cleanup changed after ENOSPC.")
            }
            do {
                try session.close()
                throw DeskError("Tainted session incorrectly reported clean close.")
            } catch let error as DeskError where error.detail.contains(String(cString: strerror(EIO))) {
                // An I/O error during a write keeps the volume dirty.
            }
            for readOnly in [true, false] {
                var code: Int32 = 0
                let reopened = readOnly ? desk_open_readonly(image.path, &code) : desk_open(image.path, &code)
                if let reopened = reopened {
                    _ = desk_close(reopened)
                    throw DeskError("Dirty image reopened.")
                }
                guard code == EIO else { throw DeskError("Unexpected dirty reopen errno \(code).") }
            }
            return ["target_errno": ENOSPC, "close_errno": EIO, "old_data_visible": true,
                    "stage_removed": true, "dirty_reopen_refused_rw_and_ro": true]
        default: throw DeskError("Unknown direct test operation.")
        }
        try timed("close") { try session.close() }
        return [:]
    }

    static func main() {
        do {
            guard CommandLine.arguments.count == 2 else { throw DeskError("Expected one test operation.") }
            var result = try run(CommandLine.arguments[1])
            result["timing_ms"] = ms
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            result["peak_rss_bytes"] = usage.ru_maxrss
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
