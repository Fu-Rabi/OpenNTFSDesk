import Foundation
import Darwin

final class FinderMount {
    private let share: FinderShare
    private let temporaryDirectory: URL
    private let volumeName: String
    private(set) var folder: URL?
    private var mountID: fsid_t?

    init(_ session: FinderShareVolume, name: String = "Open NTFS Desk",
         temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         diagnostics: ((String, Int) -> Void)? = nil) {
        self.temporaryDirectory = temporaryDirectory
        volumeName = name.isEmpty ? "Open NTFS Desk" : name
        share = FinderShare(volume: session, diagnostics: diagnostics)
    }

    #if BENCHMARK_TRACE
    // Configure before connect(), then read the high-water mark after disconnect().
    func traceRequests(_ factory: @escaping (String, String, UInt64) -> DAVRequestProbe?) {
        share.makeRequestProbe = factory
    }
    var peakActiveStagedBytes: UInt64 { share.peakActiveStagedBytes }
    #endif

    func connect() async throws -> URL {
        let url: URL = try await withCheckedThrowingContinuation { continuation in
            share.start { continuation.resume(with: $0) }
        }
        do {
            let mountPoint = temporaryDirectory.appendingPathComponent("Open NTFS Desk " + UUID().uuidString)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                _ = try VolumeService.run("/sbin/mount_webdav", ["-v", volumeName, url.absoluteString, mountPoint.path])
            } catch {
                _ = rmdir(mountPoint.path)
                // The URL is a local session credential. Do not expose mount diagnostics containing it.
                throw DeskError("macOS could not mount the Finder share. The in-app file browser is available.")
            }
            guard let record = try mountRecord(at: mountPoint) else {
                _ = rmdir(mountPoint.path)
                throw DeskError("macOS did not confirm the new Finder mount.")
            }
            folder = mountPoint
            mountID = record.f_fsid
            return mountPoint
        } catch {
            await stop()
            throw error
        }
    }

    private func mountRecord(at point: URL) throws -> statfs? {
        var status = statfs()
        if statfs(point.path, &status) != 0 {
            if errno == ENOENT { return nil }
            throw DeskError("Could not inspect the Finder mount.")
        }
        let mounted = withUnsafePointer(to: &status.f_mntonname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard URL(fileURLWithPath: mounted).resolvingSymlinksInPath().path == point.resolvingSymlinksInPath().path else { return nil }
        let fsType = withUnsafePointer(to: &status.f_fstypename) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
        }
        guard fsType == "webdav" else { throw DeskError("Another filesystem occupies the Finder mount location.") }
        return status
    }

    func isMounted() throws -> Bool {
        guard let point = folder, let record = try mountRecord(at: point) else { return false }
        guard let expected = mountID, expected.val.0 == record.f_fsid.val.0, expected.val.1 == record.f_fsid.val.1 else {
            throw DeskError("The Finder mount at this location changed. Open NTFS Desk could not confirm ownership.")
        }
        return true
    }

    func disconnect() async throws {
        if let point = folder {
            if try isMounted() {
                do { _ = try VolumeService.run("/sbin/umount", [point.path]) }
                catch {
                    // Disk Arbitration can ask clients such as Quick Look to release the share.
                    if try isMounted() {
                        _ = try? VolumeService.run(VolumeService.diskutil, ["unmount", point.path])
                    }
                }
                guard try !isMounted() else { throw DeskError("Finder could not release this mount. Close files or previews using it, then try Unmount again.") }
            }
            _ = rmdir(point.path)
            folder = nil
            mountID = nil
        }
        await stop()
    }

    private func stop() async {
        await withCheckedContinuation { continuation in share.stop { continuation.resume() } }
    }
}
