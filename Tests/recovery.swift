import Darwin
import Foundation

@main private enum RecoveryChecks {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DeskError(message) }
    }

    static func main() {
        do { try run() }
        catch { fputs("FAIL: \(error.localizedDescription)\n", stderr); exit(1) }
    }

    static func run() throws {
        // recovery.sh owns this working directory and prepares the blank image.
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let image = root.appendingPathComponent("fixture.ntfs")
        let input = root.appendingPathComponent("payload")
        let old = Data("previous verified contents".utf8)
        let new = Data((0..<310_001).map { UInt8(truncatingIfNeeded: $0) })
        for mode in ["short-write", "zero-write", "backup", "promotion", "cleanup"] {
            let directory = "/" + mode
            let path = directory + "/destination"
            let session = try NTFSSession(image: image, readOnly: false)
            try session.createDirectory(at: directory)
            try old.write(to: input)
            try session.importFile(input, at: path, overwrite: false)
            try new.write(to: input)
            arm_desk_fault(mode)
            var importError: Error?
            do { try session.replaceFile(at: path, stagedURL: input) }
            catch { importError = error }
            let committed = ["short-write", "cleanup"].contains(mode)
            try check((importError == nil) == (mode == "short-write"), "Incorrect replace result: " + mode)
            try session.close()
            let reader = try NTFSSession(image: image, readOnly: true)
            let entries = try reader.contentsOfDirectory(at: directory)
            let visible = try reader.readFile(at: path, offset: 0, count: new.count + 1)
            try check(visible == (committed ? new : old), "Incorrect destination: " + mode)
            try check(entries.count == (mode == "cleanup" ? 2 : 1), "Unexpected recovery artifacts: " + mode)
            if mode == "cleanup" {
                guard let backup = entries.first(where: { $0.name.hasPrefix(".ntfsdesk-previous-") }) else {
                    throw DeskError("The prior copy is missing.")
                }
                let recoveryPath = directory + "/" + backup.name
                let saved = try reader.readFile(at: recoveryPath, offset: 0, count: old.count + 1)
                try check(saved == old && importError?.localizedDescription.contains(recoveryPath) == true,
                          "Earlier content or recovery location differs.")
            }
            try reader.close()
            print("PASS", mode)
        }
        for mode in ["first-sync", "last-sync"] {
            let copy = root.appendingPathComponent(mode + ".ntfs")
            try FileManager.default.copyItem(at: image, to: copy)
            let session = try NTFSSession(image: copy, readOnly: false)
            try session.importFile(input, at: "/flush-witness", overwrite: false)
            arm_desk_fault(mode)
            var closeError: Error?
            do { try session.close() } catch { closeError = error }
            try check(closeError != nil, "Failed device sync reported success: " + mode)
            try session.close()  // close consumes the handle even on error
            for readOnly in [true, false] {
                var code: Int32 = 0
                let handle = readOnly ? desk_open_readonly(copy.path, &code) : desk_open(copy.path, &code)
                if let handle = handle { _ = desk_close(handle) }
                try check(handle == nil && code == EIO, "Dirty reopen accepted after " + mode)
            }
            print("PASS", mode)
        }
    }
}
