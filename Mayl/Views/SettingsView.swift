import SwiftUI

struct SettingsView: View {
    var body: some View {
        #if os(macOS)
        TabView {
            AccountSettings().tabItem { Label("Account", systemImage: "at") }
            ViewingSettings().tabItem { Label("Viewing", systemImage: "textformat.size") }
            JunkSettings().tabItem { Label("Spam", systemImage: "xmark.bin") }
            SenderSettings().tabItem { Label("Senders", systemImage: "person.crop.circle.badge.xmark") }
        }
        .frame(width: 560, height: 520)
        #else
        List {
            NavigationLink("Account") { AccountSettings() }
            NavigationLink("Viewing") { ViewingSettings() }
            NavigationLink("Spam") { JunkSettings() }
            NavigationLink("Blocked & Allowed Senders") { SenderSettings() }
        }
        .navigationTitle("Settings")
        #endif
    }
}

private struct AccountSettings: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                LabeledContent("iCloud account", value: store.settings.email.isEmpty ? "Not signed in" : store.settings.email)
                HStack {
                    Button(store.settings.email.isEmpty ? "Sign In…" : "Change Account…") { store.showAccountSetup = true }
                    if !store.settings.email.isEmpty {
                        Button("Sign Out") { store.signOut() }
                    }
                }
            }
            Section {
                Picker("Erase deleted messages", selection: $store.settings.emptyBinDays) {
                    Text("Never").tag(0)
                    Text("After 30 days").tag(30)
                    Text("After 60 days").tag(60)
                    Text("After 90 days").tag(90)
                }
            } header: {
                Text("Bin")
            } footer: {
                Text("Messages are erased for good once they've been in the Bin this long. For messages deleted outside Mayl, days count from the message's date.")
            }
            Section("Sending") {
                TextField("Your name", text: $store.settings.fullName, prompt: Text("Shown to people you write to"))
                TextField("Send from", text: $store.settings.sendAs, prompt: Text(store.settings.email))
                Text("Leave “Send from” empty to use your iCloud address. To use another address it must be one of your iCloud Mail addresses or aliases.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Account")
    }
}

private struct ViewingSettings: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                HStack {
                    Image(systemName: "textformat.size.smaller")
                    Slider(value: $store.settings.fontSize, in: 11...20, step: 1)
                    Image(systemName: "textformat.size.larger")
                }
                Text("\(Int(store.settings.fontSize)) point")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Alli Black").font(.system(size: store.settings.fontSize, weight: .bold))
                    Text("Subject of the message").font(.system(size: store.settings.fontSize))
                    Text("The first lines of the message appear here…")
                        .font(.system(size: store.settings.fontSize)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                Button("Use Standard Size") { store.settings.fontSize = 13 }
                    .disabled(store.settings.fontSize == 13)
            } header: {
                Text("Text Size")
            } footer: {
                Text("For the message list, the message header and message text.")
            }
            Section("Mailbox List") {
                ColorPicker("Background colour", selection: Binding(
                    get: { Color(hex: store.settings.sidebarColor) ?? .clear },
                    set: { store.settings.sidebarColor = $0.hex }
                ), supportsOpacity: false)
                Button("Use Standard Background") { store.settings.sidebarColor = "" }
                    .disabled(store.settings.sidebarColor.isEmpty)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Viewing")
    }
}

private struct JunkSettings: View {
    @Environment(MailStore.self) private var store
    @State private var unused = ""

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                Toggle("Block the sender of every message moved to Spam", isOn: $store.settings.blockOnJunk)
                #if os(macOS)
                Toggle("Treat senders blocked in Apple Mail as blocked", isOn: $store.settings.useAppleBlocklist)
                #endif
                Toggle("Never filter mail from people in my Contacts", isOn: $store.settings.useContacts)
            } footer: {
                Text("Spam in the Inbox is marked as read and moved to Spam. Remote images in spam aren't loaded.")
            }
            Section {
                HStack {
                    Text("Relaxed")
                    Slider(value: Binding(get: { Double(16 - store.settings.threshold) },
                                          set: { store.settings.threshold = 16 - Int($0.rounded()) }),
                           in: 2...14, step: 1)
                    Text("Strict")
                }
                Text("Messages scoring \(store.settings.threshold) or more are spam.")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } header: {
                Text("Filter")
            } footer: {
                Text("The filter scores explicit words in the subject, sender and text (subject and sender count double), undoing disguises such as h0rny, s.e.x and look-alike letters, plus scam signs: sender names that don't match their address, reply addresses elsewhere, throwaway domains and bait wording.")
            }
            Section {
                TextField("Addresses", text: $unused, prompt: Text("@icloud.com, old@me.com"), axis: .vertical)
                    .onAppear { unused = store.settings.unusedRecipients.joined(separator: ", ") }
                    .onSubmit(saveUnused)
                Button("Save Addresses", action: saveUnused)
                    .disabled(unused == store.settings.unusedRecipients.joined(separator: ", "))
            } header: {
                Text("Addresses I don't use")
            } footer: {
                Text("Mail sent to these addresses is spam, unless it was also sent to \(store.settings.email.isEmpty ? "your iCloud address" : store.settings.email). Use @domain for a whole domain.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Spam")
    }

    private func saveUnused() {
        store.settings.unusedRecipients = unused.split { $0 == "," || $0 == "\n" || $0 == " " }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        unused = store.settings.unusedRecipients.joined(separator: ", ")
    }
}

