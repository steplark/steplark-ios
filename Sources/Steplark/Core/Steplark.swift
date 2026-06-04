import Foundation
import UIKit
import WebKit

// Public SDK surface.
//
// The flow renders on a dedicated UIWindow at .normal + 1, above the
// host's. Two modes: auto (default) presents from configure() before
// the first host frame paints; manual presents on demand with a modal
// slide. A fetch error shows an in-WebView retry rather than dismissing.
//
//     Steplark.configure(
//       apiKey: "sl_…",
//       placement: "onboarding",
//       onOnboardingComplete: { ... }
//     )
//
// For manual mode pass autoPresent: false and call Steplark.present()
// on a tap. identify(userId:) and reset() are the only other entry
// points.

// MARK: - Environment

public enum SteplarkEnvironment: Sendable {
  case production
  case localhost(port: Int)
  case custom(url: URL)

  var baseURL: URL {
    switch self {
    case .production:
      return URL(string: "https://steplark.com")!
    case .localhost(let port):
      return URL(string: "http://localhost:\(port)")!
    case .custom(let url):
      return url
    }
  }
}

// MARK: - Error

// Failures surfaced to the host via steplarkDidFail(error:).
public enum SteplarkError: Error, LocalizedError, Sendable {
  case notConfigured
  case apiKeyInvalid
  case noActiveCampaign(placement: String)
  case campaignHasNoVariants(campaignId: String)
  case temporarilyUnavailable
  case loadFailed(reason: String)

  public var errorDescription: String? {
    switch self {
    case .notConfigured:
      return "Steplark.configure(...) must be called before present()."
    case .apiKeyInvalid:
      return "Steplark API key is invalid or malformed."
    case .noActiveCampaign(let placement):
      return "No active Steplark campaign for placement \"\(placement)\"."
    case .campaignHasNoVariants(let campaignId):
      return "Steplark campaign \(campaignId) has no usable variants."
    case .temporarilyUnavailable:
      return "Steplark is temporarily unavailable."
    case .loadFailed(let reason):
      return "Steplark failed to render the flow: \(reason)"
    }
  }
}

// MARK: - Delegate

// Optional observability hooks. Every method defaults to a no-op; the
// closures on configure() cover the common cases. Mirrors them, never
// replaces them.
@MainActor
public protocol SteplarkDelegate: AnyObject {
  func steplarkDidCompleteOnboarding(flowId: String, durationMs: Int)
  func steplarkDidFail(error: SteplarkError)
  func steplarkDidCompletePurchase(productId: String, transactionId: String)
  func steplarkDidAbandonPurchase(productId: String)
  // Screen JS called Steplark.action(name, value?). value is nil when
  // omitted. For host work the SDK doesn't own — permissions, URLs, etc.
  func steplarkDidReceiveAction(name: String, value: String?)
}

extension SteplarkDelegate {
  public func steplarkDidCompleteOnboarding(flowId: String, durationMs: Int) {}
  public func steplarkDidFail(error: SteplarkError) {}
  public func steplarkDidCompletePurchase(productId: String, transactionId: String) {}
  public func steplarkDidAbandonPurchase(productId: String) {}
  public func steplarkDidReceiveAction(name: String, value: String?) {}
}

// MARK: - Steplark

@MainActor
public final class Steplark {

  public static let shared = Steplark()
  public weak var delegate: SteplarkDelegate?

  // MARK: Configuration

  private(set) var apiKey: String?
  private(set) var placement: String?
  private(set) var environment: SteplarkEnvironment = .production
  // false → host presents manually via Steplark.present().
  private var autoPresent: Bool = true
  // Fallback when present() doesn't supply its own completion closure.
  private var configureOnOnboardingComplete: (() -> Void)?
  // Fires on every verified purchase. Wire into the host's entitlements.
  private var configureOnPurchaseComplete: ((String, String) -> Void)?
  // Fires on every Steplark.action(name, value?) from a screen.
  private var configureOnAction: ((String, String?) -> Void)?

