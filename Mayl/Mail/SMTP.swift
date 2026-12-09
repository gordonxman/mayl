// Sends mail through iCloud's SMTP server (smtp.mail.me.com:587, STARTTLS, app-specific password).
import Foundation
import os

let sendLog = Logger(subsystem: "local.mayl.app", category: "send")

enum SMTPClient {
    static let host = "smtp.mail.me.com"

    static func send(_ message: Data, from: String, to recipients: [String],
                     user: String, password: String) async throws {
        let s = LineStream(host: host, port: 587, tls: false)
        defer { Task { await s.close() } }
        sendLog.info("SMTP: connecting, \(message.count) bytes for \(recipients.count) recipients")

        try await expect(s, [220])
        try await s.write("EHLO [127.0.0.1]\r\n")
        try await expect(s, [250])
        try await s.write("STARTTLS\r\n")
        try await expect(s, [220])
        await s.startTLS()
        try await s.write("EHLO [127.0.0.1]\r\n")
        try await expect(s, [250])

        let auth = Data("\0\(user)\0\(password)".utf8).base64EncodedString()
        try await s.write("AUTH PLAIN \(auth)\r\n")
        let (code, _) = try await reply(s)
        sendLog.info("SMTP: login \(code)")
        guard code == 235 else {
            throw MailError.login("iCloud wouldn't let Mayl send mail. Check your app-specific password in Settings.")
        }

        try await s.write("MAIL FROM:<\(from)>\r\n")
        try await expect(s, [250], context: "iCloud won't send from \(from)")
        for r in recipients {
            try await s.write("RCPT TO:<\(r)>\r\n")
            try await expect(s, [250, 251], context: "iCloud won't send to \(r)")
        }
        try await s.write("DATA\r\n")
        try await expect(s, [354])
        try await s.write(dotStuffed(message))
        try await s.write(".\r\n")
        try await expect(s, [250], context: "iCloud didn't accept the message")
        sendLog.info("SMTP: accepted")
        try? await s.write("QUIT\r\n")
    }

    /// Reads one (possibly multi-line) reply: "250-..." lines continue, "250 ..." ends it.
    private static func reply(_ s: LineStream) async throws -> (Int, String) {
        var text: [String] = []
        while true {
            let line = String(decoding: try await s.readLine(), as: UTF8.self)
            text.append(String(line.dropFirst(4)))
            let code = Int(line.prefix(3)) ?? 0
            if line.count < 4 || line[line.index(line.startIndex, offsetBy: 3)] != "-" {
                return (code, text.joined(separator: " "))
            }
        }
    }

    private static func expect(_ s: LineStream, _ codes: [Int], context: String? = nil) async throws {
        let (code, text) = try await reply(s)
        guard codes.contains(code) else {
            throw MailError.server("\(context ?? "iCloud's mail server said"): \(code) \(text)")
        }
    }

    /// Lines starting with "." get another "." (RFC 5321 4.5.2); always ends with CRLF.
    static func dotStuffed(_ d: Data) -> Data {
        var out = Data(capacity: d.count + 64)
        var atLineStart = true
        for byte in d {
            if atLineStart && byte == 46 { out.append(46) }
            out.append(byte)
            atLineStart = byte == 10
        }
        if !out.isEmpty && out.last != 10 { out.append(contentsOf: [13, 10]) }
        return out
    }
}
