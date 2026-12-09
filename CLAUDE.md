# Working on Mayl

Mail app for iCloud, styled after Apple Mail, with Spamalot's junk filter built in. Pure Swift and SwiftUI: it must keep building for iPhone and iPad as well as the Mac.

## Build

```
./build.sh          # Mac app -> build/Mayl.app
./build.sh ios      # also checks the iOS (simulator) build compiles
xcrun swift tools/makeicon.swift   # redraw the app icon
```

- **Keep the Xcode project current.** `Mayl.xcodeproj` is the only build definition: `build.sh` runs `xcodebuild` on it. The target uses a folder-synced group (`PBXFileSystemSynchronizedRootGroup`), so new files under `Mayl/` are included without editing the pbxproj. Build settings changes go in the project, never in `build.sh` overrides.
- **macOS 27 and iOS 27 only** (the deployment targets): use the newest APIs freely, no `#available` checks for older systems.
- **Contacts needs `Mayl.entitlements`** (`com.apple.security.personal-information.addressbook`): with the hardened runtime on, macOS silently denies Contacts without it.
- **Stay multiplatform.** No Python, no `Process`, nothing Mac-only outside `#if os(macOS)`. Run `./build.sh ios` after changes that touch platform APIs.

## Versioning (same as Lumen)

- **Bump the version before every push** (`./tools/bumpversion.sh`, committed with the work). The format is `yyyy.mm.build`. The build number never resets. The version lives only in the project file (`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`).
- Commit messages start with the version: `2026.12.2: what changed`.

## Junk filter

`Mayl/Junk/SpamFilter.swift` is a copy of `../Spamalot/Shared/SpamFilter.swift` with `SharedRules` renamed to `JunkRules`. The word lists in `Mayl/Junk/words.json` come from `spamalot.py`. To update both from Spamalot:

```
SPAMALOT_HOME=$(mktemp -d) python3 ../Spamalot/MailExtension/export_words.py ../Spamalot/spamalot.py > Mayl/Junk/words.json
sed -e 's/SharedRules/JunkRules/g' ../Spamalot/Shared/SpamFilter.swift > Mayl/Junk/SpamFilter.swift   # then restore the header comment
```

Spamalot's test emails (`../Spamalot/Tests/mail/*.eml`) are good checks: the newsletter, family, shop and mild-words emails must be kept, and the rest caught.

## iCloud facts

- IMAP is `imap.mail.me.com:993` (TLS). SMTP is `smtp.mail.me.com:587` (STARTTLS, `AUTH PLAIN`). Both need an app-specific password.
- `LineStream` uses `URLSessionStreamTask` because it can switch on TLS partway through (STARTTLS) and works on iOS. Network.framework can't.
- New mail: a fourth connection waits in IMAP IDLE on the Inbox. **A read that times out closes the connection** (POSIX ETIMEDOUT from URLSessionStreamTask), so IDLE is ended by a timer writing `DONE` while the read is still waiting, never by a read timeout. Don't use a read timeout to mean "nothing happened".
- After sending, `MailService.afterSending` looks in Sent for the Message-ID and adds a copy only if iCloud didn't file one itself.