  // MARK: Subsystems

  var storage: Storage?
  var network: Network?

  // Built on first present(), torn down on dismiss.
  private var presentationWindow: UIWindow?

  // MARK: Boot state — set by configure(), consumed by present()

  // Pre-warmed at configure() so the WKWebView alloc and React parse
  // overlap host launch instead of blocking present().
  private var webView: SteplarkWebView?

  // Started by configure() so the fetch overlaps launch; present() awaits.
  private var fetchTask: Task<PresentResponse, Error>?

  // MARK: Active present()

  private var flowVC: SteplarkFlowViewController?
  // Per-call closure, else the configure() fallback. Cleared on dismiss.
  private var onOnboardingComplete: (() -> Void)?
  private var sessionId: String?

  // MARK: Telemetry state

  // Set once the fetch resolves; stamped on every flow-level event.
  private var currentFlowId: String?

  // Screen lookup for the loaded flow, for O(1) paywall attribution.
  private var screensById: [String: SdkScreen] = [:]

  // Most recent screen viewed. screenId on advance/back, lastScreenId
  // on complete.
  private var currentScreenId: String?

  // Native mirror of router.js's history so it survives an app kill.
  // Each entry is the screen left + the animation used to leave it.
  private var navigationHistory: [ResumeState.HistoryEntry] = []

  // When the current screen mounted, for dwellMs. nil before the first
  // screen_view so dwell isn't stamped pre-mount.
  private var currentScreenEnteredAt: Date?

  // When the flow first opened, for durationMs on complete.
  private var openedAt: Date?

  private init() {}

  // MARK: - configure

  // Call once at launch, before present(). placement is required: it's
  // what the pre-warm fetch loads.
  public static func configure(
    apiKey: String,
    placement: String,
    environment: SteplarkEnvironment = .production,
    autoPresent: Bool = true,
    onOnboardingComplete: (() -> Void)? = nil,
    onPurchaseComplete: ((_ productId: String, _ transactionId: String) -> Void)? = nil,
    onAction: ((_ name: String, _ value: String?) -> Void)? = nil
  ) {
    let s = shared
    s.apiKey = apiKey
    s.placement = placement
    s.environment = environment
    s.autoPresent = autoPresent
    s.configureOnOnboardingComplete = onOnboardingComplete
    s.configureOnPurchaseComplete = onPurchaseComplete
    s.configureOnAction = onAction
    s.sessionId = UUID().uuidString

    let storage = Storage()
    let network = Network(apiKey: apiKey, environment: environment)
    s.storage = storage
    s.network = network

    // Pre-warm so React + router.js parse during launch, leaving only
    // the fetch on present()'s critical path.
    let webView = SteplarkWebView()
    webView.onEvent = { [weak s] event in s?.handleBridgeEvent(event) }
    webView.loadShell(baseURL: environment.baseURL)
    s.webView = webView

    // Warm the Taptic Engine so the first haptic lands crisp.
    s.prepareHaptics()

    // Read state on the main actor so the detached fetch doesn't hop back.
    let aliasId = storage.aliasId
    let appUserId = storage.appUserId
    let cachedPicks = storage.cachedPicks
    let sessionId = s.sessionId!

    s.fetchTask = Task {
      try await Self.runFetch(
        network: network,
        placement: placement,
        aliasId: aliasId,
        appUserId: appUserId,
        sessionId: sessionId,
        cachedPicks: cachedPicks
      )
    }

    // Once per cold launch. No flowId — the flow isn't resolved yet.
    s.fireEvent(.session_start)

    // No animation: the overlay snaps in before the host frame paints.
    // Manual present() uses the modal slide-up instead.
    if autoPresent {
      s._present(onOnboardingComplete: nil, animated: false)
    }
  }

  // MARK: - present

  // Present the flow. No-op if one is already on screen. The optional
  // closure overrides the configure() completion for this present only.
  public static func present() {
    shared._present(onOnboardingComplete: nil, animated: true)
  }

