// A TCP connection for line-based mail protocols (IMAP, SMTP). TLS either from the
// start (IMAP on 993) or switched on later with STARTTLS (SMTP on 587).
// Built on URLSessionStreamTask, so it works the same on macOS and iOS.
import Foundation

enum MailError: LocalizedError {
    case server(String)     // the server answered NO / BAD / an SMTP error
    case login(String)      // wrong address or password
    case closed             // the connection dropped
    case other(String)

    var errorDescription: String? {
        switch self {
        case .server(let s), .login(let s), .other(let s): return s
        case .closed: return "The connection to iCloud was closed."
        }
    }

    /// Errors that a reconnect won't fix.
    var isFinal: Bool {
        if case .closed = self { return false }
        return true
    }
}

actor LineStream {
    private let task: URLSessionStreamTask
    private var buffer = Data()
    private static let crlf = Data([13, 10])

    /// Mail connections sit quiet for a long time (IDLE), so no short session timeouts:
    /// each read sets its own.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 3600
        c.timeoutIntervalForResource = 7 * 24 * 3600
        return URLSession(configuration: c)
    }()

    init(host: String, port: Int, tls: Bool) {
        task = Self.session.streamTask(withHostName: host, port: port)
        task.resume()
        if tls { task.startSecureConnection() }
    }

    /// STARTTLS: everything after this is encrypted.
    func startTLS() {
        task.startSecureConnection()
    }

    private func fill(timeout: TimeInterval = 90) async throws {
        let (data, eof): (Data?, Bool) = try await withCheckedThrowingContinuation { cont in
            task.readData(ofMinLength: 1, maxLength: 512 * 1024, timeout: timeout) { data, eof, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: (data, eof)) }
            }
        }
        if let data, !data.isEmpty {
            buffer.append(data)
        } else if eof {
            throw MailError.closed
        }
    }

    /// The next line, without its CRLF. Throws URLError(.timedOut) if nothing arrives in time.
    func readLine(timeout: TimeInterval = 90) async throws -> Data {
        var searchFrom = buffer.startIndex
        while true {
            if let r = buffer.range(of: Self.crlf, in: searchFrom..<buffer.endIndex) {
                let line = buffer.subdata(in: buffer.startIndex..<r.lowerBound)
                buffer = buffer.subdata(in: r.upperBound..<buffer.endIndex)
                return line
            }
            searchFrom = max(buffer.startIndex, buffer.endIndex - 1)
            try await fill(timeout: timeout)
        }
    }

    /// Exactly `count` bytes (an IMAP literal).
    func read(count: Int) async throws -> Data {
        while buffer.count < count { try await fill() }
        let d = buffer.subdata(in: buffer.startIndex..<buffer.startIndex + count)
        buffer = buffer.subdata(in: buffer.startIndex + count..<buffer.endIndex)
        return d
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            task.write(data, timeout: 90) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    func write(_ text: String) async throws {
        try await write(Data(text.utf8))
    }

    func close() {
        task.cancel()
    }
}
