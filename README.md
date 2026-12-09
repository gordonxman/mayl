# Mayl – iCloud Mail, with Spamalot's junk filter built in

**Mayl.app** is a mail app for iCloud Mail in the style of Apple Mail. It reads and files your mail, replies, forwards and writes new messages, and moves spam out of the way as it goes, using the same rules as Spamalot. There are no threaded conversations: every message is its own row.

It's written entirely in Swift (its own IMAP and SMTP client, no Python), so the same code builds for iPhone and iPad.

## First time

1. Run `./build.sh` (or open `Mayl.xcodeproj` and press ⌘R), then open `build/Mayl.app`.
2. Enter your iCloud address and an **app-specific password**. To create one, go to account.apple.com → Sign-In and Security → App-Specific Passwords. The password is stored in your Keychain.
3. On first launch on a Mac with Spamalot set up, Mayl starts from Spamalot's settings and its blocked and allowed lists. After that they're separate.

## Mail

- **Mailboxes:** one iCloud section: Inbox, Drafts, Sent, Spam, Bin and Archive, then your own mailboxes. Mailboxes inside other mailboxes are shown beneath them. Click an arrow (or the iCloud heading) to close or open it, and Mayl remembers which are closed. Drag a mailbox up or down to reorder it among its neighbours; Mayl remembers the order. **New Mailbox…** is in the Mailbox menu (and the sidebar's right-click menu).
- **Works from its cache:** Mayl keeps the mailbox list, each mailbox's messages and spam verdicts on disk, so it opens showing your mail at once and then checks iCloud. A message that isn't downloaded yet opens at once from its summary (headers and text), and the whole message with attachments follows. Every Inbox message is downloaded whole in the background (newest first, except messages over 25 MB), so Inbox mail opens instantly, even offline. The cache is in `~/Library/Application Support/Mayl/Cache/` and is deleted when you sign out. Unread counts are shown, and the Dock badge shows unread Inbox mail.
- **Filing:** drag messages onto a mailbox, or use **Move To** (toolbar, right-click), **Archive** (⌃⌘A) or **Delete** (⌘⌫). Delete moves mail to Bin; deleting in Bin removes it for good. Use **+** at the bottom of the sidebar to create a mailbox, and right-click a mailbox to delete it.
- **Reading:** HTML mail is shown with scripts off, and links open in your browser. Messages you open are kept too. Click an attachment to Quick Look it, or right-click it to save or share it.
- **Writing:** **New Message** (⌘N), **Reply** (⌘R), **Reply All** (⇧⌘R) and **Forward** (⇧⌘F) each open their own window. Forwarding includes the original's attachments. **Send** with ⇧⌘D, **Save Draft** with ⌘S. Drafts can be reopened from the Drafts mailbox with **Continue Editing**. In a message, click a person's name (From, To or Cc) for their addresses from Contacts, **Copy Address**, **Add to VIPs** (VIPs get a star and their mail is never spam), **Block Sender**, **New Email**, **Remove from Previous Recipients List** (no longer suggested when addressing mail), **Show Contact Card** and **Search for** their mail. As you type in To, Cc or Bcc, people from Contacts and mail you've had are suggested (click one, or use the arrow keys and Return). **From** is a menu of the addresses iCloud lets you send from (your name at each iCloud domain your account has, plus the Send From address in Settings); a reply is sent from the address it came to.
- **Other actions:** mark read or unread (⇧⌘U), flag (⇧⌘L), search (the search field: the loaded list is filtered at once, then iCloud searches the whole mailbox, including message text; pick a suggestion under the field to search for a person, **Subject contains** or **Sender contains**; choose **Search ▸ All Mailboxes** in the sidebar to search every mailbox except Spam and Bin, with each result's mailbox shown), and get new mail (⇧⌘N).
- **New mail arrives straight away** while Mayl is open: it waits on the Inbox with IMAP IDLE, and iCloud tells it the moment something changes (it also checks every 2 minutes as a backup). Apple Mail's own push uses a private Apple service other apps can't use, so Mayl can't alert you when it's closed.

## Spam

Mayl calls junk mail **Spam**. It's kept in iCloud's Junk mailbox, so Apple Mail on your iPhone and iPad shows the same mail as junk.

Each message is checked in the same order as in Spamalot: always allowed, blocked (your list, plus Apple Mail's blocked senders on a Mac), sent to an address you don't use, in your Contacts, then the filter score.

- **Everything in Spam is read.** Anything unread in Spam, including mail iCloud's own filter puts there, is marked read each time Mayl checks for mail.
- **All spam is marked as read and moved to Spam**: from the Inbox and from your other mailboxes (not Sent, Drafts or Bin). It's checked whenever a mailbox's list loads: the newest 100 messages, plus more if you click **Load More Messages**.
- Open a spam message to see a banner saying why it was caught. Remote images aren't loaded unless you click **Load Images**, so the sender can't see that you opened it.
- **Move to Spam** (⇧⌘J, or drag a message onto Spam) marks the message read, moves it, and blocks the sender. You can turn off the blocking in Settings. **Not Spam** moves the message back to the Inbox and always allows the sender.
- Right-click a message to **Block** its sender or their whole domain, **Unblock** it, or **Always Allow** it.
- **Erase Spam Mail** (⌥⌘J, in the Mailbox menu) deletes everything in Spam permanently, straight away. **Delete All…** at the top of the Spam mailbox does the same, but asks first.
- **Settings › Spam:** the Relaxed ↔ Strict slider, the addresses you don't use, and the Contacts and Apple Mail options. **Settings › Senders:** the blocked and allowed lists.

The filter is a copy of Spamalot's Swift filter (`Mayl/Junk/SpamFilter.swift`), and its word lists (`Mayl/Junk/words.json`) were exported from `spamalot.py`. To pick up changes from Spamalot, copy the file again and re-export the words. See CLAUDE.md for how.

## Files

- `Mayl.xcodeproj`: the Xcode project, with one multiplatform target (Mac, iPhone, iPad). It uses a folder-synced group, so any file you add under `Mayl/` is in the target automatically.
- `Mayl/Mail/`: the IMAP client, SMTP client, MIME reading and writing, and `MailService` (everything done with the account).
- `Mayl/Junk/`: the junk filter, its word lists and the rules it uses.
- `Mayl/Model/`: settings, the Keychain, sender lists, and `MailStore` (the app's state and actions).
- `Mayl/Views/`: sidebar, message list, message view, compose and Settings.
- `tools/makeicon.swift`: draws the app icon into the asset catalog.
- `tools/bumpversion.sh`: bumps the version (see CLAUDE.md).
- Settings and sender lists are stored in `~/Library/Application Support/Mayl/`.
