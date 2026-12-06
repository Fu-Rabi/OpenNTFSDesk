import Foundation
import DiskArbitration

/// A display record. Only `disk` carries VolumeService's existing device authority.
struct ManagerVolume: Identifiable {
    let id: String
    let name: String
    let bytes: Int64?
    let freeBytes: Int64?
    let mountPoint: String?
    let writable: Bool?
    let filesystem: String
    let isStartup: Bool
    let disk: Volume?

    static func image(_ url: URL) -> ManagerVolume {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return ManagerVolume(id: url.path, name: url.lastPathComponent,
                             bytes: (attributes?[.size] as? NSNumber)?.int64Value,
                             freeBytes: nil, mountPoint: nil, writable: nil,
                             filesystem: "NTFS image", isStartup: false, disk: nil)
    }

    static func inventory(inspectSerial: Bool = false) throws -> (volumes: [ManagerVolume], problems: [String]) {
        var problems = [String]()
        let external: [Volume]
        do {
            let snapshot = try VolumeService.inventory(inspectSerial: inspectSerial)
            external = snapshot.volumes
            problems.append(contentsOf: snapshot.problems)
        } catch {
            external = []
            problems.append("External NTFS volumes: \(error.localizedDescription)")
        }
        var volumes = [ManagerVolume]()
        var seen = Set<String>()
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsBrowsableKey,
                                       .volumeNameKey, .volumeTotalCapacityKey, .volumeIsReadOnlyKey]
        if let session = DASessionCreate(nil) {
            let root = URL(fileURLWithPath: "/", isDirectory: true)
            let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                                options: [.skipHiddenVolumes]) ?? []
            if mounted.isEmpty { problems.append("macOS did not return a mounted volume list.") }
            for url in [root] + mounted {
                let startup = url.path == "/"
                // These are implementation volumes of the startup system, not separate user disks.
                if !startup && (url.path == "/System/Volumes" || url.path.hasPrefix("/System/Volumes/")) { continue }
                let values = try? url.resourceValues(forKeys: keys)
                if !startup && (values?.volumeIsLocal != true || values?.volumeIsBrowsable != true) { continue }
                guard let daDisk = DADiskCreateFromVolumePath(nil, session, url as CFURL),
                      let bsd = DADiskGetBSDName(daDisk) else {
                    if startup { problems.append("Startup volume: macOS did not provide a disk identity.") }
                    continue
                }
                let id = String(cString: bsd)
                guard VolumeService.validDisk(id), !seen.contains(id) else { continue }
                let description = DADiskCopyDescription(daDisk) as? [String: Any] ?? [:]
                if description[kDADiskDescriptionVolumeNetworkKey as String] as? Bool == true { continue }
                let fs = description[kDADiskDescriptionVolumeKindKey as String] as? String
                if fs?.lowercased() == "webdav" { continue }
                let authority = external.first { $0.id == id }
                var info = [String: Any]()
                do { info = try VolumeService.plist(["info", "-plist", id]) }
                catch { problems.append("\(id): \(error.localizedDescription)") }
                let name = values?.volumeName
                    ?? (description[kDADiskDescriptionVolumeNameKey as String] as? String)
                    ?? authority?.name ?? id
                // APFS shares capacity across a container; a volume's allocation is not its capacity.
                let capacity = nonnegative(info["APFSContainerSize"])
                    ?? values?.volumeTotalCapacity.flatMap { $0 >= 0 ? Int64($0) : nil }
                    ?? nonnegative(info["TotalSize"])
                let writable = (info["WritableVolume"] as? Bool)
                    ?? values?.volumeIsReadOnly.map { !$0 }
                volumes.append(ManagerVolume(id: id, name: name, bytes: capacity,
                                             freeBytes: nonnegative(info["VolumeFreeSpace"])
                                                ?? nonnegative(info["APFSContainerFree"]),
                                             mountPoint: url.path, writable: writable,
                                             filesystem: (info["FilesystemType"] as? String) ?? fs ?? "Unknown",
                                             isStartup: startup, disk: authority))
                seen.insert(id)
            }
        } else {
            problems.append("macOS Disk Arbitration is unavailable; mounted disk identities could not be read.")
        }
        // Keep unmounted external NTFS devices available through the original service.
        for volume in external where !seen.contains(volume.id) {
            var free: Int64?
            var capacity: Int64? = volume.bytes > 0 ? volume.bytes : nil
            if volume.mountPoint != nil {
                do {
                    let info = try VolumeService.plist(["info", "-plist", volume.id])
                    free = nonnegative(info["VolumeFreeSpace"])
                    capacity = nonnegative(info["TotalSize"]) ?? capacity
                } catch { problems.append("\(volume.id): \(error.localizedDescription)") }
            }
            volumes.append(ManagerVolume(id: volume.id, name: volume.name, bytes: capacity,
                                         freeBytes: free, mountPoint: volume.mountPoint,
                                         writable: volume.writable, filesystem: volume.filesystem,
                                         isStartup: false, disk: volume))
            seen.insert(volume.id)
        }
        return (volumes, problems)
    }

    private static func nonnegative(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.int64Value >= 0 else { return nil }
        return number.int64Value
    }
}
