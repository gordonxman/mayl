// The rules the junk filter (SpamFilter.decide) works with, built from Mayl's settings.
// Checked in this order: always allowed, blocked, sent to an address you don't use,
// in your Contacts, then the filter score (explicit words + bait/scam patterns).
import Foundation
import CryptoKit

struct JunkRules {
    var email = ""                     // your login address: mail sent to it is never "unused"
    var threshold = 6                  // filter score that counts as junk
    var unusedRecipients: [String] = []
    var blocked: [String] = []
    var allowed: [String] = []
    var contacts: Set<String> = []     // empty when "never filter my Contacts" is off

    /// A fingerprint of these rules and the word lists. A cached spam verdict is reused
    /// only while this stays the same, so restarting doesn't re-check every message.
    var key: String {
        let parts = [email, String(threshold), unusedRecipients.sorted().joined(separator: ","),
                     blocked.sorted().joined(separator: ","), allowed.sorted().joined(separator: ","),
                     contacts.sorted().joined(separator: ","), Junk.wordsDigest]
        return SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum Junk {
    private static let wordsURL = Bundle.main.url(forResource: "words", withExtension: "json")

    static let filter: SpamFilter? = {
        guard let url = wordsURL, let words = FilterWords.load(url) else { return nil }
        return SpamFilter(words: words)
    }()

    /// Changes when words.json does, so new word lists re-check cached messages.
    static let wordsDigest: String = {
        guard let url = wordsURL, let d = try? Data(contentsOf: url) else { return "" }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }()

    /// Why this message is junk, or nil to keep it.
    static func verdict(_ mail: Mail, rules: JunkRules) -> String? {
        guard let filter else { return nil }
        if case .junk(let why) = filter.decide(mail, rules: rules, haveBody: true) {
            return why.prefix(1).uppercased() + why.dropFirst()
        }
        return nil
    }
}
