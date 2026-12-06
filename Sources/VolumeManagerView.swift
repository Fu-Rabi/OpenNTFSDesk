import AppKit
import SwiftUI

private enum ManagerColor {
    static let sidebar = Color(red: 0.105, green: 0.153, blue: 0.205)
    static let sidebarHeader = Color(red: 0.150, green: 0.230, blue: 0.324)
    static let section = Color(red: 0.090, green: 0.125, blue: 0.180)
    static let selected = Color(red: 0.267, green: 0.290, blue: 0.308)
    static let detail = Color(red: 0.281, green: 0.331, blue: 0.391)
    static let detailHeader = Color(red: 0.310, green: 0.376, blue: 0.440)
    static let inset = Color(red: 0.249, green: 0.298, blue: 0.357)
    static let secondary = Color(white: 0.82)
    static let teal = Color(red: 0.245, green: 0.870, blue: 0.810)
    static let blue = Color(red: 0.420, green: 0.732, blue: 1)
    static let magenta = Color(red: 0.851, green: 0.262, blue: 0.598)
    static let available = Color(red: 0.592, green: 0.673, blue: 0.744)
    static let mounted = Color(red: 0.239, green: 0.897, blue: 0.445)
}

private func capacity(_ bytes: Int64?) -> String {
    guard let bytes = bytes, bytes >= 0 else { return "Unknown" }
    if bytes == 0 { return "0 bytes" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func isImage(_ volume: ManagerVolume) -> Bool { volume.id.hasPrefix("/") }
private func isNTFS(_ volume: ManagerVolume) -> Bool { volume.disk != nil || isImage(volume) }

private struct MountIndicator: View {
    let mounted: Bool

    var body: some View {
        Circle().fill(mounted ? ManagerColor.mounted : Color(white: 0.52))
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }
}

private struct HeaderAction: View {
    let title: String
    let symbol: String
    let color: Color
    let enabled: Bool
    let helpText: String
    let invoke: () -> Void

    var body: some View {
        Button(action: invoke) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 20, weight: .semibold))
                    .foregroundColor(color).frame(height: 23)
                Text(title).font(.system(size: 12, weight: .medium))
            }.padding(.horizontal, 3).frame(minWidth: 56).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.42)
        .help(helpText)
    }
}

private struct DiskGraphic: View {
    let volume: ManagerVolume

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let path = volume.mountPoint {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                    .resizable().interpolation(.high).scaledToFit()
                    .padding(.horizontal, 5).padding(.vertical, 7)
            } else {
                Image(systemName: isImage(volume) ? "opticaldiscdrive.fill" : "externaldrive.fill")
                    .resizable().scaledToFit().foregroundColor(Color(white: 0.83))
                    .padding(.horizontal, 12).padding(.vertical, 16)
            }
            Text(volume.isStartup ? "macOS" : (isNTFS(volume) ? "NTFS" : volume.filesystem.uppercased()))
                .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                .padding(.horizontal, 11).padding(.vertical, 3)
                .background(Capsule().fill(volume.isStartup ? ManagerColor.magenta : ManagerColor.sidebarHeader))
        }.frame(width: 110, height: 120).accessibilityHidden(true)
    }
}

private struct StorageMeter: View {
    let bytes: Int64?
    let free: Int64?

    private var measured: (used: Int64, free: Int64, fraction: Double)? {
        guard let total = bytes, total > 0, let free = free, (0...total).contains(free) else { return nil }
        return (total - free, free, Double(total - free) / Double(total))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(bytes.map { capacity($0) + " total" } ?? "Capacity unknown")
                Spacer()
                if let s = measured { Text(capacity(s.free) + " free") }
            }.font(.system(size: 12)).foregroundColor(ManagerColor.secondary)
            GeometryReader { bounds in
                ZStack(alignment: .leading) {
                    Rectangle().fill(measured == nil ? ManagerColor.inset : ManagerColor.available)
                    if let value = measured {
                        Rectangle().fill(ManagerColor.magenta)
                            .frame(width: bounds.size.width * CGFloat(value.fraction))
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 2))
            }.frame(height: 11).accessibilityHidden(true)
            if let s = measured {
                HStack(spacing: 32) {
                    key("Used", amount: s.used, color: ManagerColor.magenta)
                    key("Free", amount: s.free, color: ManagerColor.available)
                }.padding(.top, 2)
            } else {
                Text("Used and free space unavailable").font(.caption).foregroundColor(ManagerColor.secondary)
            }
        }
    }

    private func key(_ name: String, amount: Int64, color: Color) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Circle().fill(color).frame(width: 8, height: 8).padding(.top, 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12, weight: .semibold))
                Text(capacity(amount)).font(.system(size: 12)).foregroundColor(ManagerColor.secondary)
            }
        }
    }
}

