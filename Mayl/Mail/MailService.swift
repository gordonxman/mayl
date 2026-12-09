// Everything Mayl does with the iCloud account: folders, message lists (with the junk
// filter applied), reading, filing, deleting and sending. Two IMAP connections: one for
// lists, one for opening and changing messages, so clicking a message never waits on a sync.
import Foundation

struct ListResult {
    var messages: [MessageSummary]
    var total: Int
    var movedToJunk: Int
}

actor MailService {
    let email: String
    private let password: String
    private let lists: IMAPSession
    private let actions: IMAPSession
    private(set) var folders: [Folder] = []

    private struct Cached {
        var summary: MessageSummary
        let mail: Mail              // headers + text, kept to re-check when the rules change
        var rulesVersion: Int
    }
    private struct FolderCache {
        var validity: Int
        var items: [Int: Cached] = [:]
    }
    private var caches: [String: FolderCache] = [:]

    /// How much of each message is read to list and classify it.
    private let previewBytes = 40_000

    init(email: String, password: String) {
        self.email = email
        self.password = password
        lists = IMAPSession(email: email, password: password)
        actions = IMAPSession(email: email, password: password)
    }

    func close() async {
        await lists.logout()
        await actions.logout()
    }

    // MARK: Folders

    func loadFolders() async throws -> [Folder] {
        let infos = try await lists.folders()
        folders = infos.map {
            Folder(name: $0.name, role: FolderRole.of(name: $0.name, flags: $0.flags),
                   unseen: $0.unseen, total: $0.total, delimiter: $0.delimiter)
        }
        // One folder per role; any extra "Sent"-like folders are shown as ordinary ones.
        var seen = Set<FolderRole>()
        folders = folders.map { f in
            if f.role == .other || !seen.contains(f.role) { seen.insert(f.role); return f }
            return Folder(name: f.name, role: .other, unseen: f.unseen, total: f.total, delimiter: f.delimiter)
        }
        folders.sort { a, b in
            a.role.order != b.role.order ? a.role.order < b.role.order
                : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return folders
    }

    func folderName(for role: FolderRole) -> String? {
        folders.first { $0.role == role }?.name
    }

    private func role(of folder: String) -> FolderRole {
        folders.first { $0.name == folder }?.role ?? (folder.uppercased() == "INBOX" ? .inbox : .other)
    }

    /// The folder for a role, created if iCloud doesn't have one (Archive, usually).
    private func ensureFolder(_ role: FolderRole, name: String) async throws -> String {
        if let f = folderName(for: role) { return f }
        try await actions.create(name)
        _ = try await loadFolders()
        return folderName(for: role) ?? name
    }

    // MARK: Lists

    /// The newest `limit` messages, newest first. In the Inbox, spam is marked read and
    /// moved to the Junk mailbox (shown as Spam).
    func list(_ folder: String, limit: Int, rules: JunkRules) async throws -> ListResult {
        let (validity, uids) = try await lists.uids(in: folder)
        var cache = caches[folder] ?? FolderCache(validity: validity)
        if cache.validity != validity { cache = FolderCache(validity: validity) }
        let present = Set(uids)
        cache.items = cache.items.filter { present.contains($0.key) }

        let window = Array(uids.suffix(limit))
        let known = window.filter { cache.items[$0] != nil }
        let missing = window.filter { cache.items[$0] == nil }.reversed()

        // New messages, newest first, in batches
        var batch: [Int] = []
        for uid in missing {
            batch.append(uid)
            if batch.count == 40 || uid == missing.last {
                for m in try await lists.fetchPartial(batch, in: folder, bytes: previewBytes) {
                    if let c = makeCached(m) { cache.items[m.uid] = c }
                }
                batch.removeAll()
            }
        }
        // Flags may have changed elsewhere (read on the iPhone, say)
        for (uid, flags) in try await lists.fetchFlags(known, in: folder) {
            cache.items[uid]?.summary.apply(flags: flags)
        }
        // Junk verdicts, worked out again only when the rules changed
        let checkJunk = ![.junk, .trash, .sent, .drafts].contains(role(of: folder))
        for uid in window {
            guard var c = cache.items[uid], c.rulesVersion != rules.version else { continue }
            c.summary.junk = checkJunk ? Junk.verdict(c.mail, rules: rules) : nil
            c.rulesVersion = rules.version
            cache.items[uid] = c
        }

        var moved = 0
        // All spam goes to Spam, read: from the Inbox and from any other mailbox of yours
        if checkJunk, let junkFolder = folderName(for: .junk) {
            let junk = window.filter { cache.items[$0]?.summary.junk != nil }
            if !junk.isEmpty {
                try await lists.store(junk, in: folder, flags: "\\Seen", add: true)
                try await lists.move(junk, from: folder, to: junkFolder)
                for uid in junk { cache.items[uid] = nil }
                caches[junkFolder] = nil
                moved = junk.count
            }
        }
        caches[folder] = cache
        let messages = window.reversed().compactMap { cache.items[$0]?.summary }
        return ListResult(messages: messages, total: uids.count - moved, movedToJunk: moved)
    }

    private func makeCached(_ m: FetchedMessage) -> Cached? {
        guard let body = m.body else { return nil }
        let mail = Mail(raw: body)
        let from = MailAddress.parse(mail.header("From")).first
        let to = MailAddress.parse(mail.header("To")).map { $0.name.isEmpty ? $0.addr : $0.name }
        let (preview, attach) = TextTools.preview(raw: body)
        var s = MessageSummary(
            uid: m.uid, fromName: from?.name ?? "", fromAddress: from?.addr ?? "",
            to: to.joined(separator: ", "), subject: mail.header("Subject"),
            date: MailDate.parse(header: mail.header("Date")) ?? MailDate.parse(internal: m.internalDate) ?? Date(),
            seen: false, flagged: false, answered: false, forwarded: false,
            preview: preview, hasAttachments: attach, junk: nil)
        s.apply(flags: m.flags)
        return Cached(summary: s, mail: mail, rulesVersion: -1)
    }

    // MARK: Reading

    func message(_ uid: Int, in folder: String, rules: JunkRules, markRead: Bool) async throws -> MessageDetail {
        let m = try await actions.fetchFull(uid, in: folder)
        let raw = m.body ?? Data()
        if markRead && !m.flags.contains(where: { $0.lowercased() == "\\seen" }) {
            try await actions.store([uid], in: folder, flags: "\\Seen", add: true)
            caches[folder]?.items[uid]?.summary.seen = true
        }
        let mail = Mail(raw: raw)
        let from = MailAddress.parse(mail.header("From")).first
        let r = role(of: folder)
        let junk: String? = r == .junk || ![.trash, .sent, .drafts].contains(r) ? Junk.verdict(mail, rules: rules) : nil
        return MessageDetail(
            uid: uid, folder: folder, fromName: from?.name ?? "", fromAddress: from?.addr ?? "",
            from: mail.header("From"), to: mail.header("To"), cc: mail.header("Cc"),
            replyTo: mail.header("Reply-To"),
            date: MailDate.parse(header: mail.header("Date")) ?? Date(),
            subject: mail.header("Subject"), messageID: mail.header("Message-ID"),
            references: mail.header("References"), body: ParsedBody(raw: raw), junk: junk,
            isDraft: r == .drafts || m.flags.contains { $0.lowercased() == "\\draft" })
    }

    // MARK: Changing

    func setFlag(_ flag: String, _ on: Bool, uids: [Int], in folder: String) async throws {
        try await actions.store(uids, in: folder, flags: flag, add: on)
        for uid in uids {
            switch flag {
            case "\\Seen": caches[folder]?.items[uid]?.summary.seen = on
            case "\\Flagged": caches[folder]?.items[uid]?.summary.flagged = on
            default: break
            }
        }
    }

    /// Marks everything unread in the folder as read (used for Spam). Returns how many.
    func markAllRead(in folder: String) async throws -> Int {
        let uids = try await actions.unseen(in: folder)
        try await setFlag("\\Seen", true, uids: uids, in: folder)
        return uids.count
    }

    func move(_ uids: [Int], from folder: String, to dest: String) async throws {
        guard folder != dest else { return }
        try await actions.move(uids, from: folder, to: dest)
        forget(uids, in: folder)
        caches[dest] = nil
    }

    func archive(_ uids: [Int], from folder: String) async throws {
        let dest = try await ensureFolder(.archive, name: "Archive")
        try await move(uids, from: folder, to: dest)
    }

    /// Moves to Trash, or deletes for good if they're already in Trash.
    func delete(_ uids: [Int], in folder: String) async throws {
        if role(of: folder) == .trash || folderName(for: .trash) == nil {
            try await actions.expunge(uids, in: folder)
            forget(uids, in: folder)
        } else {
            try await move(uids, from: folder, to: folderName(for: .trash)!)
        }
    }

    /// Deletes everything in the folder for good (Erase Junk / Erase Deleted Messages).
    func eraseAll(in folder: String) async throws -> Int {
        let (_, uids) = try await actions.uids(in: folder)
        try await actions.expunge(uids, in: folder)
        caches[folder] = nil
        return uids.count
    }

    func createFolder(_ name: String) async throws {
        try await actions.create(name)
    }

    func deleteFolder(_ name: String) async throws {
        try await actions.delete(name)
        caches[name] = nil
    }

    private func forget(_ uids: [Int], in folder: String) {
        for uid in uids { caches[folder]?.items[uid] = nil }
    }

    // MARK: Sending

    /// Sends through iCloud. Returns once iCloud has accepted the message.
    func send(_ out: OutgoingMessage) async throws {
        try await SMTPClient.send(out.mime(includeBcc: false), from: out.fromAddress,
                                  to: out.recipients, user: email, password: password)
    }

    /// After sending: make sure there's a copy in Sent (iCloud usually files one itself),
    /// mark the original as replied/forwarded, and remove the draft it came from.
    func afterSending(_ out: OutgoingMessage, draft: ComposeDraft) async {
        if let sent = folderName(for: .sent) {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            let found = (try? await actions.search(header: "Message-ID", value: out.messageID, in: sent)) ?? []
            if found.isEmpty {
                try? await actions.append(out.mime(includeBcc: true), to: sent, flags: "\\Seen")
            }
            caches[sent] = nil
        }
        if let folder = draft.originalFolder, let uid = draft.originalUID {
            switch draft.kind {
            case .reply, .replyAll: try? await actions.store([uid], in: folder, flags: "\\Answered", add: true)
            case .forward: try? await actions.store([uid], in: folder, flags: "$Forwarded", add: true)
            case .draft:
                try? await actions.expunge([uid], in: folder)
                forget([uid], in: folder)
            case .new: break
            }
        }
    }

    /// Saves to Drafts, replacing the previous copy of the same draft. Returns its folder.
    func saveDraft(_ out: OutgoingMessage, replacing old: (folder: String, uid: Int)?) async throws -> String {
        let drafts = try await ensureFolder(.drafts, name: "Drafts")
        try await actions.append(out.mime(includeBcc: true), to: drafts, flags: "\\Draft \\Seen")
        if let old { try? await actions.expunge([old.uid], in: old.folder) }
        caches[drafts] = nil
        return drafts
    }

    /// The UID of the draft we just saved (found by its Message-ID).
    func findDraft(messageID: String, in folder: String) async -> Int? {
        (try? await actions.search(header: "Message-ID", value: messageID, in: folder))?.max()
    }
}
