# Amanuensis

Amanuensis is an iOS plain-text editor with an AI writing assistant. It keeps a local revision history so you can recover deleted passages and undo edits, including changes you accept from the assistant.

Open `Amanuensis.xcodeproj` in Xcode and run it on an iPhone or simulator with iOS 18 or later. To use the assistant, choose a provider and enter your model ID and API key in **Assistant settings**.

## Development

Common checks use Apple's built-in `swift format`, SwiftPM, and `xcodebuild`:

- `make format` — format all Swift sources in place
- `make lint` — run strict formatting and lint checks
- `make test-core` — run `AmanuensisCore` unit tests
- `make test-ios` — run iOS UIKit integration tests on an available iPhone simulator
- `make check-fast` — run `lint` and `test-core`
- `make check` — run `lint`, `test-core`, and `test-ios`
