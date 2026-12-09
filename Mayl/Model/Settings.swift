// Settings, the Keychain password, and the blocked/allowed sender lists.
import Foundation
import SwiftUI
import Security
import Contacts

enum Paths {
    static let data: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mayl", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let config = data.appendingPathComponent("config.json")
    static let blocked = data.appendingPathComponent("blocked.txt")
    static let allowed = data.appendingPathComponent("allowed.txt")

    static let temp: URL = {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("Mayl", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    /// A fresh folder in temp, so files keep their own names.
    static func tempFile(named name: String) -> URL {
        let dir = temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return dir.appendingPathComponent(safe.isEmpty ? "Attachment" : safe)
    }

    #if os(macOS)
    static let appleBlocklist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences/com.apple.cmfsyncagent.plist")
    static let spamalot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Spamalot")
    #endif
}

struct AppSettings: Codable, Equatable {
    var email = ""                  // iCloud login
    var fullName = ""               // shown to people you write to
    var sendAs = ""                 // From address; empty = the login address
    var threshold = 6               // junk filter score that counts as junk
    var blockOnJunk = true          // "Move to Spam" also blocks the sender
    var useAppleBlocklist = true    // Mac: also treat Apple Mail's blocked senders as blocked
    var sidebarColor = ""           // the mailbox list's background, "#RRGGBB"; empty = the system's
    var useContacts = true          // never filter people in Contacts
    var unusedRecipients: [String] = []   // your addresses you don't use: mail sent to them is junk
    var fontSize = 13.0             // the message list, the message header and message text
    var emptyBinDays = 0            // erase messages this many days after they went into the Bin; 0 = never

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? d.email
        fullName = try c.decodeIfPresent(String.self, forKey: .fullName) ?? d.fullName
        sendAs = try c.decodeIfPresent(String.self, forKey: .sendAs) ?? d.sendAs
        threshold = try c.decodeIfPresent(Int.self, forKey: .threshold) ?? d.threshold
        blockOnJunk = try c.decodeIfPresent(Bool.self, forKey: .blockOnJunk) ?? d.blockOnJunk
        useAppleBlocklist = try c.decodeIfPresent(Bool.self, forKey: .useAppleBlocklist) ?? d.useAppleBlocklist
        sidebarColor = try c.decodeIfPresent(String.self, forKey: .sidebarColor) ?? d.sidebarColor
        useContacts = try c.decodeIfPresent(Bool.self, forKey: .useContacts) ?? d.useContacts
        unusedRecipients = try c.decodeIfPresent([String].self, forKey: .unusedRecipients) ?? d.unusedRecipients
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? d.fontSize
        emptyBinDays = try c.decodeIfPresent(Int.self, forKey: .emptyBinDays) ?? d.emptyBinDays
    }

    var fromAddress: String {
        let s = sendAs.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? email : s
    }

    /// Addresses iCloud lets you send from: the same name at each iCloud domain your account
    /// has (a mac.com account also has me.com and icloud.com; a me.com one, icloud.com),
    /// plus the Send From address in Settings (an alias or your own domain).
    var fromAddresses: [String] {
        let login = email.lowercased()
        var out: [String] = []
        let parts = login.split(separator: "@", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            let domains = ["mac.com", "me.com", "icloud.com"]
            if let i = domains.firstIndex(of: parts[1]) {
                out = domains[i...].map { parts[0] + "@" + $0 }
            } else {
                out = [login]
            }
        }
        let extra = sendAs.trimmingCharacters(in: .whitespaces).lowercased()
        if extra.contains("@") && !out.contains(extra) { out.insert(extra, at: 0) }
        return out
    }

    static func load() -> AppSettings {
        if let data = try? Data(contentsOf: Paths.config),
           let s = try? JSONDecoder().decode(AppSettings.self, from: data) {
            return s
        }
        var s = AppSettings()
        #if os(macOS)
        s.importFromSpamalot()
        #endif
        s.save()
        return s
    }

    func save() {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(self).write(to: Paths.config, options: .atomic)
    }

    #if os(macOS)
    /// First run: start from Spamalot's settings and sender lists, if it's set up on this Mac.
    private mutating func importFromSpamalot() {
        let cfg = Paths.spamalot.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: cfg),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        email = obj["email"] as? String ?? email
        threshold = obj["porn_threshold"] as? Int ?? threshold
        useAppleBlocklist = obj["use_apple_blocklist"] as? Bool ?? useAppleBlocklist
        useContacts = obj["use_contacts"] as? Bool ?? useContacts
        unusedRecipients = obj["unused_recipients"] as? [String] ?? unusedRecipients
        for (file, dest) in [("blocked.txt", Paths.blocked), ("allowed.txt", Paths.allowed)] {
            let src = Paths.spamalot.appendingPathComponent(file)
            if !FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.copyItem(at: src, to: dest)
            }
        }
    }
    #endif
}

