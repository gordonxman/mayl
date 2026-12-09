import SwiftUI

@main
struct MaylApp: App {
    @State private var store = MailStore()

    var body: some Scene {
        WindowGroup("Mayl", id: "main") {
            MainView()
                .environment(store)
        }
        .defaultSize(width: 1200, height: 760)
        .commands { MaylCommands(store: store) }

        #if os(macOS)
        WindowGroup("New Message", id: "compose", for: ComposeDraft.self) { $draft in
            if let draft = draft {
                ComposeView(draft: draft)
                    .environment(store)
            }
        }
        .defaultSize(width: 680, height: 560)

        Settings {
            SettingsView()
                .environment(store)
        }
        #endif
    }
}

struct MaylCommands: Commands {
    let store: MailStore

    private var one: Bool { store.detail != nil }
    private var any: Bool { !store.selection.isEmpty }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message") { store.compose() }
                .keyboardShortcut("n")
        }
        CommandMenu("Mailbox") {
            Button("Get New Mail") { store.refresh() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            Button("New Mailbox…") { store.showNewMailbox = true }
                .disabled(!store.connected)
            Divider()
            if let junk = store.folders.first(where: { $0.role == .junk }) {
                Button("Erase Spam Mail") { store.eraseFolder(junk.name) }
                    .keyboardShortcut("j", modifiers: [.command, .option])
            }
        }
        CommandMenu("Message") {
            Button("Reply") { store.reply(all: false) }
                .keyboardShortcut("r").disabled(!one)
            Button("Reply All") { store.reply(all: true) }
                .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!one)
            Button("Forward") { store.forward() }
                .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(!one)
            Divider()
            Button("Mark as Read/Unread") { store.toggleRead(store.targets()) }
                .keyboardShortcut("u", modifiers: [.command, .shift]).disabled(!any)
            Button("Flag") { store.toggleFlag(store.targets()) }
                .keyboardShortcut("l", modifiers: [.command, .shift]).disabled(!any)
            Divider()
            Button("Archive") { store.archive(store.targets()) }
                .keyboardShortcut("a", modifiers: [.command, .control]).disabled(!any)
            Button(store.currentRole == .junk ? "Not Spam" : "Move to Spam") {
                store.currentRole == .junk ? store.notJunk(store.targets()) : store.markJunk(store.targets())
            }
            .keyboardShortcut("j", modifiers: [.command, .shift]).disabled(!any)
            Button("Delete") { store.delete(store.targets()) }
                .keyboardShortcut(.delete, modifiers: .command).disabled(!any)
            Divider()
            Button("Block Sender") { store.blockSender(of: store.targets(), wholeDomain: false) }
                .disabled(!any)
            Button("Always Allow Sender") { store.allowSender(of: store.targets()) }
                .disabled(!any)
        }
    }
}

struct MainView: View {
    @Environment(MailStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 300)
        } content: {
            MessageListView()
                .navigationSplitViewColumnWidth(min: 280, ideal: 360, max: 520)
        } detail: {
            MessageDetailView()
        }
        .searchable(text: $store.search, tokens: $store.searchTokens, placement: .toolbar, prompt: "Search") { token in
            Label(token.label, systemImage: token.icon)
        }
        .searchSuggestions {
            // As in Mail: people it matches, then Subject contains and Sender contains
            ForEach(store.searchSuggestions) { s in
                Group {
                    switch s.kind {
                    case .person:
                        Label(s.name.isEmpty ? s.value : s.name, systemImage: "person.crop.circle")
                    case .subject:
                        Label { Text("\(Text("Subject contains:").foregroundStyle(.secondary)) \(s.value)") } icon: { Image(systemName: "envelope") }
                    case .sender:
                        Label { Text("\(Text("Sender contains:").foregroundStyle(.secondary)) \(s.value)") } icon: { Image(systemName: "person.crop.circle") }
                    }
                }
                .searchCompletion(s)
            }
        }
        .onAppear {
            store.openComposeWindow = { openWindow(id: "compose", value: $0) }
            store.start()
        }
        .sheet(isPresented: $store.showAccountSetup) {
            AccountSetupView()
                .environment(store)
                .interactiveDismissDisabled(store.settings.email.isEmpty)
        }
        #if os(iOS)
        .sheet(item: $store.composeSheet) { draft in
            ComposeView(draft: draft).environment(store)
        }
        #endif
        .alert("Mayl", isPresented: Binding(get: { store.errorMessage != nil },
                                             set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }
}
