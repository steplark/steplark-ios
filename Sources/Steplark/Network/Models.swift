import Foundation

// Wire types for the Steplark backend.
//
// The server speaks camelCase JSON on both paths, so property names stay
// camelCase and use the encoder/decoder defaults. Everything is Sendable
// so it crosses the main actor / network task boundary cleanly.

// MARK: - SdkScreen

// One screen in a flow. compiledCode is Babel output; the SDK never sees
// raw TSX.
public struct SdkScreen: Codable, Sendable, Equatable {
  // May be prefixed (pwNode__screen0) when inlined from a paywall ref.
  public let id: String
  // Editor label, used only in logs.
  public let name: String
  // Customer-set input values: string | number | boolean.
  public let inputs: [String: InputValue]
  public let compiledCode: String
  // Set only on screens inlined from a paywall ref. Its ids are stamped
  // onto every event fired while this screen is current.
  public let origin: Origin?

  public struct Origin: Codable, Sendable, Equatable {
    public let paywallId: String
    // Un-prefixed original id inside the source paywall.
    public let screenId: String
  }
}

// Input value union, surfaced to the WebView as the JSON primitive.
public enum InputValue: Codable, Sendable, Equatable {
  case string(String)
  case number(Double)
  case boolean(Bool)

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if let v = try? c.decode(Bool.self) { self = .boolean(v); return }
    // Double, not Int, so integer and float JSON both decode.
    if let v = try? c.decode(Double.self) { self = .number(v); return }
    if let v = try? c.decode(String.self) { self = .string(v); return }
    throw DecodingError.dataCorruptedError(
      in: c, debugDescription: "InputValue: not a string, number, or boolean"
    )
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .string(let v): try c.encode(v)
    case .number(let v): try c.encode(v)
    case .boolean(let v): try c.encode(v)
    }
  }

  // The value as a JSON literal, for inlining into a script.
  public var jsLiteral: String {
    switch self {
    case .string(let v):
      // Escape through JSONSerialization so quotes / control chars
      // round-trip. The unwrap can't fail for a single String.
      let data = try! JSONSerialization.data(withJSONObject: v, options: .fragmentsAllowed)
      return String(data: data, encoding: .utf8) ?? "\"\""
    case .number(let v):
      // Integer literal when whole, else Double's description.
      if v.rounded() == v && abs(v) < 1e15 {
        return String(Int64(v))
      }
      return String(v)
    case .boolean(let v):
      return v ? "true" : "false"
    }
  }
}

// MARK: - SdkEdge

// Transition between two screens. With multiple edges from one source,
// condition is matched against the value passed to Steplark.advance(...);
// the edge with no condition is the default.
public struct SdkEdge: Codable, Sendable, Equatable {
  public let source: String
  public let target: String
  public let condition: String?
  public let animation: EdgeAnimation?
  // Seconds between tap and screen swap. Router defaults to 0.3.
  public let delay: Double?
}

// Defaults to .slide, and unknown/legacy values decode to .slide so old
// flows keep loading.
public enum EdgeAnimation: String, Codable, Sendable, Equatable {
  case slide
  case none

  public init(from decoder: Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    self = EdgeAnimation(rawValue: raw) ?? .slide
  }
}

// MARK: - SdkProduct

// A purchasable product on a paywall. storeId is the App Store product
// id and the canonical key for both screen code and the StoreKit bridge.
public struct SdkProduct: Codable, Sendable, Equatable {
  public let storeId: String
  public let name: String
  // Customer-formatted display string ("$59.99"), not parsed.
  public let price: String
  public let period: ProductPeriod
  // Free trial in days; 0 means none.
  public let trial: Int
}

public enum ProductPeriod: String, Codable, Sendable, Equatable {
  case weekly
  case monthly
  case yearly
  case lifetime
}

// MARK: - SdkFlow

// A flat flow ready to render. The server has already inlined paywall and
// campaign refs into prefixed screens and rewritten edges to match.
public struct SdkFlow: Codable, Sendable, Equatable {
  public let id: String
  public let name: String
  public let version: Int
  public let startScreenId: String
  public let screens: [SdkScreen]
  public let edges: [SdkEdge]
  public let products: [SdkProduct]
}

// MARK: - Picks + exposures

// Record that a variant was picked for a campaign. firstSeen is true when
// the server picked fresh, false when it honored cachedPicks.
public struct SdkExposure: Codable, Sendable, Equatable {
  public let exposureId: String
  public let campaignId: String
  public let variantId: String
  public let firstSeen: Bool
}

// MARK: - PresentRequest

