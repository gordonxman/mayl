import SwiftUI
import WebKit
import UniformTypeIdentifiers

struct ComposeView: View {
    @Environment(MailStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var draft: ComposeDraft
    @State private var saving = false
    @State private var error: String?
    @State private var showBcc = false
    @State private var importing = false
    @State private var confirmClose = false
    @State private var edited = false
    @State private var quoteHeight: CGFloat = 200
    @State private var bodySelection: TextSelection?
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
                    .disabled(saving)
                    Button { send() } label: { Label("Send", systemImage: "paperplane.fill") }
                    .help("Send")
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(draft.to.trimmingCharacters(in: .whitespaces).isEmpty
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
                store.loadPeople()
                showBcc = !draft.bcc.isEmpty
                focus = draft.to.isEmpty ? .to : .body
                if !draft.to.isEmpty {
                    // Replies and forwards start typing at the very top, as in Mail. Again a
                    // moment later, once the editor is in the window and can take it.
                    bodySelection = TextSelection(insertionPoint: draft.body.startIndex)
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        focus = .body
                        bodySelection = TextSelection(insertionPoint: draft.body.startIndex)
                    }
                }
            }
    }

    private var content: some View {
        VStack(spacing: 0) {
            AddressField(label: "To:", text: $draft.to, field: .to, focus: $focus) {
                Button { showBcc.toggle() } label: { Text("Bcc").font(.caption) }
                    .buttonStyle(.borderless)
                    .help("Show the Bcc field")
            }
            Divider()
            AddressField(label: "Cc:", text: $draft.cc, field: .cc, focus: $focus)
            if showBcc {
                Divider()
                AddressField(label: "Bcc:", text: $draft.bcc, field: .bcc, focus: $focus)
            }
            Divider()
            field("Subject:", text: $draft.subject, .subject)
            Divider()
            HStack {
                Text("From:").foregroundStyle(.secondary).frame(width: 62, alignment: .trailing)
                // Only addresses iCloud will send from
                Picker("From", selection: Binding(
                    get: { draft.from ?? store.settings.fromAddress },
                    set: { draft.from = $0 })) {
                    ForEach(fromChoices, id: \.self) { a in
                        Text(OutgoingMessage.address(store.settings.fullName, a)).tag(a)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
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
            if let quote = draft.quote {
                // A reply or forward: what you write, then the original as it looked (as in Mail)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        editor
                            .scrollDisabled(true)
                            .frame(minHeight: 90)
                            .fixedSize(horizontal: false, vertical: true)
                        QuoteView(html: quote.quotedHTML, height: $quoteHeight)
                            .frame(height: quoteHeight)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 14)
                    }
                }
            } else {
                editor
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }

    private var editor: some View {
        TextEditor(text: $draft.body, selection: $bodySelection)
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

    private var fromChoices: [String] {
        var c = store.settings.fromAddresses
        let current = draft.from ?? store.settings.fromAddress
        if !c.contains(current) { c.insert(current, at: 0) }
        return c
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

    /// Closes at once; the message is sent in the background (the toolbar says "Sending").
    private func send() {
        do {
            try store.send(draft)
            edited = false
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

/// To, Cc or Bcc: as you type, people from Contacts (and mail you've had) are suggested
/// below; click one, or use the arrow keys and Return, to fill in the name and address.
private struct AddressField<Accessory: View>: View {
    @Environment(MailStore.self) private var store
    let label: String
    @Binding var text: String
    let field: ComposeView.Field
    var focus: FocusState<ComposeView.Field?>.Binding
    @ViewBuilder var accessory: () -> Accessory
    @State private var highlighted = 0
    @State private var dismissed = false
    @State private var keyMonitor = KeyMonitor()

    init(label: String, text: Binding<String>, field: ComposeView.Field,
         focus: FocusState<ComposeView.Field?>.Binding,
         @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.label = label
        self._text = text
        self.field = field
        self.focus = focus
        self.accessory = accessory
    }

    /// What's being typed: the text after the last comma.
    private var fragment: String {
        String(text.split(separator: ",", omittingEmptySubsequences: false).last ?? "")
            .trimmingCharacters(in: .whitespaces)
    }

    private var suggestions: [Person] {
        guard focus.wrappedValue == field, !dismissed, !fragment.contains("<") else { return [] }
        let already = Set(MailAddress.parse(text).map { $0.addr.lowercased() })
        return store.people(matching: fragment, excluding: already, limit: 6)
    }

    var body: some View {
        let list = suggestions
        HStack {
            Text(label).foregroundStyle(.secondary).frame(width: 62, alignment: .trailing)
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .focused(focus, equals: field)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                #endif
                .onChange(of: text) { _, _ in highlighted = 0; dismissed = false }
                #if os(macOS)
                // The text field takes the arrow keys and Return itself, so watch for them first
                .onChange(of: list.isEmpty, initial: true) { _, empty in
                    if empty { stopKeys() } else { startKeys() }
                }
                .onDisappear { stopKeys() }
                #else
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.return) { pick() }
                .onKeyPress(.tab) { pick() }
                .onKeyPress(.escape) { dismiss() }
                #endif
            accessory()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .overlay(alignment: .topLeading) {
            if !list.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, p in
                        Button { choose(p) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name.isEmpty ? p.address : p.name)
                                if !p.name.isEmpty {
                                    Text(p.address).font(.caption).foregroundStyle(i == highlighted ? .white.opacity(0.85) : .secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .foregroundStyle(i == highlighted ? .white : .primary)
                            .background(i == highlighted ? Color.accentColor : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { if $0 { highlighted = i } }
                    }
                }
                .padding(4)
                .frame(width: 320)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.separator))
                .shadow(radius: 8, y: 3)
                .offset(x: 80, y: 32)
            }
        }
        .zIndex(list.isEmpty ? 0 : 10)
    }

    private func move(_ by: Int) -> KeyPress.Result {
        let list = suggestions
        guard !list.isEmpty else { return .ignored }
        highlighted = min(max(highlighted + by, 0), list.count - 1)
        return .handled
    }

    private func pick() -> KeyPress.Result {
        let list = suggestions
        guard list.indices.contains(highlighted) else { return .ignored }
        choose(list[highlighted])
        return .handled
    }

    private func dismiss() -> KeyPress.Result {
        guard !suggestions.isEmpty else { return .ignored }
        dismissed = true
        return .handled
    }

    #if os(macOS)
    /// While suggestions show: ↓ ↑ move, Return or Tab picks, Esc hides them.
    private func startKeys() {
        guard keyMonitor.token == nil else { return }
        let field = self
        keyMonitor.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard field.focus.wrappedValue == field.field else { return event }
            let result: KeyPress.Result
            switch event.keyCode {
            case 125: result = field.move(1)
            case 126: result = field.move(-1)
            case 36, 76, 48: result = field.pick()
            case 53: result = field.dismiss()
            default: return event
            }
            return result == .handled ? nil : event
        }
    }

    private func stopKeys() {
        if let t = keyMonitor.token { NSEvent.removeMonitor(t) }
        keyMonitor.token = nil
    }
    #endif

    /// Replaces what's being typed with the person, ready for the next address.
    private func choose(_ p: Person) {
        var parts = text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        parts = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        parts.append(p.formatted)
        text = parts.joined(separator: ", ") + ", "
        highlighted = 0
    }
}

/// Holds an NSEvent monitor for a view (a class, so the view can change it).
final class KeyMonitor {
    var token: Any?
}

/// The quoted original in a reply or forward, rendered as HTML at its full height, so it
/// scrolls with what you write.
private struct QuoteView: PlatformViewRepresentable {
    let html: String
    @Binding var height: CGFloat

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: QuoteView
        var lastHTML = ""
        init(_ parent: QuoteView) { self.parent = parent }

        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            measure(web)
            // Images can arrive after the page: measure again shortly
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.measure(web) }
        }

        func measure(_ web: WKWebView) {
            web.evaluateJavaScript("document.documentElement.scrollHeight") { value, _ in
                if let h = value as? CGFloat, h > 0, abs(h - self.parent.height) > 1 { self.parent.height = h }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Links in the quote aren't followed from here
            decisionHandler(action.navigationType == .linkActivated ? .cancel : .allow)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private func make(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let web = QuoteWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        #if os(macOS)
        web.setValue(false, forKey: "drawsBackground")
        #else
        web.isOpaque = false
        web.scrollView.isScrollEnabled = false
        #endif
        return web
    }

    private func update(_ web: WKWebView, _ context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.lastHTML != html else { return }
        context.coordinator.lastHTML = html
        web.loadHTMLString("""
            <meta charset="utf-8"><style>
            :root { color-scheme: light; } html, body { margin: 0; overflow: hidden; }
            body { font: -apple-system-body; font-family: -apple-system, sans-serif; overflow-wrap: anywhere; }
            img { max-width: 100%; height: auto; }
            </style>
            """ + html, baseURL: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { make(context) }
    func updateNSView(_ web: WKWebView, context: Context) { update(web, context) }
    #else
    func makeUIView(context: Context) -> WKWebView { make(context) }
    func updateUIView(_ web: WKWebView, context: Context) { update(web, context) }
    #endif
}

/// The quote is shown at its full height inside the compose window's scroll view, so it
/// mustn't keep the scroll wheel to itself: it hands scrolling on to the window.
final class QuoteWebView: WKWebView {
    #if os(macOS)
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
    #endif
}
