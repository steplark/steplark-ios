import Foundation

// Build environment, sent to the server as the X-SD-Environment header.
enum AppEnvironment: String {
  case production
  case testflight
  case xcode

  static let current: AppEnvironment = {
    #if targetEnvironment(simulator)
    return .xcode
    #elseif DEBUG
    return .xcode
    #else
    // App Store builds carry a "receipt", TestFlight a "sandboxReceipt".
    if Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" {
      return .testflight
    }
    return .production
    #endif
  }()
}
