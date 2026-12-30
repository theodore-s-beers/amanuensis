# Privacy Policy

_Last updated: December 29, 2026_

Amanuensis is a local-first plain-text editor for iOS with an optional, bring-your-own-key AI writing assistant.

## Data collected by the developer

The developer of Amanuensis does not operate servers for the app and does not collect, receive, track, or sell your documents, revision history, conversations, or API keys. Amanuensis includes no third-party analytics, advertising, or tracking SDKs.

When you install Amanuensis through TestFlight or the App Store, Apple may provide crash reports, diagnostics, and usage information to the developer under [Apple's TestFlight privacy terms](https://www.apple.com/legal/privacy/data/en/test-flight/) or your iOS analytics sharing settings. For TestFlight builds, Apple automatically shares certain testing information, which may include tester identities depending on how testers were invited.

## Data stored on your device

- **Documents, revision history, and conversations** are stored locally in a SQLite database inside the app's Application Support directory. If you have iOS backups enabled (such as iCloud Backup or computer backups), this directory may be included in those backups according to your Apple device settings.
- **Assistant preferences** (your selected provider, saved model IDs, and document-sharing permission) are stored locally in `UserDefaults`.
- **API keys** are stored in the iOS Keychain with device-only accessibility (`WhenUnlockedThisDeviceOnly`), so they are not synced via iCloud Keychain or transferred to other devices in backups.
- **Clipboard** — Amanuensis writes to the system clipboard only when you explicitly use a Copy action (such as copying a document, passage, revision, or message). It does not read the clipboard in the background.

## Optional AI assistant and third-party providers

You can use Amanuensis completely offline without configuring an AI provider.

- **Browsing models:** When you open **Browse models** in **Assistant settings**, Amanuensis sends a `GET` request to the selected provider's models endpoint (including your API key if entered). No document or conversation content is sent.
- **Sending messages:** Amanuensis sends document and conversation content to an AI provider only after you choose that provider, explicitly turn on **Allow document sharing** for that provider in **Assistant settings**, and send a message.
- **What may be sent:** Requests to your chosen provider can include your message, recent conversation history in the active document, the current document's title, full text, selection or caret context, and document metadata (such as document and revision identifiers, timestamps, and text statistics). Depending on your request, the assistant's tools may also read and send earlier revisions of the current document and titles, excerpts, metadata, or contents of other active (non-trashed) documents in your library. Requests can include any personal, confidential, or sensitive information contained in that text.
- **Trash:** The assistant's library tools exclude documents in Trash. However, text from a document that was previously quoted in another document's conversation remains in that conversation until cleared.
- **Supported providers:** Because Amanuensis is a bring-your-own-key client, requests go directly from your device to the provider you choose using your own account and API key. Amanuensis does not control those providers' servers or retention practices, and cannot guarantee that they apply the same local-only protections as Amanuensis itself. Review your chosen provider's terms and account privacy settings (such as paid tiers or zero-data-retention options, where available) before enabling document sharing:
  - **OpenAI:** [How your data is used](https://platform.openai.com/docs/guides/your-data)
  - **Google Gemini:** [Gemini API Additional Terms of Service](https://ai.google.dev/gemini-api/terms) (note that on unpaid API tiers, Google may use submitted content to improve its products; avoid sending personal, confidential, or sensitive information on unpaid tiers)
  - **OpenRouter:** [Data collection and privacy](https://openrouter.ai/docs/guides/privacy/data-collection) (may forward requests to upstream model providers)
  - **OpenCode:** [Console models privacy](https://opencode.ai/docs/console/models/#privacy) (may forward requests to upstream model providers)
- **Withdrawing permission:** Turn off **Allow document sharing** in **Assistant settings** and tap **Save** at any time to stop future sharing and cancel any in-flight request. Withdrawing permission stops future requests only; it cannot recall or delete data already transmitted to a provider, which remains subject to that provider's retention and deletion policies.

## Deleting your data

- You can clear a document's conversation, move documents to Trash, permanently delete individual trashed documents, or empty Trash inside the app.
- Documents left in Trash for at least 30 days are purged automatically when the app or library is opened.
- Permanent deletion removes the deleted records from SQLite and compacts the database to purge deleted content from local storage.
- Deleting Amanuensis from your device removes its local database and preferences. You can also clear saved API keys in **Assistant settings** before deleting the app.
- Deleting data inside Amanuensis or removing the app does not delete copies of text previously sent to a third-party AI provider; manage or request deletion of previously transmitted data directly through that provider.

## Changes and contact

The canonical version of this privacy policy is published at [amanuensis.page/privacy](https://amanuensis.page/privacy/), where updates will be posted. For privacy questions or inquiries, email [support@amanuensis.page](mailto:support@amanuensis.page). For public bug reports, you can also open an issue on the [Amanuensis GitHub repository](https://github.com/theodore-s-beers/amanuensis/issues).
