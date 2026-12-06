import Darwin
import Foundation
import Security

// The only privileged executable in this path is Apple's authopen. Its right
// names one device and access mode. NTFS parsing and Finder run as the user.
final class DeviceAccess {
    private let path: String
    private let flags: Int32
    private var authorization: AuthorizationRef?

    init(_ volume: Volume, readOnly: Bool) throws {
        guard VolumeService.validDisk(volume.id), volume.mediaID != nil else {
            throw DeskError("The selected NTFS device could not be identified.")
        }
        path = "/dev/" + volume.id
        flags = readOnly ? O_RDONLY : O_RDWR
        if access(path, readOnly ? R_OK : R_OK | W_OK) != 0 { try authorize() }
    }

    deinit {
        if let authorization = authorization { AuthorizationFree(authorization, []) }
    }

    private func authorize() throws {
        let right = "sys.openfile." + (flags == O_RDONLY ? "readonly." : "readwrite.") + path
        let status = right.withCString { name -> OSStatus in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) {
                var rights = AuthorizationRights(count: 1, items: $0)
                return AuthorizationCreate(&rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], &authorization)
            }
        }
        if status == errAuthorizationCanceled { throw DeskError("Device access was cancelled.") }
        guard status == errAuthorizationSuccess, authorization != nil else {
            throw DeskError("macOS declined administrator authorization for the selected NTFS device (\(status)).")
        }
    }

    func openDescriptor() throws -> Int32 {
        if authorization == nil {
            let fd = Darwin.open(path, flags | O_CLOEXEC | O_NOFOLLOW)
            if fd >= 0 { return fd }
            let code = errno
            guard code == EACCES || code == EPERM else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            try authorize()
        }
        var form = AuthorizationExternalForm()
        guard let authorization = authorization,
              AuthorizationMakeExternalForm(authorization, &form) == errAuthorizationSuccess else {
            throw DeskError("macOS could not pass the selected device authorization to authopen.")
        }
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw DeskError("Could not create the device authorization channel.")
        }
        defer { Darwin.close(pair[0]) }
        let sender = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        guard fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0 else {
            throw DeskError("Could not isolate the device authorization channel.")
        }
        let input = Pipe(), diagnostics = Pipe(), broker = Process()
        // authopen consumes one fixed-size external form from stdin.
        try withUnsafeBytes(of: &form) { try input.fileHandleForWriting.write(contentsOf: Data($0)) }
        try input.fileHandleForWriting.close()
        broker.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        broker.arguments = ["-extauth", "-stdoutpipe", "-o", String(flags), path]
        broker.standardInput = input
        broker.standardOutput = sender
        broker.standardError = diagnostics
        try broker.run()
        try sender.close()
        let fd = desk_receive_device_fd(pair[0])
        let message = diagnostics.fileHandleForReading.readDataToEndOfFile()
        broker.waitUntilExit()
        guard fd >= 0, broker.terminationStatus == 0 else {
            if fd >= 0 { Darwin.close(fd) }
            let detail = String(decoding: message.prefix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DeskError("macOS could not open the selected NTFS device. Check Open NTFS Desk’s Removable Volumes permission in System Settings. " + (detail.isEmpty ? "authopen exited with status \(broker.terminationStatus)." : detail))
        }
        return fd
    }
}
