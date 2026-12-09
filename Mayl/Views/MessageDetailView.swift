import SwiftUI
import WebKit
import QuickLook

struct MessageDetailView: View {
    @Environment(MailStore.self) private var store

    var body: some View {
        Group {
            if let d = store.detail {
                MessageContent(detail: d)
            } else if store.loadingDetail {
                ProgressView()
            } else if store.selection.count > 1 {
                ContentUnavailableView("\(store.selection.count) Messages Selected", systemImage: "envelope")
            } else {
                ContentUnavailableView("No Message Selected", systemImage: "envelope")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar { MessageToolbar() }
        // Delete in the open message deletes it too
        .onDeleteCommand { store.delete(store.targets()) }
    }
}

private struct MessageToolbar: ToolbarContent {
    @Environment(MailStore.self) private var store

    var body: some ToolbarContent {
        let uids = store.targets()
        let none = uids.isEmpty
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.delete(uids) } label: { Label("Delete", systemImage: "trash") }
                .help("Delete").disabled(none)
            if store.currentRole == .junk {
                Button { store.notJunk(uids) } label: { Label("Not Spam", systemImage: "tray.and.arrow.up") }
                    .help("Not Spam: move to Inbox and always allow the sender").disabled(none)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.reply(all: false) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                .help("Reply").disabled(store.detail == nil)
            Button { store.reply(all: true) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                .help("Reply All").disabled(store.detail == nil)
            Button { store.forward() } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                .help("Forward").disabled(store.detail == nil)
        }
    }
}

private struct MessageContent: View {
    @Environment(MailStore.self) private var store
    let detail: MessageDetail
    @State private var preview: URL?
    @State private var headerTop: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            if store.isBlocked(detail.fromAddress) {
                // As in Mail
                Banner(icon: "nosign", text: "This message is from a blocked sender.", tint: .red) {
                    Button("Unblock") { store.unblock(detail.fromAddress) }
                }
            }
            if let reason = detail.junk {
                JunkBanner(reason: reason, inJunk: store.currentRole == .junk)
            }
            if detail.isDraft {
                Banner(icon: "doc", text: "This message is a draft.", tint: .blue) {
                    Button("Continue Editing") { store.editDraft() }
                }
            }
            header
            if detail.partial {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Downloading the whole message…").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal).padding(.bottom, 6)
            } else if !detail.body.attachments.isEmpty {
                attachments
            }
            Divider()
            MessageWebView(html: html, zoom: store.settings.fontSize / 13) { url in
                if url.scheme?.lowercased() == "mailto" {
                    let addr = (url.absoluteString.dropFirst(7).split(separator: "?").first.map(String.init) ?? "")
                    store.compose(to: addr.removingPercentEncoding ?? addr)
                } else {
                    openExternally(url)
                }
            }
        }
        .quickLookPreview($preview)
    }

