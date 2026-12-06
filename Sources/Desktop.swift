import SwiftUI
import AppKit

func background<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated) { try work() }.value
}

@MainActor
final class DeskModel: ObservableObject {
    @Published var managerVolumes = [ManagerVolume]()
    @Published var activeID: String?
    @Published var details: NTFSSession.Details?
    var presentFiles: (() -> Void)?
    var dismissFiles: (() -> Void)?
    private var images = [ManagerVolume]()
    private var labels = [String: String]()
    @Published var spotlightEnabled: Bool?
    private var activeDevice: ManagerVolume?
    private var refreshedLater = false
    private var handledConnections = Set<UInt64>()
    private var temporaryReadOnly = [String: Bool]()
    @Published var diskID: String?
    @Published var busy = false
    @Published var message = ""
    @Published var session: NTFSSession?
    @Published var location = "/"
    @Published var entries = [FinderShareItem]()
    @Published var selected: String?
    @Published var finder: FinderMount?
    @Published var title = ""

    var selectedVolume: ManagerVolume? { managerVolumes.first { $0.id == diskID } }
    var disk: Volume? { selectedVolume?.disk }
    var isActiveSelection: Bool { session != nil && activeID == diskID }
    var selectedMountPoint: String? { isActiveSelection ? finder?.folder?.path : selectedVolume?.mountPoint }
    var selectedIsMounted: Bool { selectedMountPoint != nil }
    func displayName(_ row: ManagerVolume) -> String {
        if row.id == activeID, let label = details?.label, !label.isEmpty { return label }
        let key = row.disk?.mediaID.map { "media:" + String($0) } ?? row.id
        if let name = labels[key], !name.isEmpty { return name }
        return row.name
    }
    var selectedName: String { selectedVolume.map(displayName) ?? "" }
    var selectedBytes: Int64? { isActiveSelection ? (details?.bytes ?? selectedVolume?.bytes) : selectedVolume?.bytes }
    var selectedFreeBytes: Int64? { isActiveSelection ? details?.freeBytes : selectedVolume?.freeBytes }

    private func mountReadOnly(_ volume: ManagerVolume) -> Bool {
        if let key = volume.disk?.preferenceID { return UserDefaults.standard.bool(forKey: "readOnly." + key) }
        return temporaryReadOnly[volume.disk?.mediaID.map(String.init) ?? volume.id] ?? false
    }

