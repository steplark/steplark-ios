// swift-tools-version: 5.9
//
// Steplark — remote-configured onboarding + paywall SDK for iOS.
//
// iOS 15 minimum: unlocks StoreKit 2 (`Product.purchase()`,
// `Transaction.currentEntitlements`) and native async/await without
// `_Concurrency` backports. The host app sees a clean public API in
// `Sources/Steplark/Core/Steplark.swift`; everything else is internal.
//
// Resources are .copy (not .process) — `react.runtime.bundle.js` is
// already minified by esbuild and `router.js` is hand-written and ready
// to serve; we don't want Xcode rewriting either at build time.

import PackageDescription

let package = Package(
  name: "Steplark",
  platforms: [.iOS(.v15)],
  products: [
    .library(name: "Steplark", targets: ["Steplark"])
  ],
  targets: [
    .target(
      name: "Steplark",
      resources: [
        .copy("Resources/react.runtime.bundle.js"),
        .copy("Resources/router.js"),
        .process("Resources/SteplarkAssets.xcassets")
      ]
    ),
    .testTarget(name: "SteplarkTests", dependencies: ["Steplark"]),
  ]
)