  public static func present(onOnboardingComplete: @escaping () -> Void) {
    shared._present(onOnboardingComplete: onOnboardingComplete, animated: true)
  }

  // Tear down the overlay from host code, e.g. inside onPurchaseComplete.
  // Animates out like a natural complete and clears resume state, but
  // fires no completion closure or telemetry. No-op if nothing's shown.
  public static func dismiss() {
    let s = shared
    guard s.flowVC != nil else { return }
    s.storage?.clearResumeState()
    s.navigationHistory = []
    // Host-initiated dismiss is silent.
    s.onOnboardingComplete = nil
    s.handleComplete()
  }

  private func _present(onOnboardingComplete: (() -> Void)?, animated: Bool) {
    guard flowVC == nil else { return }
    guard let webView = webView else {
      preconditionFailure("Steplark.configure(...) must be called before present().")
    }

    // No scene during App.init: wait for the host window to become key
    // and re-enter. That fires inside makeKeyAndVisible(), before the
    // first host frame commits.
    guard let scene = Self.activeWindowScene() else {
      Self.observeHostWindowKeyOnce { [weak self] in
        self?._present(onOnboardingComplete: onOnboardingComplete, animated: animated)
      }
      return
    }

    // animated = false (auto): flow VC is the window root directly.
    //   A modal present() would defer attachment a tick and flash the
    //   host through. animated = true (manual): an empty root VC with
    //   the flow VC modal-presented on top, so UIKit drives the slide.
    let vc = SteplarkFlowViewController(webView: webView)
    let window = UIWindow(windowScene: scene)
    window.windowLevel = .normal + 1
    // Match the host's interface style before loadView, or dynamic
    // colors resolve light-then-dark and flash on dark-mode hosts.
    if let host = scene.windows.first(where: { $0 !== window }) {
      window.overrideUserInterfaceStyle = host.traitCollection.userInterfaceStyle
    }

    if animated {
      let root = UIViewController()
      window.rootViewController = root
      window.makeKeyAndVisible()
      vc.modalPresentationStyle = .overFullScreen
      root.present(vc, animated: true)
    } else {
      window.rootViewController = vc
      window.makeKeyAndVisible()
      window.layoutIfNeeded()
    }

    presentationWindow = window
    flowVC = vc
    self.onOnboardingComplete = onOnboardingComplete ?? configureOnOnboardingComplete

    Task { @MainActor [weak self] in await self?.awaitFetchAndRender() }
  }

  // MARK: - identify / reset

  public static func identify(userId: String) {
    let s = shared
    s.storage?.identify(userId: userId)
    // After the update, so the event carries the new appUserId.
    s.fireEvent(.identify)
  }

  public static func reset() {
    let s = shared
    // Before the wipe, so the event carries the user being forgotten.
    s.fireEvent(.reset)
    s.storage?.reset()
  }

  // MARK: - Internal

