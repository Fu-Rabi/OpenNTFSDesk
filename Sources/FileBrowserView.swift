import SwiftUI

struct FileBrowserView: View {
    @ObservedObject var m: DeskModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Up") { let parent = (m.location as NSString).deletingLastPathComponent; m.work { try await m.list(parent.isEmpty ? "/" : parent) } }.disabled(m.location == "/" || m.finder != nil)
                Text(m.location).font(.system(.body, design: .monospaced)).lineLimit(1)
                Spacer()
                Button(m.finder == nil ? "Open in Finder" : "Disconnect Finder") { m.toggleFinder() }
                Button("Close volume") { m.closeActive() }
            }
            List(selection: $m.selected) {
                ForEach(m.entries, id: \.name) { entry in
                    HStack {
                        Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc")
                        Spacer()
                        if !entry.isDirectory { Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: entry.size), countStyle: .file)).foregroundColor(.secondary) }
                    }.contentShape(Rectangle()).tag(entry.name)
                     .onTapGesture(count: 2) { m.selected = entry.name; m.enter() }
                }
            }.disabled(m.finder != nil)
            if m.finder != nil { Text("Finder has access to this volume. Disconnect Finder to resume editing here.").foregroundColor(.secondary) }
            HStack {
                Button("Open folder") { m.enter() }.disabled(m.entry?.isDirectory != true)
                Button("Export…") { m.exportFile() }.disabled(m.entry?.isDirectory != false)
                Divider().frame(height: 16)
                HStack {
                    Button("Import…") { m.importFile() }
                    Button("New folder…") { m.editName(rename: false) }
                    Button("Rename…") { m.editName(rename: true) }.disabled(m.selected == nil)
                    Button("Delete…") { m.deleteItem() }.disabled(m.selected == nil)
                }.disabled(m.session?.isReadOnly != false)
            }.disabled(m.finder != nil)
        }.padding(16).frame(minWidth: 660, minHeight: 330).disabled(m.busy)
    }
}
