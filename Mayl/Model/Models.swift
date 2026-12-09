import Foundation

enum FolderRole: String, Codable, CaseIterable {
    case inbox, drafts, sent, junk, trash, archive, other

    var order: Int { Self.allCases.firstIndex(of: self) ?? 99 }

    static func of(name: String, flags: [String]) -> FolderRole {
        let f = Set(flags.map { $0.lowercased() })
        if name.uppercased() == "INBOX" { return .inbox }
        if f.contains("\\sent") { return .sent }
        if f.contains("\\trash") { return .trash }
        if f.contains("\\junk") { return .junk }
        if f.contains("\\drafts") { return .drafts }
        if f.contains("\\archive") { return .archive }
        switch name.lowercased() {
        case "sent messages", "sent", "sent items", "sent mail": return .sent
        case "deleted messages", "trash", "deleted items", "bin": return .trash
        case "junk", "spam", "junk e-mail": return .junk
        case "drafts": return .drafts
        case "archive": return .archive
        default: return .other
        }
    }
}

struct Folder: Identifiable, Hashable, Codable {
    let name: String
    let role: FolderRole
    var unseen: Int
    var total: Int
    let delimiter: String?

    var id: String { name }

    /// Bin in Australian/British English, like Apple Mail.
    private static let trashName: String = {
        let region = Locale.current.region?.identifier ?? ""
        return ["AU", "GB", "NZ", "IE"].contains(region) ? "Bin" : "Trash"
    }()

    var displayName: String {
        switch role {
        case .inbox: return "Inbox"
        case .drafts: return "Drafts"
        case .sent: return "Sent"
        case .junk: return "Spam"
        case .trash: return Self.trashName
        case .archive: return "Archive"
        case .other:
            if let d = delimiter, !d.isEmpty, let last = name.components(separatedBy: d).last { return last }
            return name
        }
    }

    var icon: String {
        switch role {
        case .inbox: return "tray"
        case .drafts: return "doc"
        case .sent: return "paperplane"
        case .junk: return "xmark.bin"
        case .trash: return "trash"
        case .archive: return "archivebox"
        case .other: return "folder"
        }
    }
}

struct MessageSummary: Identifiable, Hashable, Codable {
    /// The IMAP UID; in All Mailboxes search results, a key for the list instead (the
    /// real mailbox and UID are kept in MailStore).
    var uid: Int
    /// The mailbox it's in, shown on All Mailboxes search results.
    var mailbox: String? = nil
    var fromName: String
    var fromAddress: String
    var to: String
    var subject: String
    var date: Date
    var seen: Bool
    var flagged: Bool
    var answered: Bool
    var forwarded: Bool
    var preview: String
    var hasAttachments: Bool
    var size = 0               // bytes, as iCloud reports it
    var junk: String?           // why the junk filter caught it, or nil

    var id: Int { uid }

    var sender: String { fromName.isEmpty ? fromAddress : fromName }

    mutating func apply(flags: [String]) {
        let f = Set(flags.map { $0.lowercased() })
        seen = f.contains("\\seen")
        flagged = f.contains("\\flagged")
        answered = f.contains("\\answered")
        forwarded = f.contains("$forwarded")
    }
}

struct MessageDetail: Identifiable {
    let uid: Int
    let folder: String
    let fromName: String
    let fromAddress: String
    let from: String
    let to: String
    let cc: String
    let replyTo: String
    let date: Date
    let subject: String
    let messageID: String
    let references: String
    var body: ParsedBody
    let junk: String?
    let isDraft: Bool
    /// Shown from the summary while the whole message (and its attachments) downloads.
    var partial = false
    /// The message's key in the list (its UID, except in All Mailboxes search results).
    var key: Int = 0

    var id: String { "\(folder)/\(uid)" }
    var sender: String { fromName.isEmpty ? fromAddress : fromName }
}

/// A message being written. Codable so each one can have its own window on the Mac.
struct ComposeDraft: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case new, reply, replyAll, forward, draft }

    var id = UUID()
    var kind = Kind.new
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""
    var attachments: [DraftAttachment] = []
    var inReplyTo: String?
    var references: String?
    var originalFolder: String?     // the message replied to / forwarded / the saved draft
    var originalUID: Int?
    var from: String?               // nil: the Send From address in Settings
    var quote: QuotedOriginal?      // the message replied to or forwarded, shown below what you write
}

/// The original message in a reply or forward, kept as HTML so it looks as it did (as in
/// Mail), with a plain-text copy for the text part of what's sent.
struct QuotedOriginal: Codable, Hashable {
    var intro: String       // "On 9 Dec 2026, at 1:30 pm, Alli Black wrote:" or the forward header
    var html: String        // the original's HTML (or its text, escaped)
    var plain: String       // the original's text

    /// The quote as HTML: the intro and the original beside a blue bar.
    var quotedHTML: String {
        """
        <blockquote type="cite" style="margin: 0 0 0 4px; padding-left: 10px; border-left: 2px solid #5856d6;">\
        <div style="color: #5856d6;">\(TextTools.htmlEscape(intro).replacingOccurrences(of: "\n", with: "<br>"))</div><br>\
        \(Self.bodyContent(html))</blockquote>
        """
    }

    /// The quote as text: the intro, then each line of the original after "> ".
    var quotedPlain: String {
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix(">") ? ">" + $0 : "> " + $0 }
        return intro + "\n\n" + lines.joined(separator: "\n")
    }

    /// What's inside <body> (with any <style> from <head>), so it can sit inside a reply.
    static func bodyContent(_ html: String) -> String {
        let lower = html.lowercased()
        guard let b = lower.range(of: "<body") else { return html }
        let styles = (try? NSRegularExpression(pattern: "<style[\\s\\S]*?</style>", options: .caseInsensitive))
            .map { rx in rx.matches(in: html, range: NSRange(html.startIndex..<b.lowerBound, in: html))
                .compactMap { Range($0.range, in: html).map { String(html[$0]) } }.joined() } ?? ""
        guard let open = lower[b.upperBound...].firstIndex(of: ">") else { return html }
        let start = html.index(after: open)
        let end = lower.range(of: "</body>", options: .backwards)?.lowerBound ?? html.endIndex
        return styles + String(html[start..<max(start, end)])
    }
}

struct DraftAttachment: Codable, Hashable, Identifiable {
    var id = UUID()
    var path: String                // a copy in the app's temporary folder
    var name: String
    var size: Int
}

/// A search chip in the search field, chosen from the suggestions (as in Mail).
struct SearchToken: Identifiable, Hashable {
    enum Kind: Hashable { case person, subject, sender }
    var kind: Kind
    var value: String       // an address for a person, else the text typed
    var name = ""           // a person's name, as shown

    var id: String { "\(kind)|\(value)" }

    var label: String {
        switch kind {
        case .person: return name.isEmpty ? value : name
        case .subject: return "Subject: " + value
        case .sender: return "Sender: " + value
        }
    }

    var icon: String { kind == .subject ? "envelope" : "person.crop.circle" }

    /// The IMAP search criterion.
    var criterion: (key: String, value: String) {
        switch kind {
        case .person, .sender: return ("FROM", value)
        case .subject: return ("SUBJECT", value)
        }
    }

    func matches(_ m: MessageSummary) -> Bool {
        switch kind {
        case .person: return m.fromAddress.lowercased() == value.lowercased()
        case .sender: return m.sender.localizedCaseInsensitiveContains(value) || m.fromAddress.localizedCaseInsensitiveContains(value)
        case .subject: return m.subject.localizedCaseInsensitiveContains(value)
        }
    }
}
