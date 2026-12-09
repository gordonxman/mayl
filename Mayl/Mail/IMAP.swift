// A small IMAP4rev1 client for iCloud Mail: just the commands Mayl needs.
// One IMAPSession is one connection; its commands run one at a time.
import Foundation

// MARK: - Parsed responses

indirect enum IMAPValue {
    case atom(String)
    case string(Data)          // quoted string or literal
    case list([IMAPValue])
    case none                  // NIL

    var string: String? {
        switch self {
        case .atom(let s): return s
        case .string(let d): return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
        default: return nil
        }
    }
    var data: Data? {
        switch self {
        case .string(let d): return d
        case .atom(let s): return Data(s.utf8)
        default: return nil
        }
    }
    var list: [IMAPValue] {
        if case .list(let l) = self { return l }
        return []
    }
    var int: Int? { string.flatMap { Int($0) } }
}

struct IMAPResponse {
    var tag: String            // "*", "+" or the command's tag
    var values: [IMAPValue]
    var text: String           // the response as text (literals left out)

    /// "LIST", "SEARCH", "STATUS", "FETCH" (skipping the message number), "OK"...
    var keyword: String {
        guard let first = values.first?.string else { return "" }
        if Int(first) != nil, values.count > 1 { return values[1].string?.uppercased() ?? "" }
        return first.uppercased()
    }

    /// "NO [AUTHENTICATIONFAILED] Authentication failed." -> "Authentication failed."
    var message: String {
        var t = text
        if let sp = t.firstIndex(of: " ") { t = String(t[t.index(after: sp)...]) }
        if t.hasPrefix("["), let end = t.firstIndex(of: "]") { t = String(t[t.index(after: end)...]) }
        return t.trimmingCharacters(in: .whitespaces)
    }
}

struct IMAPParser {
    private let b: [UInt8]
    private var i = 0
    private let literals: [Data]
    private var li = 0

    static func parse(_ bytes: [UInt8], literals: [Data]) -> [IMAPValue] {
        var p = IMAPParser(b: bytes, literals: literals)
        return p.values(closing: false)
    }

    private init(b: [UInt8], literals: [Data]) {
        self.b = b
        self.literals = literals
    }

    private mutating func values(closing: Bool) -> [IMAPValue] {
        var out: [IMAPValue] = []
        while i < b.count {
            let c = b[i]
            switch c {
            case 32:
                i += 1
            case 41:   // )
                i += 1
                if closing { return out }
            case 40:   // (
                i += 1
                out.append(.list(values(closing: true)))
            case 34:   // "
                out.append(.string(quoted()))
            case 123:  // {
                if let lit = literal() { out.append(.string(lit)) } else { out.append(atom()) }
            default:
                out.append(atom())
            }
        }
        return out
    }

    private mutating func quoted() -> Data {
        i += 1
        var d: [UInt8] = []
        while i < b.count {
            let c = b[i]
            if c == 92, i + 1 < b.count { d.append(b[i + 1]); i += 2; continue }
            if c == 34 { i += 1; break }
            d.append(c)
            i += 1
        }
        return Data(d)
    }

    private mutating func literal() -> Data? {
        var j = i + 1, n = 0, digits = 0
        while j < b.count, b[j] >= 48, b[j] <= 57 { n = n * 10 + Int(b[j] - 48); j += 1; digits += 1 }
        if j < b.count, b[j] == 43 { j += 1 }   // {n+}
        guard digits > 0, j < b.count, b[j] == 125, li < literals.count else { return nil }
        i = j + 1
        defer { li += 1 }
        return literals[li]
    }

    /// An atom; brackets keep spaces and parens inside, as in BODY[HEADER.FIELDS (FROM)].
    private mutating func atom() -> IMAPValue {
        let start = i
        var depth = 0
        while i < b.count {
            let c = b[i]
            if c == 91 { depth += 1 } else if c == 93 { depth = max(0, depth - 1) }
            else if depth == 0 && (c == 32 || c == 40 || c == 41) { break }
            i += 1
        }
        if i == start { i += 1 }
        let s = String(decoding: b[start..<i], as: UTF8.self)
        return s.uppercased() == "NIL" ? .none : .atom(s)
    }
}

