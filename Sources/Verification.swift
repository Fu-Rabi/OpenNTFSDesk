import Foundation

enum Verification {
    static func run(finder: Bool, device: Bool) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("NTFS-Desk-Check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let image = temp.appendingPathComponent("proof.img")
        let original = temp.appendingPathComponent("input")
        let exported = temp.appendingPathComponent("output")
        let bytes = Data((0..<300_017).map { UInt8(truncatingIfNeeded: $0 * 13) })
        try bytes.write(to: original)
        try ImageTools.make(at: image, sizeMiB: 64, label: "Desk Before")
        let session = try NTFSSession(image: image, readOnly: false)
        let before = try session.volumeDetails()
        guard before.label == "Desk Before", before.bytes > 0, let free = before.freeBytes,
              free > 0, free < before.bytes else { throw DeskError("Invalid NTFS label or allocation report.") }
        try session.renameVolume(to: "DeskCheck")
        try session.createDirectory(at: "/Proof")
        try session.importFile(original, at: "/Proof/証拠.bin", overwrite: false)
        try session.moveItem(at: "/Proof/証拠.bin", to: "/Proof/result.bin", overwrite: false)
        try session.exportFile(at: "/Proof/result.bin", to: exported)
        guard try Data(contentsOf: exported) == bytes else { throw DeskError("Export differs from import.") }
        if finder {
            let share = FinderMount(session) { method, status in fputs("\(method) \(status)\n", stderr) }
            let point = try await share.connect()
            do {
                let throughFinder = point.appendingPathComponent("Proof/result.bin")
                guard try Data(contentsOf: throughFinder) == bytes else { throw DeskError("Finder mount read differs.") }
                let copied = point.appendingPathComponent("Proof/from-finder.bin")
                try FileManager.default.copyItem(at: original, to: copied)
                guard try Data(contentsOf: copied) == bytes else { throw DeskError("Finder write differs.") }
                try await share.disconnect()
            } catch {
                // Keep the image and report unmount errors before releasing its session.
                try await share.disconnect()
                throw DeskError(String(reflecting: error as NSError))
            }
            guard try session.readFile(at: "/Proof/from-finder.bin", offset: 0, count: bytes.count) == bytes else { throw DeskError("Finder write failed NTFS readback.") }
        }
        try session.close()
        let ro = try NTFSSession(image: image, readOnly: true)
        guard try ro.contentsOfDirectory(at: "/Proof").contains(where: { $0.name == "result.bin" }),
              try ro.readFile(at: "/Proof/result.bin", offset: 0, count: bytes.count) == bytes else { throw DeskError("Reopen persistence failed.") }
        let after = try ro.volumeDetails()
        guard after.label == "DeskCheck", after.bytes == before.bytes, let remaining = after.freeBytes,
              remaining < free else { throw DeskError("NTFS label or allocation did not persist.") }
        var rejectedRename = false
        do { try ro.renameVolume(to: "Invalid Write") } catch { rejectedRename = true }
        guard rejectedRename else { throw DeskError("Read-only volume allowed rename.") }
        try ro.close()
        let data = try VolumeService.run(ImageTools.binary("ntfscat"), [image.path, "/Proof/result.bin"])
        guard data == bytes else { throw DeskError("NTFS-3G cross-check differs.") }
        if finder {
            guard try VolumeService.run(ImageTools.binary("ntfscat"), [image.path, "/Proof/from-finder.bin"]) == bytes else {
                throw DeskError("NTFS-3G cross-check of Finder write differs.")
            }
        }
        _ = try VolumeService.run(ImageTools.binary("ntfsfix"), ["-n", image.path])
        if device { try deviceCheck(image, bytes: bytes) }
        try FileManager.default.removeItem(at: temp)
        print("PASS: NTFS allocation, persistent volume rename, read-only rename rejection, format, Unicode import, rename, export, read-only reopen, independent readback and consistency check." + (finder ? " Finder filesystem mount read and write passed." : ""))
    }
    private static func deviceCheck(_ image: URL, bytes: Data) throws {
        let other = image.deletingLastPathComponent().appendingPathComponent("other.img")
        try FileManager.default.copyItem(at: image, to: other)
        let reply = try VolumeService.run("/usr/bin/hdiutil", ["attach", "-nomount", "-plist", "-imagekey", "diskimage-class=CRawDiskImage", image.path])
        // hdiutil may append a deprecation advisory after its XML on macOS 27.
        guard let end = reply.range(of: Data("</plist>".utf8)),
              let plist = try PropertyListSerialization.propertyList(from: Data(reply[..<end.upperBound]), format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let path = entities.first?["dev-entry"] as? String, path.hasPrefix("/dev/") else {
            throw DeskError("Could not identify the test attachment for " + image.path)
        }
        let id = String(path.dropFirst(5))
        func verifyAttachment() throws {
            let info = try VolumeService.run("/usr/bin/hdiutil", ["info", "-plist"])
            guard let p = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
                  let images = p["images"] as? [[String: Any]],
                  images.contains(where: { row in
                      guard let source = row["image-path"] as? String, let nodes = row["system-entities"] as? [[String: Any]] else { return false }
                      return URL(fileURLWithPath: source).resolvingSymlinksInPath() == image.resolvingSymlinksInPath() && nodes.contains { $0["dev-entry"] as? String == path }
                  }) else { throw DeskError("The disposable image identity changed.") }
        }
        do {
            try verifyAttachment()
            guard let v = try VolumeService.inventory().volumes.first(where: { $0.id == id && $0.name == "DeskCheck" && $0.mountPoint == nil }) else { throw DeskError("Could not discover the unmounted test volume.") }
            func expectRejectedDescriptor(_ fd: Int32, readOnly: Bool) throws {
                guard fd >= 0 else { throw DeskError("Could not obtain a test descriptor.") }
                var code: Int32 = 0
                if let handle = desk_open_device(path, fd, readOnly ? 1 : 0, &code) {
                    _ = desk_close(handle)
                    throw DeskError("The engine accepted a mismatched device descriptor.")
                }
                guard code == EINVAL, fcntl(fd, F_GETFD) == -1, errno == EBADF else {
                    throw DeskError("The engine did not reject and consume the mismatched descriptor.")
                }
            }
            try expectRejectedDescriptor(Darwin.open(other.path, O_RDONLY | O_CLOEXEC), readOnly: true)
            try expectRejectedDescriptor(DeviceAccess(v, readOnly: true).openDescriptor(), readOnly: false)
            let raw = try NTFSSession(volume: v, readOnly: false)
            do { try raw.moveItem(at: "/Proof/result.bin", to: "/Proof/device.bin", overwrite: false) }
            catch { try raw.close(); throw error }
            try raw.close()

            // Keep the engine busy on a different image so a real takeover of
            // this disposable native mount fails after claim and descriptor open.
            try verifyAttachment()
            _ = try VolumeService.run(VolumeService.diskutil, ["mount", "readOnly", id])
            let original = try VolumeService.same(v)
            guard original.mountPoint != nil, original.writable == false else { throw DeskError("Test requires the original read-only mount.") }
            let busy = try NTFSSession(image: other, readOnly: true)
            defer { try? busy.close() }
            do {
                let unexpected = try NTFSSession(volume: original, readOnly: false)
                try unexpected.close()
                throw DeskError("Another engine session was allowed to take over the test device.")
            } catch {
                guard error.localizedDescription.contains(String(cString: strerror(EBUSY))) else { throw error }
            }
            let restored = try VolumeService.same(original)
            guard restored.mountPoint != nil, restored.writable == false else { throw DeskError("The failed device open did not restore the original mount.") }
            try busy.close()
        } catch {
            try verifyAttachment()
            _ = try VolumeService.run("/usr/bin/hdiutil", ["detach", path])
            throw error
        }
        try verifyAttachment()
        _ = try VolumeService.run("/usr/bin/hdiutil", ["detach", path])
        guard try VolumeService.run(ImageTools.binary("ntfscat"), [image.path, "/Proof/device.bin"]) == bytes else { throw DeskError("Device write did not persist.") }
        print("PASS: Disk Arbitration discovery, exclusive claim, write, restoration of a displaced mount after a refused open, detach and independent readback on a disk-image device.")
    }

}