struct DeskView: View {
    @ObservedObject var m: DeskModel

    var body: some View {
        GeometryReader { bounds in
            HStack(spacing: 0) {
                sidebar.frame(width: min(360, max(240, bounds.size.width * 0.343)))
                VStack(spacing: 0) {
                    header
                    if let volume = m.selectedVolume {
                        ScrollView {
                            details(volume)
                                .padding(.horizontal, 29).padding(.top, 24).padding(.bottom, 20)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "externaldrive").font(.system(size: 36))
                            Text(m.busy ? "Looking for volumes…" : "No volume selected")
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                         .foregroundColor(ManagerColor.secondary)
                    }
                    if !m.message.isEmpty {
                        Text(m.message).textSelection(.enabled).font(.caption)
                            .padding(.horizontal, 18).padding(.vertical, 9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(3).help(m.message).background(ManagerColor.inset)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(ManagerColor.detail)
            }
        }
        .frame(minWidth: 800, minHeight: 510)
        .foregroundColor(.white).preferredColorScheme(.dark)
        .ignoresSafeArea(.container, edges: .top)
        .onAppear { m.refresh() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 25, height: 25)
                Text("Open NTFS Desk").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { m.refresh() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 24, height: 24)
                }.buttonStyle(.plain).accessibilityLabel("Refresh volumes").help("Refresh volumes")
                 .disabled(m.busy)
            }.padding(.horizontal, 19).padding(.top, 23)
             .frame(height: 70).background(ManagerColor.sidebarHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    section("NTFS volumes", volumes: m.managerVolumes.filter(isNTFS))
                    section("Other volumes", volumes: m.managerVolumes.filter { !isNTFS($0) })
                }
            }
            Spacer(minLength: 10)
            HStack(spacing: 8) {
                imageButton("Open image…") { m.chooseImage() }
                imageButton("New image…") { m.newImage() }
            }.padding(12).disabled(m.busy || m.session != nil)
        }.background(ManagerColor.sidebar)
    }

    private func imageButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium))
                .padding(.vertical, 5).frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 4).fill(ManagerColor.sidebarHeader))
        }.buttonStyle(.plain)
    }

    @ViewBuilder
    private func section(_ title: String, volumes: [ManagerVolume]) -> some View {
        if !volumes.isEmpty {
            Text(title).font(.system(size: 11, weight: .medium))
                .foregroundColor(ManagerColor.secondary)
                .padding(.horizontal, 20).frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .background(ManagerColor.section)
            ForEach(volumes) { volume in
                volumeRow(volume)
            }
        }
    }

    private func volumeRow(_ v: ManagerVolume) -> some View {
        let selected = m.diskID == v.id
        let active = m.activeID == v.id
        let mounted = selected ? m.selectedIsMounted : (active ? m.finder != nil : v.mountPoint != nil)
        let readOnly = active ? m.session?.isReadOnly == true : (v.mountPoint != nil && v.writable == false)
        return HStack(spacing: 0) {
            Button {
                m.diskID = v.id
            } label: {
                HStack(spacing: 9) {
                    MountIndicator(mounted: mounted)
                    Image(systemName: v.isStartup ? "internaldrive" : "externaldrive")
                        .font(.system(size: 21, weight: .medium)).frame(width: 25)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.displayName(v)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if let size = v.bytes { Text(capacity(size)).font(.system(size: 12)) }
                    }
                    Spacer(minLength: 1)
                    if readOnly {
                        Text("read-only").font(.system(size: 9, weight: .semibold))
                            .foregroundColor(ManagerColor.sidebar).padding(.horizontal, 3)
                            .background(RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.86)))
                    }
                }
                .padding(.horizontal, 19).frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(m.busy)
             .accessibilityLabel(m.displayName(v) + (mounted ? ", mounted" : ", unmounted") + (readOnly ? ", read-only" : ""))
             .accessibilityAddTraits(selected ? .isSelected : [])
            if v.disk?.mediaID != nil && v.disk?.parent != nil {
                Button {
                    m.diskID = v.id
                    m.eject()
                } label: {
                    Image(systemName: "eject.fill").font(.system(size: 11))
                }.buttonStyle(.plain).padding(.trailing, 15)
                 .accessibilityLabel("Eject " + m.displayName(v)).help("Eject disk")
                 .disabled(m.busy)
            }
        }.background(selected ? ManagerColor.selected : Color.clear)
    }

    private var header: some View {
        HStack(spacing: 3) {
            HeaderAction(title: m.mountLabel, symbol: m.selectedIsMounted ? "eject.fill" : "externaldrive.badge.plus",
                         color: ManagerColor.blue, enabled: m.canMount,
                         helpText: m.mountLabel + " the selected volume") { m.performMount() }
            HeaderAction(title: "Verify", symbol: "checkmark", color: ManagerColor.teal,
                         enabled: m.canVerify, helpText: "Verify the selected filesystem") { m.verifySelected() }
            HeaderAction(title: "Erase", symbol: "eraser.fill", color: Color.pink,
                         enabled: m.canErase, helpText: "Erase and format the selected NTFS partition") { m.maintenance(format: true) }
            HeaderAction(title: "Startup", symbol: "arrow.up.forward.app.fill", color: ManagerColor.blue,
                         enabled: m.selectedVolume?.isStartup == true, helpText: "Open Startup Disk settings") { m.openStartupSettings() }
        }.padding(.top, 8).frame(maxWidth: .infinity).frame(height: 70)
         .background(ManagerColor.detailHeader).disabled(m.busy)
    }

    private func details(_ v: ManagerVolume) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                DiskGraphic(volume: v)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Text(m.selectedName).font(.system(size: 21, weight: .regular)).lineLimit(2)
                        if m.canRenameVolume {
                            Button { m.renameSelectedVolume() } label: {
                                Image(systemName: "pencil").foregroundColor(ManagerColor.secondary)
                            }.buttonStyle(.plain).accessibilityLabel("Rename volume").help("Rename volume")
                             .disabled(m.busy)
                        }
                    }
                    VStack(spacing: 5) {
                        fact("Mounted") {
                            MountIndicator(mounted: m.selectedIsMounted)
                            Text(m.selectedIsMounted ? "Yes" : "No")
                            if let point = m.selectedMountPoint, m.canReveal {
                                Button { m.revealSelected() } label: {
                                    Text(point == "/" ? "/" : "Show in Finder").lineLimit(1)
                                        .foregroundColor(ManagerColor.blue)
                                }.buttonStyle(.plain).help(point)
                            }
                        }
                        fact(isImage(v) ? "Image" : "Device") {
                            Text(isImage(v) ? v.name : v.id).lineLimit(1).truncationMode(.middle)
                        }
                        fact("File system") { Text(v.filesystem.uppercased()) }
                        if v.isStartup {
                            fact("Operating system") {
                                let os = ProcessInfo.processInfo.operatingSystemVersion
                                Text("macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
                            }
                        } else if let session = m.session, m.activeID == v.id {
                            fact("Access") { Text(session.isReadOnly ? "Read-only" : "Read and write") }
                        }
                    }.padding(10).background(RoundedRectangle(cornerRadius: 4).fill(ManagerColor.inset))
                }
            }
            StorageMeter(bytes: m.selectedBytes, free: m.selectedFreeBytes)
                .padding(.top, 33)
            VStack(alignment: .leading, spacing: 13) {
                if v.isStartup, let indexed = m.spotlightEnabled {
                    Toggle("Enable Spotlight indexing", isOn: Binding(get: { indexed }, set: { m.setStartupIndexing($0) }))
                        .toggleStyle(.checkbox)
                }
                if v.disk != nil || isImage(v) {
                    Toggle("Mount in read-only mode", isOn: Binding(
                        get: { m.activeID == v.id ? (m.session?.isReadOnly ?? m.readOnly) : m.readOnly },
                        set: { m.readOnly = $0 }
                    ))
                        .toggleStyle(.checkbox).disabled(m.activeID == v.id || m.busy)
                }
                if v.disk != nil {
                    Toggle("Mount automatically when connected", isOn: $m.automountSelected)
                        .toggleStyle(.checkbox).disabled(!m.canConfigureAutomount)
                }
                if m.canTakeOver {
                    Button("Mount read/write") { m.takeOver() }
                        .controlSize(.small)
                }
                HStack(spacing: 10) {
                    if m.canReveal {
                        Button("Open in Finder") { m.revealSelected() }
                    }
                    if v.isStartup {
                        Button("Storage Settings…") { m.openStorageSettings() }
                        if m.spotlightEnabled == nil { Button("Spotlight Settings…") { m.openSpotlightSettings() } }
                    }
                    if m.canBrowse { Button("Browse files…") { m.showFiles() } }
                    if m.canRepair { Button("Repair…") { m.maintenance(format: false) } }
                    if m.canEject { Button("Eject…") { m.eject() } }
                    if m.session != nil && m.activeID == v.id && m.finder == nil {
                        Button("Close volume") { m.closeActive() }
                    }
                }.controlSize(.small)
            }.padding(.top, 31).disabled(m.busy)
        }
    }

    private func fact<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 5) {
            Text(label).foregroundColor(ManagerColor.secondary)
            Spacer(minLength: 6)
            content()
        }.font(.system(size: 12))
    }
}
