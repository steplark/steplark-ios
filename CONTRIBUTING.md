# Contributing to Steplark iOS

Thanks for taking the time to contribute! This guide covers how to report issues
and submit changes.

## Reporting bugs or requesting features

Open an [issue](https://github.com/steplark/steplark-ios/issues). For bugs, please include:

- What you expected vs. what happened
- Steps to reproduce
- iOS version, Xcode version, and the Steplark SDK version
- A code snippet or sample project if you can

## Development setup

- **Requirements:** Xcode 15+, targeting iOS 15+.
- This is an **iOS-only** package (it uses UIKit, WebKit, and StoreKit), so plain
  `swift build` on macOS will not compile. Build and test against an iOS target:
  - Open `Package.swift` in Xcode and build the `Steplark` scheme, or
  - From the command line:

    ```bash
    xcodebuild -scheme Steplark -destination 'generic/platform=iOS' build
    ```

  - Run the tests against a simulator:

    ```bash
    xcodebuild test -scheme Steplark -destination 'platform=iOS Simulator,name=iPhone 15'
    ```

## Submitting a change

1. **Fork** this repository (button at the top right of the repo page).
2. Create a branch:

   ```bash
   git checkout -b fix/short-description
   ```

3. Make your change and make sure it builds on iOS (see above).
4. Commit and push to your fork:

   ```bash
   git commit -m "Describe your change"
   git push origin fix/short-description
   ```

5. Open a **Pull Request** against `main`. Describe *what* changed and *why*.

A maintainer will review it and merge once it looks good. Nothing lands without review.

## Code style

- Match the surrounding code: naming, comment density, and idiom. Keep it clean,
  simple, and minimal.
- No new third-party dependencies. The SDK ships dependency-free on purpose.
- Keep the public API surface small; most types are internal by design.

## A note on the resources

- `Sources/Steplark/Resources/react.runtime.bundle.js` is a **generated, vendored**
  React build. Don't hand-edit it.
- `Sources/Steplark/Resources/router.js` is the hand-written runtime; changes here
  are welcome.
- If you touch code or assets adapted from third parties, keep `NOTICE.md` accurate.

## License

By contributing, you agree that your contributions are licensed under the
[MIT License](LICENSE).