  // Await the fetch, then inject the flow or show the retry UI.
  private func awaitFetchAndRender() async {
    guard let task = fetchTask, let webView = webView else { return }
    do {
      let response = try await task.value
      // The server falls back to any active flow when the placement has
      // no campaign. Log it so a typo or stale placement is obvious.
      if let requested = placement, response.placement != requested {
        print(
          "[Steplark] ERROR placement \"\(requested)\" has no active campaign — served \"\(response.placement)\" as fallback. Check the placement string in Steplark.configure(...) or activate a campaign for this placement in the dashboard."
        )
      }
      storage?.cachedPicks = response.picks
      storage?.contentVersion = response.contentVersion
      currentFlowId = response.flow.id
      screensById = Dictionary(
        uniqueKeysWithValues: response.flow.screens.map { ($0.id, $0) },
      )

      // Replay the saved position when the flow id matches and a screen
      // survives the clamp; otherwise start fresh and drop the entry.
      // Re-saved so disk reflects what JS actually mounted.
      let resume: ResumeState? = {
        guard let saved = storage?.readResumeState(),
              saved.flowId == response.flow.id,
              let clamped = Self.clampResume(saved, screensById: screensById)
        else {
          storage?.clearResumeState()
          return nil
        }
        let next = ResumeState(
          flowId: saved.flowId,
          screenId: clamped.screenId,
          history: clamped.history,
          savedAt: Date()
        )
        storage?.saveResumeState(next)
        return next
      }()
      if let resume = resume {
        currentScreenId = resume.screenId
        navigationHistory = resume.history
      } else {
        navigationHistory = []
      }
      webView.injectFlow(response.flow, resume: resume)
    } catch {
      let sdkError = (error as? SteplarkError)
        ?? (error as? NetworkError)?.asSteplarkError
        ?? .loadFailed(reason: String(describing: error))
      webView.showError(sdkError.errorDescription ?? "Couldn't load onboarding.")
      fireEvent(.error, value: sdkError.errorDescription, errorType: "network")
      delegate?.steplarkDidFail(error: sdkError)
    }
  }

  // Bridge → native event dispatch.
  private func handleBridgeEvent(_ event: BridgeEvent) {
    switch event.eventName {
    case "ready":
      flowVC?.revealWebView()
    case "open":
      openedAt = Date()
      fireEvent(.open)
    case "screen_view":
      currentScreenId = event.value
      currentScreenEnteredAt = Date()
      fireEvent(.screen_view, screenId: event.value)
      saveResumeStateIfPossible()
    case "advance":
      fireEvent(
        .advance,
        screenId: currentScreenId,
        value: event.value,
        dwellMs: dwellSinceScreenEntered()
      )
      // Mirror router.js's history append: the screen we're leaving plus
      // the animation that took us forward.
      if let from = currentScreenId {
        navigationHistory.append(.init(id: from, animation: event.animation))
      }
    case "back":
      fireEvent(
        .back,
        screenId: currentScreenId,
        dwellMs: dwellSinceScreenEntered()
      )
      // Mirror router.js's history pop.
      if !navigationHistory.isEmpty {
        navigationHistory.removeLast()
      }
    case "complete":
      let duration = openedAt.map { Int(Date().timeIntervalSince($0) * 1000) }
      fireEvent(
        .complete,
        lastScreenId: currentScreenId,
        value: event.value,
        dwellMs: dwellSinceScreenEntered(),
        durationMs: duration
      )
      if let flowId = currentFlowId {
        delegate?.steplarkDidCompleteOnboarding(flowId: flowId, durationMs: duration ?? 0)
      }
      // Flow done — drop saved position so the next session starts over.
      storage?.clearResumeState()
      navigationHistory = []
      handleComplete()
    case "retry":
      handleRetry()
    case "purchase":
      if let storeId = event.value { handlePurchase(storeId: storeId) }
    case "restore":
      handleRestore()
    case "haptic":
      playHaptic(style: event.value, intensity: event.intensity)
    case "action":
      // Closure and delegate both fire. Skip if malformed (no name).
      if let name = event.value {
        configureOnAction?(name, event.actionValue)
        delegate?.steplarkDidReceiveAction(name: name, value: event.actionValue)
      }
    default:
      break
    }
  }

  // MARK: - StoreKit dispatch
  //
  // StoreKit calls live in Purchasing.swift; this only turns outcomes
  // into events and callbacks.

