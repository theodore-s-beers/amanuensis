# Amanuensis

Amanuensis is a plain-text editor for iOS with lossless branching revision history and an integrated AI writing assistant. It is designed as a text editor first: the assistant understands intent, locates material, and proposes changes, while the editor handles exactness, reversibility, and durable recovery.

Built with Swift 6, SwiftUI, UIKit, and SQLite with zero third-party dependencies (iOS 18+). Website and support: [amanuensis.page](https://amanuensis.page/).

## Features

- **Split-view workspace** — Vertical split between the document editor and assistant conversation that expands the focused pane, with horizontal swiping to full-screen either pane. Native `UITextView` editing and dictation with live word and character counts.
- **Lossless branching history** — Every committed edit (typed, pasted, dictated, restored, or accepted from the assistant) is recorded in a persistent revision tree. Editing after undo creates a new branch without discarding earlier revisions, and the History view lets you inspect revisions, view diffs, and restore any state as a reversible edit.
- **Local multi-document library** — Documents, revision histories, and per-document conversations are stored locally in SQLite. Trashed documents can be restored or permanently purged, and any left in Trash for at least 30 days are purged automatically when the app or library is opened.
- **Staged assistant proposals** — The assistant never modifies a document directly. Proposed edits, historical restorations, and renames are staged for preview and explicit approval; text proposals are anchored to a specific revision and cannot be applied if the document changes underneath them.
- **Assistant tools** — Read-only access to the current document (including selection/caret context), literal search, deterministic document analysis (counts, Unicode/NFC, whitespace, and typography), full revision history and diffs, and active (non-trashed) documents in the library.

## Assistant setup and privacy

Open **Assistant settings** to choose a provider (**OpenAI**, **Google Gemini**, **OpenRouter**, or **OpenCode**), pick or enter a Chat Completions model that supports tool calling, save your API key (stored in the iOS Keychain, device-only), and explicitly allow document sharing for that provider.

Amanuensis sends document and conversation content to your configured provider only after you allow sharing for that provider and send a message. Requests can include the current document, selection, recent conversation, requested revision history, and other active documents. The assistant's library tools exclude Trash, though text previously quoted in another document's conversation remains in that conversation until cleared. See [amanuensis.page/privacy](https://amanuensis.page/privacy/) (mirrored in [PRIVACY.md](PRIVACY.md)) for the full privacy policy.

## Project layout

- `Amanuensis/Core/` — `AmanuensisCore` SwiftPM library: document buffer and branching revision model, SQLite persistence, undo grouping, history search, deterministic document analysis, proposal previews, Markdown block parsing, agent tools, and the Chat Completions client.
- `Amanuensis/App/` — iOS SwiftUI/UIKit interface (`Workspace`, `DocumentTextView`, `DocumentsView`, `HistoryView`, `ProposalPreviewSheet`, `SettingsView`, `Theme`).
- `Tests/` — `AmanuensisCore` unit tests (Swift Testing).
- `AmanuensisTests/` — iOS UIKit integration tests.
- `Artwork/` — SVG source for the app icon.

## Building and development

Open `Amanuensis.xcodeproj` in Xcode and run on an iOS 18+ device or simulator.

Common checks use Apple's built-in `swift format`, SwiftPM, and `xcodebuild`:

- `make format` — format all Swift sources in place
- `make lint` — run strict formatting and lint checks
- `make test-core` — run `AmanuensisCore` unit tests
- `make test-ios` — run iOS UIKit integration tests on an available iPhone simulator (override with `IOS_DESTINATION=...`)
- `make check-fast` — run `lint` and `test-core`
- `make check` — run `lint`, `test-core`, and `test-ios`
- `make icon` — re-export the app icon PNG from `Artwork/AppIcon.svg` (requires `rsvg-convert`)

## License

MIT. See [LICENSE](LICENSE).
