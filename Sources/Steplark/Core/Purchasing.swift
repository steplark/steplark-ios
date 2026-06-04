import Foundation
import StoreKit

// StoreKit 2 wrapper. Flattens Apple's purchase result + verification
// into one outcome type; Steplark handles telemetry and callbacks.
enum Purchasing {

  // MARK: - Purchase

  enum PurchaseOutcome: Sendable {
    // Verified and finished. trial is true for a free-trial intro offer.
    case complete(
      transactionId: String,
      price: String,
      currency: String,
      trial: Bool
    )
    // Cancelled or pending (Ask-to-Buy) — closed without payment.
    case abandoned
    case unverified(message: String)
    case fail(message: String)
  }

  // Callers must check existingEntitlement(for:) first — already-owned
  // users shouldn't reach product.purchase().
  static func purchase(storeId: String) async -> PurchaseOutcome {
    do {
      let products = try await Product.products(for: [storeId])
      guard let product = products.first else {
        return .fail(message: "Product not found in App Store Connect")
      }

      let result = try await product.purchase()
      switch result {
      case .success(let verification):
        switch verification {
        case .verified(let transaction):
          await transaction.finish()
          return .complete(
            transactionId: String(transaction.id),
            price: product.displayPrice,
            currency: product.priceFormatStyle.currencyCode,
            trial: isFreeTrial(transaction: transaction, product: product)
          )
        case .unverified(_, let error):
          return .unverified(message: error.localizedDescription)
        }
      case .userCancelled, .pending:
        return .abandoned
      @unknown default:
        return .fail(message: "Unknown StoreKit result")
      }
    } catch {
      return .fail(message: error.localizedDescription)
    }
  }

  // .introductory also covers paid intro pricing, so check paymentMode
  // to isolate actual free trials.
  private static func isFreeTrial(
    transaction: Transaction,
    product: Product
  ) -> Bool {
    guard transaction.offerType == .introductory else { return false }
    return product.subscription?.introductoryOffer?.paymentMode == .freeTrial
  }

  // MARK: - Entitlements

  struct RestoredEntitlement: Sendable {
    let productId: String
    let transactionId: String
  }

  // First verified entitlement for storeId, or nil if not owned.
  static func existingEntitlement(for storeId: String) async -> RestoredEntitlement? {
    for await result in Transaction.currentEntitlements {
      if case .verified(let txn) = result, txn.productID == storeId {
        return .init(productId: txn.productID, transactionId: String(txn.id))
      }
    }
    return nil
  }

  // All verified entitlements on the Apple ID.
  static func restore() async -> [RestoredEntitlement] {
    var results: [RestoredEntitlement] = []
    for await result in Transaction.currentEntitlements {
      if case .verified(let txn) = result {
        results.append(.init(
          productId: txn.productID,
          transactionId: String(txn.id)
        ))
      }
    }
    return results
  }
}