    private var header: some View {
        // As in Mail: photo, sender, mailbox and time; subject; To and Cc
        HStack(alignment: .center, spacing: 12) {
            Avatar(name: detail.sender, address: detail.fromAddress)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 20) {
                    // The same sizes as the message list
                    AddressChip(name: detail.fromName, address: detail.fromAddress,
                                font: .system(size: size, weight: .bold), color: .primary)
                    Spacer()
                    Label(mailboxName, systemImage: "folder")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(when).foregroundStyle(.secondary).monospacedDigit()
                }
                Text(detail.subject.isEmpty ? "(No Subject)" : detail.subject)
                    .textSelection(.enabled)
                if !detail.to.isEmpty { addressLine("To:", detail.to) }
                if !detail.cc.isEmpty { addressLine("Cc:", detail.cc) }
                if !detail.replyTo.isEmpty, MailAddress.parse(detail.replyTo).first?.addr.lowercased() != detail.fromAddress.lowercased() {
                    addressLine("Reply-To:", detail.replyTo)
                }
            }
        }
        .font(.system(size: size))
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        // Ends on the same line as the first message row (taller only if there's more to show)
        .frame(minHeight: max(0, (store.firstRowLine ?? 0) - headerTop))
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { headerTop = $0 }
    }

    /// "To:" and each person as a name with a menu, wrapping onto more lines as needed.
    private func addressLine(_ label: String, _ value: String) -> some View {
        let people = MailAddress.parse(value)
        return FlowLayout(spacing: 2, lineSpacing: 2) {
            Text(label).padding(.trailing, 8)
            ForEach(Array(people.enumerated()), id: \.offset) { i, p in
                HStack(spacing: 0) {
                    AddressChip(name: p.name, address: p.addr, font: .system(size: size))
                    if i < people.count - 1 { Text(",").foregroundStyle(.secondary) }
                }
            }
        }
    }

    private var size: CGFloat { store.settings.fontSize }

    /// "Inbox - iCloud", as in Mail.
    private var mailboxName: String {
        (store.folders.first { $0.name == detail.folder }?.displayName ?? detail.folder) + " - iCloud"
    }

    /// The time today; the date and time otherwise.
    private var when: String {
        Calendar.current.isDateInToday(detail.date)
            ? detail.date.formatted(date: .omitted, time: .shortened)
            : detail.date.formatted(date: .abbreviated, time: .shortened)
    }

    private var attachments: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(detail.body.attachments) { a in
                    AttachmentChip(attachment: a) { preview = store.file(for: a) }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }

    /// The HTML shown: the message's own, or its text. Remote images are blocked in junk.
    private var html: String {
        let blockRemote = detail.junk != nil && !store.showRemoteContent
        let csp = blockRemote
            ? "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:\">"
            : ""
        let base = """
            <meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">\(csp)
            <style>
            body { margin: 18px; font: -apple-system-body; font-family: -apple-system, sans-serif; overflow-wrap: anywhere; }
            img { max-width: 100%; height: auto; }
            blockquote { margin-left: 0; padding-left: 10px; border-left: 2px solid #8884; }
            </style>
            """
        if let h = detail.body.html {
            // HTML mail is designed for a white page, so it gets one in Dark Mode too (as in Mail)
            return base + "<style>:root { color-scheme: light; } html { background: #fff; }</style>" + h
        }
        let text = TextTools.htmlEscape(detail.body.plain)
        let linked = text.replacingOccurrences(of: #"(https?://[^\s<>"]+)"#, with: "<a href=\"$1\">$1</a>",
                                               options: .regularExpression)
        let quoted = linked.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            line.hasPrefix("&gt;") ? "<span style=\"color:#2a6fdb\">\(line)</span>" : String(line)
        }.joined(separator: "\n")
        return base + """
            <style>:root { color-scheme: light dark; } body { background: transparent; }
            a { color: -apple-system-blue; }</style>
            <div style="white-space: pre-wrap">\(quoted)</div>
            """
    }

    fileprivate func openExternally(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }
}

private struct JunkBanner: View {
    @Environment(MailStore.self) private var store
    let reason: String
    let inJunk: Bool
    @State private var showWhy = false

    var body: some View {
        Banner(icon: "xmark.bin.fill", text: inJunk ? "This message is spam." : "Mayl thinks this message is spam.",
               tint: .brown) {
            Button(showWhy ? "Hide Details" : "Why?") { showWhy.toggle() }
            if !store.showRemoteContent {
                Button("Load Images") { store.showRemoteContent = true }
                    .help("Remote images are blocked in spam so senders can't tell you opened it.")
            }
            if let d = store.detail {
                Button("Not Spam") { store.notJunk([d.key]) }
                if !inJunk { Button("Move to Spam") { store.markJunk([d.key]) } }
            }
        }
        if showWhy {
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background(Color.brown.opacity(0.08))
        }
    }
}

private struct Banner<Buttons: View>: View {
    let icon: String
    let text: String
    let tint: Color
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.callout)
            Spacer()
            buttons.controlSize(.small)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(tint.opacity(0.14))
    }
}

struct Avatar: View {
    let name: String
    var address = ""
    @State private var photo: Image?

    var body: some View {
        Group {
            if let photo {
                photo.resizable().scaledToFill()
            } else {
                Circle()
                    .fill(LinearGradient(colors: [Color(white: 0.68), Color(white: 0.5)], startPoint: .top, endPoint: .bottom))
                    .overlay(Text(initials).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white))
            }
        }
        .frame(width: 46, height: 46)
        .clipShape(Circle())
        .task(id: address) {
            // Their Contacts photo, when they have one
            photo = nil
            guard let data = await ContactsBook.photo(for: address) else { return }
            #if os(macOS)
            if let img = NSImage(data: data) { photo = Image(nsImage: img) }
            #else
            if let img = UIImage(data: data) { photo = Image(uiImage: img) }
            #endif
        }
    }

    private var initials: String {
        let words = name.split { !$0.isLetter }.prefix(2)
        let s = words.compactMap(\.first).map(String.init).joined().uppercased()
        return s.isEmpty ? "?" : s
    }
}

