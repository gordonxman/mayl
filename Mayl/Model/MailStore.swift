// The app's state: the account, folders, the message list, the open message, and every
// action the UI can take. Views read it from the environment.
import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#endif

@Observable @MainActor
final class MailStore {
    // Settings and sender lists
    var settings = AppSettings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            if junkSettingsChanged(oldValue) { rulesChanged() }
            if settings.emptyBinDays != oldValue.emptyBinDays { emptyBin(force: true) }
        }
    }
    var blocked = SenderList.read(Paths.blocked)
    var allowed = SenderList.read(Paths.allowed)
    /// Very important people: their mail is starred and never treated as spam.
    var vips = Set(UserDefaults.standard.stringArray(forKey: "vips") ?? []) {
        didSet { UserDefaults.standard.set(vips.sorted(), forKey: "vips"); rulesChanged() }
    }
    /// People taken off the address suggestions (Remove from Previous Recipients List).
    var forgottenRecipients = Set(UserDefaults.standard.stringArray(forKey: "forgottenRecipients") ?? []) {
        didSet { UserDefaults.standard.set(forgottenRecipients.sorted(), forKey: "forgottenRecipients") }
    }
    func isVIP(_ address: String) -> Bool { vips.contains(address.lowercased()) }

    // Account
    var connected = false
    var connecting = false
    var showAccountSetup = false

    // Mailboxes and messages
    var folders: [Folder] = []
    /// Mailboxes whose sub-mailboxes are hidden in the sidebar (full paths), kept between launches.
    var collapsedFolders = Set(UserDefaults.standard.stringArray(forKey: "collapsedFolders") ?? []) {
        didSet { UserDefaults.standard.set(collapsedFolders.sorted(), forKey: "collapsedFolders") }
    }
    /// Mailbox order chosen by dragging. Only the order among siblings matters; mailboxes
    /// not in it keep their usual place after the ones that are.
    var folderOrder = UserDefaults.standard.stringArray(forKey: "folderOrder") ?? [] {
        didSet { UserDefaults.standard.set(folderOrder, forKey: "folderOrder") }
    }

    /// Sorts sibling mailboxes (by id) into the saved order; a stable sort.
    func ordered<T>(_ items: [T], id: (T) -> String) -> [T] {
        let rank = Dictionary(folderOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return items.enumerated().sorted { a, b in
            let ra = rank[id(a.element)] ?? Int.max, rb = rank[id(b.element)] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// Saves a drag among siblings: `ids` is their order as shown.
    func moveFolders(_ ids: [String], from: IndexSet, to: Int) {
        var new = ids
        new.move(fromOffsets: from, toOffset: to)
        folderOrder = folderOrder.filter { !ids.contains($0) } + new
    }

    var selectedFolder: String? = "INBOX" {
        didSet { if selectedFolder != oldValue { folderChanged() } }
    }
    var messages: [MessageSummary] = []
    var total = 0
    var loadingList = false
    var downloading = false
    var sending = 0
    var erasing = false

    /// What Mayl is busy with, shown beside the toolbar spinner; nil when idle.
    var activity: String? {
        if sending > 0 { return "Sending" }
        if erasing { return "Deleting" }
        if searching { return "Searching" }
        if loadingList { return "Checking Mail" }
        if downloading { return "Downloading" }
        return nil
    }
    var search = "" {
        didSet { if search != oldValue { searchChanged() } }
    }
    /// Chips in the search field: a person, "Subject contains" or "Sender contains".
    var searchTokens: [SearchToken] = [] {
        didSet { if searchTokens != oldValue { searchChanged() } }
    }
    var isSearching: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty || !searchTokens.isEmpty }

    /// Suggestions under the search field for what's typed: people it matches (from mail
    /// Mayl has listed), then Subject contains and Sender contains.
    var searchSuggestions: [SearchToken] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        var people: [SearchToken] = []
        var seen = Set<String>()
        let mail = messages + listCache.values.joined()
        for m in mail.sorted(by: { $0.date > $1.date }) where people.count < 3 {
            let addr = m.fromAddress.lowercased()
            guard addr.contains("@"), !seen.contains(addr),
                  m.fromName.localizedCaseInsensitiveContains(q) || addr.localizedCaseInsensitiveContains(q) else { continue }
            seen.insert(addr)
            people.append(SearchToken(kind: .person, value: addr, name: m.fromName))
        }
        return people + [SearchToken(kind: .subject, value: q), SearchToken(kind: .sender, value: q)]
    }

    /// What to ask iCloud: every chip, plus the typed text anywhere in the message.
    private var searchCriteria: [(key: String, value: String)] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return searchTokens.map(\.criterion) + (q.isEmpty ? [] : [("TEXT", q)])
    }

    private func matchesSearch(_ m: MessageSummary) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard searchTokens.allSatisfy({ $0.matches(m) }) else { return false }
        return q.isEmpty || m.subject.localizedCaseInsensitiveContains(q) || m.sender.localizedCaseInsensitiveContains(q)
            || m.fromAddress.localizedCaseInsensitiveContains(q) || m.preview.localizedCaseInsensitiveContains(q)
            || m.to.localizedCaseInsensitiveContains(q)
    }

    /// What iCloud found for `search` in the open mailbox (nil until it answers).
    var searchResults: [MessageSummary]?
    var searching = false
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    /// The sidebar's Search ▸ All Mailboxes, selected like a mailbox while searching.
    static let allMailboxes = "§all"
    var searchingAll: Bool { selectedFolder == Self.allMailboxes }
    /// All Mailboxes results: list key → where the message really is.
    @ObservationIgnored private var refs: [Int: (folder: String, uid: Int)] = [:]
    /// The mailbox to go back to when the search is cleared.
    @ObservationIgnored private var folderBeforeSearch: String?
    var selection: Set<Int> = [] {
        didSet { if selection != oldValue { selectionChanged() } }
    }

    // The open message
    var detail: MessageDetail?
    var loadingDetail = false
    var showRemoteContent = false

    // Feedback
    var errorMessage: String?
    var showNewMailbox = false
    /// Where the first row line of the message list is (window coordinates), so the open
    /// message's header can end on the same line, as in Mail.
    var firstRowLine: CGFloat?

    // Compose: a window per message on the Mac, a sheet on iPhone/iPad
    var composeSheet: ComposeDraft?
    @ObservationIgnored var openComposeWindow: ((ComposeDraft) -> Void)?

    @ObservationIgnored private var service: MailService?
    @ObservationIgnored private var listCache: [String: [MessageSummary]] = [:]
    @ObservationIgnored private var limit = 100
    @ObservationIgnored private var contacts: Set<String> = []
    @ObservationIgnored private var contactPeople: [Person]?

    /// Loads Contacts for address lookups (asks for permission the first time).
    func loadPeople() {
        guard contactPeople == nil else { return }
        contactPeople = []
        Task { contactPeople = await ContactsBook.people() }
    }

    /// The Contacts card with this address, if any.
    func contact(for address: String) -> Person? {
        let a = address.lowercased()
        return contactPeople?.first { $0.address == a }
    }

    /// Every address on the same Contacts card as this one (just it, if none).
    func addresses(sameContactAs address: String) -> [String] {
        let a = address.lowercased()
        guard let id = contact(for: a)?.contactID, !id.isEmpty else { return [a] }
        return contactPeople?.filter { $0.contactID == id }.map(\.address) ?? [a]
    }

    /// Searches every mailbox for mail from this person.
    func searchFor(_ name: String, address: String) {
        search = ""
        searchTokens = [SearchToken(kind: .person, value: address.lowercased(), name: name)]
        selectedFolder = Self.allMailboxes
    }

    /// People to suggest for what's typed in To, Cc or Bcc: Contacts first, then people
    /// you've had mail with. Matches the start of any word of the name, or the address.
    func people(matching q: String, excluding: Set<String> = [], limit: Int = 8) -> [Person] {
        let q = q.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        func matches(_ p: Person) -> Bool {
            p.address.hasPrefix(q) || p.address.contains(q)
                || p.name.lowercased().split(separator: " ").contains { $0.hasPrefix(q) }
                || p.name.lowercased().hasPrefix(q)
        }
        // How much you use each address: mail you've sent to it counts most, then mail from it
        var uses: [String: Int] = [:]
        let mail = messages + listCache.values.joined()
        for m in mail { uses[m.fromAddress.lowercased(), default: 0] += 1 }
        for (a, n) in recipientCounts { uses[a, default: 0] += n * 5 }
        let fromMail = mail.map { Person(name: $0.fromName, address: $0.fromAddress.lowercased()) }
            .filter { !forgottenRecipients.contains($0.address) }
        // Yourself included: people do write to themselves
        var seen = excluding
        var found: [Person] = []
        for p in (contactPeople ?? []) + fromMail {
            guard p.address.contains("@"), !seen.contains(p.address), matches(p) else { continue }
            seen.insert(p.address)
            found.append(p)
        }
        // Most used first, so the one picked by Return is the one you probably want
        return Array(found.enumerated().sorted { a, b in
            let ua = uses[a.element.address] ?? 0, ub = uses[b.element.address] ?? 0
            return ua != ub ? ua > ub : a.offset < b.offset
        }.map(\.element).prefix(limit))
    }

    /// How many messages you've sent to each address (for ranking suggestions).
    var recipientCounts: [String: Int] = (UserDefaults.standard.dictionary(forKey: "recipientCounts") as? [String: Int]) ?? [:] {
        didSet { UserDefaults.standard.set(recipientCounts, forKey: "recipientCounts") }
    }

    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var started = false

    // MARK: - Derived

    var currentFolder: Folder? { folders.first { $0.name == selectedFolder } }
    var listTitle: String { searchingAll ? "All Mailboxes" : currentFolder?.displayName ?? "Mayl" }
    var currentRole: FolderRole { currentFolder?.role ?? (selectedFolder == "INBOX" ? .inbox : .other) }
    var myAddresses: Set<String> { Set(([settings.email, settings.fromAddress] + settings.fromAddresses).map { $0.lowercased() }) }

    var visibleMessages: [MessageSummary] {
        guard isSearching, !searchingAll else { return messages }
        let local = messages.filter(matchesSearch)
        guard let found = searchResults else { return local }
        // iCloud's results, plus loaded ones it missed; loaded copies win (they're current)
        var byUID = Dictionary(found.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        for m in local { byUID[m.uid] = m }
        for m in messages where byUID[m.uid] != nil { byUID[m.uid] = m }
        return byUID.values.sorted { $0.date > $1.date }
    }

    var canLoadMore: Bool { messages.count < total && !isSearching }

    var rules: JunkRules {
        var r = JunkRules()
        r.email = settings.email.lowercased()
        r.threshold = settings.threshold
        r.unusedRecipients = settings.unusedRecipients
        r.blocked = blocked
        #if os(macOS)
        if settings.useAppleBlocklist { r.blocked += appleBlocked }
        #endif
        r.allowed = allowed + vips.sorted()
        r.contacts = settings.useContacts ? contacts : []
        return r
    }

    func summary(_ uid: Int) -> MessageSummary? {
        messages.first { $0.uid == uid } ?? searchResults?.first { $0.uid == uid }
    }

    /// Searches iCloud once typing pauses; the loaded list is filtered at once meanwhile.
    private func searchChanged() {
        searchTask?.cancel()
        searchResults = nil
        searching = false
        let criteria = searchCriteria
        if criteria.isEmpty && searchingAll {
            // Search cleared: back to the mailbox you were in. Checked a moment later,
            // because choosing a suggestion clears the text just before adding its chip.
            Task { @MainActor in
                if searchCriteria.isEmpty && searchingAll { selectedFolder = folderBeforeSearch ?? "INBOX" }
            }
            return
        }
        if searchingAll {
            messages = []
            total = 0
            refs = [:]
        }
        guard !criteria.isEmpty, let service, let folder = selectedFolder else { return }
        if folder == Self.allMailboxes { searchAllMailboxes(criteria, service: service); return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            searching = true
            defer { if !Task.isCancelled { searching = false } }
            do {
                let found = try await service.search(criteria, in: folder)
                guard !Task.isCancelled, selectedFolder == folder else { return }
                searchResults = found
            } catch {
                if !Task.isCancelled { report(error) }
            }
        }
    }

    private func searchAllMailboxes(_ criteria: [(key: String, value: String)], service: MailService) {
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            searching = true
            defer { if !Task.isCancelled { searching = false } }
            do {
                let found = try await service.searchAll(criteria)
                guard !Task.isCancelled, searchingAll else { return }
                var r: [Int: (folder: String, uid: Int)] = [:]
                messages = found.enumerated().map { i, hit in
                    var s = hit.summary
                    r[i + 1] = (hit.folder, s.uid)
                    s.uid = i + 1
                    s.mailbox = folders.first { $0.name == hit.folder }?.displayName ?? hit.folder
                    return s
                }
                refs = r
                total = messages.count
            } catch {
                if !Task.isCancelled { report(error) }
            }
        }
    }

    /// Where list keys really are: (mailbox, UIDs) groups.
    private func locate(_ keys: [Int]) -> [(folder: String, uids: [Int])] {
        guard searchingAll else { return selectedFolder.map { [($0, keys)] } ?? [] }
        var groups: [String: [Int]] = [:]
        var order: [String] = []
        for k in keys {
            guard let r = refs[k] else { continue }
            if groups[r.folder] == nil { order.append(r.folder) }
            groups[r.folder, default: []].append(r.uid)
        }
        return order.map { ($0, groups[$0]!) }
    }

    // MARK: - Account

    func start() {
        guard !started else { return }
        guard !settings.email.isEmpty, let password = Keychain.load(account: settings.email) else {
            showAccountSetup = true
            return
        }
        started = true
        showCached()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh(quiet: true) }
            }
        }
        Task {
            // Contacts first, so mail from people you know is never moved to Spam meanwhile
            if settings.useContacts { contacts = await ContactsBook.addresses() }
            connect(password: password)
        }
    }

    private var disk: MailCache { MailCache(account: settings.email) }

    /// What we had last time, shown at once while iCloud is checked.
    private func showCached() {
        let cached = disk.loadFolders()
        if !cached.isEmpty { setFolders(cached) }
        if selectedFolder == nil { selectedFolder = "INBOX" }
        if let saved = disk.loadList(selectedFolder ?? "INBOX") {
            messages = saved.entries.map(\.summary)
            total = saved.total
            listCache[selectedFolder ?? "INBOX"] = messages
            updateBadge()
        }
    }

    private func connect(password: String) {
        let old = service
        Task { await old?.close() }
        service = MailService(email: settings.email, password: password)
        listCache = [:]
        connected = true
        refresh()
        watchInbox()
        countSentRecipients()
    }

    /// Once per account: counts who you've written to in your latest sent mail, so address
    /// suggestions start in the right order. Sending keeps the counts up to date after that.
    private func countSentRecipients() {
        let key = "recipientCountsFrom"
        guard let service, UserDefaults.standard.string(forKey: key) != settings.email else { return }
        let account = settings.email
        Task {
            // After the first check for mail, so this doesn't hold it up
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let counts = try? await service.sentRecipientCounts(), !counts.isEmpty else { return }
            for (a, n) in counts { recipientCounts[a] = max(recipientCounts[a] ?? 0, n) }
            UserDefaults.standard.set(account, forKey: key)
        }
    }

    /// Push-style new mail: a connection waits in IMAP IDLE on the Inbox, and iCloud
    /// tells it the moment something changes. The 2-minute check stays as a backup.
    private func watchInbox() {
        watchTask?.cancel()
        guard let service else { return }
        watchTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    switch try await service.waitForInboxChange() {
                    case .changed:
                        failures = 0
                        try? await Task.sleep(nanoseconds: 1_000_000_000)   // let a burst of mail land
                        guard let self, self.service === service else { return }
                        self.refresh(quiet: true)
                    case .timedOut:
                        failures = 0
                    case .unsupported:
                        return
                    }
                } catch {
                    // Offline or asleep: back off, then try again
                    failures += 1
                    try? await Task.sleep(nanoseconds: UInt64(min(300, 15 * failures)) * 1_000_000_000)
                }
                guard let self, self.service === service else { return }
            }
        }
    }

    /// Tries the login; on success saves the password and connects. Returns an error message.
    func signIn(email: String, password: String) async -> String? {
        let email = email.trimmingCharacters(in: .whitespaces).lowercased()
        let password = password.trimmingCharacters(in: .whitespaces)
        guard email.contains("@"), !password.isEmpty else { return "Enter your iCloud address and an app-specific password." }
        connecting = true
        defer { connecting = false }
        let test = MailService(email: email, password: password)
        do {
            _ = try await test.loadFolders()
            await test.close()
        } catch {
            return error.localizedDescription
        }
        guard Keychain.save(password, account: email) else { return "Couldn't save the password to the Keychain." }
        if email != settings.email {
            Keychain.delete(account: settings.email)
            disk.removeAll()
            messages = []
            folders = []
        }
        settings.email = email
        showAccountSetup = false
        selectedFolder = "INBOX"
        started = false
        start()
        return nil
    }

    func signOut() {
        watchTask?.cancel()
        Keychain.delete(account: settings.email)
        disk.removeAll()
        started = false
        let old = service
        Task { await old?.close() }
        service = nil
        connected = false
        folders = []
        messages = []
        detail = nil
        listCache = [:]
        showAccountSetup = true
    }

    private func loadContacts() {
        Task {
            contacts = await ContactsBook.addresses()
            rulesChanged()
        }
    }

    // MARK: - Loading

    func refresh(quiet: Bool = false) {
        guard let service else { return }
        Task {
            do {
                // First run: the mailbox list is needed before anything can be listed
                if folders.isEmpty { setFolders(try await service.loadFolders()) }
                if !searchingAll, selectedFolder == nil || !folders.contains(where: { $0.name == selectedFolder }) {
                    selectedFolder = folders.first?.name
                }
                // Lists first, counts after, so a new message and its unread count appear together
                loadList(quiet: quiet)
                if let inbox = folders.first(where: { $0.role == .inbox })?.name, inbox != selectedFolder {
                    // The Inbox is checked even when another mailbox is open, so spam is moved at once
                    let r = try await service.list(inbox, limit: 100, rules: rules)
                    blockSpamSenders(r.junkSenders)
                    listCache[inbox] = r.messages
                    if let i = folders.firstIndex(where: { $0.name == inbox }) { folders[i].total = r.total }
                    updateBadge()
                    downloadWhole(inbox)
                }
                await listTask?.value
                setFolders(try await service.loadFolders())
                markSpamRead()
                emptyBin()
                spamFromBin()
                downloadInbox()
            } catch {
                if !quiet { report(error) }
            }
        }
    }

    /// Erases messages that have been in the Bin longer than the setting allows (checked
    /// at most once an hour, and whenever the setting changes).
    func emptyBin(force: Bool = false) {
        let days = settings.emptyBinDays
        guard let service else { return }
        if !force, let last = lastBinCheck, Date().timeIntervalSince(last) < 3600 { return }
        lastBinCheck = Date()
        Task {
            if (try? await service.emptyBin(after: days)) ?? 0 > 0 { refreshFolderCounts() }
        }
    }
    @ObservationIgnored private var lastBinCheck: Date?

    /// Looks in the Bin for mail from blocked senders put there by something else (Apple
    /// Mail can be set to bin it), which the list load moves to Spam.
    private func spamFromBin() {
        guard let service, let bin = folders.first(where: { $0.role == .trash })?.name,
              bin != selectedFolder else { return }   // an open Bin does this as it loads
        let rules = rules
        Task {
            let r: ListResult
            do { r = try await service.list(bin, limit: 100, rules: rules) } catch {
                sendLog.error("Bin check failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            sendLog.info("Bin check: \(r.movedToJunk) moved to Spam")
            guard r.movedToJunk > 0 else { return }
            listCache[bin] = r.messages
            refreshFolderCounts()
        }
    }

    /// Spam is always read: anything unread in it (iCloud's own filter puts mail there too)
    /// is marked read whenever Mayl checks for mail.
    private func markSpamRead() {
        guard let service, let spam = folders.first(where: { $0.role == .junk }), spam.unseen > 0 else { return }
        Task {
            do {
                _ = try await service.markAllRead(in: spam.name)
                adjustUnread(spam.name, by: -spam.unseen)
                if selectedFolder == spam.name {
                    for i in messages.indices { messages[i].seen = true }
                    listCache[spam.name] = messages
                    updateBadge()
                    loadList(quiet: true)
                }
            } catch {
                report(error)
            }
        }
    }

    private func refreshFolderCounts() {
        guard let service else { return }
        Task {
            if let f = try? await service.loadFolders() { setFolders(f) }
        }
    }

    func loadList(quiet: Bool = false) {
        if searchingAll { if !quiet { searchChanged() }; return }
        guard let service, let folder = selectedFolder else { return }
        listTask?.cancel()
        loadingList = true
        let rules = self.rules, limit = self.limit
        listTask = Task {
            defer { if selectedFolder == folder { loadingList = false } }
            do {
                let r = try await service.list(folder, limit: limit, rules: rules)
                blockSpamSenders(r.junkSenders)
                guard !Task.isCancelled, selectedFolder == folder else { return }
                messages = r.messages
                total = r.total
                listCache[folder] = r.messages
                if let i = folders.firstIndex(where: { $0.name == folder }) { folders[i].total = r.total }
                updateBadge()
                // Previews are in: now the whole messages, so they open with no wait
                downloadWhole(folder)
                selection = selection.filter { uid in r.messages.contains { $0.uid == uid } }
            } catch {
                if !Task.isCancelled && !quiet { report(error) }
            }
        }
    }

    func loadMore() {
        limit += 100
        loadList()
    }

    private func folderChanged() {
        detail = nil
        selection = []
        limit = 100
        if searchingAll {
            searchChanged()
            return
        }
        folderBeforeSearch = selectedFolder
        refs = [:]
        searchChanged()   // the search moves with you to the new mailbox
        let f = selectedFolder ?? ""
        if let m = listCache[f] {
            messages = m
            total = m.count
        } else {
            let saved = disk.loadList(f)
            messages = saved?.entries.map(\.summary) ?? []
            total = saved?.total ?? 0
        }
        loadList()
    }

    /// Fetches the whole messages listed in a mailbox in the background, newest first (all
    /// of them for the Inbox; Spam's are left until opened).
    private func downloadWhole(_ folder: String) {
        guard let service, folders.first(where: { $0.name == folder })?.role != .junk else { return }
        let inbox = folders.first { $0.role == .inbox }?.name ?? "INBOX"
        let newest = folder == inbox ? nil : limit
        Task {
            let show = Task { try await Task.sleep(nanoseconds: 700_000_000); downloading = true }
            defer { show.cancel(); downloading = false }
            _ = try? await service.download(folder, newest: newest)
        }
    }

    /// Fetches whole Inbox messages in the background, so they open at once, even offline.
    private func downloadInbox() {
        guard let service else { return }
        Task {
            // Shown only if it takes a moment, so a quick check doesn't flash
            let show = Task { try await Task.sleep(nanoseconds: 700_000_000); downloading = true }
            defer { show.cancel(); downloading = false }
            do {
                _ = try await service.downloadInbox()
            } catch {
                // Picked up again at the next check
            }
        }
    }

    private func selectionChanged() {
        detailTask?.cancel()
        showRemoteContent = false
        guard selection.count == 1, let key = selection.first, let (folder, uids) = locate([key]).first,
              let uid = uids.first, let service else {
            detail = nil
            loadingDetail = false
            return
        }
        if detail?.uid == uid && detail?.folder == folder && detail?.partial == false { return }
        let rules = self.rules
        let wasUnread = summary(key)?.seen == false
        var s = summary(key)
        s?.uid = uid
        loadingDetail = true
        detailTask = Task {
            // Show what we have straight away, then the whole message with attachments
            if var quick = await service.quickMessage(uid, in: folder, summary: s, rules: rules), !Task.isCancelled {
                quick.key = key
                detail = quick
                loadingDetail = false
            }
            do {
                var d = try await service.message(uid, in: folder, rules: rules, markRead: true)
                guard !Task.isCancelled else { return }
                d.key = key
                detail = d
                loadingDetail = false
                if wasUnread { setLocal(key) { $0.seen = true }; adjustUnread(folder, by: -1) }
            } catch {
                guard !Task.isCancelled else { return }
                loadingDetail = false
                report(error)
            }
        }
    }

    private func setLocal(_ uid: Int, _ change: (inout MessageSummary) -> Void) {
        if let i = messages.firstIndex(where: { $0.uid == uid }) { change(&messages[i]) }
        if let i = searchResults?.firstIndex(where: { $0.uid == uid }) { change(&searchResults![i]) }
        if let f = selectedFolder, !searchingAll { listCache[f] = messages }
        updateBadge()
    }

    private func adjustUnread(_ folder: String, by n: Int) {
        if let i = folders.firstIndex(where: { $0.name == folder }) {
            folders[i].unseen = max(0, folders[i].unseen + n)
            updateBadge()
        }
    }

    /// Takes a fresh mailbox list, with unread counts from loaded lists, and changes the
    /// sidebar only if something differs, so it doesn't redraw (and flash) for nothing.
    private func setFolders(_ new: [Folder]) {
        var f = new
        for i in f.indices {
            guard let list = listCache[f[i].name], list.count >= f[i].total else { continue }
            f[i].unseen = list.filter { !$0.seen }.count
        }
        if f != folders { folders = f }
        updateBadge()
    }

    /// Unread counts match the list you see: when a mailbox's whole list is loaded, its
    /// count is the unread messages in it, not iCloud's count (which lags behind changes).
    private func syncUnread() {
        for i in folders.indices {
            guard let list = listCache[folders[i].name], list.count >= folders[i].total else { continue }
            let n = list.filter { !$0.seen }.count
            if folders[i].unseen != n { folders[i].unseen = n }
        }
    }

    private func updateBadge() {
        syncUnread()
        #if os(macOS)
        let n = folders.first { $0.role == .inbox }?.unseen ?? 0
        NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
        #endif
    }

    func report(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    // MARK: - Actions on messages

    /// The messages an action applies to: the clicked one, or the selection.
    func targets(_ uids: Set<Int>? = nil) -> [Int] {
        Array(uids ?? selection)
    }

    /// Takes messages out of the list straight away and selects the next one, like Mail.
    private func removeLocally(_ uids: [Int]) {
        let gone = Set(uids)
        let firstIndex = messages.firstIndex { gone.contains($0.uid) }
        let unreadKeys = messages.filter { gone.contains($0.uid) && !$0.seen }.map(\.uid)
        for g in locate(unreadKeys) { adjustUnread(g.folder, by: -g.uids.count) }
        messages.removeAll { gone.contains($0.uid) }
        searchResults?.removeAll { gone.contains($0.uid) }
        total = max(0, total - uids.count)
        if let f = selectedFolder, !searchingAll {
            listCache[f] = messages
            updateBadge()
        }
        if !selection.isDisjoint(with: gone) {
            if let i = firstIndex, !messages.isEmpty {
                selection = [messages[min(i, messages.count - 1)].uid]
            } else {
                selection = []
            }
        }
    }

    /// Messages just moved into `dest` join its list straight away (newest first).
    private func arrived(_ moved: [MessageSummary], in dest: String) {
        guard !moved.isEmpty, var list = listCache[dest] ?? disk.loadList(dest)?.entries.map(\.summary) else { return }
        list.removeAll { m in moved.contains { $0.uid == m.uid } }
        list = (list + moved).sorted { $0.uid > $1.uid }
        listCache[dest] = list
        if selectedFolder == dest {
            messages = list
            total += moved.count
        }
        updateBadge()
    }

    /// Runs `op` on iCloud for each mailbox the messages are in, with their real UIDs.
    private func run(_ keys: [Int], _ op: @escaping (MailService, String, [Int]) async throws -> Void) {
        let groups = locate(keys)
        guard let service, !groups.isEmpty else { return }
        Task {
            do {
                for g in groups { try await op(service, g.folder, g.uids) }
                refreshFolderCounts()
            } catch {
                report(error)
                loadList()
            }
        }
    }

    func setRead(_ read: Bool, _ uids: [Int]) {
        for uid in uids {
            if summary(uid)?.seen != read {
                setLocal(uid) { $0.seen = read }
                if let f = locate([uid]).first?.folder { adjustUnread(f, by: read ? -1 : 1) }
            }
        }
        run(uids) { try await $0.setFlag("\\Seen", read, uids: $2, in: $1) }
    }

    func toggleRead(_ uids: [Int]) {
        let anyUnread = uids.contains { summary($0)?.seen == false }
        setRead(anyUnread, uids)
    }

    func toggleFlag(_ uids: [Int]) {
        let flag = uids.contains { summary($0)?.flagged == false }
        for uid in uids { setLocal(uid) { $0.flagged = flag } }
        run(uids) { try await $0.setFlag("\\Flagged", flag, uids: $2, in: $1) }
    }

    func move(_ uids: [Int], to dest: String) {
        guard dest != selectedFolder else { return }
        removeLocally(uids)
        run(uids) { service, folder, real in
            guard folder != dest else { return }
            let moved = try await service.move(real, from: folder, to: dest)
            self.arrived(moved, in: dest)
        }
    }

    func archive(_ uids: [Int]) {
        removeLocally(uids)
        run(uids) { service, folder, real in
            let r = try await service.archive(real, from: folder)
            self.arrived(r.moved, in: r.dest)
        }
    }

    func delete(_ uids: [Int]) {
        removeLocally(uids)
        run(uids) { service, folder, real in
            if let r = try await service.delete(real, in: folder) { self.arrived(r.moved, in: r.dest) }
        }
    }

    /// Moves to Junk and (if that setting is on) blocks the sender, so their mail goes
    /// straight to Junk from now on.
    func markJunk(_ uids: [Int]) {
        guard let junk = folders.first(where: { $0.role == .junk })?.name else { return }
        if settings.blockOnJunk {
            let senders = uids.compactMap { summary($0)?.fromAddress.lowercased() }.filter { !$0.isEmpty }
            addSenders(senders, to: .blocked)
        }
        removeLocally(uids)
        run(uids) { service, folder, real in
            try await service.setFlag("\\Seen", true, uids: real, in: folder)
            if folder != junk {
                let moved = try await service.move(real, from: folder, to: junk)
                self.arrived(moved, in: junk)
            }
        }
    }

    /// Back to the Inbox, and always allow the sender so it isn't caught again.
    func notJunk(_ uids: [Int]) {
        let senders = uids.compactMap { summary($0)?.fromAddress.lowercased() }.filter { !$0.isEmpty }
        addSenders(senders, to: .allowed)
        if currentRole == .junk, let inbox = folders.first(where: { $0.role == .inbox })?.name {
            for uid in uids { setLocal(uid) { $0.junk = nil } }
            move(uids, to: inbox)
        } else {
            for uid in uids { setLocal(uid) { $0.junk = nil } }
            if let d = detail, uids.contains(d.key) { reloadDetail() }
        }
    }

    func eraseFolder(_ name: String) {
        guard let service else { return }
        if name == selectedFolder { messages = []; total = 0; selection = []; listCache[name] = [] }
        Task {
            erasing = true
            defer { erasing = false }
            do {
                _ = try await service.eraseAll(in: name)
                refreshFolderCounts()
            } catch { report(error) }
        }
    }

    func createFolder(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard let service, !name.isEmpty else { return }
        Task {
            do { try await service.createFolder(name); refresh(quiet: true) } catch { report(error) }
        }
    }

    func deleteFolder(_ name: String) {
        guard let service else { return }
        Task {
            do {
                try await service.deleteFolder(name)
                if selectedFolder == name { selectedFolder = "INBOX" }
                refresh(quiet: true)
            } catch { report(error) }
        }
    }

    /// Drag and drop: "uid,uid,..." dropped on a mailbox.
    func dropped(_ items: [String], on folder: String) -> Bool {
        let uids = items.flatMap { $0.split(separator: ",").compactMap { Int($0) } }
        guard !uids.isEmpty, folder != selectedFolder, folder != Self.allMailboxes else { return false }
        if folders.first(where: { $0.name == folder })?.role == .junk { markJunk(uids) } else { move(uids, to: folder) }
        return true
    }

    func dragPayload(for uid: Int) -> String {
        let uids = selection.contains(uid) ? Array(selection) : [uid]
        return uids.map(String.init).joined(separator: ",")
    }

    private func reloadDetail() {
        let sel = selection
        detail = nil
        selection = []
        selection = sel
    }

    // MARK: - Senders (junk rules)

    enum ListKind { case blocked, allowed }

    /// Spam Mayl's filter moved to Spam blocks its sender too (with the same setting as
    /// moving it yourself). Never you, your contacts or senders you've allowed.
    private func blockSpamSenders(_ senders: [String]) {
        guard settings.blockOnJunk else { return }
        let me = Set([settings.email, settings.sendAs].map { $0.lowercased() })
        let new = Set(senders).filter {
            $0.contains("@") && !me.contains($0) && !contacts.contains($0) && !isAllowed($0) && !isBlocked($0)
        }
        if !new.isEmpty { addSenders(new.sorted(), to: .blocked) }
    }

    func addSenders(_ entries: [String], to kind: ListKind) {
        let clean = entries.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return }
        switch kind {
        case .blocked:
            blocked += clean.filter { !blocked.contains($0) }
            allowed.removeAll { clean.contains($0) }
        case .allowed:
            allowed += clean.filter { !allowed.contains($0) }
            blocked.removeAll { clean.contains($0) }
        }
        saveLists()
    }

    func removeSender(_ entry: String, from kind: ListKind) {
        switch kind {
        case .blocked: blocked.removeAll { $0 == entry }
        case .allowed: allowed.removeAll { $0 == entry }
        }
        saveLists()
    }

    /// Asked for every row in the list, so the patterns are built once per change of the
    /// blocked list, not each time.
    func isBlocked(_ address: String) -> Bool {
        var list = blocked
        #if os(macOS)
        if settings.useAppleBlocklist { list += appleBlocked }
        #endif
        if blockedPatterns?.list != list { blockedPatterns = (list, PatternSet(list)) }
        return blockedPatterns!.set.match(address) != nil
    }
    @ObservationIgnored private var blockedPatterns: (list: [String], set: PatternSet)?
    #if os(macOS)
    /// Apple Mail's blocked senders, read once a minute at most.
    @ObservationIgnored private var appleBlockedRead: (at: Date, list: [String])?
    private var appleBlocked: [String] {
        if let r = appleBlockedRead, Date().timeIntervalSince(r.at) < 60 { return r.list }
        let list = appleBlockedAddresses()
        appleBlockedRead = (Date(), list)
        return list
    }
    #endif

    func isAllowed(_ address: String) -> Bool {
        PatternSet(allowed).match(address) != nil
    }

    func blockSender(of uids: [Int], wholeDomain: Bool) {
        let entries = uids.compactMap { summary($0)?.fromAddress.lowercased() }.filter { $0.contains("@") }
            .map { wholeDomain ? "@" + ($0.split(separator: "@").last.map(String.init) ?? "") : $0 }
        addSenders(entries, to: .blocked)
    }

    /// Takes the address (and its whole domain, if that's what was blocked) off the blocked list.
    func unblock(_ address: String) {
        let a = address.lowercased()
        let domain = "@" + (a.split(separator: "@").last.map(String.init) ?? "")
        blocked.removeAll { $0 == a || $0 == domain }
        saveLists()
    }

    func unblockSender(of uids: [Int]) {
        for a in uids.compactMap({ summary($0)?.fromAddress.lowercased() }) {
            let domain = "@" + (a.split(separator: "@").last.map(String.init) ?? "")
            blocked.removeAll { $0 == a || $0 == domain }
        }
        saveLists()
    }

    func allowSender(of uids: [Int]) {
        let entries = uids.compactMap { summary($0)?.fromAddress.lowercased() }.filter { $0.contains("@") }
        addSenders(entries, to: .allowed)
        for uid in uids { setLocal(uid) { $0.junk = nil } }
    }

    private func saveLists() {
        SenderList.write(Paths.blocked, blocked)
        SenderList.write(Paths.allowed, allowed)
        rulesChanged()
    }

    private func junkSettingsChanged(_ old: AppSettings) -> Bool {
        old.threshold != settings.threshold || old.unusedRecipients != settings.unusedRecipients
            || old.useAppleBlocklist != settings.useAppleBlocklist || old.useContacts != settings.useContacts
            || old.email != settings.email
    }

    /// The junk rules changed: work out the verdicts again (the list re-checks each message).
    func rulesChanged() {
        if settings.useContacts && contacts.isEmpty && started { loadContacts(); return }
        if connected { loadList(quiet: true) }
    }

    // MARK: - Writing

    func compose(_ draft: ComposeDraft = ComposeDraft()) {
        #if os(macOS)
        if let open = openComposeWindow { open(draft); return }
        #endif
        composeSheet = draft
    }

    func compose(to address: String) {
        var d = ComposeDraft()
        d.to = address
        compose(d)
    }

    /// Text as HTML that keeps its lines.
    static func textAsHTML(_ text: String) -> String {
        "<div style=\"white-space: pre-wrap\">" + TextTools.htmlEscape(text) + "</div>"
    }

    private static let replyDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    func reply(all: Bool) {
        guard let d = detail else { return }
        var draft = ComposeDraft()
        draft.kind = all ? .replyAll : .reply
        let me = myAddresses
        let replyTo = MailAddress.parse(d.replyTo.isEmpty ? d.from : d.replyTo)
        var to = replyTo.filter { !me.contains($0.addr.lowercased()) }
        var cc: [(name: String, addr: String)] = []
        if all {
            let seen = Set(to.map { $0.addr.lowercased() })
            to += MailAddress.parse(d.to).filter { !me.contains($0.addr.lowercased()) && !seen.contains($0.addr.lowercased()) }
            let inTo = Set(to.map { $0.addr.lowercased() })
            cc = MailAddress.parse(d.cc).filter { !me.contains($0.addr.lowercased()) && !inTo.contains($0.addr.lowercased()) }
        }
        if to.isEmpty { to = replyTo }   // replying to your own message
        // Reply from the address it was sent to, when that's one of yours
        let mine = settings.fromAddresses
        draft.from = (MailAddress.parse(d.to) + MailAddress.parse(d.cc)).map { $0.addr.lowercased() }.first { mine.contains($0) }
        draft.to = to.map { OutgoingMessage.address($0.name, $0.addr) }.joined(separator: ", ")
        draft.cc = cc.map { OutgoingMessage.address($0.name, $0.addr) }.joined(separator: ", ")
        draft.subject = Self.prefixed("Re:", d.subject)
        draft.inReplyTo = d.messageID
        draft.references = [d.references, d.messageID].filter { !$0.isEmpty }.joined(separator: " ")
        draft.originalFolder = d.folder
        draft.originalUID = d.uid
        // The original stays as it looked, below a blue bar, as in Mail
        draft.quote = QuotedOriginal(
            intro: "On \(Self.replyDate.string(from: d.date)), \(d.sender) wrote:",
            html: d.body.html ?? Self.textAsHTML(d.body.plain), plain: d.body.plain)
        draft.body = "\n\n"
        compose(draft)
    }

    func forward() {
        guard let d = detail else { return }
        var draft = ComposeDraft()
        draft.kind = .forward
        draft.subject = Self.prefixed("Fwd:", d.subject)
        draft.originalFolder = d.folder
        draft.originalUID = d.uid
        var header = "Begin forwarded message:\n\nFrom: \(d.from)\nSubject: \(d.subject)\nDate: \(Self.replyDate.string(from: d.date))\nTo: \(d.to)"
        if !d.cc.isEmpty { header += "\nCc: \(d.cc)" }
        draft.quote = QuotedOriginal(intro: header, html: d.body.html ?? Self.textAsHTML(d.body.plain), plain: d.body.plain)
        draft.body = "\n\n"
        draft.attachments = d.body.attachments.compactMap { Self.saveTemp($0) }
        compose(draft)
    }

    func editDraft() {
        guard let d = detail else { return }
        var draft = ComposeDraft()
        draft.kind = .draft
        draft.to = d.to
        draft.cc = d.cc
        draft.subject = d.subject
        draft.body = d.body.plain
        draft.originalFolder = d.folder
        draft.originalUID = d.uid
        draft.attachments = d.body.attachments.compactMap { Self.saveTemp($0) }
        compose(draft)
    }

    private static func prefixed(_ prefix: String, _ subject: String) -> String {
        subject.lowercased().hasPrefix(prefix.lowercased()) ? subject : "\(prefix) \(subject)"
    }

    static func saveTemp(_ a: Attachment) -> DraftAttachment? {
        let url = Paths.tempFile(named: a.name)
        guard (try? a.data.write(to: url)) != nil else { return nil }
        return DraftAttachment(path: url.path, name: a.name, size: a.size)
    }

    private func outgoing(_ draft: ComposeDraft) throws -> OutgoingMessage {
        var body = draft.body
        if let q = draft.quote {
            // What you wrote, then the original: as text, and as HTML that keeps its look
            body = draft.body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + q.quotedPlain + "\n"
        }
        var out = OutgoingMessage(fromName: settings.fullName, fromAddress: draft.from ?? settings.fromAddress,
                                  to: draft.to, cc: draft.cc, bcc: draft.bcc,
                                  subject: draft.subject, body: body)
        if let q = draft.quote {
            let mine = TextTools.htmlEscape(draft.body.trimmingCharacters(in: .whitespacesAndNewlines))
                .replacingOccurrences(of: "\n", with: "<br>")
            out.html = """
                <html><head><meta charset="utf-8"></head>\
                <body style="font-family: -apple-system, Helvetica, sans-serif; font-size: 13px; overflow-wrap: anywhere;">\
                <div>\(mine)</div><br>\(q.quotedHTML)</body></html>
                """
        }
        out.inReplyTo = draft.inReplyTo
        out.references = draft.references
        out.attachments = try draft.attachments.map { a in
            (a.name, try Data(contentsOf: URL(fileURLWithPath: a.path)))
        }
        return out
    }

    /// Sends the draft. Throws if iCloud didn't take it, so the compose window stays open.
    /// Checks the message and starts sending it, then returns at once so its window can
    /// close (as in Mail). Throws only if the message can't be sent as it is (no recipients,
    /// a bad address). If iCloud then refuses it, the message opens again with the reason.
    func send(_ draft: ComposeDraft) throws {
        guard let service else { throw MailError.other("Mayl isn't signed in to iCloud.") }
        let out = try outgoing(draft)
        guard !out.recipients.isEmpty else { throw MailError.other("Add at least one recipient.") }
        let bad = (MailAddress.parse(draft.to) + MailAddress.parse(draft.cc) + MailAddress.parse(draft.bcc))
            .filter { !$0.addr.contains("@") }
        if let b = bad.first { throw MailError.other("“\(b.addr)” isn't an email address.") }
        sending += 1
        sendLog.info("Send: started")
        Task {
            defer { sending -= 1 }
            do {
                try await deliver(out, draft: draft, service: service)
                sendLog.info("Send: done")
            } catch {
                sendLog.error("Send failed: \(error.localizedDescription, privacy: .public)")
                // Nothing is lost: the message comes back to be sent again
                let subject = draft.subject.isEmpty ? "your message" : "“\(draft.subject)”"
                errorMessage = "Couldn't send \(subject): \(error.localizedDescription)"
                compose(draft)
            }
        }
    }

    private func deliver(_ out: OutgoingMessage, draft: ComposeDraft, service: MailService) async throws {
        try await service.send(out)
        for a in out.recipients { recipientCounts[a.lowercased(), default: 0] += 1 }
        if let folder = draft.originalFolder, let uid = draft.originalUID, folder == selectedFolder {
            switch draft.kind {
            case .reply, .replyAll: setLocal(uid) { $0.answered = true }
            case .forward: setLocal(uid) { $0.forwarded = true }
            case .draft: removeLocally([uid])
            case .new: break
            }
        }
        Task {
            await service.afterSending(out, draft: draft)
            if currentRole == .sent { loadList(quiet: true) }
        }
    }

    /// Saves to Drafts. Returns the draft updated to point at the saved copy.
    func saveDraft(_ draft: ComposeDraft) async throws -> ComposeDraft {
        guard let service else { throw MailError.other("Mayl isn't signed in to iCloud.") }
        let out = try outgoing(draft)
        var old: (folder: String, uid: Int)?
        if draft.kind == .draft, let f = draft.originalFolder, let u = draft.originalUID { old = (f, u) }
        let folder = try await service.saveDraft(out, replacing: old)
        var d = draft
        if let uid = await service.findDraft(messageID: out.messageID, in: folder) {
            // From now on this window edits the saved draft (replies already have their flags set on send)
            d.kind = .draft
            d.originalFolder = folder
            d.originalUID = uid
        }
        if currentRole == .drafts { loadList(quiet: true) }
        refreshFolderCounts()
        return d
    }

    // MARK: - Attachments

    /// Writes an attachment to a temporary file, to open or share it.
    func file(for a: Attachment) -> URL? {
        let url = Paths.tempFile(named: a.name)
        return (try? a.data.write(to: url)) != nil ? url : nil
    }
}