// Body of POST /api/v1/present.
public struct PresentRequest: Codable, Sendable, Equatable {
  public let placement: String
  // Set only after identify(userId:). The server uses appUserId ?? aliasId.
  public let appUserId: String?
  // Auto-generated on first launch, always sent.
  public let aliasId: String
  // One present() attempt — joins follow-up events to the exposure.
  public let sessionId: String
  // Local (campaignId → variantId) cache; honored where the variant exists.
  public let cachedPicks: [String: String]
}

// MARK: - PresentResponse

// 200 body of POST /api/v1/present. The flow is flat, picks are
// authoritative, and contentVersion drives the next 304 negotiation.
public struct PresentResponse: Codable, Sendable, Equatable {
  public let flow: SdkFlow
  public let picks: [String: String]
  public let exposures: [SdkExposure]
  public let contentVersion: String
  // What the server actually served — differs from the requested
  // placement on a fallback, which the SDK logs.
  public let placement: String
}

// MARK: - PresentResult

// The 304 case carries no body; the caller keeps what it had cached.
public enum PresentResult: Sendable {
  case fresh(PresentResponse)
  case notModified
}

// MARK: - SdkEvent

// Telemetry event for POST /api/v1/event. type, ts, sessionId, and flowId
// are required; the rest depend on the event type. Encode-only.
public struct SdkEvent: Encodable, Sendable {

  // MARK: Required

  public let type: SdkEventType
  // Device-local epoch milliseconds.
  public let ts: Int64
  public let sessionId: String
  // Set on flow-level events; nil for app-level ones fired before a flow
  // loads (session_start, identify, reset).
  public let flowId: String?

  // MARK: Identity

  public var appUserId: String?
  public var aliasId: String?

  // MARK: Navigation

  public var screenId: String?
  // Set on complete — last screen before the terminal state.
  public var lastScreenId: String?
  // Value passed to Steplark.advance("value"); nil for default branches.
  public var value: String?
  // Time on the screen just left. Set on advance/back (screenId) and
  // complete (lastScreenId).
  public var dwellMs: Int?

  // MARK: Paywall + purchase

  // Echoed from the current screen's origin when it came from a paywall
  // ref, so revenue rolls up per paywall.
  public var paywallId: String?
  public var paywallScreenId: String?
  public var storeId: String?
  public var transactionId: String?
  // Product.displayPrice ("$59.99"), stored verbatim.
  public var price: String?
  // ISO-4217 code ("USD").
  public var currency: String?
  // purchase_complete only — true for a free-trial offer, false if paid.
  public var trial: Bool?

  // MARK: Misc

  public var durationMs: Int?
  public var errorMessage: String?
  // error events only: js_runtime | webkit_crash | compile | sdk_internal
  // | network.
  public var errorType: String?

  public init(
    type: SdkEventType,
    ts: Int64 = Self.now(),
    sessionId: String,
    flowId: String? = nil,
    appUserId: String? = nil,
    aliasId: String? = nil,
    screenId: String? = nil,
    lastScreenId: String? = nil,
    value: String? = nil,
    dwellMs: Int? = nil,
    paywallId: String? = nil,
    paywallScreenId: String? = nil,
    storeId: String? = nil,
    transactionId: String? = nil,
    price: String? = nil,
    currency: String? = nil,
    trial: Bool? = nil,
    durationMs: Int? = nil,
    errorMessage: String? = nil,
    errorType: String? = nil
  ) {
    self.type = type
    self.ts = ts
    self.sessionId = sessionId
    self.flowId = flowId
    self.appUserId = appUserId
    self.aliasId = aliasId
    self.screenId = screenId
    self.lastScreenId = lastScreenId
    self.value = value
    self.dwellMs = dwellMs
    self.paywallId = paywallId
    self.paywallScreenId = paywallScreenId
    self.storeId = storeId
    self.transactionId = transactionId
    self.price = price
    self.currency = currency
    self.trial = trial
    self.durationMs = durationMs
    self.errorMessage = errorMessage
    self.errorType = errorType
  }

  // Pulled out so tests can stub time.
  public static func now() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
  }
}

// The server prefixes these with sdk_ for analytics (open → sdk_open).
public enum SdkEventType: String, Encodable, Sendable {
  case session_start
  case open
  case screen_view
  case advance
  case back
  case complete
  case purchase_start
  case purchase_complete
  // Tapped purchase on an already-owned product. Fires instead of
  // purchase_complete, with no price/currency/trial.
  case purchase_already_owned
  case purchase_fail
  case purchase_abandon
  case restore_start
  case restore_complete
  case restore_fail
  case identify
  case reset
  case error
}

// One event per request normally, but the endpoint accepts a batch.
public struct EventBatch: Encodable, Sendable {
  public let events: [SdkEvent]
}