  private func handlePurchase(storeId: String) {
    Task { @MainActor in
      // Always fires — represents the tap, not the outcome.
      fireEvent(.purchase_start, screenId: currentScreenId, storeId: storeId)

      // Already-owned short-circuit: no StoreKit dialog, fire
      // `purchase_already_owned` instead of `purchase_complete`. Host
      // callback + delegate still fire so entitlement gating proceeds.
      if let existing = await Purchasing.existingEntitlement(for: storeId) {
        fireEvent(
          .purchase_already_owned,
          screenId: currentScreenId,
          storeId: storeId,
          transactionId: existing.transactionId
        )
        configureOnPurchaseComplete?(storeId, existing.transactionId)
        delegate?.steplarkDidCompletePurchase(
          productId: storeId,
          transactionId: existing.transactionId
        )
        return
      }

      let outcome = await Purchasing.purchase(storeId: storeId)
      switch outcome {
      case .complete(let txnId, let price, let currency, let trial):
        fireEvent(
          .purchase_complete,
          screenId: currentScreenId,
          storeId: storeId,
          transactionId: txnId,
          price: price,
          currency: currency,
          trial: trial
        )
        configureOnPurchaseComplete?(storeId, txnId)
        delegate?.steplarkDidCompletePurchase(productId: storeId, transactionId: txnId)
      case .abandoned:
        fireEvent(.purchase_abandon, screenId: currentScreenId, storeId: storeId)
        delegate?.steplarkDidAbandonPurchase(productId: storeId)
      case .unverified(let message):
        fireEvent(
          .purchase_fail,
          screenId: currentScreenId,
          value: "Unverified: \(message)",
          storeId: storeId
        )
      case .fail(let message):
        fireEvent(
          .purchase_fail,
          screenId: currentScreenId,
          value: message,
          storeId: storeId
        )
      }
    }
  }

  private func handleRestore() {
    Task { @MainActor in
      fireEvent(.restore_start, screenId: currentScreenId)
      let restored = await Purchasing.restore()
      guard !restored.isEmpty else {
        fireEvent(.restore_fail, screenId: currentScreenId, value: "No active entitlements")
        return
      }
      fireEvent(.restore_complete, screenId: currentScreenId, value: String(restored.count))
      // Same purchase callbacks as a fresh buy, so gating lives in one place.
      for entitlement in restored {
        configureOnPurchaseComplete?(entitlement.productId, entitlement.transactionId)
        delegate?.steplarkDidCompletePurchase(
          productId: entitlement.productId,
          transactionId: entitlement.transactionId
        )
      }
    }
  }

  // MARK: - Haptic

  // Long-lived generators, prepare()'d at configure() so the first hit
  // doesn't land late.
  private let hapticLight     = UIImpactFeedbackGenerator(style: .light)
  private let hapticMedium    = UIImpactFeedbackGenerator(style: .medium)
  private let hapticHeavy     = UIImpactFeedbackGenerator(style: .heavy)
  private let hapticSoft      = UIImpactFeedbackGenerator(style: .soft)
  private let hapticRigid     = UIImpactFeedbackGenerator(style: .rigid)
  private let hapticNotif     = UINotificationFeedbackGenerator()
  private let hapticSelection = UISelectionFeedbackGenerator()

  fileprivate func prepareHaptics() {
    hapticLight.prepare()
    hapticMedium.prepare()
    hapticHeavy.prepare()
    hapticSoft.prepare()
    hapticRigid.prepare()
    hapticNotif.prepare()
    hapticSelection.prepare()
  }

  // intensity (0–1) applies to impact styles only; defaults to full.
  private func playHaptic(style: String?, intensity: Double?) {
    guard let style = style else { return }
    let i = intensity.map { CGFloat(max(0.0, min(1.0, $0))) }
    switch style {
    case "light":
      if let i = i { hapticLight.impactOccurred(intensity: i) }
      else { hapticLight.impactOccurred() }
    case "medium":
      if let i = i { hapticMedium.impactOccurred(intensity: i) }
      else { hapticMedium.impactOccurred() }
    case "heavy":
      if let i = i { hapticHeavy.impactOccurred(intensity: i) }
      else { hapticHeavy.impactOccurred() }
    case "soft":
      if let i = i { hapticSoft.impactOccurred(intensity: i) }
      else { hapticSoft.impactOccurred() }
    case "rigid":
      if let i = i { hapticRigid.impactOccurred(intensity: i) }
      else { hapticRigid.impactOccurred() }
    case "success":   hapticNotif.notificationOccurred(.success)
    case "warning":   hapticNotif.notificationOccurred(.warning)
    case "error":     hapticNotif.notificationOccurred(.error)
    case "selection": hapticSelection.selectionChanged()
    default:          break
    }
  }

