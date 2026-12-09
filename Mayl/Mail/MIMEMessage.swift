// Reading messages for display (body, inline images, attachments) and building
// outgoing ones. Uses the MIME helpers in Junk/SpamFilter.swift for decoding.
import Foundation
import UniformTypeIdentifiers

// MARK: - Reading

final class MIMEPart {
    let headers: [(name: String, value: String)]
    let type: String
    let params: [String: String]
    let rawBody: String              // ISO-8859-1 string: one character per byte
    private(set) var children: [MIMEPart] = []

    init(headers: [(name: String, value: String)], body: String, depth: Int = 0) {
        self.headers = headers
        let ct = headers.first { $0.name == "content-type" }?.value ?? "text/plain"
        (type, params) = MIME.contentType(ct)
        rawBody = body
        guard depth < 20, type.hasPrefix("multipart/"), let boundary = params["boundary"], !boundary.isEmpty else { return }
        var sections = body.components(separatedBy: "--" + boundary)
        guard sections.count > 1 else { return }
        sections.removeFirst()   // preamble
        for sec in sections {
            if sec.hasPrefix("--") { break }
            var s = Substring(sec)
            if s.hasPrefix("\r\n") || s.hasPrefix("\n") { s = s.dropFirst() }
            if s.hasSuffix("\r\n") || s.hasSuffix("\n") { s = s.dropLast() }
            let (h, b): (String, String) = s.hasPrefix("\r\n") || s.hasPrefix("\n")
                ? ("", String(s.drop { $0 == "\r" || $0 == "\n" }))
                : MIME.split(String(s))
            children.append(MIMEPart(headers: MIME.headers(h), body: b, depth: depth + 1))
        }
    }

    convenience init(raw: Data) {
        let (h, b) = MIME.split(MIME.latin1(raw))
        self.init(headers: MIME.headers(h), body: b)
    }

    func header(_ name: String) -> String {
        let n = name.lowercased()
        return headers.first { $0.name == n }?.value ?? ""
    }

    var data: Data {
        switch header("content-transfer-encoding").lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64": return MIME.base64(rawBody)
        case "quoted-printable": return MIME.quotedPrintable(rawBody)
        default: return MIME.bytes(rawBody)
        }
    }

    var text: String {
        MIME.text(data, charset: params["charset"] ?? "utf-8").replacingOccurrences(of: "\r\n", with: "\n")
    }

    private var disposition: (String, [String: String]) {
        let d = header("content-disposition")
        return d.isEmpty ? ("", [:]) : MIME.contentType(d)
    }

    var filename: String? {
        let p = disposition.1
        if let star = p["filename*"] ?? params["name*"] { return Self.rfc2231(star) }
        let name = p["filename"] ?? params["name"]
        return name.map(MIME.decodeWords).flatMap { $0.isEmpty ? nil : $0 }
    }

    var contentID: String? {
        let c = header("content-id").trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        return c.isEmpty ? nil : c
    }

    /// Leaves of the tree, in order (an attached message counts as one leaf).
    var leaves: [MIMEPart] { children.isEmpty ? [self] : children.flatMap(\.leaves) }

    var isText: Bool { type == "text/plain" || type == "text/html" }

    var isAttachment: Bool {
        guard children.isEmpty else { return false }
        if disposition.0 == "attachment" { return true }
        if isText { return filename != nil && disposition.0 != "inline" }
        if type.hasPrefix("image/") && contentID != nil { return false }    // shown inline
        return true
    }

    /// utf-8''na%C3%AFve.txt -> naïve.txt
    private static func rfc2231(_ v: String) -> String {
        let parts = v.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        let value = parts.count == 3 ? String(parts[2]) : v
        return value.removingPercentEncoding ?? value
    }
}

struct Attachment: Identifiable, Hashable {
    let id: Int
    let name: String
    let mimeType: String
    let data: Data
    var size: Int { data.count }
}

/// What the message view shows.
struct ParsedBody {
    var html: String?
    var plain: String
    var attachments: [Attachment]

    init(html: String? = nil, plain: String, attachments: [Attachment] = []) {
        self.html = html
        self.plain = plain
        self.attachments = attachments
    }