// MARK: - Mailbox names (modified UTF-7, RFC 3501 5.1.3)

enum IMAPUTF7 {
    static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = "", i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "&", let dash = s[s.index(after: i)...].firstIndex(of: "-") {
                let chunk = s[s.index(after: i)..<dash]
                if chunk.isEmpty {
                    out.append("&")
                } else {
                    var b64 = chunk.replacingOccurrences(of: ",", with: "/")
                    b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
                    if let d = Data(base64Encoded: b64), let t = String(data: d, encoding: .utf16BigEndian) {
                        out += t
                    }
                }
                i = s.index(after: dash)
            } else {
                out.append(c)
                i = s.index(after: i)
            }
        }
        return out
    }

    static func encode(_ s: String) -> String {
        var out = "", pending = ""
        func flush() {
            guard !pending.isEmpty else { return }
            let b64 = (pending.data(using: .utf16BigEndian) ?? Data()).base64EncodedString()
                .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "/", with: ",")
            out += "&" + b64 + "-"
            pending = ""
        }
        for ch in s {
            if let a = ch.asciiValue, a >= 0x20, a <= 0x7e {
                flush()
                out += ch == "&" ? "&-" : String(ch)
            } else {
                pending.append(ch)
            }
        }
        flush()
        return out
    }
}

// MARK: - Session

struct FetchedMessage {
    var uid: Int
    var flags: [String] = []
    var internalDate: String?
    var size = 0
    var body: Data?
}

struct FolderInfo {
    var name: String
    var flags: [String]
    var delimiter: String?
    var total = 0
    var unseen = 0
}