  private func handleComplete() {
    let callback = onOnboardingComplete
    let vc = flowVC
    onOnboardingComplete = nil
    flowVC = nil

    // Modal present dismisses natively. Auto present owns the window
    // directly, so slide the transform down to match.
    if let vc = vc, vc.presentingViewController != nil {
      vc.dismiss(animated: true) { [weak self] in
        self?.destroyPresentationWindow()
        callback?()
      }
    } else if let view = vc?.view {
      UIView.animate(
        withDuration: 0.35,
        delay: 0,
        options: [.curveEaseInOut],
        animations: {
          view.transform = CGAffineTransform(translationX: 0, y: view.bounds.height)
        },
        completion: { [weak self] _ in
          self?.destroyPresentationWindow()
          callback?()
        }
      )
    } else {
      destroyPresentationWindow()
      callback?()
    }
  }

  // Clearing windowScene is what removes the window from the scene
  // graph; nil'ing the reference alone isn't enough.
  private func destroyPresentationWindow() {
    presentationWindow?.windowScene = nil
    presentationWindow = nil
  }

  private func handleRetry() {
    guard let network = network,
          let storage = storage,
          let placement = placement,
          let sessionId = sessionId
    else { return }

    let aliasId = storage.aliasId
    let appUserId = storage.appUserId
    let cachedPicks = storage.cachedPicks

    fetchTask = Task {
      try await Self.runFetch(
        network: network,
        placement: placement,
        aliasId: aliasId,
        appUserId: appUserId,
        sessionId: sessionId,
        cachedPicks: cachedPicks
      )
    }
    Task { @MainActor in await awaitFetchAndRender() }
  }

  // MARK: - Telemetry

  // Build an event with the common fields filled in. nil before
  // configure() sets up storage. Paywall ids are stamped automatically
  // from the screen's origin (see SdkScreen.Origin).
  private func makeEvent(
    _ type: SdkEventType,
    screenId: String? = nil,
    lastScreenId: String? = nil,
    value: String? = nil,
    dwellMs: Int? = nil,
    durationMs: Int? = nil,
    errorType: String? = nil,
    storeId: String? = nil,
    transactionId: String? = nil,
    price: String? = nil,
    currency: String? = nil,
    trial: Bool? = nil
  ) -> SdkEvent? {
    guard let sessionId = sessionId else { return nil }
    let origin = screensById[screenId ?? lastScreenId ?? ""]?.origin
    return SdkEvent(
      type: type,
      sessionId: sessionId,
      flowId: currentFlowId,
      appUserId: storage?.appUserId,
      aliasId: storage?.aliasId,
      screenId: screenId,
      lastScreenId: lastScreenId,
      value: value,
      dwellMs: dwellMs,
      paywallId: origin?.paywallId,
      paywallScreenId: origin?.screenId,
      storeId: storeId,
      transactionId: transactionId,
      price: price,
      currency: currency,
      trial: trial,
      durationMs: durationMs,
      errorMessage: type == .error ? value : nil,
      errorType: errorType
    )
  }

  // nil before the first screen_view, so dwell isn't a misleading zero.
  private func dwellSinceScreenEntered() -> Int? {
    guard let enteredAt = currentScreenEnteredAt else { return nil }
    return Int(Date().timeIntervalSince(enteredAt) * 1000)
  }

  // Snapshot the position for resume. Skips until state is assembled —
  // a dropped save beats a half-formed entry that fails the next read.
  private func saveResumeStateIfPossible() {
    guard let storage = storage,
          let flowId = currentFlowId,
          let screenId = currentScreenId
    else { return }
    storage.saveResumeState(.init(
      flowId: flowId,
      screenId: screenId,
      history: navigationHistory,
      savedAt: Date()
    ))
  }

