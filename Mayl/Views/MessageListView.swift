import SwiftUI

struct MessageListView: View {
    @Environment(MailStore.self) private var store
    @State private var confirmErase = false
    @State private var rowTops: [Int: CGFloat] = [:]
    @State private var listTop: CGFloat = 0

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selection) {
            ForEach(store.visibleMessages) { m in
                MessageRow(message: m, role: store.currentRole, size: store.settings.fontSize,
                           blocked: store.isBlocked(m.fromAddress))
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { y in
                        rowTops[m.uid] = y
                    }
                    .tag(m.uid)
                    .draggable(store.dragPayload(for: m.uid))
                    .swipeActions(edge: .leading) {
                        Button { store.toggleRead([m.uid]) } label: {
                            Label(m.seen ? "Unread" : "Read", systemImage: m.seen ? "envelope.badge" : "envelope.open")
                        }
                        .tint(.blue)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { store.delete([m.uid]) } label: { Label("Delete", systemImage: "trash") }
                        Button { store.toggleFlag([m.uid]) } label: { Label("Flag", systemImage: "flag") }
                            .tint(.orange)
                    }
            }
            if store.canLoadMore {
                HStack {
                    Spacer()
                    Button("Load More Messages") { store.loadMore() }
                        .buttonStyle(.borderless)
                    Spacer()
                }
                .padding(.vertical, 6)
            }
        }
        .listStyle(.plain)
        // The list's own idea of a row's height: without it, a message arriving at the top
        // can be given a one-line row, whatever height the row asks for
        .environment(\.defaultMinListRowHeight, MessageRow.height(store.settings.fontSize))
        // New mail drops in without the insert animation, which is when the height went wrong
        .transaction { $0.animation = nil }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { listTop = $0; lineUpHeader() }
        .onChange(of: rowTops) { _, _ in lineUpHeader() }
        // The Delete key deletes the selected messages, as in Mail
        .onDeleteCommand { store.delete(store.targets()) }
        .contextMenu(forSelectionType: Int.self) { uids in
            MessageMenu(uids: Array(uids))
        }
        .overlay {
            if store.visibleMessages.isEmpty && !store.loadingList && !store.searching {
                if !store.isSearching {
                    ContentUnavailableView("No Messages", systemImage: store.currentFolder?.icon ?? "tray")
                } else {
                    ContentUnavailableView.search(text: store.search)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                #if os(macOS)
                Divider()   // the line under the mailbox title, as in Mail
                #endif
                if (store.currentRole == .junk || store.currentRole == .trash) && !store.messages.isEmpty {
                    EraseBar(role: store.currentRole) { confirmErase = true }
                    Divider()
                }
            }
        }
        .navigationTitle(store.listTitle)
        #if os(macOS)
        .navigationSubtitle(subtitle)
        #endif
        .toolbar {
            // What Mayl is busy with, beside the buttons (not inside one). Always there at a
            // fixed width, so the toolbar doesn't change size when it comes and goes.
            ToolbarItem {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    if let activity = store.activity {
                        Text(activity).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(width: 120, alignment: .trailing)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Button { store.refresh() } label: { Label("Get Mail", systemImage: "envelope") }
                .help("Get New Mail")
                Button { store.compose() } label: { Label("New Message", systemImage: "square.and.pencil") }
                    .help("New Message")
            }
        }
        .refreshable { store.refresh() }
        .confirmationDialog(eraseTitle, isPresented: $confirmErase) {
            Button("Delete Permanently", role: .destructive) {
                if let f = store.selectedFolder { store.eraseFolder(f) }
            }
        } message: {
            Text("All \(store.total) messages are deleted from iCloud for good. You can't undo this.")
        }
    }

    /// The first row line is one row pitch (row top to next row top) below the top of the
    /// list, wherever the list is scrolled to.
    private func lineUpHeader() {
        let rows = store.visibleMessages.prefix(2).map(\.uid)
        guard rows.count == 2, let a = rowTops[rows[0]], let b = rowTops[rows[1]], b > a else { return }
        let line = listTop + 1 + (b - a)   // 1: the line under the mailbox title
        if abs((store.firstRowLine ?? 0) - line) > 0.5 { store.firstRowLine = line }
    }

    private var subtitle: String {
        let unread = store.currentFolder?.unseen ?? 0
        let n = store.total
        let counts = "\(n) message\(n == 1 ? "" : "s")" + (unread > 0 ? ", \(unread) unread" : "")
        // Sending shows under the mailbox name too, where there's always room for it
        return store.sending > 0 ? "Sending \(store.sending == 1 ? "1 message" : "\(store.sending) messages")…" : counts
    }

    private var eraseTitle: String {
        store.currentRole == .junk ? "Delete all spam permanently?" : "Erase all deleted messages?"
    }
}

private struct EraseBar: View {
    let role: FolderRole
    let erase: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: role == .junk ? "xmark.bin.fill" : "trash.fill").foregroundStyle(.secondary)
            Text(role == .junk ? "Spam is marked as read; all spam senders are automatically blocked." : "Deleted messages stay here until you erase them.")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button(role == .junk ? "Delete All…" : "Erase…", role: .destructive, action: erase)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
    }
}

