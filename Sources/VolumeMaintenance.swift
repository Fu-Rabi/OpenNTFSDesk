import Foundation

/// Explicit maintenance of an existing external NTFS partition, never a whole disk.
/// Call with the desktop/Finder session closed; Disk Arbitration arbitrates other owners.
enum VolumeMaintenance {
    private struct Geometry: Equatable {
        let identity: UInt64
        let parent: String
        let bytes: Int64
        let sectorBytes: Int64
        let offsetBytes: Int64
    }

    private static func geometry(_ volume: Volume) throws -> Geometry {
        let live = try VolumeService.same(volume)
        let record = try VolumeService.plist(["info", "-plist", live.id])
        guard VolumeService.validDisk(live.id),
              live.id.range(of: #"^disk[0-9]+s[0-9]+$"#, options: .regularExpression) != nil,
              record["DeviceIdentifier"] as? String == live.id,
              record["DeviceNode"] as? String == "/dev/" + live.id,
              record["WholeDisk"] as? Bool == false,
              record["PartitionMapPartition"] as? Bool == true,
              record["Internal"] as? Bool == false,
              record["WritableMedia"] as? Bool == true,
              let fs = record["FilesystemType"] as? String,
              VolumeService.fsTypes.contains(fs.lowercased()),
              let identity = live.mediaID,
              let parent = record["ParentWholeDisk"] as? String,
              parent != live.id, parent == live.parent, VolumeService.validDisk(parent),
              let bytes = record["TotalSize"] as? Int64, bytes > 0,
              let sector = record["DeviceBlockSize"] as? Int64,
              [Int64(512), 1024, 2048, 4096].contains(sector),
              let offset = record["PartitionMapPartitionOffset"] as? Int64, offset > 0,
              bytes % sector == 0, offset % sector == 0, offset / sector <= Int64(UInt32.max) else {
            throw DeskError("Maintenance requires the same writable external NTFS partition, with known partition geometry. Whole disks and unknown media are refused.")
        }
        guard try VolumeService.same(volume).mediaID == identity else {
            throw DeskError("The partition changed while its geometry was being checked.")
        }
        return Geometry(identity: identity, parent: parent, bytes: bytes, sectorBytes: sector, offsetBytes: offset)
    }

    private static func confirmed(_ volume: Volume, confirmation: String) throws {
        guard confirmation == volume.id else {
            throw DeskError("Type the exact partition identifier \(volume.id) to confirm this operation.")
        }
    }

    private static func perform(_ volume: Volume, tool: String, arguments: (Geometry) -> [String]) throws -> String {
        let executable = try ImageTools.binary(tool)
        let checker = try ImageTools.binary("ntfsfix")
        let before = try geometry(volume)
        try VolumeService.unmount(volume)
        let claim = try DiskClaim(volume)
        return try withExtendedLifetime(claim) {
            let ready = try geometry(volume)
            guard ready == before, try VolumeService.same(volume).mountPoint == nil else {
                throw DeskError("The selected partition changed or became mounted. Maintenance was stopped.")
            }
            let output = try VolumeService.run(executable, arguments(ready))
            guard try geometry(volume) == ready, try VolumeService.same(volume).mountPoint == nil else {
                throw DeskError("The tool finished, but the partition changed before verification. Refresh and inspect it before further use.")
            }
            let inspection = try VolumeService.run(checker, ["-n", "/dev/" + volume.id])
            return String(decoding: output + inspection, as: UTF8.self)
        }
    }

    /// Destroys the selected partition's existing contents. Leaves its partition map intact.
    static func format(_ volume: Volume, confirmation: String, label: String) throws -> String {
        try confirmed(volume, confirmation: confirmation)
        guard !label.isEmpty, label.utf16.count <= 32, !label.contains("\0") else {
            throw DeskError("Enter a nonempty NTFS label of at most 32 UTF-16 units.")
        }
        return try perform(volume, tool: "mkntfs") { geometry in
            ["-Q", "-L", label, "-s", String(geometry.sectorBytes),
             "-p", String(geometry.offsetBytes / geometry.sectorBytes),
             "/dev/" + volume.id, String(geometry.bytes / geometry.sectorBytes)]
        }
    }

    /// Upstream ntfsfix only: basic inconsistencies/journal handling and Windows check scheduling.
    /// It is not chkdsk. No force, clear-dirty, or bad-sector-reset switches are used.
    static func repair(_ volume: Volume, confirmation: String) throws -> String {
        try confirmed(volume, confirmation: confirmation)
        return try perform(volume, tool: "ntfsfix") { _ in ["/dev/" + volume.id] }
    }
}