  // Project a saved ResumeState onto the fetched flow, dropping screens
  // that no longer exist. Returns nil if nothing survives.
  //
  //   1. Pick the current screen: the saved one if it still exists, else
  //      the most recent surviving history entry, discarding newer ones.
  //   2. Truncate the back stack at the first entry that no longer
  //      exists, so a back-pop never lands on a removed screen.
  private static func clampResume(
    _ resume: ResumeState,
    screensById: [String: SdkScreen]
  ) -> (screenId: String, history: [ResumeState.HistoryEntry])? {
    var working = resume.history
    let resolvedCurrent: String? = {
      if screensById[resume.screenId] != nil { return resume.screenId }
      while let last = working.popLast() {
        if screensById[last.id] != nil { return last.id }
      }
      return nil
    }()
    guard let current = resolvedCurrent else { return nil }

    var kept: [ResumeState.HistoryEntry] = []
    for entry in working.reversed() {
      guard screensById[entry.id] != nil else { break }
      kept.append(entry)
    }
    kept.reverse()
    return (current, kept)
  }

  // Fire-and-forget: no queue, no retry. Telemetry never blocks the user.
  private func track(_ event: SdkEvent) {
    guard let network = network else { return }
    Task.detached(priority: .utility) {
      try? await network.sendEvents([event])
    }
  }

  // Build + send in one call. Skips when state isn't ready.
  private func fireEvent(
    _ type: SdkEventType,
    screenId: String? = nil,
    lastScreenId: String? = nil,
    value: String? = nil,
    dwellMs: Int? = nil,
    durationMs: Int? = nil,
    errorType: String? = nil,
    storeId: String? = nil,
    transactionId: String? = nil,
    price: String? = nil,
    currency: String? = nil,
    trial: Bool? = nil
  ) {
    guard let event = makeEvent(
      type,
      screenId: screenId,
      lastScreenId: lastScreenId,
      value: value,
      dwellMs: dwellMs,
      durationMs: durationMs,
      errorType: errorType,
      storeId: storeId,
      transactionId: transactionId,
      price: price,
      currency: currency,
      trial: trial
    ) else { return }
    track(event)
  }

  // Static so the prefetch Task doesn't capture self.
  private static func runFetch(
    network: Network,
    placement: String,
    aliasId: String,
    appUserId: String?,
    sessionId: String,
    cachedPicks: [String: String]
  ) async throws -> PresentResponse {
    let result = try await network.getPresent(
      placement: placement,
      aliasId: aliasId,
      appUserId: appUserId,
      sessionId: sessionId,
      cachedPicks: cachedPicks,
      contentVersion: nil
    )
    switch result {
    case .fresh(let response):
      return response
    case .notModified:
      // No cached body to pair with a 304 yet.
      throw SteplarkError.loadFailed(reason: "Server returned 304 but the SDK has no cached body.")
    }
  }

  // Foreground scene for the overlay, else the first connected one.
  private static func activeWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
  }

  // Run body once when the host window becomes key. This fires inside
  // makeKeyAndVisible(), before the first CATransaction commit, so our
  // overlay lands in the same commit and paints on top from frame one.
  //
  // queue: nil runs synchronously on the posting (main) thread; .main
  // would defer and let the host frame commit first → flash. The
  // observer removes itself before body() so our own makeKeyAndVisible()
  // can't re-fire it; windowScene != nil filters internal windows.
  private static func observeHostWindowKeyOnce(body: @escaping @MainActor () -> Void) {
    let center = NotificationCenter.default
    var token: NSObjectProtocol?
    token = center.addObserver(
      forName: UIWindow.didBecomeKeyNotification,
      object: nil,
      queue: nil
    ) { notification in
      guard let window = notification.object as? UIWindow,
            window.windowScene != nil
      else { return }
      if let t = token { center.removeObserver(t) }
      MainActor.assumeIsolated { body() }
    }
  }
}
