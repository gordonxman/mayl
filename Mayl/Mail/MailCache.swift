// Mail kept on disk between launches, so Mayl opens showing your mail straight away:
// the mailbox list, each mailbox's message list (with spam verdicts), and message
// contents (the start of every listed message; whole messages once downloaded).
//
//   Application Support/Mayl/Cache/<account>/folders.json
//   Application Support/Mayl/Cache/<account>/mailboxes/<mailbox>/list.json
//   Application Support/Mayl/Cache/<account>/mailboxes/<mailbox>/<UIDVALIDITY>/<uid>.eml   whole message
//   Application Support/Mayl/Cache/<account>/mailboxes/<mailbox>/<UIDVALIDITY>/<uid>.part  first 40 KB
import Foundation

struct MailCache: Sendable {
    let root: URL

    struct Entry: Codable {
        var summary: MessageSummary
        var rulesKey: String        // the spam rules its verdict was worked out with
    }

    struct ListFile: Codable {
        var validity: Int
        var total: Int
        var entries: [Entry]        // newest first
    }

    init(account: String) {
        root = Paths.data.appendingPathComponent("Cache", isDirectory: true)
            .appendingPathComponent(Self.safe(account.lowercased()), isDirectory: true)
    }

    /// A file name for any mailbox or account name ("Investments/Beam" -> "Investments%2FBeam").
    static func safe(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.@ ")
        let out = s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "mailbox"
        return out.hasPrefix(".") ? "%2E" + out.dropFirst() : out
    }

    private var fm: FileManager { .default }

    private func mailboxDir(_ folder: String) -> URL {
        root.appendingPathComponent("mailboxes", isDirectory: true)
            .appendingPathComponent(Self.safe(folder), isDirectory: true)
    }

    private func messagesDir(_ folder: String, _ validity: Int) -> URL {
        mailboxDir(folder).appendingPathComponent(String(validity), isDirectory: true)
    }

    private func file(_ folder: String, _ validity: Int, _ uid: Int, full: Bool) -> URL {
        messagesDir(folder, validity).appendingPathComponent("\(uid).\(full ? "eml" : "part")")
    }

    private func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }

    private func write<T: Encodable>(_ value: T, _ url: URL) {
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    // MARK: Mailboxes

    func loadFolders() -> [Folder] {
        read([Folder].self, root.appendingPathComponent("folders.json")) ?? []
    }

    func saveFolders(_ folders: [Folder]) {
        write(folders, root.appendingPathComponent("folders.json"))
    }

    // MARK: Message lists

    func loadList(_ folder: String) -> ListFile? {
        read(ListFile.self, mailboxDir(folder).appendingPathComponent("list.json"))
    }

    func saveList(_ folder: String, _ list: ListFile) {
        write(list, mailboxDir(folder).appendingPathComponent("list.json"))
    }

    // MARK: Message contents

    /// The message's bytes, whole if we have them, else its first part.
    func raw(_ folder: String, validity: Int, uid: Int) -> (data: Data, full: Bool)? {
        if let d = try? Data(contentsOf: file(folder, validity, uid, full: true)) { return (d, true) }
        if let d = try? Data(contentsOf: file(folder, validity, uid, full: false)) { return (d, false) }
        return nil
    }

    func hasFull(_ folder: String, validity: Int, uid: Int) -> Bool {
        fm.fileExists(atPath: file(folder, validity, uid, full: true).path)
    }

    func save(_ data: Data, folder: String, validity: Int, uid: Int, full: Bool) {
        let url = file(folder, validity, uid, full: full)
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        if full { try? fm.removeItem(at: file(folder, validity, uid, full: false)) }
    }

    /// Moves a message's file to another mailbox (it has a new UID there), without copying.
    func move(_ folder: String, validity: Int, uid: Int, to dest: String, validity newValidity: Int, uid newUID: Int) {
        for full in [true, false] {
            let from = file(folder, validity, uid, full: full)
            guard fm.fileExists(atPath: from.path) else { continue }
            let to = file(dest, newValidity, newUID, full: full)
            try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: to)
            try? fm.moveItem(at: from, to: to)
        }
    }

    /// When each message went into the Bin (iCloud doesn't record it): set by Mayl when it
    /// deletes a message, or when it first finds one deleted elsewhere.
    struct BinDates: Codable {
        var validity: Int
        var since: [Int: Date]
        var mine: Set<Int>? = []    // the ones Mayl deleted (never moved out again)
    }

    func loadBinDates() -> BinDates? { read(BinDates.self, root.appendingPathComponent("bin-dates.json")) }
    func saveBinDates(_ d: BinDates) { write(d, root.appendingPathComponent("bin-dates.json")) }

    func remove(_ uids: [Int], folder: String, validity: Int) {
        for uid in uids {
            try? fm.removeItem(at: file(folder, validity, uid, full: true))
            try? fm.removeItem(at: file(folder, validity, uid, full: false))
        }
    }

    /// Drops messages no longer in the mailbox, and everything from an old UIDVALIDITY.
    func prune(_ folder: String, validity: Int, keep: Set<Int>) {
        let dir = mailboxDir(folder)
        for sub in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where sub != "list.json" && sub != String(validity) {
            try? fm.removeItem(at: dir.appendingPathComponent(sub))
        }
        let msgs = messagesDir(folder, validity)
        for name in (try? fm.contentsOfDirectory(atPath: msgs.path)) ?? [] {
            let uid = Int(name.split(separator: ".").first ?? "") ?? -1
            if !keep.contains(uid) { try? fm.removeItem(at: msgs.appendingPathComponent(name)) }
        }
    }

    func removeMailbox(_ folder: String) {
        try? fm.removeItem(at: mailboxDir(folder))
    }

    /// Everything for this account (on sign-out).
    func removeAll() {
        try? fm.removeItem(at: root)
    }
}
