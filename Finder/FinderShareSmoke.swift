// Standalone disposable-directory integration harness. Compile explicitly with
// FinderShare.swift; do not include this @main file in the application target.
import Foundation
import Darwin

private final class DirectoryVolume: FinderShareVolume {
    let isReadOnly = false
    let root: URL
    init(_ root: URL) { self.root = root }
    private func url(_ path: String) -> URL { root.appendingPathComponent(String(path.dropFirst())) }
    private func translate<T>(_ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { throw FinderShareError.notFound }
            throw error
        }
    }
    func attributes(at path: String) throws -> FinderShareItem {
        try translate {
            let values = try url(path).resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            return FinderShareItem(name: path == "/" ? "Desk smoke" : url(path).lastPathComponent, isDirectory: values.isDirectory ?? false, size: UInt64(values.fileSize ?? 0), modificationDate: values.contentModificationDate ?? Date(timeIntervalSince1970: 0))
        }
    }
    func contentsOfDirectory(at path: String) throws -> [FinderShareItem] {
        try translate { try FileManager.default.contentsOfDirectory(atPath: url(path).path).sorted().map { try attributes(at: path == "/" ? "/" + $0 : path + "/" + $0) } }
    }
    func readFile(at path: String, offset: UInt64, count: Int) throws -> Data {
        try translate {
            let handle = try FileHandle(forReadingFrom: url(path))
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count) ?? Data()
        }
    }
    func replaceFile(at path: String, stagedURL: URL) throws {
        try translate {
            let data = try Data(contentsOf: stagedURL)
            try data.write(to: url(path), options: .atomic)
        }
    }
    func createDirectory(at path: String) throws { try FileManager.default.createDirectory(at: url(path), withIntermediateDirectories: false) }
    func removeItem(at path: String) throws { try translate { try FileManager.default.removeItem(at: url(path)) } }
    func moveItem(at path: String, to destination: String, overwrite: Bool) throws {
        if FileManager.default.fileExists(atPath: url(destination).path) {
            guard overwrite else { throw FinderShareError.conflict }
            try FileManager.default.removeItem(at: url(destination))
        }
        try FileManager.default.moveItem(at: url(path), to: url(destination))
    }
}

@main private enum SmokeMain {
    static var share: FinderShare?
    static var termination: DispatchSourceSignal?
    static func main() {
        if CommandLine.arguments.count == 3 && ["--copy", "--copy-no-read"].contains(CommandLine.arguments[1]) {
            let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let source = FileManager.default.temporaryDirectory.appendingPathComponent("Desk-copy-" + UUID().uuidString + ".txt")
            defer { try? FileManager.default.removeItem(at: source) }
            let payload = Data((0..<300_017).map { UInt8(truncatingIfNeeded: $0 * 13) })
            try! payload.write(to: source)
            let existing = root.appendingPathComponent("Proof/direct.txt")
            if CommandLine.arguments[1] == "--copy", FileManager.default.fileExists(atPath: existing.path) { _ = try? Data(contentsOf: existing) }
            do { let target = root.appendingPathComponent("Proof/copy-" + UUID().uuidString + ".bin"); try FileManager.default.copyItem(at: source, to: target); guard try Data(contentsOf: target) == payload else { fatalError("Copy readback differs") }; print("COPY 300017 BINARY + READBACK OK") }
            catch { print("COPY ERROR", error as NSError) }
            do { try Data("open-write payload".utf8).write(to: root.appendingPathComponent("Proof/direct.txt")); print("WRITE OK") }
            catch { print("WRITE ERROR", error as NSError) }
            return
        }
        guard CommandLine.arguments.count == 2 else { fatalError("Pass a disposable directory") }
        let volume = DirectoryVolume(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        let log: (String, Int) -> Void = { method, status in
            FileHandle.standardError.write(Data("DAV \(method) \(status)\n".utf8))
        }
        #if TEST_SCRATCH_DIRECTORY
        guard let path = ProcessInfo.processInfo.environment["DESK_TEST_SCRATCH"], !path.isEmpty else { exit(2) }
        let server = FinderShare(volume: volume, maximumUploadBytes: 64 * 1024 * 1024,
                                 stagingDirectory: URL(fileURLWithPath: path, isDirectory: true), diagnostics: log)
        #else
        let server = FinderShare(volume: volume, maximumUploadBytes: 64 * 1024 * 1024, diagnostics: log)
        #endif
        share = server
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { server.stop { exit(0) } }
        source.resume()
        termination = source
        server.start { result in
            switch result {
            case .success(let url): FileHandle.standardOutput.write(Data((url.absoluteString + "\n").utf8))
            case .failure(let error): FileHandle.standardError.write(Data(("\(error)\n").utf8)); exit(1)
            }
        }
        dispatchMain()
    }
}
