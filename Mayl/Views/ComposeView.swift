import SwiftUI
import UniformTypeIdentifiers

struct ComposeView: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var draft: ComposeDraft
    @State private var sending = false
    @State private var saving = false
    @State private var error: String?
    @State private var showBcc = false
    @State private var importing = false
    @State private var confirmClose = false
    @State private var edited = false
    @FocusState private var focus: Field?

    enum Field { case to, cc, bcc, subject, body }

    var body: some View {
        content
            .navigationTitle(draft.subject.isEmpty ? "New Message" : draft.subject)
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { edited ? (confirmClose = true) : dismiss() }
                }
                #endif
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { importing = true } label: { Label("Attach", systemImage: "paperclip") }
                        .help("Attach files")
                    Button { Task { await save() } } label: {
                        if saving { ProgressView().controlSize(.small) } else { Label("Save Draft", systemImage: "square.and.arrow.down") }
                    }
                    .help("Save to Drafts")
                    .keyboardShortcut("s")
                    .disabled(saving || sending)
                    Button { Task { await send() } } label: {
                        if sending { ProgressView().controlSize(.small) } else { Label("Send", systemImage: "paperplane.fill") }
                    }
                    .help("Send")
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(sending || draft.to.trimmingCharacters(in: .whitespaces).isEmpty
                              && draft.cc.isEmpty && draft.bcc.isEmpty)
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { attach(urls) }
            }
            .alert("Couldn't Send", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
            .confirmationDialog("Save this message as a draft?", isPresented: $confirmClose) {
                Button("Save Draft") { Task { await save(); dismiss() } }
                Button("Delete Draft", role: .destructive) { dismiss() }
            }
            .onChange(of: draft) { _, _ in edited = true }
            .onAppear {
                showBcc = !draft.bcc.isEmpty
                focus = draft.to.isEmpty ? .to : .body
            }
    }

    private var content: some View {
        VStack(spacing: 0) {
            field("To:", text: $draft.to, .to) {
                Button { showBcc.toggle() } label: { Text("Bcc").font(.caption) }
                    .buttonStyle(.borderless)
                    .help("Show the Bcc field")
            }
            Divider()
            field("Cc:", text: $draft.cc, .cc)
            if showBcc {
                Divider()
                field("Bcc:", text: $draft.bcc, .bcc)
            }
            Divider()
            field("Subject:", text: $draft.subject, .subject)
            Divider()
            HStack {
                Text("From:").foregroundStyle(.secondary)
                Text(OutgoingMessage.address(store.settings.fullName, store.settings.fromAddress))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            if !draft.attachments.isEmpty {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(draft.attachments) { a in
                            HStack(spacing: 4) {
                                Image(systemName: "doc").foregroundStyle(.secondary)
                                Text(a.name).lineLimit(1)
                                Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
                                    .foregroundStyle(.secondary)
                                Button { draft.attachments.removeAll { $0.id == a.id } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove")
                            }
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.quaternary, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
            }
            Divider()
            TextEditor(text: $draft.body)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .focused($focus, equals: .body)
                .dropDestination(for: URL.self) { urls, _ in
                    attach(urls)
                    return true
                }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }

    private func field<Accessory: View>(_ label: String, text: Binding<String>, _ f: Field,
                                        @ViewBuilder accessory: () -> Accessory = { EmptyView() }) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary).frame(width: 62, alignment: .trailing)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .focused($focus, equals: f)
                #if os(iOS)
                .keyboardType(f == .subject ? .default : .emailAddress)
                .textInputAutocapitalization(f == .subject ? .sentences : .never)
                .autocorrectionDisabled(f != .subject)
                #endif
            accessory()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private func attach(_ urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { continue }
            let copy = Paths.tempFile(named: url.lastPathComponent)
            guard (try? data.write(to: copy)) != nil else { continue }
            draft.attachments.append(DraftAttachment(path: copy.path, name: url.lastPathComponent, size: data.count))
        }
    }

    private func send() async {
        sending = true
        defer { sending = false }
        do {
            try await store.send(draft)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            draft = try await store.saveDraft(draft)
            edited = false
        } catch {
            self.error = error.localizedDescription
        }
    }
}