enum Keychain {
    static let service = "mayl-icloud"

    static func save(_ password: String, account: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrLabel as String] = "Mayl iCloud Mail"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func load(account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }
}

/// blocked.txt / allowed.txt: one sender per line, the same format as Spamalot.
///   person@example.com   @example.com (domain + subdomains)   example.com   *@*.xyz
enum SenderList {
    private static let headers = [
        Paths.blocked: "# Blocked senders - Mayl treats their mail as spam.\n"
            + "# One per line:  person@example.com   @example.com (domain + subdomains)\n"
            + "#                example.com          *@*.xyz (wildcards)\n",
        Paths.allowed: "# Allowed senders - never treated as spam.\n# Same formats as blocked.txt.\n",
    ]

    static func read(_ url: URL) -> [String] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            let s = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            return s.isEmpty ? nil : s
        }
    }

    static func write(_ url: URL, _ entries: [String]) {
        let body = (headers[url] ?? "") + entries.joined(separator: "\n") + (entries.isEmpty ? "" : "\n")
        try? body.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Someone to send to: from Contacts, or someone you've had mail with.
struct Person: Hashable, Identifiable {
    var name: String
    var address: String
    var contactID = ""      // the Contacts card it's from, if any
    var id: String { address }
    var formatted: String { OutgoingMessage.address(name, address) }
}

enum ContactsBook {
    /// The Contacts photo for this address, if there is one.
    static func photo(for address: String) async -> Data? {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized, address.contains("@") else { return nil }
        return await Task.detached {
            let keys = [CNContactThumbnailImageDataKey] as [CNKeyDescriptor]
            let pred = CNContact.predicateForContacts(matchingEmailAddress: address)
            return (try? CNContactStore().unifiedContacts(matching: pred, keysToFetch: keys))?
                .lazy.compactMap(\.thumbnailImageData).first
        }.value
    }

    /// Everyone in Contacts with an email address (one entry per address).
    static func people() async -> [Person] {
        let store = CNContactStore()
        guard (try? await store.requestAccess(for: .contacts)) == true else { return [] }
        return await Task.detached {
            var out: [Person] = []
            let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey,
                        CNContactEmailAddressesKey] as [CNKeyDescriptor]
            let req = CNContactFetchRequest(keysToFetch: keys)
            try? store.enumerateContacts(with: req) { c, _ in
                let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
                for e in c.emailAddresses {
                    out.append(Person(name: name.isEmpty ? c.organizationName : name,
                                      address: (e.value as String).lowercased(), contactID: c.identifier))
                }
            }
            return out
        }.value
    }

    /// Every email address in Contacts, lowercased. Asks for permission the first time.
    static func addresses() async -> Set<String> {
        let store = CNContactStore()
        guard (try? await store.requestAccess(for: .contacts)) == true else { return [] }
        return await Task.detached {
            var out = Set<String>()
            let req = CNContactFetchRequest(keysToFetch: [CNContactEmailAddressesKey as CNKeyDescriptor])
            try? store.enumerateContacts(with: req) { c, _ in
                for e in c.emailAddresses { out.insert((e.value as String).lowercased()) }
            }
            return out
        }.value
    }
}

#if os(macOS)
/// Addresses blocked in Apple Mail / Messages / FaceTime, which macOS keeps in this plist.
func appleBlockedAddresses() -> [String] {
    guard let data = try? Data(contentsOf: Paths.appleBlocklist),
          let obj = try? PropertyListSerialization.propertyList(from: data, format: nil),
          let xml = try? PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0),
          let s = String(data: xml, encoding: .utf8),
          let rx = try? NSRegularExpression(pattern: "[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}")
    else { return [] }
    let found = rx.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
        Range($0.range, in: s).map { s[$0].lowercased() }
    }
    return Array(Set(found)).sorted()
}
#endif

extension Color {
    /// From "#RRGGBB"; nil if empty or not a colour.
    init?(hex: String) {
        let h = hex.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(.sRGB, red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    /// "#RRGGBB" in sRGB.
    var hex: String {
        let c = resolve(in: EnvironmentValues())
        func b(_ x: Float) -> Int { Int((max(0, min(1, x)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", b(c.red), b(c.green), b(c.blue))
    }
}
