import SwiftUI

struct SidebarView: View {
    @Environment(MailStore.self) private var store
    @State private var newMailbox = false
    @State private var newName = ""
    @State private var deleting: Folder?
    @State private var showSettings = false

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selectedFolder) {
            Section("Mailboxes") {
                ForEach(store.folders.filter { $0.role != .other }) { FolderRow(folder: $0) }
            }
            let others = store.folders.filter { $0.role == .other }
            if !others.isEmpty {
                Section("iCloud") {
                    ForEach(others) { f in
                        FolderRow(folder: f)
                            .contextMenu {
                                Button("Delete Mailbox…", role: .destructive) { deleting = f }
                            }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button { newName = ""; newMailbox = true } label: { Label("New Mailbox", systemImage: "plus") }
                    .labelStyle(.iconOnly)
                    .help("New Mailbox")
                Spacer()
                if !store.status.isEmpty {
                    Text(store.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                #if os(iOS)
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                #endif
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .navigationTitle("Mayl")
        .alert("New Mailbox", isPresented: $newMailbox) {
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
    @State private var targeted = false

    var body: some View {
        Label(folder.displayName, systemImage: folder.icon)
            .padding(.leading, CGFloat(folder.depth) * 12)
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
