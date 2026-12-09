// Spam filter, copied from Spamalot (Shared/SpamFilter.swift), which ports spamalot.py.
// The word lists are in words.json (exported from spamalot.py). Mayl also uses the
// MIME helpers here (MIME, MailAddress, HTMLText) to read messages.
import Foundation

// MARK: - Word lists (words.json, generated from spamalot.py)

struct FilterWords: Decodable {
    struct Weighted: Decodable { let weight: Int; let terms: [String] }
    struct Brand: Decodable { let name: String; let orgs: [String] }
    let pornTerms: [Weighted]
    let adultTlds: [String]
    let adultDomains: [String]
    let baitPhrases: [String]
    let spamTlds: [String]
    let freemail: [String]
    let replyServices: [String]
    let brands: [Brand]

    static func load(_ url: URL) -> FilterWords? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try? d.decode(FilterWords.self, from: data)
    }
}

// MARK: - Regex helpers

final class Rx {
    let re: NSRegularExpression
    init(_ pattern: String, caseInsensitive: Bool = false) {
        re = try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }
    private func range(_ s: String) -> NSRange { NSRange(location: 0, length: (s as NSString).length) }
    func count(_ s: String) -> Int { re.numberOfMatches(in: s, range: range(s)) }
    func test(_ s: String) -> Bool { re.firstMatch(in: s, range: range(s)) != nil }
    func full(_ s: String) -> Bool {
        guard let m = re.firstMatch(in: s, options: [.anchored], range: range(s)) else { return false }
        return m.range.length == (s as NSString).length
    }
    /// Captured group `g` of every match (the whole match for g = 0).
    func all(_ s: String, group g: Int = 0) -> [String] {
        let ns = s as NSString
        return re.matches(in: s, range: range(s)).compactMap {
            let r = $0.range(at: g)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }
    func replace(_ s: String, with f: (String) -> String) -> String {
        let ns = s as NSString
        var out = "", last = 0
        for m in re.matches(in: s, range: range(s)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += f(ns.substring(with: m.range))
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
    func replace(_ s: String, template: String) -> String {
        re.stringByReplacingMatches(in: s, range: range(s), withTemplate: template)
    }
}

// MARK: - Message (headers + text of the body)

struct Mail {
    var headers: [(name: String, value: String)] = []   // names lowercased, values decoded
    var body = ""                                         // text/plain and text/html parts, as text

    /// First value of a header, like Python's msg.get(name).
    func header(_ name: String) -> String {
        let n = name.lowercased()
        return headers.first { $0.name == n }?.value ?? ""
    }

    /// Addresses in these headers, lowercased, like spamalot.py's addresses().
    func addresses(_ names: String...) -> [String] {
        names.flatMap { MailAddress.parse(header($0)) }.map { $0.addr.lowercased() }.filter { $0.contains("@") }
    }

    /// From the headers Apple Mail gives an extension before the body is downloaded.
    init(headers dict: [String: [String]], subject: String) {
        for (k, vs) in dict { for v in vs { headers.append((k.lowercased(), MIME.decodeWords(v))) } }
        if header("subject").isEmpty && !subject.isEmpty { headers.append(("subject", subject)) }
    }

    /// From the whole RFC 822 message.
    init(raw: Data) {
        let (h, b) = MIME.split(MIME.latin1(raw))
        headers = MIME.headers(h)
        var parts: [String] = []
        MIME.walk(headers: headers, body: b, into: &parts)
        body = String(parts.joined(separator: "\n").prefix(200_000))
    }
}

enum MailAddress {
    /// Like Python's email.utils.getaddresses: [(display name, address)].
    static func parse(_ s: String) -> [(name: String, addr: String)] {
        var pieces: [String] = [], cur = "", quote = false, angle = 0, paren = 0, escape = false
        for c in s {
            if escape { cur.append(c); escape = false; continue }
            switch c {
            case "\\" where quote: escape = true; cur.append(c)
            case "\"" where paren == 0: quote.toggle(); cur.append(c)
            case "<" where !quote && paren == 0: angle += 1; cur.append(c)
            case ">" where !quote && paren == 0: angle = max(0, angle - 1); cur.append(c)
            case "(" where !quote: paren += 1; cur.append(c)
            case ")" where !quote: paren = max(0, paren - 1); cur.append(c)
            case "," where !quote && angle == 0 && paren == 0: pieces.append(cur); cur = ""
            default: cur.append(c)
            }
        }
        pieces.append(cur)
        return pieces.compactMap { p -> (String, String)? in
            let p = p.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { return nil }
            if let lt = p.lastIndex(of: "<"), let gt = p[lt...].firstIndex(of: ">") {
                let addr = p[p.index(after: lt)..<gt].trimmingCharacters(in: .whitespaces)
                return (unquote(String(p[..<lt])), stripRoute(addr))
            }
            // bare address, maybe with a (comment) holding the name
            let comment = Rx(#"\(([^)]*)\)"#).all(p, group: 1).first ?? ""
            let addr = Rx(#"\([^)]*\)"#).replace(p, template: "").trimmingCharacters(in: .whitespaces)
            return (comment.trimmingCharacters(in: .whitespaces), addr.replacingOccurrences(of: " ", with: ""))
        }
    }

    /// Display name of the first address, like email.utils.parseaddr(s)[0].
    static func name(_ s: String) -> String { parse(s).first?.name ?? "" }

    private static func stripRoute(_ a: String) -> String {
        // <@relay:user@host> -> user@host
        if a.hasPrefix("@"), let colon = a.firstIndex(of: ":") { return String(a[a.index(after: colon)...]) }
        return a
    }

    private static func unquote(_ s: String) -> String {
        var t = Rx(#"\([^)]*\)"#).replace(s, template: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") {
            t = String(t.dropFirst().dropLast())
            t = t.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        return t
    }
}

// MARK: - MIME

enum MIME {
    /// Byte-for-byte string (each byte is one character) so the raw message can be split safely.
    static func latin1(_ d: Data) -> String { String(data: d, encoding: .isoLatin1) ?? "" }
    static func bytes(_ s: String) -> Data { s.data(using: .isoLatin1) ?? Data() }

    static func split(_ s: String) -> (String, String) {
        let crlf = s.range(of: "\r\n\r\n"), lf = s.range(of: "\n\n")
        let r = [crlf, lf].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
        guard let r else { return (s, "") }
        return (String(s[..<r.lowerBound]), String(s[r.upperBound...]))
    }

    static func headers(_ block: String) -> [(name: String, value: String)] {
        var out: [(String, String)] = []
        let lines = block.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        var name = "", value = ""
        func flush() { if !name.isEmpty { out.append((name, decodeWords(text(bytes(value), charset: "utf-8").trimmingCharacters(in: .whitespaces)))) } }
        for line in lines {
            if line.first == " " || line.first == "\t" {
                value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                flush()
                name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                value = String(line[line.index(after: colon)...])
            }
        }
        flush()
        return out
    }

    /// RFC 2047: =?utf-8?B?...?= and =?iso-8859-1?Q?...?= words in headers.
    static func decodeWords(_ s: String) -> String {
        guard s.contains("=?") else { return s }
        let word = Rx(#"=\?([^?\s]+)\?([BbQq])\?([^?\s]*)\?="#)
        // whitespace between two encoded words is dropped
        let joined = Rx(#"(\?=)\s+(=\?)"#).replace(s, template: "$1$2")
        return word.re.matches(in: joined, range: NSRange(location: 0, length: (joined as NSString).length))
            .reversed().reduce(joined) { acc, m in
                let ns = joined as NSString
                let charset = ns.substring(with: m.range(at: 1)).split(separator: "*").first.map(String.init) ?? "utf-8"
                let enc = ns.substring(with: m.range(at: 2)).uppercased()
                let payload = ns.substring(with: m.range(at: 3))
                let data = enc == "B" ? base64(payload) : quotedPrintable(payload.replacingOccurrences(of: "_", with: " "))
                let accNS = acc as NSString
                return accNS.replacingCharacters(in: m.range, with: text(data, charset: charset))
            }
    }

    static func base64(_ s: String) -> Data {
        var t = s.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/") }
        t += String(repeating: "=", count: (4 - t.count % 4) % 4)
        return Data(base64Encoded: t) ?? Data()
    }

    static func quotedPrintable(_ s: String) -> Data {
        let b = [UInt8](s.data(using: .isoLatin1) ?? Data(s.utf8))
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var out = Data(), i = 0
        while i < b.count {
            if b[i] == UInt8(ascii: "=") {
                if i + 1 < b.count && b[i + 1] == 10 { i += 2; continue }                       // soft break
                if i + 2 < b.count && b[i + 1] == 13 && b[i + 2] == 10 { i += 3; continue }
                if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
                    out.append(h << 4 | l); i += 3; continue
                }
            }
            out.append(b[i]); i += 1
        }
        return out
    }

    static func text(_ d: Data, charset: String) -> String {
        let cs = charset.lowercased()
        if cs == "utf-8" || cs == "utf8" || cs == "us-ascii" || cs.isEmpty {
            return String(decoding: d, as: UTF8.self)
        }
        let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
        if cf != kCFStringEncodingInvalidId,
           let s = String(data: d, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
            return s
        }
        return String(decoding: d, as: UTF8.self)
    }

    /// "text/html; charset=utf-8" -> ("text/html", ["charset": "utf-8"])
    static func contentType(_ v: String) -> (String, [String: String]) {
        let parts = v.split(separator: ";", omittingEmptySubsequences: true)
        let type = parts.first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        var params: [String: String] = [:]
        for p in parts.dropFirst() {
            guard let eq = p.firstIndex(of: "=") else { continue }
            let k = p[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 { val = String(val.dropFirst().dropLast()) }
            params[k] = val
        }
        return (type.isEmpty ? "text/plain" : type, params)
    }

    /// Collect the text of every text/plain and text/html part, in order (like msg.walk()).
    static func walk(headers: [(name: String, value: String)], body: String, into out: inout [String], depth: Int = 0) {
        guard depth < 20 else { return }
        let ct = headers.first { $0.name == "content-type" }?.value ?? "text/plain"
        let (type, params) = contentType(ct)
        if type.hasPrefix("multipart/"), let boundary = params["boundary"], !boundary.isEmpty {
            let delim = "--" + boundary
            var sections = body.components(separatedBy: delim)
            guard sections.count > 1 else { return }
            sections.removeFirst()                                   // preamble
            for sec in sections {
                if sec.hasPrefix("--") { break }                     // closing delimiter
                // "\r\n" is one Character in Swift, so dropFirst()/dropLast() remove a whole line break
                var s = Substring(sec)
                if s.hasPrefix("\r\n") || s.hasPrefix("\n") { s = s.dropFirst() }
                if s.hasSuffix("\r\n") || s.hasSuffix("\n") { s = s.dropLast() }
                let (h, b): (String, String) = s.hasPrefix("\r\n") || s.hasPrefix("\n")
                    ? ("", String(s.drop { $0 == "\r" || $0 == "\n" }))
                    : split(String(s))
                walk(headers: self.headers(h), body: b, into: &out, depth: depth + 1)
            }
            return
        }
        if type == "message/rfc822" {
            let (h, b) = split(body)
            walk(headers: self.headers(h), body: b, into: &out, depth: depth + 1)
            return
        }
        guard type == "text/plain" || type == "text/html" else { return }
        let cte = (headers.first { $0.name == "content-transfer-encoding" }?.value ?? "").lowercased()
        let data: Data
        switch cte.trimmingCharacters(in: .whitespaces) {
        case "base64": data = base64(body)
        case "quoted-printable": data = quotedPrintable(body)
        default: data = bytes(body)
        }
        let t = text(data, charset: params["charset"] ?? "utf-8")
        out.append(type == "text/html" ? HTMLText.extract(t) : t)
    }
}

/// Visible text of HTML plus href/src/alt/title values, like spamalot.py's _HTMLText.
enum HTMLText {
    private static let tag = Rx(#"<(/?)([A-Za-z][A-Za-z0-9:-]*)((?:[^>"']|"[^"]*"|'[^']*')*)>|<!--[\s\S]*?-->|<![^>]*>|<\?[^>]*>"#)
    private static let attr = Rx(#"([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*("[^"]*"|'[^']*'|[^\s>"']+)"#)
    // script/style contents are raw text (a "<" in them isn't a tag); keep the start tag for its src
    private static let rawBlock = Rx(#"(<(script|style)\b(?:[^>"']|"[^"]*"|'[^']*')*>)[\s\S]*?</\2\s*>"#, caseInsensitive: true)

    static func extract(_ input: String) -> String {
        let html = rawBlock.re.stringByReplacingMatches(
            in: input, range: NSRange(location: 0, length: (input as NSString).length), withTemplate: "$1</$2>")
        let ns = html as NSString
        var out: [String] = [], skip = 0, last = 0
        func data(_ upTo: Int) {
            if last < upTo, skip == 0 {
                out.append(unescape(ns.substring(with: NSRange(location: last, length: upTo - last))))
            }
        }
        for m in tag.re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            data(m.range.location)
            last = m.range.location + m.range.length
            guard m.range(at: 2).location != NSNotFound else { continue }   // comment / doctype
            let closing = ns.substring(with: m.range(at: 1)) == "/"
            let name = ns.substring(with: m.range(at: 2)).lowercased()
            let isRaw = name == "script" || name == "style"
            if closing {
                if isRaw && skip > 0 { skip -= 1 }
                continue
            }
            if isRaw { skip += 1 }
            let attrs = m.range(at: 3).location == NSNotFound ? "" : ns.substring(with: m.range(at: 3))
            let ans = attrs as NSString
            for a in attr.re.matches(in: attrs, range: NSRange(location: 0, length: ans.length)) {
                let k = ans.substring(with: a.range(at: 1)).lowercased()
                guard ["href", "src", "alt", "title"].contains(k) else { continue }
                var v = ans.substring(with: a.range(at: 2))
                if let f = v.first, (f == "\"" || f == "'"), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
                if !v.isEmpty { out.append(" \(unescape(v)) ") }
            }
        }
        data(ns.length)
        return out.joined(separator: " ")
    }

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{a0}",
        "zwnj": "\u{200c}", "zwj": "\u{200d}", "shy": "\u{ad}", "copy": "©", "reg": "®",
        "hellip": "…", "mdash": "—", "ndash": "–", "rsquo": "’", "lsquo": "‘",
        "rdquo": "”", "ldquo": "“", "bull": "•", "middot": "·", "trade": "™",
    ]
    private static let entity = Rx(#"&(#[0-9]+|#[xX][0-9a-fA-F]+|[A-Za-z][A-Za-z0-9]*);?"#)

    static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return entity.replace(s) { m in
            var body = m.dropFirst()
            if body.hasSuffix(";") { body = body.dropLast() }
            if body.hasPrefix("#") {
                let n = body.dropFirst()
                let v = n.hasPrefix("x") || n.hasPrefix("X") ? UInt32(n.dropFirst(), radix: 16) : UInt32(n)
                if let v, let u = Unicode.Scalar(v) { return String(Character(u)) }
                return m
            }
            return named[String(body)] ?? m
        }
    }
}

// MARK: - Sender patterns

/// person@x.com, @x.com or x.com (domain + subdomains), *@*.xyz. Same as spamalot.py's PatternSet.
struct PatternSet {
    private var exact: [String: String] = [:], domains: [String: String] = [:], wild: [(String, NSRegularExpression)] = []

    init(_ patterns: [String]) {
        for raw in patterns {
            let p = raw.lowercased().trimmingCharacters(in: .whitespaces)
            if p.contains("*") || p.contains("?") {
                let rx = "^" + NSRegularExpression.escapedPattern(for: p)
                    .replacingOccurrences(of: "\\*", with: ".*").replacingOccurrences(of: "\\?", with: ".") + "$"
                if let r = try? NSRegularExpression(pattern: rx) { wild.append((p, r)) }
            } else if p.hasPrefix("@") {
                if domains[String(p.dropFirst())] == nil { domains[String(p.dropFirst())] = p }
            } else if p.contains("@") {
                if exact[p] == nil { exact[p] = p }
            } else if !p.isEmpty {
                if domains[p] == nil { domains[p] = p }
            }
        }
    }

    var isEmpty: Bool { exact.isEmpty && domains.isEmpty && wild.isEmpty }

    func match(_ address: String) -> String? {
        let a = address.lowercased().trimmingCharacters(in: .whitespaces)
        guard let at = a.lastIndex(of: "@") else { return nil }
        if let p = exact[a] { return p }
        let parts = a[a.index(after: at)...].split(separator: ".", omittingEmptySubsequences: false)
        for k in parts.indices {
            if let p = domains[parts[k...].joined(separator: ".")] { return p }
        }
        for (p, r) in wild where r.firstMatch(in: a, range: NSRange(location: 0, length: (a as NSString).length)) != nil {
            return p
        }
        return nil
    }
}

// MARK: - Scoring

final class SpamFilter {
    let words: FilterWords
    private let porn: [(weight: Int, term: String, rx: Rx)]
    private let bait: [(term: String, rx: Rx)]

    init(words: FilterWords) {
        self.words = words
        porn = words.pornTerms.flatMap { w in w.terms.map { (w.weight, $0, SpamFilter.termRegex($0)) } }
        bait = words.baitPhrases.map { ($0, SpamFilter.termRegex($0)) }
    }

    static func termRegex(_ term: String) -> Rx {
        let body = term.components(separatedBy: " ").map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: #"[\s\W_]*"#)
        return Rx(#"(?<![a-z0-9])"# + body + #"(?:s|es)?(?![a-z0-9])"#)
    }

    // normalise(): undo zero-width chars, fancy letters, homoglyphs, l33t and s.p.a.c.i.n.g
    private static let zeroWidth: Set<Character> = ["\u{200b}", "\u{200c}", "\u{200d}", "\u{2060}", "\u{feff}", "\u{ad}", "\u{34f}"]
    private static let homoglyphs: [Character: Character] = Dictionary(uniqueKeysWithValues:
        zip("аеорсхуіјкмнтвѕ", "aeopcxyijkmhtbs"))
    private static let leet: [Character: Character] = ["0": "o", "1": "i", "3": "e", "4": "a", "5": "s",
                                                        "7": "t", "@": "a", "$": "s"]
    private static let leetRx = Rx(#"(?<=[a-z])[0134578@$]|[0134578@$](?=[a-z])"#)
    private static let spacedRx = Rx(#"\b(?:[a-z][\s.\-_*•]){2,}[a-z]\b"#)
    private static let spacerRx = Rx(#"[\s.\-_*•]"#)

    static func normalise(_ input: String) -> String {
        var s = String(input.filter { !zeroWidth.contains($0) })
        s = s.decomposedStringWithCompatibilityMapping
        var scalars = String.UnicodeScalarView()
        for u in s.unicodeScalars where u.properties.canonicalCombiningClass == .notReordered { scalars.append(u) }
        s = String(scalars).lowercased()
        s = String(s.map { homoglyphs[$0] ?? $0 })
        s = leetRx.replace(s) { m in String(m.map { leet[$0] ?? $0 }) }
        s = spacedRx.replace(s) { m in spacerRx.replace(m, template: "") }
        return s
    }

    private static let hostRx = Rx(#"https?://([^/\s"'<>?#:]+)"#)

    func pornScore(subject: String, from: String, body: String) -> (Int, [String]) {
        var score = 0, reasons: [String] = []
        let fields = [("subject", SpamFilter.normalise(subject), 2, 3),
                      ("from", SpamFilter.normalise(from), 2, 1),
                      ("body", SpamFilter.normalise(body), 1, 2)]
        for (whereName, text, mult, cap) in fields {
            for (weight, term, rx) in porn {
                if whereName == "body" && weight < 2 { continue }
                let n = rx.count(text)
                if n > 0 {
                    let pts = weight * mult * min(n, cap)
                    score += pts
                    reasons.append("\(whereName):'\(term)'+\(pts)")
                }
            }
        }
        var hosts = Set(SpamFilter.hostRx.all(body, group: 1).map { $0.lowercased() })
        for (_, a) in MailAddress.parse(from) where a.contains("@") {
            hosts.insert(String(a[a.index(after: a.lastIndex(of: "@")!)...]))
        }
        for h in hosts {
            let labels = h.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            if words.adultTlds.contains(where: { h.hasSuffix($0) }) || words.adultDomains.contains(where: labels.contains) {
                score += 6
                reasons.append("filter site:\(h)+6")
            }
        }
        return (score, reasons)
    }

    // header_signals() helpers
    static func domain(_ addr: String) -> String {
        guard let at = addr.lastIndex(of: "@") else { return "" }
        return addr[addr.index(after: at)...].lowercased()
    }

    static func orgName(_ domain: String) -> String {
        let parts = domain.lowercased().split(separator: ".").map(String.init)
        if parts.count >= 3, parts[parts.count - 1].count == 2,
           ["com", "co", "net", "org", "gov", "edu", "ac"].contains(parts[parts.count - 2]) {
            return parts[parts.count - 3]
        }
        return parts.count >= 2 ? parts[parts.count - 2] : domain
    }

    func related(_ a: String, _ b: String) -> Bool {
        let na = SpamFilter.orgName(a), nb = SpamFilter.orgName(b)
        if na == nb || words.replyServices.contains(na) || words.replyServices.contains(nb) { return true }
        let (short, long) = nb.count < na.count ? (nb, na) : (na, nb)
        return short.count >= 4 && long.contains(short)
    }

    static func randomLocal(_ local: String) -> Bool {
        let core = Rx(#"(19|20)\d\d"#).replace(local, template: "")
        let letters = core.filter { ("a"..."z").contains($0) }
        let digits = core.filter { ("0"..."9").contains($0) }
        if Rx("[bcdfghjklmnpqrstvwxz]{6,}").test(letters) { return true }
        guard core.count >= 6, digits.count >= 2, letters.count >= 3 else { return false }
        let vowels = letters.filter { "aeiouy".contains($0) }.count
        return Double(vowels) / Double(letters.count) < 0.15
    }

    func headerSignals(_ m: Mail) -> [(String, Int)] {
        var signals: [(String, Int)] = []
        let fromDom = m.addresses("From").map(SpamFilter.domain)
        let replyDom = m.addresses("Reply-To").map(SpamFilter.domain)
        let freemail = Set(words.freemail)
        if let f = fromDom.first, !f.isEmpty {
            let odd = replyDom.filter { !$0.isEmpty && !related(f, $0) }
            if let o = odd.first {
                signals.append(("reply address \(o) doesn't match sender \(f)", 3))
                if freemail.contains(SpamFilter.orgName(f)) && !freemail.contains(SpamFilter.orgName(o)) {
                    signals.append(("personal email address with a business reply address", 2))
                }
                if !freemail.contains(SpamFilter.orgName(f)) && words.brands.contains(where: { $0.orgs.contains(SpamFilter.orgName(f)) }) {
                    signals.append(("replies to \(f) go somewhere else", 3))
                }
            }
            let rawName = MailAddress.name(m.header("From"))
            let name = SpamFilter.normalise(rawName)
            for b in words.brands {
                let hit = b.name.count <= 3
                    ? Rx("(?<![A-Za-z])" + NSRegularExpression.escapedPattern(for: b.name.uppercased()) + "(?![A-Za-z])").test(rawName)
                    : Rx("(?<![a-z])" + NSRegularExpression.escapedPattern(for: b.name) + "(?![a-z])").test(name)
                if hit && !b.orgs.contains(SpamFilter.orgName(f)) {
                    signals.append(("sender name says '\(b.name)' but it's from \(f)", 4))
                    break
                }
            }
        }
        if (fromDom + replyDom).contains(where: { d in words.spamTlds.contains { d.hasSuffix($0) } }) {
            signals.append(("throwaway domain", 3))
        }

        // Display name vs address: "Ethel" <xk7q2@somesite.com>
        let froms = m.addresses("From")
        let rawName = MailAddress.name(m.header("From")).trimmingCharacters(in: .whitespacesAndNewlines)
        if let addr = froms.first, !rawName.isEmpty {
            let local = String(addr.split(separator: "@", omittingEmptySubsequences: false).first ?? "")
            let flat = Rx("[^a-z0-9]").replace(addr, template: "")
            let nameWords = Rx("[a-z]+").all(SpamFilter.normalise(rawName))
            let companyish: Set<String> = ["team", "support", "service", "news", "info", "store", "shop",
                                           "from", "the", "and", "noreply", "admin", "notification"]
            if (1...3).contains(nameWords.count) && !rawName.contains(".") && !rawName.contains("@")
                && !nameWords.contains(where: companyish.contains) {
                if !nameWords.contains(where: { $0.count >= 3 && flat.contains(String($0.prefix(4))) }) {
                    signals.append(("name '\(rawName.prefix(30))' doesn't match address \(addr)", 2))
                }
            }
            if SpamFilter.randomLocal(local) {
                signals.append(("random-looking address \(addr)", 2))
            }
        }
        return signals
    }

    private static let galleryRx = Rx(#"\b(?:photo|pic|image|img)\s*#?\s*(\d{1,2})\b"#)
    private static let webNameRx = Rx(#"[a-z0-9-]+(\.[a-z0-9-]+)+"#)
    private static let massRx = Rx(#"unsubscribe|no longer wish to receive|don't see the email|click here"#)

    func baitScore(_ m: Mail, subject: String, from: String, body: String) -> (Int, [String]) {
        var score = 0, reasons: [String] = []
        let heads = headerSignals(m)
        for (label, p) in heads { score += p; reasons.append("\(label)+\(p)") }

        let subj = SpamFilter.normalise(subject), text = SpamFilter.normalise(body)
        let teasers = bait.filter { $0.rx.test(subj) || $0.rx.test(text) }.map(\.term)
        let inSubject = bait.filter { $0.rx.test(subj) }.map(\.term)
        var signals: [(String, Int)] = []
        if Set(SpamFilter.galleryRx.all(text, group: 1)).count >= 3 { signals.append(("photo gallery", 4)) }
        let name = MailAddress.name(from).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if SpamFilter.webNameRx.full(name) { signals.append(("sender name is a web address", 2)) }
        if SpamFilter.massRx.test(text) { signals.append(("mass mail", 2)) }

        if !teasers.isEmpty && (!signals.isEmpty || !heads.isEmpty) {   // friendly wording alone never counts
            let pts = min(10, 2 * teasers.count + 2 * inSubject.count)
            score += pts
            reasons.append("teaser wording \(teasers.prefix(4).map { "'\($0)'" }.joined(separator: "/"))+\(pts)")
            for (label, p) in signals { score += p; reasons.append("\(label)+\(p)") }
        }
        return (score, reasons)
    }

    /// Explicit words + bait/scam patterns, like filter_score().
    func score(_ m: Mail) -> (Int, [String]) {
        let subject = m.header("Subject"), from = m.header("From")
        let (s1, r1) = pornScore(subject: subject, from: from, body: m.body)
        let (s2, r2) = baitScore(m, subject: subject, from: from, body: m.body)
        return (s1 + s2, r1 + r2)
    }

    // MARK: Verdict

    enum Decision: Equatable {
        case keep(String)
        case needBody
        case junk(String)
    }

    /// The mail address of yours you don't use that this was sent to, like unused_recipient().
    static func unusedRecipient(_ m: Mail, _ r: JunkRules) -> String? {
        let pats = PatternSet(r.unusedRecipients)
        guard !pats.isEmpty else { return nil }
        let login = r.email.lowercased()
        if !login.isEmpty && pats.match(login) != nil { return nil }
        let recips = m.addresses("To", "Cc")
        if !login.isEmpty && recips.contains(login) { return nil }
        return recips.first { pats.match($0) != nil }
    }

    /// Same order as the app's verdict: allowed, blocked, unused address, Contacts, filter score.
    func decide(_ m: Mail, rules r: JunkRules, haveBody: Bool) -> Decision {
        let froms = m.addresses("From")
        let allowed = PatternSet(r.allowed)
        if let a = froms.lazy.compactMap(allowed.match).first { return .keep("allowed sender (\(a))") }
        let blocked = PatternSet(r.blocked)
        for a in m.addresses("From", "Sender", "Reply-To", "Return-Path") {
            if let p = blocked.match(a) { return .junk("blocked sender (\(a) matches \(p))") }
        }
        if let u = SpamFilter.unusedRecipient(m, r) { return .junk("sent to \(u), an address you don't use") }
        if let s = froms.first, r.contacts.contains(s) { return .keep("in Contacts") }
        guard haveBody else { return .needBody }
        let (score, reasons) = score(m)
        if score >= r.threshold {
            return .junk("filter score \(score): \(reasons.prefix(6).joined(separator: ", "))")
        }
        return .keep("filter score \(score)")
    }
}