struct MessageRow: View {
    let message: MessageSummary
    let role: FolderRole
    var size: CGFloat = 13
    var blocked = false

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(spacing: 6) {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 9, height: 9)
                    .opacity(message.seen ? 0 : 1)
                if message.answered {
                    Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 8)).foregroundStyle(.secondary)
                } else if message.forwarded {
                    Image(systemName: "arrowshape.turn.up.right.fill").font(.system(size: 8)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 12)
            .padding(.top, 4)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    if blocked {
                        // From a blocked sender, as in Mail
                        Image(systemName: "nosign")
                            .font(.system(size: size - 1, weight: .semibold))
                            .foregroundStyle(.red)
                            .help("From a blocked sender")
                    }
                    Text(who)
                        .font(.system(size: size, weight: message.seen ? .semibold : .bold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if message.hasAttachments {
                        Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(MessageRow.shortDate(message.date))
                        .font(.system(size: size))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(message.subject.isEmpty ? "(No Subject)" : message.subject)
                        .font(.system(size: size))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let mailbox = message.mailbox {
                        Text(mailbox).font(.system(size: size - 2)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if message.flagged {
                        Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange)
                    }
                }
                // Always two lines, so every row is the same height (macOS lists can keep a
                // stale height for a row whose content changes, cutting it off)
                if let junk = message.junk, role != .junk {
                    Text("Spam: " + junk)
                        .font(.system(size: size))
                        .foregroundStyle(.brown)
                        .lineLimit(2, reservesSpace: true)
                } else {
                    Text(message.preview)
                        .font(.system(size: size))
                        .foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
        // A fixed height worked out from the text size, never from the content: the list
        // keeps the first height it measures for a row, and a row that arrives (new mail)
        // before its text is laid out was being cut to one line
        .frame(height: Self.height(size), alignment: .top)
        .clipped()
    }

    /// Four lines of text (sender, subject, two of preview), the gaps between them and padding.
    static func height(_ size: CGFloat) -> CGFloat {
        #if os(macOS)
        let f = NSFont.systemFont(ofSize: size)
        let line = ceil(f.ascender - f.descender + f.leading)
        #else
        let f = UIFont.systemFont(ofSize: size)
        let line = ceil(f.lineHeight)
        #endif
        return line * 4 + 2 * 3 + 5 * 2
    }

    /// Sent and Drafts show who it's to, like Mail.
    private var who: String {
        if role == .sent || role == .drafts { return message.to.isEmpty ? "No Recipients" : message.to }
        return message.sender.isEmpty ? "(Unknown Sender)" : message.sender
    }

    static func shortDate(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: d, to: Date()).day, days < 7 {
            return d.formatted(.dateTime.weekday(.wide))
        }
        return d.formatted(date: .numeric, time: .omitted)
    }
}

/// Right-click menu for messages (also used by the message view's toolbar menus).
struct MessageMenu: View {
    @Environment(MailStore.self) private var store
    let uids: [Int]

    var body: some View {
        if !uids.isEmpty {
            let one = uids.count == 1 ? store.summary(uids[0]) : nil
            if let one, store.detail?.key == one.uid {
                Button("Reply") { store.reply(all: false) }
                Button("Reply All") { store.reply(all: true) }
                Button("Forward") { store.forward() }
                Divider()
            }
            let unread = uids.contains { store.summary($0)?.seen == false }
            Button(unread ? "Mark as Read" : "Mark as Unread") { store.setRead(unread, uids) }
            let unflagged = uids.contains { store.summary($0)?.flagged == false }
            Button(unflagged ? "Flag" : "Unflag") { store.toggleFlag(uids) }
            Divider()
            MoveMenu(uids: uids)
            Button("Archive") { store.archive(uids) }
            if store.currentRole == .junk || uids.contains(where: { store.summary($0)?.junk != nil }) {
                Button("Not Spam") { store.notJunk(uids) }
            }
            if store.currentRole != .junk {
                Button("Move to Spam") { store.markJunk(uids) }
            }
            Divider()
            if let one, !one.fromAddress.isEmpty {
                let addr = one.fromAddress.lowercased()
                let domain = addr.split(separator: "@").last.map(String.init) ?? ""
                if store.isBlocked(addr) {
                    Button("Unblock \(addr)") { store.unblockSender(of: uids) }
                } else {
                    Button("Block \(addr)") { store.blockSender(of: uids, wholeDomain: false) }
                    Button("Block Everyone @\(domain)") { store.blockSender(of: uids, wholeDomain: true) }
                }
                if !store.isAllowed(addr) {
                    Button("Always Allow \(addr)") { store.allowSender(of: uids) }
                }
            } else {
                Button("Block Senders") { store.blockSender(of: uids, wholeDomain: false) }
                Button("Always Allow Senders") { store.allowSender(of: uids) }
            }
            Divider()
            Button("Delete", role: .destructive) { store.delete(uids) }
        }
    }
}

struct MoveMenu: View {
    @Environment(MailStore.self) private var store
    let uids: [Int]

    var body: some View {
        Menu("Move To") {
            ForEach(store.folders.filter { $0.name != store.selectedFolder }) { f in
                Button { store.move(uids, to: f.name) } label: { Label(f.displayName, systemImage: f.icon) }
            }
        }
    }
}
