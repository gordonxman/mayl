import SwiftUI

struct SidebarView: View {
    /// Key in MailStore.collapsedFolders for the iCloud section itself.
    static let sectionKey = "§iCloud"

    @Environment(MailStore.self) private var store
    @State private var newName = ""
    @State private var deleting: Folder?
    @State private var showSettings = false

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selectedFolder) {
            // While searching, as in Mail: search every mailbox at once
            if store.isSearching {
                Section("Search") {
                    Label("All Mailboxes", systemImage: "tray.2")
                        .tag(MailStore.allMailboxes)
                }
            }
            // Everything is in iCloud: the standard mailboxes first, then yours
            Section("iCloud", isExpanded: Binding(
                get: { !store.collapsedFolders.contains(Self.sectionKey) },
                set: { open in
                    if open { store.collapsedFolders.remove(Self.sectionKey) } else { store.collapsedFolders.insert(Self.sectionKey) }
                })) {
                // Drag a mailbox to reorder it among its neighbours; the order is remembered
                let standard = store.ordered(store.folders.filter { $0.role != .other }, id: \.name)
                ForEach(standard) { FolderRow(folder: $0) }
                    .onMove { store.moveFolders(standard.map(\.name), from: $0, to: $1) }
                let tree = FolderNode.tree(store.folders.filter { $0.role == .other }, store: store)
                ForEach(tree) {
                    FolderTreeRow(node: $0, deleting: $deleting)
                }
                .onMove { store.moveFolders(tree.map(\.id), from: $0, to: $1) }
            }
        }
        .listStyle(.sidebar)
        // A colour of your own (Settings > Viewing), else the system's
        .scrollContentBackground(Color(hex: store.settings.sidebarColor) == nil ? .automatic : .hidden)
        .background {
            if let c = Color(hex: store.settings.sidebarColor) { c.ignoresSafeArea() }
        }
        // What Mayl is busy with, at the foot of the mailboxes as in Mail
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Always there at a fixed height, so the mailboxes above never move or redraw
            // when it comes and goes; only its own contents change
            HStack(spacing: 8) {
                if let activity = store.activity {
                    ProgressView().controlSize(.small)
                    Text(activity + "…").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 20)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        #if os(iOS)
        .toolbar {
            ToolbarItem { Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") } }
        }
        #endif
        .navigationTitle("Mayl")
        .onChange(of: store.showNewMailbox) { _, show in if show { newName = "" } }
        .contextMenu {
            Button("New Mailbox…") { store.showNewMailbox = true }
        }
        .alert("New Mailbox", isPresented: $store.showNewMailbox) {
            TextField("Name", text: $newName)
            Button("Create") { store.createFolder(newName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create a new mailbox in iCloud.")
        }
        .confirmationDialog("Delete the mailbox “\(deleting?.displayName ?? "")”?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete Mailbox", role: .destructive) {
                if let d = deleting { store.deleteFolder(d.name) }
            }
        } message: {
            Text("The mailbox and all the messages in it are deleted from iCloud. This can't be undone.")
        }
        #if os(iOS)
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }.environment(store)
        }
        #endif
    }
}

private struct FolderRow: View {
    @Environment(MailStore.self) private var store
    let folder: Folder
    var title: String?
    @State private var targeted = false

    var body: some View {
        Label(title ?? folder.displayName, systemImage: folder.icon)
            .badge(badge)
            .tag(folder.name)
            .dropDestination(for: String.self) { items, _ in
                store.dropped(items, on: folder.name)
            } isTargeted: { targeted = $0 }
            .listRowBackground(targeted ? Color.accentColor.opacity(0.25) : nil)
    }

    private var badge: Int {
        switch folder.role {
        case .drafts: return folder.total
        case .sent, .trash, .archive: return 0
        default: return folder.unseen
        }
    }
}

/// A mailbox and the mailboxes inside it ("Investments" holds "Investments/Beam").
struct FolderNode: Identifiable {
    let id: String               // the full path
    let name: String             // the last part, as shown
    var folder: Folder?          // nil for a parent that only exists as a path
    var children: [FolderNode] = []

    /// The tree with siblings in the order the user dragged them into.
    @MainActor static func tree(_ folders: [Folder], store: MailStore) -> [FolderNode] {
        func sort(_ nodes: [FolderNode]) -> [FolderNode] {
            store.ordered(nodes, id: \.id).map { var n = $0; n.children = sort(n.children); return n }
        }
        return sort(tree(folders))
    }

    static func tree(_ folders: [Folder]) -> [FolderNode] {
        var roots: [FolderNode] = []
        for f in folders.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            let d = f.delimiter ?? ""
            let parts = d.isEmpty ? [f.name] : f.name.components(separatedBy: d)
            insert(f, parts: parts[...], path: "", delimiter: d, into: &roots)
        }
        return roots
    }

    private static func insert(_ f: Folder, parts: ArraySlice<String>, path: String, delimiter: String,
                               into nodes: inout [FolderNode]) {
        guard let first = parts.first else { return }
        let id = path.isEmpty ? first : path + delimiter + first
        let i = nodes.firstIndex { $0.id == id } ?? {
            nodes.append(FolderNode(id: id, name: first))
            return nodes.count - 1
        }()
        if parts.count == 1 {
            nodes[i].folder = f
        } else {
            insert(f, parts: parts.dropFirst(), path: id, delimiter: delimiter, into: &nodes[i].children)
        }
    }
}

/// One mailbox, with a disclosure arrow when it has mailboxes inside it.
private struct FolderTreeRow: View {
    @Environment(MailStore.self) private var store
    let node: FolderNode
    @Binding var deleting: Folder?

    var body: some View {
        if node.children.isEmpty {
            row
        } else {
            DisclosureGroup(isExpanded: Binding(
                get: { !store.collapsedFolders.contains(node.id) },
                set: { open in
                    if open { store.collapsedFolders.remove(node.id) } else { store.collapsedFolders.insert(node.id) }
                })) {
                ForEach(node.children) { child in
                    AnyView(FolderTreeRow(node: child, deleting: $deleting))
                }
                .onMove { store.moveFolders(node.children.map(\.id), from: $0, to: $1) }
            } label: {
                row
            }
        }
    }

    @ViewBuilder private var row: some View {
        if let f = node.folder {
            FolderRow(folder: f, title: node.name)
                .contextMenu {
                    Button("Delete Mailbox…", role: .destructive) { deleting = f }
                }
        } else {
            Label(node.name, systemImage: "folder")
                .foregroundStyle(.secondary)
        }
    }
}
