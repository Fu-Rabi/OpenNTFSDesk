import Foundation
import DiskArbitration
import IOKit
import Darwin

struct DeskError: LocalizedError {
    let detail: String
    init(_ detail: String) { self.detail = detail }
    var errorDescription: String? { detail }
}

struct Volume: Identifiable, Codable {
    let id: String
    let mediaID: UInt64?
    let name: String
    let bytes: Int64
    let mountPoint: String?
    let writable: Bool?
    let parent: String?
    let filesystem: String
    let mediumWritable: Bool?
    // App preferences stay out of the established CLI JSON representation.
    var preferenceID: String? = nil
    private enum CodingKeys: String, CodingKey {
        case id, mediaID, name, bytes, mountPoint, writable, parent, filesystem, mediumWritable
    }
    var state: String {
        guard mountPoint != nil else { return "Unmounted" }
        switch writable {
        case true: return "Read & write"
        case false: return "Read-only"
        default: return "Mounted"
        }
    }
}

struct Snapshot {
    let volumes: [Volume]
    let problems: [String]
}

struct VolumeService {
    static let diskutil = "/usr/sbin/diskutil"
    static let fsTypes: Set<String> = ["ntfs", "ntfs4mac", "ufsd_ntfs", "tuxera_ntfs", "fusefs_txantfs"]

    static func run(_ tool: String, _ args: [String]) throws -> Data {
        let task = Process(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = args
        task.standardOutput = output
        task.standardError = output
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let diagnostic = object?["ErrorMessage"] as? String ?? String(decoding: data.prefix(2400), as: UTF8.self)
            throw DeskError(diagnostic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "\(task.executableURL!.lastPathComponent) exited with status \(task.terminationStatus)." : diagnostic)
        }
        return data
    }

