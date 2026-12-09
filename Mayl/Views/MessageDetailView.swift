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
    }
}

private struct MessageToolbar: ToolbarContent {
    @Environment(MailStore.self) private var store

    var body: some ToolbarContent {
        let uids = store.targets()
        let none = uids.isEmpty
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.archive(uids) } label: { Label("Archive", systemImage: "archivebox") }
                .help("Archive").disabled(none)
            Button { store.delete(uids) } label: { Label("Delete", systemImage: "trash") }
                .help("Delete").disabled(none)
            if store.currentRole == .junk {
                Button { store.notJunk(uids) } label: { Label("Not Spam", systemImage: "tray.and.arrow.up") }
                    .help("Not Spam: move to Inbox and always allow the sender").disabled(none)
            } else {
                Button { store.markJunk(uids) } label: { Label("Spam", systemImage: "xmark.bin") }
                    .help(store.settings.blockOnJunk ? "Move to Spam and block the sender" : "Move to Spam").disabled(none)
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
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.toggleFlag(uids) } label: { Label("Flag", systemImage: "flag") }
                .help("Flag").disabled(none)
            Menu {
                ForEach(store.folders.filter { $0.name != store.selectedFolder }) { f in
                    Button { store.move(uids, to: f.name) } label: { Label(f.displayName, systemImage: f.icon) }
                }
            } label: {
                Label("Move To", systemImage: "folder")
            }
            .help("Move to a mailbox").disabled(none)
        }
    }
}

private struct MessageContent: View {
    @Environment(MailStore.self) private var store
    let detail: MessageDetail
    @State private var preview: URL?

    var body: some View {
        VStack(spacing: 0) {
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
            MessageWebView(html: html) { url in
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
        HStack(alignment: .top, spacing: 12) {
            Avatar(name: detail.sender)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(detail.sender).font(.headline).textSelection(.enabled)
                    if !detail.fromName.isEmpty {
                        Text(detail.fromAddress).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Text(detail.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Text(detail.subject.isEmpty ? "(No Subject)" : detail.subject)
                    .font(.subheadline.weight(.semibold)).textSelection(.enabled)
                if !detail.to.isEmpty { addressLine("To:", detail.to) }
                if !detail.cc.isEmpty { addressLine("Cc:", detail.cc) }
                if !detail.replyTo.isEmpty, MailAddress.parse(detail.replyTo).first?.addr.lowercased() != detail.fromAddress.lowercased() {
                    addressLine("Reply-To:", detail.replyTo)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func addressLine(_ label: String, _ value: String) -> some View {
        let names = MailAddress.parse(value).map { $0.name.isEmpty ? $0.addr : $0.name }
        let tag = Text(label + " ").foregroundStyle(.secondary)
        return Text("\(tag)\(names.joined(separator: ", "))")
            .font(.subheadline)
            .lineLimit(2)
            .textSelection(.enabled)
            .help(value)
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

    private func openExternally(_ url: URL) {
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
                Button("Not Spam") { store.notJunk([d.uid]) }
                if !inJunk { Button("Move to Spam") { store.markJunk([d.uid]) } }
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

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(white: 0.68), Color(white: 0.5)], startPoint: .top, endPoint: .bottom))
            .frame(width: 40, height: 40)
            .overlay(Text(initials).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white))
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