private struct AttachmentChip: View {
    @Environment(MailStore.self) private var store
    let attachment: Attachment
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(attachment.name).font(.caption).lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Quick Look") { open() }
            #if os(macOS)
            Button("Save Attachment…") { save() }
            #endif
            if let url = store.file(for: attachment) {
                ShareLink(item: url)
            }
        }
    }

    private var icon: String {
        let t = attachment.mimeType
        if t.hasPrefix("image/") { return "photo" }
        if t == "application/pdf" { return "doc.richtext" }
        if t.hasPrefix("text/") { return "doc.text" }
        if t.contains("zip") { return "doc.zipper" }
        return "doc"
    }

    #if os(macOS)
    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.name
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let url = panel.url {
            do { try attachment.data.write(to: url) } catch { store.report(error) }
        }
    }
    #endif
}

// MARK: - Web view (scripts off, links open in the browser)

#if os(macOS)
typealias PlatformViewRepresentable = NSViewRepresentable
#else
typealias PlatformViewRepresentable = UIViewRepresentable
#endif

struct MessageWebView: PlatformViewRepresentable {
    let html: String
    /// The Text Size setting, relative to the standard size.
    var zoom: Double = 1
    let openLink: (URL) -> Void

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHTML = ""
        var openLink: (URL) -> Void = { _ in }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url {
                openLink(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func makeWebView(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        return web
    }

    private func update(_ web: WKWebView, _ context: Context) {
        context.coordinator.openLink = openLink
        if web.pageZoom != zoom { web.pageZoom = zoom }
        guard context.coordinator.lastHTML != html else { return }
        context.coordinator.lastHTML = html
        web.loadHTMLString(html, baseURL: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView {
        let web = makeWebView(context)
        web.setValue(false, forKey: "drawsBackground")
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) { update(web, context) }
    #else
    func makeUIView(context: Context) -> WKWebView {
        let web = makeWebView(context)
        web.isOpaque = false
        web.backgroundColor = .clear
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) { update(web, context) }
    #endif
}

/// A person in the message header, shown by name; clicking it opens a menu, as in Mail:
/// their addresses from Contacts (the one used ticked), copy, block, new email, their
/// contact card, and a search for their mail.
private struct AddressChip: View {
    @Environment(MailStore.self) private var store
    @Environment(\.openURL) private var openURL
    let name: String
    let address: String
    var font: Font = .body
    var color: Color = .secondary
    @State private var hovering = false

    var body: some View {
        let shown = name.isEmpty ? address : name
        let a = address.lowercased()
        Menu {
            // Their addresses, greyed, with the one this message used ticked
            ForEach(store.addresses(sameContactAs: address), id: \.self) { other in
                Button {} label: {
                    if other == a { Label(other, systemImage: "checkmark") } else { Text(other) }
                }
                .disabled(true)
            }
            Divider()
            Button("Copy Address") { copy(OutgoingMessage.address(name, address)) }
            if store.isVIP(a) {
                Button("Remove from VIPs") { store.vips.remove(a) }
            } else {
                Button("Add to VIPs") { store.vips.insert(a) }
            }
            if store.isBlocked(address) {
                Button("Unblock Sender") { store.removeSender(a, from: .blocked) }
            } else if !store.myAddresses.contains(a) {
                Button("Block Sender") { store.addSenders([a], to: .blocked) }
            }
            Button("New Email") { store.compose(to: OutgoingMessage.address(name, address)) }
            Divider()
            if store.forgottenRecipients.contains(a) {
                Button("Add to Previous Recipients List") { store.forgottenRecipients.remove(a) }
            } else {
                Button("Remove from Previous Recipients List") { store.forgottenRecipients.insert(a) }
            }
            #if os(macOS)
            if let c = store.contact(for: address), !c.contactID.isEmpty,
               let url = URL(string: "addressbook://" + c.contactID) {
                Button("Show Contact Card") { openURL(url) }
            }
            #endif
            Button("Search for “\(shown)”") { store.searchFor(name, address: address) }
        } label: {
            // As in Mail: blue with a chevron when the pointer is over it
            HStack(spacing: 2) {
                if store.isVIP(a) { Image(systemName: "star.fill").imageScale(.small) }
                Text(shown).font(font)
                if hovering { Image(systemName: "chevron.down").font(.caption2.weight(.bold)) }
            }
            .foregroundStyle(hovering ? .white : color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(hovering ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 4))
            .padding(.horizontal, -4)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(address)
        .onAppear { store.loadPeople() }
    }

    private func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
    }
}

/// Lays views out left to right, wrapping onto new lines, like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - s.height) / 2), proposal: .unspecified)
                x += s.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows = [Row()]
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].items.isEmpty && rows[rows.count - 1].width + spacing + s.width > width {
                rows.append(Row())
            }
            var r = rows[rows.count - 1]
            r.width += (r.items.isEmpty ? 0 : spacing) + s.width
            r.height = max(r.height, s.height)
            r.items.append(i)
            rows[rows.count - 1] = r
        }
        return rows
    }
}
