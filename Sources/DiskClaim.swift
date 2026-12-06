import Foundation
import DiskArbitration

final class DiskClaim {
    private let session: DASession
    private let disk: DADisk
    private let queue = DispatchQueue(label: "local.ntfsdesk.claim")
    private final class Reply {
        let done = DispatchSemaphore(value: 0)
        var error: String?
    }

    init(_ volume: Volume) throws {
        guard let session = DASessionCreate(nil), let disk = DADiskCreateFromBSDName(nil, session, volume.id) else {
            throw DeskError("Disk Arbitration could not identify the selected device.")
        }
        self.session = session
        self.disk = disk
        DASessionSetDispatchQueue(session, queue)
        let reply = Reply()
        DADiskClaim(disk, 0, { _, _ in
            let answer = DADissenterCreate(nil, DAReturn(kDAReturnBusy), "The volume is open in Open NTFS Desk." as CFString)
            return Unmanaged.passRetained(answer)
        }, nil, { _, dissenter, context in
            let reply = Unmanaged<Reply>.fromOpaque(context!).takeUnretainedValue()
            if let dissenter = dissenter {
                reply.error = DADissenterGetStatusString(dissenter) as String? ?? "macOS refused the exclusive disk claim."
            }
            reply.done.signal()
        }, Unmanaged.passUnretained(reply).toOpaque())
        reply.done.wait()
        if let problem = reply.error { throw DeskError(problem) }
        guard try VolumeService.same(volume).mountPoint == nil else {
            DADiskUnclaim(disk)
            throw DeskError("Unmount the volume before opening it.")
        }
    }

    deinit {
        DADiskUnclaim(disk)
        DASessionSetDispatchQueue(session, nil)
    }
}
