# GMessage for macOS

A **100% native macOS SwiftUI + AppKit messaging app for Google Messages** (SMS, MMS, and RCS) powered by an embedded Go sync engine built on [`mautrix/gmessages` (`pkg/libgm`)](https://github.com/mautrix/gmessages) and a local SQLite FTS5 store.

---

## Install

### Option 1: Homebrew (Recommended)
```bash
brew install --cask mmeyers830/tap/gmessage
```

*(Homebrew automatically clears the macOS quarantine attribute for you so GMessage launches cleanly.)*

### Option 2: Direct Download
1. Download **`GMessage-x.y.z-universal.dmg`** (Apple Silicon & Intel) from [GitHub Releases](https://github.com/mmeyers830/gmessage/releases/latest).
2. Drag **GMessage.app** into **Applications**.
3. Because this free open-source build is ad-hoc signed rather than notarized with a paid Apple Developer ID, run once if macOS Gatekeeper warns on first launch:
   ```bash
   xattr -dr com.apple.quarantine /Applications/GMessage.app
   ```

### Automatic Updates
GMessage checks GitHub Releases automatically in the background (and on demand via **GMessage → Check for Updates…** or **Settings → General**), verifies the release's **SHA-256** checksum, installs the update in place, and relaunches while keeping your paired Google session and local history intact. Homebrew users can also run `brew upgrade --cask gmessage`.

---

## Features

### Messaging & Always-Synced Reliability
- **Google Account (Gaia) Emoji Pairing** — built-in Google Sign-In sheet (`WKWebView` cookie capture), plus an advanced **Paste Cookies / Copy as cURL** fallback and legacy **QR Code** tab.
- **Full SMS / MMS / RCS Support** — 1:1 and group chats, RCS encryption indicators, dual-SIM awareness, delivery & read receipts (`Sending`, `Queued`, `Sent`, `Delivered`, `Read`, `Not Delivered` with 1-click Retry).
- **Rich Interactions** — Google Messages-style overlapping emoji reactions (`❤️ 👍 👎 😂 😮 😢 🔥 🎉`), quoted replies, link previews, built-in **GIF picker**, staged photo/GIF attachments, Quick Look media viewer, message deletion, group renaming, mute/pin/archive, and leave RCS group.
- **Always Synced + Phone Alert Protection** — persistent Tachyon long-poll with exponential-backoff reconnection, instant wake-from-sleep & network-change reconnect, configurable **Pause When Away / Locked** and **Only While GMessage Is Focused** modes (plus 1-click manual Pause/Resume) so your Android phone still alerts when you step away from your Mac, idle auto-read protection, browser-takeover recovery (**Use Here**), and a persistent offline outbox queue.

### Native macOS Integrations
- **Native Split View & Inspector** — macOS vibrancy sidebar, All / Unread / Archived filters, pinned threads, hover quick actions, Apple or Google bubble color themes, and slide-over Conversation Info inspector with Shared Media grid.
- **macOS Notifications & 2FA Auto-Fill** — inline Quick Reply, Mark as Read, one-click Copy OTP, **automatic clipboard copy for incoming 2FA codes**, and a **non-activating floating Auto-Fill pill** that pastes verification codes directly into whatever text box is focused (works in Chrome, Arc, Safari, and every macOS app), plus reliable Dock + Menu Bar unread badges.
- **macOS Contacts (`CNContactStore`)** — enriches phone numbers with real macOS Contacts names, photos, and New Message autocomplete.
- **Menu Bar Extra & Launch at Login** — keep syncing in the background when the main window is closed, plus native `SMAppService` Launch at Login.
- **Drag & Drop + `⌘V` Clipboard Paste + CoreSpotlight** — drop photos or paste screenshots directly into the composer, and search threads from Spotlight.

### Keyboard Shortcuts
| Shortcut | Action |
|---|---|
| `⌘N` | New message |
| `⌘P` | Quick conversation switcher (keyboard navigable) |
| `⌥⌘U` | Jump to next unread conversation |
| `⌘F` | Search conversations & messages (FTS5) |
| `⌘1` – `⌘9` | Jump to top conversations |
| `⌥↑` / `⌥↓` | Previous / next conversation |
| `⌘I` | Toggle conversation info inspector |
| `⌘⇧P` / `⌘⇧M` / `⌘⇧U` / `⌘⇧A` | Pin / Mute / Mark Unread / Archive |
| `⌘R` / `⌘⇧R` | Sync now / Reconnect to phone |
| `⌥⌘P` | Pause / Resume sync (Phone Alerts) |
| `Return` / `⇧Return` | Send message / Insert newline |
| `⌘,` | Settings |

---

## Architecture & Storage

- **Protocol Engine (`core/` — Go `gmessage-core`):** Embedded at `GMessage.app/Contents/Helpers/gmessage-core`, built on `go.mau.fi/mautrix-gmessages/pkg/libgm`, listening only on `127.0.0.1` with a per-launch random 256-bit Bearer token.
- **Local Data:** Conversations, full-text search index, media cache, and your paired session live solely on your Mac in `~/Library/Application Support/GMessage/`.

---

## Build From Source

### Prerequisites
- macOS 14+ (Apple Silicon or Intel)
- Go 1.26+ (`brew install go`)
- Swift 6+ / Xcode Command Line Tools

```bash
# Run all Go & Swift unit tests
make test

# Build local release GMessage.app bundle
make build

# Build Universal (arm64 + x86_64) ZIP, DMG, and SHA256SUMS.txt
make release

# Install into /Applications/GMessage.app
make install
```

### Publishing a New Release
1. Bump [VERSION](VERSION) (e.g. `1.0.1`), commit, and push a matching tag:
   ```bash
   git tag v1.0.1 && git push origin v1.0.1
   ```
2. GitHub Actions automatically tests, builds the Universal ZIP & DMG, computes `SHA256SUMS.txt`, and publishes the GitHub Release (so all installed copies auto-update).

---

## License

Licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** — see [LICENSE](LICENSE).
