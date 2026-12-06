import Foundation
import Darwin

enum ImageTools {
    static func binary(_ name: String) throws -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "Tools") else {
            throw DeskError("The app bundle is missing \(name). Rebuild Open NTFS Desk.")
        }
        return url.path
    }

    static func make(at url: URL, sizeMiB: Int, label: String) throws {
        let tool = try binary("mkntfs")
        guard sizeMiB >= 32, let size = Int64(exactly: sizeMiB), size <= Int64.max / 1048576 else {
            throw DeskError("Choose an image size of at least 32 MiB.")
        }
        guard !label.isEmpty, label.utf16.count <= 32, !label.contains("\0") else { throw DeskError("Enter an NTFS label up to 32 UTF-16 units long.") }
        let stage = url.deletingLastPathComponent().appendingPathComponent(".ntfsdesk-image-" + UUID().uuidString)
        let fd = Darwin.open(stage.path, O_CREAT | O_RDWR | O_EXCL, 0o600)
        guard fd >= 0 else { throw DeskError(String(cString: strerror(errno))) }
        defer { close(fd); unlink(stage.path) }
        guard ftruncate(fd, size * 1048576) == 0 else { throw DeskError(String(cString: strerror(errno))) }
        _ = try VolumeService.run(tool, ["-F", "-Q", "-L", label, stage.path])
        // An existing destination survives a canceled save or a failed format.
        guard link(stage.path, url.path) == 0 else { throw DeskError("Could not create the new image. Choose an unused filename on a filesystem supporting hard links. \(String(cString: strerror(errno)))") }
    }
}