private struct SenderSettings: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        #if os(macOS)
        HStack(alignment: .top, spacing: 16) {
            SenderListEditor(title: "Blocked", kind: .blocked, entries: store.blocked,
                             note: "Their mail goes to Spam.")
            SenderListEditor(title: "Always allowed", kind: .allowed, entries: store.allowed,
                             note: "Never treated as spam.")
        }
        .padding()
        #else
        Form {
            SenderListEditor(title: "Blocked", kind: .blocked, entries: store.blocked, note: "Their mail goes to Spam.")
            SenderListEditor(title: "Always allowed", kind: .allowed, entries: store.allowed, note: "Never treated as spam.")
        }
        .navigationTitle("Senders")
        #endif
    }
}

private struct SenderListEditor: View {
    @Environment(MailStore.self) private var store
    let title: String
    let kind: MailStore.ListKind
    let entries: [String]
    let note: String
    @State private var newEntry = ""
    @State private var selected: String?

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(note).font(.caption).foregroundStyle(.secondary)
            List(entries, id: \.self, selection: $selected) { Text($0) }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            HStack(spacing: 4) {
                TextField("person@example.com or @domain", text: $newEntry)
                    .onSubmit(add)
                Button(action: add) { Image(systemName: "plus") }.disabled(newEntry.isEmpty)
                Button { if let s = selected { store.removeSender(s, from: kind) } } label: { Image(systemName: "minus") }
                    .disabled(selected == nil)
            }
        }
        #else
        Section {
            ForEach(entries, id: \.self) { Text($0) }
                .onDelete { idx in idx.map { entries[$0] }.forEach { store.removeSender($0, from: kind) } }
            HStack {
                TextField("person@example.com or @domain", text: $newEntry)
                    .textInputAutocapitalization(.never).keyboardType(.emailAddress).autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add).disabled(newEntry.isEmpty)
            }
        } header: {
            Text(title)
        } footer: {
            Text(note)
        }
        #endif
    }

    private func add() {
        store.addSenders(newEntry.split { $0 == "," || $0 == " " }.map(String.init), to: kind)
        newEntry = ""
    }
}

struct AccountSetupView: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "envelope.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(LinearGradient(colors: [Color(red: 0.36, green: 0.42, blue: 1), Color(red: 0.2, green: 0.16, blue: 0.62)],
                                               startPoint: .top, endPoint: .bottom),
                                in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading) {
                    Text("Sign in to iCloud Mail").font(.title2.bold())
                    Text("Mayl reads and sends your iCloud mail directly.").foregroundStyle(.secondary)
                }
            }
            TextField("iCloud email address", text: $email)
                #if os(iOS)
                .textInputAutocapitalization(.never).keyboardType(.emailAddress).autocorrectionDisabled()
                #endif
            SecureField("App-specific password", text: $password, prompt: Text("xxxx-xxxx-xxxx-xxxx"))
                .onSubmit { Task { await signIn() } }
            Text("Use an app-specific password, not your Apple Account password. Create one at account.apple.com → Sign-In and Security → App-Specific Passwords. It's stored in your Keychain.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Link("Open account.apple.com", destination: URL(string: "https://account.apple.com")!)
                    .font(.callout)
                Spacer()
                if !store.settings.email.isEmpty {
                    Button("Cancel") { dismiss() }
                }
                Button {
                    Task { await signIn() }
                } label: {
                    if store.connecting { ProgressView().controlSize(.small) } else { Text("Sign In") }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(store.connecting || email.isEmpty || password.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(maxWidth: 460)
        .onAppear { email = store.settings.email }
    }

    private func signIn() async {
        error = await store.signIn(email: email, password: password)
    }
}
