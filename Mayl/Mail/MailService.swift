// Everything Mayl does with the iCloud account: folders, message lists (with the junk
// filter applied), reading, filing, deleting and sending. Three IMAP connections: one for
// lists, one for opening and changing messages (so clicking a message never waits on a
// sync), and one for downloading the Inbox in the background. Lists, verdicts and message
// contents are kept on disk (MailCache), so a restart picks up where it left off.
import Foundation

struct ListResult {
    var messages: [MessageSummary]
    var total: Int
    var movedToJunk: Int
    /// Who sent the messages just moved to Spam.
    var junkSenders: [String] = []
}

actor MailService {
    let email: String
    private let password: String
    private let lists: IMAPSession
    private let actions: IMAPSession
    private let downloads: IMAPSession
    private let watcher: IMAPSession   // parked in IDLE on the Inbox
    nonisolated let disk: MailCache
    private(set) var folders: [Folder] = []
    private var downloading = false
    private var wanted: [(folder: String, newest: Int?)] = []
    private var restart = false

    private struct Cached {
        var summary: MessageSummary
        var rulesKey: String        // the rules its spam verdict was worked out with
    }
    private struct FolderCache {
        var validity: Int
        var items: [Int: Cached] = [:]
    }
    private var caches: [String: FolderCache] = [:]

    /// How much of each message is read to list and classify it.
    private let previewBytes = 40_000
    /// Inbox messages bigger than this are downloaded only when opened.
    private let downloadLimit = 25_000_000

    init(email: String, password: String) {
        self.email = email
        self.password = password
        lists = IMAPSession(email: email, password: password)
        actions = IMAPSession(email: email, password: password)
        downloads = IMAPSession(email: email, password: password)
        watcher = IMAPSession(email: email, password: password)
        disk = MailCache(account: email)
        folders = disk.loadFolders()
    }

    func close() async {
        await watcher.abort()
        await lists.logout()
        await actions.logout()
        await downloads.logout()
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
        disk.saveFolders(folders)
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

    /// The newest `limit` messages, newest first. Spam found in the Inbox or your other
    /// mailboxes is marked read and moved to the Junk mailbox (shown as Spam).
    func list(_ folder: String, limit: Int, rules: JunkRules) async throws -> ListResult {
        let (validity, uids) = try await lists.uids(in: folder)
        var cache = caches[folder] ?? seed(folder, validity: validity)
        if cache.validity != validity { cache = FolderCache(validity: validity) }
        let present = Set(uids)
        cache.items = cache.items.filter { present.contains($0.key) }

        let window = Array(uids.suffix(limit))
        var fresh = Set<Int>()       // fetched just now, flags included
        // Messages not yet listed: from disk if we have them, else their first part from iCloud
        var toFetch: [Int] = []
        for uid in window.reversed() where cache.items[uid] == nil {
            if let raw = disk.raw(folder, validity: validity, uid: uid) {
                cache.items[uid] = makeCached(uid: uid, raw: raw.data, flags: [], internalDate: nil, size: 0)
            } else {
                toFetch.append(uid)
            }
        }
        for batch in stride(from: 0, to: toFetch.count, by: 40).map({ Array(toFetch[$0..<min($0 + 40, toFetch.count)]) }) {
            for m in try await lists.fetchPartial(batch, in: folder, bytes: previewBytes) {
                guard let body = m.body else { continue }
                disk.save(body, folder: folder, validity: validity, uid: m.uid, full: m.size > 0 && body.count >= m.size)
                cache.items[m.uid] = makeCached(uid: m.uid, raw: body, flags: m.flags, internalDate: m.internalDate, size: m.size)
                fresh.insert(m.uid)
            }
        }
        // Flags may have changed elsewhere (read on the iPhone, say)
        let stale = window.filter { cache.items[$0] != nil && !fresh.contains($0) }
        for (uid, flags) in try await lists.fetchFlags(stale, in: folder) {
            cache.items[uid]?.summary.apply(flags: flags)
        }
        // Spam verdicts, worked out again only when the rules have changed
        let checkJunk = ![.junk, .trash, .sent, .drafts].contains(role(of: folder))
        // The summary format is part of the key, so a change to how previews are made
        // redoes them from the saved messages too
        let key = rules.key + "|summary2"
        for uid in window {
            guard var c = cache.items[uid], c.rulesKey != key else { continue }
            let raw = disk.raw(folder, validity: validity, uid: uid)
            if let raw {
                (c.summary.preview, c.summary.hasAttachments) = TextTools.preview(raw: raw.data)
            }
            if checkJunk {
                guard let raw else { continue }
                c.summary.junk = Junk.verdict(Mail(raw: raw.data), rules: rules)
            } else {
                c.summary.junk = nil
            }
            c.rulesKey = key
            cache.items[uid] = c
        }

        var moved = 0
        var senders: [String] = []
        if checkJunk, let junkFolder = folderName(for: .junk) {
            let junk = window.filter { cache.items[$0]?.summary.junk != nil }
            if !junk.isEmpty {
                try await lists.store(junk, in: folder, flags: "\\Seen", add: true)
                try await lists.move(junk, from: folder, to: junkFolder)
                senders = junk.compactMap { cache.items[$0]?.summary.fromAddress.lowercased() }
                for uid in junk { cache.items[uid] = nil }
                disk.remove(junk, folder: folder, validity: validity)
                caches[junkFolder] = nil
                moved = junk.count
            }
        }
        // Mail from blocked senders that something else put in the Bin (Apple Mail can be
        // set to bin it) goes to Spam instead, read. Messages Mayl deleted itself stay.
        if role(of: folder) == .trash, let junkFolder = folderName(for: .junk), !rules.blocked.isEmpty {
            let blocked = PatternSet(rules.blocked)
            let dates = disk.loadBinDates()
            let mine = dates?.validity == validity ? (dates?.mine ?? []) : []
            let out = window.filter { uid in
                guard !mine.contains(uid), let s = cache.items[uid]?.summary else { return false }
                return blocked.match(s.fromAddress.lowercased()) != nil
            }
            if !out.isEmpty {
                try await lists.store(out, in: folder, flags: "\\Seen", add: true)
                try await lists.move(out, from: folder, to: junkFolder)
                for uid in out { cache.items[uid] = nil }
                disk.remove(out, folder: folder, validity: validity)
                caches[junkFolder] = nil
                moved += out.count
            }
        }
        caches[folder] = cache
        let total = uids.count - moved
        let shown = window.reversed().compactMap { cache.items[$0] }
        disk.saveList(folder, MailCache.ListFile(validity: validity, total: total,
                                                 entries: shown.map { .init(summary: $0.summary, rulesKey: $0.rulesKey) }))
        disk.prune(folder, validity: validity, keep: present)
        return ListResult(messages: shown.map(\.summary), total: total, movedToJunk: moved, junkSenders: senders)
    }

    /// The list saved last time, as a starting point (flags are refreshed from iCloud).
    // MARK: Searching

    /// Asks iCloud for every message in the folder containing `text` (sender, recipients,
    /// subject or body); returns the newest `limit`, newest first.
    func search(_ criteria: [(key: String, value: String)], in folder: String, limit: Int = 200) async throws -> [MessageSummary] {
        let (validity, _) = try await actions.uids(in: folder)
        let found = Array(try await actions.search(criteria, in: folder).sorted().suffix(limit))
        guard !found.isEmpty else { return [] }
        var cache = caches[folder] ?? seed(folder, validity: validity)
        if cache.validity != validity { cache = FolderCache(validity: validity) }
        var toFetch: [Int] = []
        for uid in found where cache.items[uid] == nil {
            if let raw = disk.raw(folder, validity: validity, uid: uid) {
                cache.items[uid] = makeCached(uid: uid, raw: raw.data, flags: [], internalDate: nil, size: 0)
            } else {
                toFetch.append(uid)
            }
        }
        for batch in stride(from: 0, to: toFetch.count, by: 40).map({ Array(toFetch[$0..<min($0 + 40, toFetch.count)]) }) {
            for m in try await actions.fetchPartial(batch, in: folder, bytes: previewBytes) {
                guard let body = m.body else { continue }
                disk.save(body, folder: folder, validity: validity, uid: m.uid, full: m.size > 0 && body.count >= m.size)
                cache.items[m.uid] = makeCached(uid: m.uid, raw: body, flags: m.flags, internalDate: m.internalDate, size: m.size)
            }
        }
        // Read, flagged and replied marks as they are now
        for (uid, flags) in try await actions.fetchFlags(found, in: folder) {
            cache.items[uid]?.summary.apply(flags: flags)
        }
        caches[folder] = cache
        return found.reversed().compactMap { cache.items[$0]?.summary }
    }

    /// Searches every mailbox (except Spam and Bin); newest first, with their mailbox.
    func searchAll(_ criteria: [(key: String, value: String)], limit: Int = 300) async throws -> [(folder: String, summary: MessageSummary)] {
        var all: [(folder: String, summary: MessageSummary)] = []
        for f in folders where f.role != .junk && f.role != .trash {
            try Task.checkCancellation()
            do {
                all += try await search(criteria, in: f.name, limit: 100).map { (f.name, $0) }
            } catch MailError.server {
                continue   // a mailbox iCloud won't open doesn't stop the search
            }
        }
        return Array(all.sorted { $0.summary.date > $1.summary.date }.prefix(limit))
    }

    private func seed(_ folder: String, validity: Int) -> FolderCache {
        var cache = FolderCache(validity: validity)
        guard let saved = disk.loadList(folder), saved.validity == validity else { return cache }
        for e in saved.entries { cache.items[e.summary.uid] = Cached(summary: e.summary, rulesKey: e.rulesKey) }
        return cache
    }

    private func makeCached(uid: Int, raw: Data, flags: [String], internalDate: String?, size: Int) -> Cached {
        let mail = Mail(raw: raw)
        let from = MailAddress.parse(mail.header("From")).first
        let to = MailAddress.parse(mail.header("To")).map { $0.name.isEmpty ? $0.addr : $0.name }
        let (preview, attach) = TextTools.preview(raw: raw)
        var s = MessageSummary(
            uid: uid, fromName: from?.name ?? "", fromAddress: from?.addr ?? "",
            to: to.joined(separator: ", "), subject: mail.header("Subject"),
            date: MailDate.parse(header: mail.header("Date")) ?? MailDate.parse(internal: internalDate) ?? Date(),
            seen: false, flagged: false, answered: false, forwarded: false,
            preview: preview, hasAttachments: attach, size: size, junk: nil)
        s.apply(flags: flags)
        return Cached(summary: s, rulesKey: "")
    }

    // MARK: New mail

    /// Waits until iCloud says the Inbox changed (or ~9 minutes pass). `.unsupported`
    /// means the server has no IDLE, and the app's regular check is all there is.
    func waitForInboxChange() async throws -> IMAPSession.IdleResult {
        try await watcher.idle(in: folderName(for: .inbox) ?? "INBOX", for: 9 * 60)
    }

    // MARK: Downloading

    /// Who you write to most: reads the headers of your latest `limit` sent messages and
    /// counts each To, Cc and Bcc address.
    func sentRecipientCounts(limit: Int = 500) async throws -> [String: Int] {
        guard let sent = folderName(for: .sent) else { return [:] }
        let (_, uids) = try await downloads.uids(in: sent)
        let recent = Array(uids.suffix(limit))
        var counts: [String: Int] = [:]
        for batch in stride(from: 0, to: recent.count, by: 100).map({ Array(recent[$0..<min($0 + 100, recent.count)]) }) {
            // The start of each message is enough for its headers
            for m in try await downloads.fetchPartial(batch, in: sent, bytes: 6000) {
                guard let raw = m.body else { continue }
                let mail = Mail(raw: raw)
                let addrs = ["To", "Cc", "Bcc"].flatMap { MailAddress.parse(mail.header($0)) }
                for a in Set(addrs.map { $0.addr.lowercased() }) where a.contains("@") {
                    counts[a, default: 0] += 1
                }
            }
        }
        return counts
    }

    /// Downloads every Inbox message we don't have whole yet (newest first, skipping very
    /// large ones), so they open instantly and are there after a restart.
    func downloadInbox() async throws -> Int {
        guard let inbox = folderName(for: .inbox) else { return 0 }
        return try await download(inbox)
    }

    /// Downloads whole messages in a mailbox (the newest `newest`, or all), newest first,
    /// skipping big ones. A mailbox asked for while a download runs goes first, and the
    /// running one picks up new mail between batches, so the latest is never kept waiting.
    @discardableResult
    func download(_ folder: String, newest: Int? = nil) async throws -> Int {
        wanted.removeAll { $0.folder == folder }
        wanted.insert((folder, newest), at: 0)
        restart = true
        guard !downloading else { return 0 }
        downloading = true
        defer { downloading = false }
        var done = 0
        while let job = wanted.first {
            restart = false
            let (validity, all) = try await downloads.uids(in: job.folder)
            let uids = job.newest.map { Array(all.suffix($0)) } ?? all
            let needed = uids.reversed().filter { !disk.hasFull(job.folder, validity: validity, uid: $0) }
            var sizes: [Int: Int] = [:]
            for chunk in stride(from: 0, to: needed.count, by: 500).map({ Array(needed[$0..<min($0 + 500, needed.count)]) }) {
                sizes.merge(try await downloads.sizes(chunk, in: job.folder)) { a, _ in a }
            }
            let todo = needed.filter { (sizes[$0] ?? 0) <= downloadLimit }
            var batch: [Int] = [], bytes = 0, interrupted = false
            for (n, uid) in todo.enumerated() {
                batch.append(uid)
                bytes += sizes[uid] ?? 0
                guard batch.count >= 25 || bytes >= 4_000_000 || n == todo.count - 1 else { continue }
                for m in try await downloads.fetchFull(batch, in: job.folder) {
                    if let body = m.body { disk.save(body, folder: job.folder, validity: validity, uid: m.uid, full: true) }
                }
                done += batch.count
                batch.removeAll()
                bytes = 0
                if restart { interrupted = true; break }   // new mail, or another mailbox opened
            }
            if !interrupted { wanted.removeAll { $0.folder == job.folder && $0.newest == job.newest } }
        }
        return done
    }

    // MARK: Reading

    func message(_ uid: Int, in folder: String, rules: JunkRules, markRead: Bool) async throws -> MessageDetail {
        // Whole messages on disk open without the network
        let saved = caches[folder] == nil ? disk.loadList(folder) : nil
        let validity = caches[folder]?.validity ?? saved?.validity
        let raw: Data
        let flags: [String]
        if let validity, let cached = disk.raw(folder, validity: validity, uid: uid), cached.full {
            raw = cached.data
            let s = caches[folder]?.items[uid]?.summary ?? saved?.entries.first { $0.summary.uid == uid }?.summary
            flags = (s?.seen == true ? ["\\Seen"] : []) + (role(of: folder) == .drafts ? ["\\Draft"] : [])
        } else {
            let m = try await actions.fetchFull(uid, in: folder)
            raw = m.body ?? Data()
            flags = m.flags
            if let validity, !raw.isEmpty { disk.save(raw, folder: folder, validity: validity, uid: uid, full: true) }
        }
        if markRead && !flags.contains(where: { $0.lowercased() == "\\seen" }) {
            // Offline, it stays unread on iCloud until the next time; the message still opens
            try? await actions.store([uid], in: folder, flags: "\\Seen", add: true)
            caches[folder]?.items[uid]?.summary.seen = true
        }
        return detail(raw: raw, uid: uid, folder: folder, flags: flags, rules: rules, partial: false)
    }

    /// What can be shown at once, before the whole message is downloaded: the first part
    /// of the message saved when the list was loaded (headers and text, no attachments),
    /// or else the list summary. Nil if the whole message is on disk (open that instead).
    func quickMessage(_ uid: Int, in folder: String, summary: MessageSummary?, rules: JunkRules) -> MessageDetail? {
        let saved = caches[folder] == nil ? disk.loadList(folder) : nil
        let flags = role(of: folder) == .drafts ? ["\\Draft"] : []
        if let validity = caches[folder]?.validity ?? saved?.validity,
           let cached = disk.raw(folder, validity: validity, uid: uid) {
            if cached.full { return nil }
            var d = detail(raw: cached.data, uid: uid, folder: folder, flags: flags, rules: rules, partial: true)
            d.body.attachments = []
            return d
        }
        guard let s = summary else { return nil }
        return MessageDetail(
            uid: uid, folder: folder, fromName: s.fromName, fromAddress: s.fromAddress,
            from: s.fromName.isEmpty ? s.fromAddress : "\(s.fromName) <\(s.fromAddress)>",
            to: s.to, cc: "", replyTo: "", date: s.date, subject: s.subject, messageID: "",
            references: "", body: ParsedBody(plain: s.preview), junk: s.junk,
            isDraft: !flags.isEmpty, partial: true)
    }

    private func detail(raw: Data, uid: Int, folder: String, flags: [String], rules: JunkRules, partial: Bool) -> MessageDetail {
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
            isDraft: r == .drafts || flags.contains { $0.lowercased() == "\\draft" }, partial: partial)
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

    /// Moves messages, and moves them in the cache too: their list entries and downloaded
    /// files go to the other mailbox under their new UIDs, so nothing is fetched again.
    /// Returns the moved messages as they now are in `dest` (empty if iCloud didn't say).
    @discardableResult
    func move(_ uids: [Int], from folder: String, to dest: String) async throws -> [MessageSummary] {
        guard folder != dest else { return [] }
        let moved = try await actions.move(uids, from: folder, to: dest)
        if let moved, role(of: dest) == .trash { putInBin(Array(moved.uids.values), validity: moved.validity) }
        let saved = disk.loadList(folder)
        let oldValidity = caches[folder]?.validity ?? saved?.validity
        // What we knew about each message, from memory or disk
        var known: [Int: Cached] = [:]
        for e in saved?.entries ?? [] where uids.contains(e.summary.uid) {
            known[e.summary.uid] = Cached(summary: e.summary, rulesKey: e.rulesKey)
        }
        for uid in uids { if let c = caches[folder]?.items[uid] { known[uid] = c } }

        var arrived: [Cached] = []
        if let moved, let oldValidity {
            let checkJunk = ![.junk, .trash, .sent, .drafts].contains(role(of: dest))
            for (old, new) in moved.uids {
                disk.move(folder, validity: oldValidity, uid: old, to: dest, validity: moved.validity, uid: new)
                guard var c = known[old] else { continue }
                c.summary.uid = new
                c.summary.mailbox = nil
                if !checkJunk { c.summary.junk = nil }
                arrived.append(c)
            }
        }
        // Gone from where they were
        forget(uids, in: folder)
        if var s = saved {
            s.entries.removeAll { uids.contains($0.summary.uid) }
            s.total = max(0, s.total - uids.count)
            disk.saveList(folder, s)
        }
        // Here in their new mailbox
        if let moved, !arrived.isEmpty {
            if caches[dest]?.validity == moved.validity {
                for c in arrived { caches[dest]?.items[c.summary.uid] = c }
            } else {
                caches[dest] = nil
            }
            var list = disk.loadList(dest).flatMap { $0.validity == moved.validity ? $0 : nil }
                ?? MailCache.ListFile(validity: moved.validity, total: 0, entries: [])
            list.entries.removeAll { e in arrived.contains { $0.summary.uid == e.summary.uid } }
            list.entries += arrived.map { .init(summary: $0.summary, rulesKey: $0.rulesKey) }
            list.entries.sort { $0.summary.uid > $1.summary.uid }
            list.total += arrived.count
            disk.saveList(dest, list)
        } else {
            caches[dest] = nil
        }
        return arrived.map(\.summary)
    }

    @discardableResult
    func archive(_ uids: [Int], from folder: String) async throws -> (dest: String, moved: [MessageSummary]) {
        let dest = try await ensureFolder(.archive, name: "Archive")
        return (dest, try await move(uids, from: folder, to: dest))
    }

    /// Moves to Trash, or deletes for good if they're already in Trash.
    @discardableResult
    func delete(_ uids: [Int], in folder: String) async throws -> (dest: String, moved: [MessageSummary])? {
        if role(of: folder) == .trash || folderName(for: .trash) == nil {
            try await actions.expunge(uids, in: folder)
            forget(uids, in: folder)
            return nil
        } else {
            let trash = folderName(for: .trash)!
            return (trash, try await move(uids, from: folder, to: trash))
        }
    }

    /// Erases messages that have been in the Bin for `days` or more (0: none, but still
    /// notes when messages arrived, so the count is right if the setting is turned on).
    /// Returns how many.
    func emptyBin(after days: Int) async throws -> Int {
        guard let bin = folderName(for: .trash) else { return 0 }
        let (validity, uids) = try await actions.uids(in: bin)
        let now = Date()
        var dates = disk.loadBinDates() ?? .init(validity: validity, since: [:])
        if dates.validity != validity { dates = .init(validity: validity, since: [:]) }
        let present = Set(uids)
        dates.since = dates.since.filter { present.contains($0.key) }
        // Deleted somewhere else, so when isn't known: counted from the message's own date
        let unknown = uids.filter { dates.since[$0] == nil }
        if !unknown.isEmpty {
            let arrived = try await actions.arrivals(unknown, in: bin)
            for uid in unknown { dates.since[uid] = arrived[uid] ?? now }
        }
        let old = days <= 0 ? [] : uids.filter { now.timeIntervalSince(dates.since[$0]!) >= Double(days) * 86_400 }
        if !old.isEmpty {
            try await actions.expunge(old, in: bin)
            forget(old, in: bin)
            for uid in old { dates.since[uid] = nil }
        }
        disk.saveBinDates(dates)
        return old.count
    }

    /// Notes that these messages (by their UIDs in the Bin) went in just now.
    private func putInBin(_ uids: [Int], validity: Int) {
        var dates = disk.loadBinDates() ?? .init(validity: validity, since: [:])
        if dates.validity != validity { dates = .init(validity: validity, since: [:]) }
        for uid in uids { dates.since[uid] = Date() }
        dates.mine = (dates.mine ?? []).union(uids)
        disk.saveBinDates(dates)
    }

    /// Deletes everything in the folder for good (Erase Junk / Erase Deleted Messages).
    func eraseAll(in folder: String) async throws -> Int {
        let (_, uids) = try await actions.uids(in: folder)
        try await actions.expunge(uids, in: folder)
        caches[folder] = nil
        disk.removeMailbox(folder)
        return uids.count
    }

    func createFolder(_ name: String) async throws {
        try await actions.create(name)
    }

    func deleteFolder(_ name: String) async throws {
        try await actions.delete(name)
        caches[name] = nil
        disk.removeMailbox(name)
    }

    private func forget(_ uids: [Int], in folder: String) {
        if let v = caches[folder]?.validity { disk.remove(uids, folder: folder, validity: v) }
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
