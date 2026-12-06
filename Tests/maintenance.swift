import Foundation
import Darwin

@main struct MaintenanceCheck {
    static func main() {
        setbuf(stdout, nil)
        do { try run() } catch { fputs("FAIL: \(error.localizedDescription)\n", stderr); exit(1) }
    }
    static func run() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 4 else { throw DeskError("Usage: maintenance image partition wholeDisk") }
        let image = URL(fileURLWithPath: arguments[1]).resolvingSymlinksInPath()
        var partition = arguments[2], whole = arguments[3]
        func ownedAttachment() throws {
            let data = try VolumeService.run("/usr/bin/hdiutil", ["info", "-plist"])
            guard let p = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let images = p["images"] as? [[String: Any]],
                  images.contains(where: { row in
                      guard let path = row["image-path"] as? String,
                            let entities = row["system-entities"] as? [[String: Any]] else { return false }
                      return URL(fileURLWithPath: path).resolvingSymlinksInPath() == image &&
                          entities.contains { $0["dev-entry"] as? String == "/dev/" + partition } &&
                          entities.contains { $0["dev-entry"] as? String == "/dev/" + whole }
                  }) else { throw DeskError("Private fixture attachment identity does not match.") }
        }
        try ownedAttachment()
        guard let selected = try VolumeService.info(partition), selected.parent == whole,
              selected.name == "MaintSeed", selected.bytes == 64 * 1048576 else {
            throw DeskError("Not the expected freshly created test partition.")
        }
        func rejected(_ body: () throws -> String) throws {
            do { _ = try body() } catch { print("PASS refusal: \(error.localizedDescription)"); return }
            throw DeskError("An invalid maintenance request was accepted.")
        }
        try rejected { try VolumeMaintenance.format(selected, confirmation: "wrong", label: "NoChange") }
        try rejected { try VolumeMaintenance.repair(selected, confirmation: "wrong") }
        try rejected { try VolumeMaintenance.format(selected, confirmation: selected.id, label: "") }
        try rejected { try VolumeMaintenance.format(selected, confirmation: selected.id, label: String(repeating: "x", count: 33)) }
        guard try VolumeService.same(selected).name == "MaintSeed" else { throw DeskError("A refused operation changed the label.") }
        try ownedAttachment()
        print(try VolumeMaintenance.format(selected, confirmation: selected.id, label: "MaintenanceNew"))
        // Disk Arbitration caches the previous label until the media is reprobed.
        // Reattach only this owned fixture, then verify the on-disk label independently.
        try ownedAttachment()
        _ = try VolumeService.run("/usr/bin/hdiutil", ["detach", "/dev/" + whole])
        let attachment = try VolumeService.run("/usr/bin/hdiutil", ["attach", "-nomount", "-plist", "-imagekey", "diskimage-class=CRawDiskImage", image.path])
        guard let end = attachment.range(of: Data("</plist>".utf8)),
              let p = try PropertyListSerialization.propertyList(from: Data(attachment[..<end.upperBound]), format: nil) as? [String: Any],
              let entities = p["system-entities"] as? [[String: Any]],
              let partPath = entities.first(where: { $0["volume-kind"] as? String == "ntfs" })?["dev-entry"] as? String,
              let wholePath = entities.first(where: { $0["content-hint"] as? String == "FDisk_partition_scheme" })?["dev-entry"] as? String else { throw DeskError("Could not reidentify own reprobed fixture.") }
        partition = String(partPath.dropFirst(5)); whole = String(wholePath.dropFirst(5))
        try ownedAttachment()
        guard let formatted = try VolumeService.info(partition), formatted.parent == whole else { throw DeskError("Formatted partition could not be reprobed.") }
        print("Observed new label after reprobe: \(formatted.name)")
        guard formatted.name == "MaintenanceNew" else { throw DeskError("Fresh format label could not be verified.") }
        try ownedAttachment()
        print(try VolumeMaintenance.repair(formatted, confirmation: formatted.id))
        try ownedAttachment()
        _ = try VolumeService.run("/usr/bin/hdiutil", ["detach", "/dev/" + whole])
        print("PASS format, new label, limited repair and private attachment cleanup")
    }
}
