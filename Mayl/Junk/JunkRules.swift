// The rules the junk filter (SpamFilter.decide) works with, built from Mayl's settings.
// Checked in this order: always allowed, blocked, sent to an address you don't use,
// in your Contacts, then the filter score (explicit words + bait/scam patterns).
import Foundation

struct JunkRules {
    var email = ""                     // your login address: mail sent to it is never "unused"
    var threshold = 6                  // filter score that counts as junk
    var unusedRecipients: [String] = []
    var blocked: [String] = []
    var allowed: [String] = []
    var contacts: Set<String> = []     // empty when "never filter my Contacts" is off
    var version = 0                    // goes up whenever any of the above changes
}

enum Junk {
    static let filter: SpamFilter? = {
        guard let url = Bundle.main.url(forResource: "words", withExtension: "json"),
              let words = FilterWords.load(url) else { return nil }
        return SpamFilter(words: words)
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