    static func plist(_ args: [String]) throws -> [String: Any] {
        let data = try run(diskutil, args)
        guard let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DeskError("macOS returned an unreadable disk record.")
        }
        return result
    }

    static func validDisk(_ id: String) -> Bool {
        id.range(of: #"^disk[0-9]+(?:s[0-9]+)*$"#, options: .regularExpression) != nil
    }

    static func mediaID(_ id: String) -> UInt64? {
        guard let session = DASessionCreate(nil), let disk = DADiskCreateFromBSDName(nil, session, id) else { return nil }
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var value: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &value) == KERN_SUCCESS ? value : nil
    }

    static func decode(_ p: [String: Any], id: String, identity: UInt64?) -> Volume? {
        guard validDisk(id), p["DeviceIdentifier"] as? String == id, p["Internal"] as? Bool == false,
              let fs = p["FilesystemType"] as? String, fsTypes.contains(fs.lowercased()) else { return nil }
        let path = p["MountPoint"] as? String
        let name = p["VolumeName"] as? String
        let parent = p["ParentWholeDisk"] as? String ?? ((p["WholeDisk"] as? Bool == true) ? id : nil)
        var volume = Volume(id: id, mediaID: identity, name: name?.isEmpty == false ? name! : id,
                      bytes: p["TotalSize"] as? Int64 ?? 0, mountPoint: path?.hasPrefix("/") == true ? path : nil,
                      writable: p["WritableVolume"] as? Bool, parent: parent.flatMap { validDisk($0) ? $0 : nil },
                      filesystem: fs, mediumWritable: p["WritableMedia"] as? Bool)
        if identity != nil {
            for key in ["DiskUUID", "VolumeUUID"] {
                if let source = p[key] as? String, let uuid = UUID(uuidString: source) {
                    volume.preferenceID = "uuid:" + uuid.uuidString.lowercased()
                    break
                }
            }
        }
        return volume
    }

    static func info(_ id: String, inspectSerial: Bool = false) throws -> Volume? {
        let before = mediaID(id)
        let p = try plist(["info", "-plist", id])
        guard var volume = decode(p, id: id, identity: before == mediaID(id) ? before : nil) else { return nil }
        if inspectSerial, volume.preferenceID == nil, let identity = volume.mediaID {
            volume.preferenceID = serialPreferenceID(id, identity: identity, bytes: volume.bytes)
        }
        // The preference is only valid for the same media observed before metadata/read access.
        if volume.mediaID != mediaID(id) { return nil }
        return volume
    }

    private static func serialPreferenceID(_ id: String, identity: UInt64, bytes: Int64) -> String? {
        guard validDisk(id), mediaID(id) == identity else { return nil }
        // This fallback is reached only after external NTFS classification. Never follow a
        // replacement symlink, and never open a raw device for writing or filesystem repair.
        let fd = Darwin.open("/dev/" + id, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var stat = Darwin.stat()
        guard fstat(fd, &stat) == 0, (stat.st_mode & S_IFMT) == S_IFBLK else { return nil }
        var boot = [UInt8](repeating: 0, count: 4096)
        let count = boot.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count >= 512, mediaID(id) == identity,
              Array(boot[3..<11]) == Array("NTFS    ".utf8),
              boot[510] == 0x55, boot[511] == 0xaa,
              (boot[0] == 0xeb && boot[2] == 0x90) || boot[0] == 0xe9 else { return nil }
        let sectorBytes = Int(boot[11]) | Int(boot[12]) << 8
        let clusterSectors = Int(boot[13])
        guard [512, 1024, 2048, 4096].contains(sectorBytes), count >= sectorBytes,
              clusterSectors > 0, clusterSectors <= 128,
              clusterSectors & (clusterSectors - 1) == 0,
              boot[14] == 0, boot[15] == 0, boot[16] == 0 else { return nil }
        func uint64(at offset: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(boot[offset + $1]) << ($1 * 8) }
        }
        let sectors = uint64(at: 40), serial = uint64(at: 72)
        guard sectors >= UInt64(clusterSectors), bytes > 0,
              sectors <= UInt64(bytes) / UInt64(sectorBytes),
              uint64(at: 48) < sectors / UInt64(clusterSectors),
              uint64(at: 56) < sectors / UInt64(clusterSectors),
              serial != 0, serial != UInt64.max else { return nil }
        return String(format: "ntfs-serial:%016llx", serial)
    }

    static func inventory(inspectSerial: Bool = false) throws -> Snapshot {
        guard let ids = try plist(["list", "-plist", "external"])["AllDisks"] as? [String] else {
            throw DeskError("macOS did not return an external disk list.")
        }
        var volumes = [Volume](), problems = [String]()
        for id in ids where validDisk(id) {
            do { if let volume = try info(id, inspectSerial: inspectSerial) { volumes.append(volume) } }
            catch { problems.append("\(id): \(error.localizedDescription)") }
        }
        return Snapshot(volumes: volumes, problems: problems)
    }

    static func same(_ previous: Volume) throws -> Volume {
        guard let identity = previous.mediaID, let now = try info(previous.id), now.mediaID == identity else {
            throw DeskError("The selected volume has changed. Refresh and select it again.")
        }
        return now
    }


    static func unmount(_ volume: Volume) throws {
        let current = try same(volume)
        if current.mountPoint != nil {
            _ = try run(diskutil, ["unmount", current.id])
        }
        guard try same(current).mountPoint == nil else { throw DeskError("macOS still has this volume mounted.") }
    }

    static func unmountForOpen(_ original: Volume) throws -> Volume? {
        let current = try same(original)
        guard let point = current.mountPoint else { return nil }
        guard current.writable == false, point == original.mountPoint else {
            throw DeskError("The existing mount changed while authorizing access. Refresh and select the volume again.")
        }
        _ = try run(diskutil, ["unmount", current.id])
        return current
    }

    static func restoreAfterFailedOpen(_ displaced: Volume?, cause: Error) throws -> Never {
        guard let original = displaced else { throw cause }
        do {
            let current = try same(original)
            if current.mountPoint == nil {
                _ = try run(diskutil, ["mount", "readOnly", current.id])
            }
            let restored = try same(original)
            guard restored.mountPoint != nil, restored.writable == false else {
                throw DeskError("macOS did not confirm a read-only mount.")
            }
        } catch {
            throw DeskError("\(cause.localizedDescription)\nThe original macOS mount could not be confirmed. \(error.localizedDescription)")
        }
        throw DeskError("\(cause.localizedDescription)\nThe volume is available again through its original read-only macOS mount.")
    }

    static func eject(_ volume: Volume) throws {
        let current = try same(volume)
        guard let parent = current.parent else { throw DeskError("The enclosing disk is unknown.") }
        _ = try run(diskutil, ["eject", parent])
    }

    static func ensureDetached(_ image: URL) throws {
        let data = try run("/usr/bin/hdiutil", ["info", "-plist"])
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else {
            throw DeskError("Could not verify whether macOS already has this image attached.")
        }
        let selected = try FileManager.default.attributesOfItem(atPath: image.resolvingSymlinksInPath().path)
        for record in images {
            guard let path = record["image-path"] as? String,
                  let other = try? FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: path).resolvingSymlinksInPath().path) else { continue }
            if selected[.systemFileNumber] as? NSNumber == other[.systemFileNumber] as? NSNumber,
               selected[.systemNumber] as? NSNumber == other[.systemNumber] as? NSNumber {
                throw DeskError("This image is attached to macOS. Select its volume in the device list or eject the image first.")
            }
        }
    }
}