    init(raw: Data) {
        let root = MIMEPart(raw: raw)
        let leaves = root.leaves
        let htmlPart = leaves.first { $0.type == "text/html" && !$0.isAttachment }
        let plainPart = leaves.first { $0.type == "text/plain" && !$0.isAttachment }
        var html = htmlPart?.text
        if var h = html {
            // cid: links to inline images become data: URLs
            for p in leaves where p.type.hasPrefix("image/") {
                guard let cid = p.contentID else { continue }
                let url = "data:\(p.type);base64,\(p.data.base64EncodedString())"
                h = h.replacingOccurrences(of: "cid:\(cid)", with: url)
            }
            html = h
        }
        self.html = html
        plain = plainPart?.text ?? html.map(TextTools.plainText(fromHTML:)) ?? ""
        attachments = leaves.filter(\.isAttachment).enumerated().map { i, p in
            let name = p.filename ?? (p.type == "message/rfc822" ? "Message.eml"
                : "Attachment \(i + 1)" + (UTType(mimeType: p.type)?.preferredFilenameExtension.map { "." + $0 } ?? ""))
            return Attachment(id: i, name: name, mimeType: p.type, data: p.data)
        }
    }
}

enum TextTools {
    private static func rx(_ p: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }
    private static let hidden = rx(#"<(script|style|head|title)\b[^>]*>[\s\S]*?</\1\s*>"#)
    private static let comments = rx(#"<!--[\s\S]*?-->"#)
    /// A style or script cut off by the end of a partly downloaded message.
    private static let unclosed = rx(#"<(script|style|head)\b[^>]*>[\s\S]*$"#)
    private static let breaks = rx(#"<br\s*/?>"#)
    private static let blockEnds = rx(#"</(p|div|tr|h[1-6]|li|blockquote|table)\s*>"#)
    private static let items = rx(#"<li\b[^>]*>"#)
    private static let tags = rx(#"<[^>]+>"#)
    private static let blankLines = rx(#"\n{3,}"#)

    private static func sub(_ r: NSRegularExpression, _ s: String, _ t: String) -> String {
        r.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: t)
    }

    static func plainText(fromHTML html: String) -> String {
        var s = sub(hidden, html, "")
        s = sub(unclosed, s, "")
        s = sub(comments, s, "")
        s = s.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
        s = sub(breaks, s, "\n")
        s = sub(blockEnds, s, "\n")
        s = sub(items, s, "• ")
        s = sub(tags, s, "")
        s = HTMLText.unescape(s).replacingOccurrences(of: "\u{a0}", with: " ")
        s = s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        s = sub(blankLines, s, "\n\n")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first couple of lines of a message, for the list.
    static func preview(raw: Data) -> (String, Bool) {
        let root = MIMEPart(raw: raw)
        let leaves = root.leaves
        let hasAttachments = leaves.contains(where: \.isAttachment)
        var text = ""
        if let p = leaves.first(where: { $0.type == "text/plain" && !$0.isAttachment }) {
            text = p.text
        } else if let h = leaves.first(where: { $0.type == "text/html" && !$0.isAttachment }) {
            text = plainText(fromHTML: h.text)
        }
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return (String(flat.prefix(240)), hasAttachments)
    }

    static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

enum MailDate {
    private static func formatter(_ f: String) -> DateFormatter {
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.dateFormat = f
        return d
    }
    private static let headerFormats = ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z",
                                        "EEE, d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm Z",
                                        "EEE, d MMM yyyy HH:mm:ss zzz", "EEE, d MMM yy HH:mm:ss Z"].map(formatter)
    private static let internalFormat = formatter("dd-MMM-yyyy HH:mm:ss Z")
    private static let outFormat = formatter("EEE, d MMM yyyy HH:mm:ss Z")

    static func parse(header s: String) -> Date? {
        var t = s.trimmingCharacters(in: .whitespaces)
        if let paren = t.firstIndex(of: "(") { t = t[..<paren].trimmingCharacters(in: .whitespaces) }
        for f in headerFormats { if let d = f.date(from: t) { return d } }
        return nil
    }

    static func parse(internal s: String?) -> Date? {
        s.flatMap { internalFormat.date(from: $0.trimmingCharacters(in: .whitespaces)) }
    }

    static func header(_ d: Date) -> String { outFormat.string(from: d) }
}

// MARK: - Building

struct OutgoingMessage {
    var fromName: String
    var fromAddress: String
    var to: [(name: String, addr: String)]
    var cc: [(name: String, addr: String)]
    var bcc: [(name: String, addr: String)]
    var subject: String
    var body: String
    var attachments: [(name: String, data: Data)] = []
    /// HTML version of the body (replies and forwards quote the original as HTML).
    var html: String?
    var inReplyTo: String?
    var references: String?
    var messageID: String

    init(fromName: String, fromAddress: String, to: String, cc: String, bcc: String, subject: String, body: String) {
        self.fromName = fromName
        self.fromAddress = fromAddress
        self.to = MailAddress.parse(to).filter { $0.addr.contains("@") }
        self.cc = MailAddress.parse(cc).filter { $0.addr.contains("@") }
        self.bcc = MailAddress.parse(bcc).filter { $0.addr.contains("@") }
        self.subject = subject
        self.body = body
        let domain = fromAddress.split(separator: "@").last.map(String.init) ?? "mayl.local"
        messageID = "<\(UUID().uuidString)@\(domain)>"
    }

    var recipients: [String] { (to + cc + bcc).map(\.addr) }

    /// RFC 5322 message with CRLF line ends. The Bcc header is only kept for the Sent copy.
    func mime(includeBcc: Bool) -> Data {
        var h: [String] = []
        h.append("From: " + Self.address(fromName, fromAddress))
        if !to.isEmpty { h.append("To: " + to.map { Self.address($0.name, $0.addr) }.joined(separator: ", ")) }
        if !cc.isEmpty { h.append("Cc: " + cc.map { Self.address($0.name, $0.addr) }.joined(separator: ", ")) }
        if includeBcc && !bcc.isEmpty { h.append("Bcc: " + bcc.map { Self.address($0.name, $0.addr) }.joined(separator: ", ")) }
        h.append("Subject: " + Self.encodeWord(subject))
        h.append("Date: " + MailDate.header(Date()))
        h.append("Message-ID: " + messageID)
        if let inReplyTo, !inReplyTo.isEmpty { h.append("In-Reply-To: " + inReplyTo) }
        if let references, !references.isEmpty { h.append("References: " + references) }
        h.append("MIME-Version: 1.0")
        h.append("X-Mailer: Mayl")

        var textPart = "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n"
            + Self.quotedPrintable(body)
        if let html {
            // Text and HTML versions of the same message
            let alt = "Mayl-alt-" + UUID().uuidString
            textPart = "Content-Type: multipart/alternative; boundary=\"\(alt)\"\r\n\r\n"
                + "--\(alt)\r\n" + textPart + "\r\n"
                + "--\(alt)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
                + Data(html.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
                + "\r\n--\(alt)--\r\n"
        }
        var out: String
        if attachments.isEmpty {
            out = h.joined(separator: "\r\n") + "\r\n" + textPart + "\r\n"
        } else {
            let boundary = "Mayl-" + UUID().uuidString
            h.append("Content-Type: multipart/mixed; boundary=\"\(boundary)\"")
            out = h.joined(separator: "\r\n") + "\r\n\r\n"
            out += "--\(boundary)\r\n" + textPart + "\r\n"
            for a in attachments {
                let type = UTType(filenameExtension: (a.name as NSString).pathExtension)?.preferredMIMEType
                    ?? "application/octet-stream"
                let name = Self.encodeWord(a.name).replacingOccurrences(of: "\"", with: "'")
                out += "--\(boundary)\r\n"
                out += "Content-Type: \(type); name=\"\(name)\"\r\n"
                out += "Content-Disposition: attachment; filename=\"\(name)\"\r\n"
                out += "Content-Transfer-Encoding: base64\r\n\r\n"
                out += a.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
                out += "\r\n"
            }
            out += "--\(boundary)--\r\n"
        }
        return Data(out.utf8)
    }

    static func encodeWord(_ s: String) -> String {
        if s.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }) { return s }
        return "=?UTF-8?B?" + Data(s.utf8).base64EncodedString() + "?="
    }

    static func address(_ name: String, _ addr: String) -> String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return addr }
        let encoded = encodeWord(n)
        if encoded != n { return "\(encoded) <\(addr)>" }
        let needsQuotes = n.contains { ",;:<>@()[]\".\\".contains($0) }
        return needsQuotes ? "\"\(n.replacingOccurrences(of: "\"", with: "\\\""))\" <\(addr)>" : "\(n) <\(addr)>"
    }

    static func quotedPrintable(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        var out: [String] = []
        for line in lines {
            let bytes = Array(line.utf8)
            var cur = ""
            for (i, b) in bytes.enumerated() {
                let last = i == bytes.count - 1
                var piece: String
                if (b >= 33 && b <= 126 && b != 61) || ((b == 32 || b == 9) && !last) {
                    piece = String(UnicodeScalar(b))
                } else {
                    piece = String(format: "=%02X", b)
                }
                if cur.count + piece.count > 75 {
                    out.append(cur + "=")
                    cur = ""
                }
                cur += piece
            }
            out.append(cur)
        }
        return out.joined(separator: "\r\n")
    }
}