    var readOnly: Bool {
        get { selectedVolume.map(mountReadOnly) ?? false }
        set {
            guard let volume = selectedVolume else { return }
            objectWillChange.send()
            if let key = disk?.preferenceID { UserDefaults.standard.set(newValue, forKey: "readOnly." + key) }
            else { temporaryReadOnly[disk?.mediaID.map(String.init) ?? volume.id] = newValue }
        }
    }
    var canConfigureAutomount: Bool { disk?.preferenceID != nil && disk?.mediaID != nil }
    var automountSelected: Bool {
        get { disk?.preferenceID.map { UserDefaults.standard.bool(forKey: "autoMount." + $0) } ?? false }
        set {
            guard let disk = disk, let key = disk.preferenceID else { return }
            if newValue && !confirm("Mount \(disk.name) automatically?", "While Open NTFS Desk is running, the next connection of this volume can replace a read-only macOS mount with a Finder mount using your selected access mode.", "Enable") { return }
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "autoMount." + key)
            if let id = disk.mediaID { handledConnections.insert(id) }
        }
    }
    var isImage: Bool { selectedVolume?.id.hasPrefix("/") == true }
    var canMount: Bool {
        if isActiveSelection { return true }
        return session == nil && (disk?.mediaID != nil || isImage)
    }
    var mountLabel: String { selectedIsMounted ? "Unmount" : "Mount" }
    var canTakeOver: Bool { session == nil && disk?.mediaID != nil && disk?.mountPoint != nil && disk?.writable == false && disk?.mediumWritable != false }
    var canVerify: Bool { disk?.mediaID != nil || isImage || selectedVolume?.mountPoint != nil }
    var canErase: Bool { disk?.mediaID != nil && disk?.parent != nil && disk?.parent != disk?.id && disk?.mediumWritable == true && !readOnly }
    var canRepair: Bool { canErase }
    var canReveal: Bool { selectedMountPoint != nil }
    var canBrowse: Bool { isActiveSelection }
    var canRenameVolume: Bool { isActiveSelection && session?.isReadOnly == false }
    var canEject: Bool { disk?.mediaID != nil && disk?.parent != nil }

    var entry: FinderShareItem? { entries.first { $0.name == selected } }

    func work(_ perform: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = ""
        Task {
            defer {
                busy = false
                if refreshedLater { refreshedLater = false; refresh() }
            }
            do { try await perform() }
            catch {
                message = error.localizedDescription
                let alert = NSAlert()
                alert.messageText = "Open NTFS Desk"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    func refresh() {
        if busy { refreshedLater = true; return }
        work { try await self.reloadVolumes() }
    }

    func reloadVolumes() async throws {
        if let finder = finder, try !finder.isMounted() { try await closeSession() }
        let inspectSerial = session == nil
        let snap = try await background { try ManagerVolume.inventory(inspectSerial: inspectSerial) }
        var rows = snap.volumes + images
        if let active = activeDevice, let id = active.disk?.mediaID, VolumeService.mediaID(active.id) != id {
            try await closeSession()
        }
        // A claimed or unplugged NTFS device can disappear from discovery before close.
        if let active = activeDevice {
            rows.removeAll { $0.id == active.id }
            rows.insert(active, at: 0)
        }
        managerVolumes = rows
        if selectedVolume == nil { diskID = rows.first(where: { $0.disk != nil })?.id ?? rows.first?.id }
        message = snap.problems.joined(separator: "\n")
        if let session = session { details = try await background { try session.volumeDetails() } }
        spotlightEnabled = await backgroundSpotlightStatus()
        let devices = snap.volumes.compactMap { $0.disk }
        if snap.problems.isEmpty { handledConnections.formIntersection(Set(devices.compactMap { $0.mediaID })) }
        guard session == nil else { return }
        for device in devices {
            guard let id = device.mediaID, let key = device.preferenceID,
                  UserDefaults.standard.bool(forKey: "autoMount." + key),
                  devices.filter({ $0.preferenceID == key }).count == 1,
                  handledConnections.insert(id).inserted,
                  device.mountPoint == nil || device.writable == false,
                  let row = rows.first(where: { $0.id == device.id }) else { continue }
            diskID = row.id
            try await start(row, readOnly: mountReadOnly(row))
            break
        }
    }

    private func start(_ row: ManagerVolume, readOnly: Bool) async throws {
        guard session == nil else { throw DeskError("Unmount the current Open NTFS Desk volume first.") }
        let next = try await background {
            if let target = row.disk { return try NTFSSession(volume: target, readOnly: readOnly) }
            guard row.id.hasPrefix("/") else { throw DeskError("Choose an NTFS volume.") }
            return try NTFSSession(image: URL(fileURLWithPath: row.id), readOnly: readOnly)
        }
        session = next
        activeID = row.id
        activeDevice = row.disk == nil ? nil : row
        diskID = row.id
        title = row.name
        details = try await background { try next.volumeDetails() }
        try await connectFinder()
    }

    private func connectFinder() async throws {
        guard let session = session, finder == nil else { return }
        let share = FinderMount(session, name: selectedName)
        _ = try await share.connect()
        finder = share
    }

    func finderDidUnmount(_ url: URL) {
        guard finder?.folder?.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() else { return }
        refresh()
    }

    func performMount() {
        guard canMount, let row = selectedVolume else { return }
        if isActiveSelection {
            if selectedIsMounted { closeActive() } else { work { try await self.connectFinder() } }
        } else if row.mountPoint != nil, let disk = row.disk {
            work { try await background { try VolumeService.unmount(disk) }; try await self.reloadVolumes() }
        } else {
            let mode = readOnly
            work { try await self.start(row, readOnly: mode) }
        }
    }

    func takeOver() {
        guard canTakeOver, let row = selectedVolume,
              confirm("Mount \(row.name) for writing?", "Close files on this volume. Open NTFS Desk will unmount the macOS read-only volume and make it available in Finder.", "Mount read/write") else { return }
        readOnly = false
        work { try await self.start(row, readOnly: false) }
    }

    func closeActive() {
        work { try await self.closeSession(); try await self.reloadVolumes() }
    }

    func revealSelected() {
        guard let point = selectedMountPoint else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath: point)) { message = "Could not open " + point }
    }

    private func backgroundSpotlightStatus() async -> Bool? {
        try? await background {
            let result = String(decoding: try VolumeService.run("/usr/bin/mdutil", ["-s", "/"]), as: UTF8.self)
            if result.contains("Indexing enabled.") { return true }
            if result.contains("Indexing disabled.") || result.contains("Indexing and searching disabled.") { return false }
            return nil
        }
    }
    func setStartupIndexing(_ enabled: Bool) {
        guard selectedVolume?.isStartup == true, spotlightEnabled != nil,
              confirm(enabled ? "Enable Spotlight indexing on the startup volume?" : "Disable Spotlight indexing on the startup volume?",
                      "macOS will request administrator approval for this change.", "Continue") else { return }
        work {
            // Only the startup root is supported here. No user-controlled paths enter the privileged command.
            let mode = enabled ? "on" : "off"
            let script = "do shell script \"/usr/bin/mdutil -i " + mode + " /\" with administrator privileges"
            _ = try await background { try VolumeService.run("/usr/bin/osascript", ["-e", script]) }
            self.spotlightEnabled = await self.backgroundSpotlightStatus()
            guard self.spotlightEnabled == enabled else { throw DeskError("macOS did not confirm the new indexing state.") }
        }
    }
    func openStorageSettings() { settings("com.apple.settings.Storage") }
    func openStartupSettings() { settings("com.apple.Startup-Disk-Settings.extension") }
    func openSpotlightSettings() { settings("com.apple.Spotlight-Settings.extension") }
    private func settings(_ id: String) {
        if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:" + id)!) { message = "Open System Settings to manage this option." }
    }

    func showFiles() {
        guard isActiveSelection else { return }
        if finder != nil && !confirm("Switch to the built-in file browser?", "Close files in Finder first. Its mount will disconnect while you edit in Open NTFS Desk.", "Browse files") { return }
        work {
            if let active = self.finder { try await active.disconnect(); self.finder = nil }
            try await self.list("/")
            self.presentFiles?()
        }
    }

    func renameSelectedVolume() {
        guard canRenameVolume, let session = session else { return }
        let alert = NSAlert()
        alert.messageText = "Rename NTFS volume"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = selectedName
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue
        work {
            try await background { try session.renameVolume(to: name) }
            self.details = try await background { try session.volumeDetails() }
            if let row = self.selectedVolume {
                let key = row.disk?.mediaID.map { "media:" + String($0) } ?? row.id
                self.labels[key] = self.details?.label
            }
        }
    }

    func list(_ path: String) async throws {
        guard let session = session else { return }
        let items = try await background { try session.contentsOfDirectory(at: path) }
        entries = items.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        location = path
        selected = nil
    }

    private func openImage(_ url: URL, size: Int? = nil) {
        let row = ManagerVolume.image(url)
        work {
            if let size = size { try await background { try ImageTools.make(at: url, sizeMiB: size, label: "Open NTFS Desk") } }
            let current = ManagerVolume.image(url)
            self.images.removeAll { $0.id == row.id }
            self.images.append(current)
            self.managerVolumes.removeAll { $0.id == row.id }
            self.managerVolumes.append(current)
            try await self.start(current, readOnly: self.mountReadOnly(current))
        }
    }

    func chooseImage() {
        let panel = NSOpenPanel()
        panel.message = "Choose a raw NTFS volume image without a partition table."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openImage(url)
    }

    func newImage() {
        let panel = NSSavePanel()
        panel.title = "Create NTFS volume image"
        panel.nameFieldStringValue = "NTFS.img"
        let size = NSTextField(string: "128")
        let view = NSStackView(views: [NSTextField(labelWithString: "Size (MiB)"), size])
        view.orientation = .horizontal
        size.frame.size.width = 100
        panel.accessoryView = view
        guard panel.runModal() == .OK, let url = panel.url, let count = Int(size.stringValue) else { return }
        openImage(url, size: count)
    }

    func closeSession() async throws {
        if let finder = finder {
            try await finder.disconnect()
            self.finder = nil
        }
        let current = session
        defer { session = nil; entries = []; title = ""; location = "/"; selected = nil; activeID = nil; activeDevice = nil; details = nil; dismissFiles?() }
        try await background { try current?.close() }
    }

    func toggleFinder() {
        guard let session = session else { return }
        work {
            if let active = self.finder {
                try await active.disconnect()
                self.finder = nil
                try await self.list(self.location)
            } else {
                let name = self.details?.label ?? self.title
                let active = FinderMount(session, name: name)
                let path = try await active.connect()
                self.finder = active
                if !NSWorkspace.shared.open(path) { self.message = "Mounted at " + path.path }
            }
        }
    }

    func enter() {
        guard let entry = entry, entry.isDirectory else { return }
        work { try await self.list(try childPath(self.location, entry.name)) }
    }

    func importFile() {
        guard let session = session else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.prompt = "Copy to NTFS"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        work {
            let target = try childPath(self.location, url.lastPathComponent)
            try await background { try session.importFile(url, at: target, overwrite: false) }
            try await self.list(self.location)
        }
    }

    func exportFile() {
        guard let session = session, let entry = entry, !entry.isDirectory else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        work {
            let target = try childPath(self.location, entry.name)
            try await background { try session.exportFile(at: target, to: url) }
            self.message = "Copied to " + url.path
        }
    }

    func editName(rename: Bool) {
        guard let session = session else { return }
        let alert = NSAlert()
        alert.messageText = rename ? "Rename item" : "New folder"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 24))
        input.stringValue = rename ? (selected ?? "") : ""
        alert.accessoryView = input
        alert.addButton(withTitle: rename ? "Rename" : "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        work {
            let dest = try childPath(self.location, input.stringValue)
            if rename, let name = self.selected {
                let source = try childPath(self.location, name)
                try await background { try session.moveItem(at: source, to: dest, overwrite: false) }
            } else { try await background { try session.createDirectory(at: dest) } }
            try await self.list(self.location)
        }
    }

    func deleteItem() {
        guard let session = session, let name = selected,
              confirm("Permanently delete \(name)?", "This removes the selected file or empty folder from NTFS. It cannot be recovered from Trash.", "Delete") else { return }
        work {
            let target = try childPath(self.location, name)
            try await background { try session.removeItem(at: target) }
            try await self.list(self.location)
        }
    }

    func verifySelected() {
        guard canVerify, let row = selectedVolume else { return }
        let active = isActiveSelection
        if (active || row.disk?.mountPoint != nil) && !confirm("Unmount and verify \(selectedName)?", "Close any open files first. Verification leaves this NTFS volume unmounted.", "Verify") { return }
        work {
            if active { try await self.closeSession() }
            let report = try await background { () throws -> String in
                let output: Data
                if let disk = row.disk {
                    try VolumeService.unmount(disk)
                    let claim = try DiskClaim(disk)
                    output = try withExtendedLifetime(claim) { try VolumeService.run(ImageTools.binary("ntfsfix"), ["-n", "/dev/" + disk.id]) }
                } else if row.id.hasPrefix("/") {
                    try VolumeService.ensureDetached(URL(fileURLWithPath: row.id))
                    output = try VolumeService.run(ImageTools.binary("ntfsfix"), ["-n", row.id])
                } else {
                    guard let path = row.mountPoint, try VolumeService.plist(["info", "-plist", path])["DeviceIdentifier"] as? String == row.id else { throw DeskError("The selected volume changed. Refresh and select it again.") }
                    output = try VolumeService.run(VolumeService.diskutil, ["verifyVolume", row.id])
                }
                return String(decoding: output, as: UTF8.self)
            }
            try await self.reloadVolumes()
            let alert = NSAlert()
            alert.messageText = "Filesystem check"
            alert.informativeText = report
            alert.runModal()
        }
    }

    func maintenance(format: Bool) {
        guard let disk = disk, disk.parent != nil, disk.parent != disk.id else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = format ? "Erase and format \(disk.name) as NTFS?" : "Run limited NTFS repair on \(disk.name)?"
        let size = ByteCountFormatter.string(fromByteCount: disk.bytes, countStyle: .file)
        let effect = format ? "Formatting permanently erases all files in this partition." :
            "NTFS-3G can update metadata, reset the journal and request a Windows consistency check. Back up the volume first."
        alert.informativeText = "\(effect) The partition is \(disk.id) (\(size)). Type its exact identifier to continue."
        let identifier = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 24))
        identifier.placeholderString = "Disk identifier"
        let label = NSTextField(string: disk.name)
        let fields = NSStackView(views: format ? [identifier, NSTextField(labelWithString: "New volume label"), label] : [identifier])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.frame.size.width = 290
        alert.accessoryView = fields
        alert.window.initialFirstResponder = identifier
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: format ? "Erase partition" : "Run repair")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let confirmation = identifier.stringValue, name = label.stringValue
        guard confirmation == disk.id else { message = "Type the exact partition identifier to confirm."; return }
        let active = isActiveSelection
        work {
            if active { try await self.closeSession() }
            let result = try await background {
                if format { return try VolumeMaintenance.format(disk, confirmation: confirmation, label: name) }
                return try VolumeMaintenance.repair(disk, confirmation: confirmation)
            }
            try await self.reloadVolumes()
            self.message = result
        }
    }

    func eject() {
        guard let disk = disk, let id = disk.parent, confirm("Eject \(id)?", "This ejects every volume on the disk containing \(disk.name).", "Eject disk") else { return }
        let closeFirst = activeDevice?.disk?.parent == id
        work {
            if closeFirst { try await self.closeSession() }
            try await background { try VolumeService.eject(disk) }
            try await self.reloadVolumes()
        }
    }

    func confirm(_ title: String, _ details: String, _ label: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: label)
        return alert.runModal() == .alertSecondButtonReturn
    }
}