actor IMAPSession {
    static let host = "imap.mail.me.com"

    private let email: String
    private let password: String
    private var stream: LineStream?
    private var tagNo = 0
    private var selected: String?
    private var validity = 0
    private var caps: Set<String> = []
    /// The text of the last command's tagged OK (COPYUID comes there after a COPY).
    private var lastOK = ""
    private var busy = false
    private var shutDown = false       // abort() was called: never reconnect
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(email: String, password: String) {
        self.email = email
        self.password = password
    }

    // MARK: Plumbing

    private func lock() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func unlock() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    /// Runs `op` alone on this connection, connecting first if needed. If the connection
    /// has dropped (iCloud closes idle ones), it reconnects and tries once more.
    @discardableResult
    private func locked<T>(_ op: () async throws -> T) async throws -> T {
        await lock()
        defer { unlock() }
        do {
            if stream == nil { try await connect() }
            return try await op()
        } catch let e as MailError where e.isFinal {
            throw e
        } catch {
            disconnect()
            try await connect()
            return try await op()
        }
    }

    private func connect() async throws {
        guard !shutDown else { throw MailError.other("The connection was closed.") }
        let s = LineStream(host: Self.host, port: 993, tls: true)
        stream = s
        selected = nil
        let greeting = try await readResponse()
        guard greeting.tag == "*" else { throw MailError.other("iCloud sent an unexpected greeting.") }
        do {
            try await command("LOGIN \(quote(email)) \(quote(password))")
        } catch MailError.server(_) {
            disconnect()
            throw MailError.login("iCloud refused the login. Check the address, and that you used an "
                                  + "app-specific password (account.apple.com), not your Apple Account password.")
        }
        let r = try await command("CAPABILITY")
        caps = Set(r.filter { $0.keyword == "CAPABILITY" }
            .flatMap { $0.values.dropFirst().compactMap { $0.string?.uppercased() } })
    }

    private func disconnect() {
        if let s = stream { Task { await s.close() } }
        stream = nil
        selected = nil
    }

    /// Closes the connection at once, even in the middle of IDLE, and for good.
    func abort() {
        shutDown = true
        disconnect()
    }

    func logout() async {
        await lock()
        defer { unlock() }
        if stream != nil { _ = try? await command("LOGOUT") }
        disconnect()
    }

    private func readResponse(timeout: TimeInterval = 90) async throws -> IMAPResponse {
        guard let s = stream else { throw MailError.closed }
        var text: [UInt8] = []
        var literals: [Data] = []
        while true {
            let line = try await s.readLine(timeout: text.isEmpty ? timeout : 90)
            text.append(contentsOf: line)
            if let n = Self.literalSize(line) {
                literals.append(try await s.read(count: n))
                continue
            }
            break
        }
        let sp = text.firstIndex(of: 32) ?? text.count
        let tag = String(decoding: text[..<sp], as: UTF8.self)
        let rest = sp < text.count ? Array(text[(sp + 1)...]) : []
        return IMAPResponse(tag: tag, values: IMAPParser.parse(rest, literals: literals),
                            text: String(decoding: rest, as: UTF8.self))
    }

    private static func literalSize(_ line: Data) -> Int? {
        guard line.last == 125, let open = line.lastIndex(of: 123) else { return nil }
        var digits = line[line.index(after: open)..<line.index(before: line.endIndex)]
        if digits.last == 43 { digits = digits.dropLast() }
        return Int(String(decoding: digits, as: UTF8.self))
    }

    /// Sends one command and returns its untagged responses; throws if the server says NO or BAD.
    @discardableResult
    private func command(_ cmd: String, literal: Data? = nil) async throws -> [IMAPResponse] {
        guard let s = stream else { throw MailError.closed }
        tagNo += 1
        let tag = "M\(tagNo)"
        var untagged: [IMAPResponse] = []
        if let literal {
            try await s.write("\(tag) \(cmd) {\(literal.count)}\r\n")
            while true {
                let r = try await readResponse()
                if r.tag == "+" { break }
                if r.tag == tag { throw MailError.server(r.message) }
                untagged.append(r)
            }
            try await s.write(literal + Data([13, 10]))
        } else {
            try await s.write("\(tag) \(cmd)\r\n")
        }
        while true {
            let r = try await readResponse()
            if r.tag == tag {
                if r.values.first?.string?.uppercased() == "OK" { lastOK = r.text; return untagged }
                throw MailError.server("iCloud: " + r.message)
            }
            if r.tag == "*" { untagged.append(r) }
        }
    }

    enum CommandPart { case text(String), literal(Data) }

    /// A command with any number of literals: each is announced, the server's "+" awaited,
    /// then its bytes sent.
    private func command(_ parts: [CommandPart]) async throws -> [IMAPResponse] {
        guard let s = stream else { throw MailError.closed }
        tagNo += 1
        let tag = "M\(tagNo)"
        var untagged: [IMAPResponse] = []
        var pending = Data("\(tag) ".utf8)
        for p in parts {
            switch p {
            case .text(let t): pending += Data(t.utf8)
            case .literal(let d):
                try await s.write(pending + Data("{\(d.count)}\r\n".utf8))
                while true {
                    let r = try await readResponse()
                    if r.tag == "+" { break }
                    if r.tag == tag { throw MailError.server("iCloud: " + r.message) }
                    untagged.append(r)
                }
                pending = d
            }
        }
        try await s.write(pending + Data([13, 10]))
        while true {
            let r = try await readResponse()
            if r.tag == tag {
                if r.values.first?.string?.uppercased() == "OK" { lastOK = r.text; return untagged }
                throw MailError.server("iCloud: " + r.message)
            }
            if r.tag == "*" { untagged.append(r) }
        }
    }

    private func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func mailbox(_ name: String) -> String { quote(IMAPUTF7.encode(name)) }

    private func select(_ folder: String) async throws {
        if selected == folder { return }
        selected = nil
        let rs = try await command("SELECT \(mailbox(folder))")
        selected = folder
        for r in rs {
            if let range = r.text.range(of: #"UIDVALIDITY (\d+)"#, options: .regularExpression) {
                validity = Int(r.text[range].split(separator: " ")[1]) ?? 0
            }
        }
    }

    static func uidSet(_ uids: [Int]) -> String {
        let sorted = Array(Set(uids)).sorted()
        var parts: [String] = []
        var i = 0
        while i < sorted.count {
            var j = i
            while j + 1 < sorted.count && sorted[j + 1] == sorted[j] + 1 { j += 1 }
            parts.append(i == j ? "\(sorted[i])" : "\(sorted[i]):\(sorted[j])")
            i = j + 1
        }
        return parts.joined(separator: ",")
    }

    private func parseFetches(_ rs: [IMAPResponse]) -> [FetchedMessage] {
        rs.compactMap { r -> FetchedMessage? in
            guard r.keyword == "FETCH", r.values.count >= 3 else { return nil }
            let kv = r.values[2].list
            var m = FetchedMessage(uid: 0)
            var k = 0
            while k + 1 < kv.count {
                let key = kv[k].string?.uppercased() ?? ""
                let v = kv[k + 1]
                switch key {
                case "UID": m.uid = v.int ?? 0
                case "FLAGS": m.flags = v.list.compactMap(\.string)
                case "INTERNALDATE": m.internalDate = v.string
                case "RFC822.SIZE": m.size = v.int ?? 0
                default: if key.hasPrefix("BODY[") { m.body = v.data }
                }
                k += 2
            }
            return m.uid > 0 ? m : nil
        }
    }

    // MARK: IDLE (RFC 2177)

    enum IdleResult { case changed, timedOut, unsupported }

    private var idleDoneSent = true

    /// Ends the current IDLE (once). Runs while idle() is waiting on its read.
    private func endIdle() async {
        guard !idleDoneSent, let s = stream else { return }
        idleDoneSent = true
        try? await s.write("DONE\r\n")
    }

    /// Waits up to `seconds` for the folder to change (new mail, deletions, flags), with
    /// the server telling us the moment it happens. Servers drop IDLE after ~30 minutes,
    /// so callers wait in shorter rounds. A read that times out closes the connection,
    /// so the wait is ended by sending DONE from a timer, never by a read timeout.
    func idle(in folder: String, for seconds: TimeInterval) async throws -> IdleResult {
        try await locked {
            guard caps.contains("IDLE") else { return .unsupported }
            try await select(folder)
            guard let s = stream else { throw MailError.closed }
            tagNo += 1
            let tag = "M\(tagNo)"
            try await s.write("\(tag) IDLE\r\n")
            idleDoneSent = false
            defer { idleDoneSent = true }
            var changed = false
            func isChange(_ r: IMAPResponse) -> Bool {
                r.tag == "*" && ["EXISTS", "EXPUNGE", "FETCH", "RECENT"].contains(r.keyword)
            }
            while true {
                let r = try await readResponse()
                if r.tag == "+" { break }
                if r.tag == tag { throw MailError.server("iCloud: " + r.message) }
                if isChange(r) { changed = true }
            }
            if changed { await endIdle() }
            let timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                await self?.endIdle()
            }
            defer { timer.cancel() }
            // Read until the server confirms DONE; the first change ends the wait early
            while true {
                let r = try await readResponse(timeout: seconds + 300)
                if r.tag == tag { break }
                if isChange(r) && !changed {
                    changed = true
                    await endIdle()
                }
            }
            return changed ? .changed : .timedOut
        }
    }

    // MARK: Commands

    func folders() async throws -> [FolderInfo] {
        try await locked {
            var out: [FolderInfo] = []
            for r in try await command("LIST \"\" \"*\"") where r.keyword == "LIST" {
                let v = r.values
                guard v.count >= 4, let raw = v[3].string else { continue }
                let flags = v[1].list.compactMap { $0.string?.lowercased() }
                if flags.contains("\\noselect") || flags.contains("\\nonexistent") { continue }
                out.append(FolderInfo(name: IMAPUTF7.decode(raw), flags: flags, delimiter: v[2].string))
            }
            for k in out.indices {
                guard let rs = try? await command("STATUS \(mailbox(out[k].name)) (MESSAGES UNSEEN)"),
                      let st = rs.first(where: { $0.keyword == "STATUS" }), st.values.count >= 3 else { continue }
                let l = st.values[2].list
                var j = 0
                while j + 1 < l.count {
                    switch l[j].string?.uppercased() {
                    case "MESSAGES": out[k].total = l[j + 1].int ?? 0
                    case "UNSEEN": out[k].unseen = l[j + 1].int ?? 0
                    default: break
                    }
                    j += 2
                }
            }
            return out
        }
    }

    /// Every UID in the folder (ascending) and the folder's UIDVALIDITY.
    func uids(in folder: String) async throws -> (validity: Int, uids: [Int]) {
        try await locked {
            try await select(folder)
            let rs = try await command("UID SEARCH ALL")
            let uids = rs.filter { $0.keyword == "SEARCH" }.flatMap { $0.values.dropFirst().compactMap(\.int) }
            return (validity, uids.sorted())
        }
    }

    func search(header: String, value: String, in folder: String) async throws -> [Int] {
        try await locked {
            try await select(folder)
            let rs = try await command("UID SEARCH HEADER \(quote(header)) \(quote(value))")
            return rs.filter { $0.keyword == "SEARCH" }.flatMap { $0.values.dropFirst().compactMap(\.int) }
        }
    }

    /// UIDs of messages whose headers or text contain `text` (any case), searched by iCloud.
    func search(text: String, in folder: String) async throws -> [Int] {
        try await search([("TEXT", text)], in: folder)
    }

    /// UIDs of messages matching every criterion, e.g. [("FROM", "alli"), ("SUBJECT", "invoice")].
    /// Keys are IMAP search keys that take a string (FROM, TO, SUBJECT, BODY, TEXT).
    func search(_ criteria: [(key: String, value: String)], in folder: String) async throws -> [Int] {
        guard !criteria.isEmpty else { return [] }
        return try await locked {
            try await select(folder)
            // Values go as literals, so any characters work; quoted plain text again if
            // the server doesn't take a charset
            var parts: [CommandPart] = [.text("UID SEARCH CHARSET UTF-8")]
            for c in criteria { parts += [.text(" \(c.key) "), .literal(Data(c.value.utf8))] }
            let rs: [IMAPResponse]
            do {
                rs = try await command(parts)
            } catch MailError.server where criteria.allSatisfy({ $0.value.allSatisfy(\.isASCII) }) {
                rs = try await command("UID SEARCH " + criteria.map { "\($0.key) \(quote($0.value))" }.joined(separator: " "))
            }
            return rs.filter { $0.keyword == "SEARCH" }.flatMap { $0.values.dropFirst().compactMap(\.int) }
        }
    }

    /// UIDs of messages that arrived before the given day.
    func before(_ date: Date, in folder: String) async throws -> [Int] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d-MMM-yyyy"
        let day = f.string(from: date)
        return try await locked {
            try await select(folder)
            let rs = try await command("UID SEARCH BEFORE \(day)")
            return rs.filter { $0.keyword == "SEARCH" }.flatMap { $0.values.dropFirst().compactMap(\.int) }
        }
    }

    /// UIDs of the unread messages in the folder.
    func unseen(in folder: String) async throws -> [Int] {
        try await locked {
            try await select(folder)
            let rs = try await command("UID SEARCH UNSEEN")
            return rs.filter { $0.keyword == "SEARCH" }.flatMap { $0.values.dropFirst().compactMap(\.int) }
        }
    }

    /// Flags, dates and the first `bytes` of each message (enough to list and classify it).
    func fetchPartial(_ uids: [Int], in folder: String, bytes: Int) async throws -> [FetchedMessage] {
        guard !uids.isEmpty else { return [] }
        return try await locked {
            try await select(folder)
            return parseFetches(try await command(
                "UID FETCH \(Self.uidSet(uids)) (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[]<0.\(bytes)>)"))
        }
    }

    func fetchFlags(_ uids: [Int], in folder: String) async throws -> [Int: [String]] {
        guard !uids.isEmpty else { return [:] }
        return try await locked {
            try await select(folder)
            let ms = parseFetches(try await command("UID FETCH \(Self.uidSet(uids)) (UID FLAGS)"))
            return Dictionary(ms.map { ($0.uid, $0.flags) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// The size of each message, for deciding what to download.
    func sizes(_ uids: [Int], in folder: String) async throws -> [Int: Int] {
        guard !uids.isEmpty else { return [:] }
        return try await locked {
            try await select(folder)
            let ms = parseFetches(try await command("UID FETCH \(Self.uidSet(uids)) (UID RFC822.SIZE)"))
            return Dictionary(ms.map { ($0.uid, $0.size) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// Several whole messages in one go, without marking them read.
    func fetchFull(_ uids: [Int], in folder: String) async throws -> [FetchedMessage] {
        guard !uids.isEmpty else { return [] }
        return try await locked {
            try await select(folder)
            return parseFetches(try await command("UID FETCH \(Self.uidSet(uids)) (UID FLAGS BODY.PEEK[])"))
        }
    }

    /// The whole message, without marking it read.
    func fetchFull(_ uid: Int, in folder: String) async throws -> FetchedMessage {
        try await locked {
            try await select(folder)
            guard let m = parseFetches(try await command("UID FETCH \(uid) (UID FLAGS BODY.PEEK[])")).first(where: { $0.uid == uid }),
                  m.body != nil else {
                throw MailError.other("That message is no longer on the server.")
            }
            return m
        }
    }

    func store(_ uids: [Int], in folder: String, flags: String, add: Bool) async throws {
        guard !uids.isEmpty else { return }
        try await locked {
            try await select(folder)
            try await command("UID STORE \(Self.uidSet(uids)) \(add ? "+" : "-")FLAGS.SILENT (\(flags))")
        }
    }

    /// Moves messages; returns where they went (old UID → new UID, and the destination's
    /// UIDVALIDITY) when iCloud says (COPYUID, RFC 4315), else nil.
    @discardableResult
    func move(_ uids: [Int], from folder: String, to dest: String) async throws -> (validity: Int, uids: [Int: Int])? {
        guard !uids.isEmpty else { return nil }
        return try await locked {
            try await select(folder)
            let set = Self.uidSet(uids)
            var texts: [String] = []
            if caps.contains("MOVE") {
                texts = try await command("UID MOVE \(set) \(mailbox(dest))").map(\.text) + [lastOK]
            } else {
                _ = try await command("UID COPY \(set) \(mailbox(dest))")
                texts = [lastOK]
                try await command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
                try await command(caps.contains("UIDPLUS") ? "UID EXPUNGE \(set)" : "EXPUNGE")
            }
            return texts.lazy.compactMap(Self.copyUID).first
        }
    }

    /// Reads "[COPYUID 1234 5:7,9 101:104]": the destination's UIDVALIDITY, then the old
    /// and new UIDs in the same order.
    static func copyUID(_ text: String) -> (validity: Int, uids: [Int: Int])? {
        guard let r = text.range(of: #"COPYUID\s+(\d+)\s+([\d:,]+)\s+([\d:,]+)"#, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        let parts = text[r].split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 4, let validity = Int(parts[1]) else { return nil }
        let old = expand(parts[2]), new = expand(parts[3])
        guard old.count == new.count, !old.isEmpty else { return nil }
        return (validity, Dictionary(zip(old, new), uniquingKeysWith: { a, _ in a }))
    }

    /// "5:7,9" → [5, 6, 7, 9]
    static func expand(_ set: String) -> [Int] {
        set.split(separator: ",").flatMap { piece -> [Int] in
            let ends = piece.split(separator: ":").compactMap { Int($0) }
            if ends.count == 2 { return ends[0] <= ends[1] ? Array(ends[0]...ends[1]) : Array((ends[1]...ends[0]).reversed()) }
            return ends
        }
    }

    /// Deletes for good: no Trash, no undo.
    func expunge(_ uids: [Int], in folder: String) async throws {
        guard !uids.isEmpty else { return }
        try await locked {
            try await select(folder)
            let set = Self.uidSet(uids)
            try await command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
            try await command(caps.contains("UIDPLUS") ? "UID EXPUNGE \(set)" : "EXPUNGE")
        }
    }

    func append(_ message: Data, to folder: String, flags: String) async throws {
        try await locked {
            try await command("APPEND \(mailbox(folder)) (\(flags))", literal: message)
        }
    }

    func create(_ folder: String) async throws {
        try await locked { try await command("CREATE \(mailbox(folder))") }
    }

    func delete(_ folder: String) async throws {
        try await locked {
            if selected == folder { try await command("CLOSE"); selected = nil }
            try await command("DELETE \(mailbox(folder))")
        }
    }
}
