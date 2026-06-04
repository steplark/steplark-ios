import Foundation
import UIKit
import WebKit

// WebView layer:
//
// - SteplarkWebView: WKWebView holding the shell HTML (React + router.js)
//   and the message bridge, with an outbound queue gated on a JS ping.
// - SteplarkFlowViewController: hosts the WebView as a non-dismissable
//   fullScreen modal.
//
// The shell loads once at configure(); present() just swaps content via
// injectFlow(_:) / showError(_:).

// MARK: - Bridge wire types

struct BridgeEnvelope: Decodable {
  let version: Int
  let payload: BridgePayload
}

struct BridgePayload: Decodable {
  let events: [BridgeEvent]
}

// One inbound event. value carries the routing/haptic/action payload;
// intensity is haptic-only; animation is advance-only (for back-pop
// replay after a resume); actionValue is the action's second arg.
struct BridgeEvent: Decodable, Equatable, Sendable {
  let eventName: String
  let value: String?
  let intensity: Double?
  let animation: String?
  let actionValue: String?
}

// MARK: - SteplarkWebView

@MainActor
final class SteplarkWebView: WKWebView, WKScriptMessageHandler {

  static let bridgeName = "steplarkBridge"

  // Called for every non-ping event. Wired by configure().
  var onEvent: ((BridgeEvent) -> Void)?

  // Queued until the JS ping fires, so an early injectFlow isn't lost.
  private var outboundQueue: [String] = []
  private var jsReady = false

  // Clamp scroll inset/offset to zero so WebKit's scroll-input-above-
  // keyboard behavior can't shift the layout.
  private var insetObservation: NSKeyValueObservation?
  private var offsetObservation: NSKeyValueObservation?

  init() {
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []

    let userController = WKUserContentController()
    config.userContentController = userController

    super.init(frame: .zero, configuration: config)

    userController.add(self, name: Self.bridgeName)
    scrollView.bounces = false
    scrollView.contentInsetAdjustmentBehavior = .never
    scrollView.backgroundColor = .clear
    // Tapping to dismiss the keyboard over a WKWebView input crashes
    // inside the gesture-recognizer touch-delay path; we don't need it.
    scrollView.delaysContentTouches = false
    for gesture in scrollView.gestureRecognizers ?? [] {
      gesture.delaysTouchesBegan = false
    }

    // The shell is overflow:hidden, so re-zero any inset/offset iOS adds
    // on keyboard show / focus change.
    insetObservation = scrollView.observe(\.contentInset, options: .new) { sv, _ in
      if sv.contentInset != .zero { sv.contentInset = .zero }
    }
    offsetObservation = scrollView.observe(\.contentOffset, options: .new) { sv, _ in
      if sv.contentOffset != .zero { sv.setContentOffset(.zero, animated: false) }
    }
    // Hidden until JS posts `ready`, so no partially-styled page shows.
    isOpaque = false
    backgroundColor = .clear
    alpha = 0
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  // MARK: Loading

  // Load the shell once at configure() so it's warm by present().
  // baseURL is the environment origin, so relative URLs in screen code
  // resolve against it. .localhost(port:) also needs NSAllowsLocalNetworking.
  func loadShell(baseURL: URL?) {
    loadHTMLString(Self.shellHtml, baseURL: baseURL)
  }

  // base64 so quotes / backslashes in compiled code can't break the
  // script string. resume, if set, seeds the router at the saved position.
  func injectFlow(_ flow: SdkFlow, resume: ResumeState? = nil) {
    let flowB64 = ((try? JSONEncoder().encode(flow)) ?? Data()).base64EncodedString()
    guard let resume = resume else {
      sendOrQueue("window.STEPLARK_INIT(JSON.parse(atob('\(flowB64)')))")
      return
    }
    struct ResumePayload: Encodable {
      let screenId: String
      let history: [ResumeState.HistoryEntry]
    }
    let payload = ResumePayload(screenId: resume.screenId, history: resume.history)
    let resumeB64 = ((try? JSONEncoder().encode(payload)) ?? Data()).base64EncodedString()
    sendOrQueue("window.STEPLARK_INIT(JSON.parse(atob('\(flowB64)')), JSON.parse(atob('\(resumeB64)')))")
  }

  // Show the retry UI when the fetch fails and there's no flow to render.
  func showError(_ message: String) {
    let b64 = Data(message.utf8).base64EncodedString()
    sendOrQueue("window.STEPLARK_ERROR(atob('\(b64)'))")
  }

  // MARK: Outbound queue

  private func sendOrQueue(_ script: String) {
    if jsReady {
      evaluateJavaScript(script)
    } else {
      outboundQueue.append(script)
    }
  }

  private func drainQueue() {
    let pending = outboundQueue
    outboundQueue.removeAll()
    for script in pending { evaluateJavaScript(script) }
  }

  // MARK: WKScriptMessageHandler

  nonisolated func userContentController(
    _ uc: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    guard let body = message.body as? String else { return }
    Task { @MainActor [weak self] in self?.handleBridgeBody(body) }
  }

  private func handleBridgeBody(_ body: String) {
    guard let data = body.data(using: .utf8),
          let envelope = try? JSONDecoder().decode(BridgeEnvelope.self, from: data)
    else { return }

    for event in envelope.payload.events {
      if event.eventName == "ping" {
        jsReady = true
        drainQueue()
        continue
      }
      onEvent?(event)
    }
  }

  // MARK: Shell HTML

  // A missing bundled resource is a build-config bug, so fail loudly.
  private static let reactBundle: String = {
    guard let url = Bundle.module.url(
      forResource: "react.runtime.bundle.js", withExtension: nil
    ) else {
      fatalError("Missing react.runtime.bundle.js — check Package.swift resources")
    }
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
  }()

  private static let routerJs: String = {
    guard let url = Bundle.module.url(
      forResource: "router.js", withExtension: nil
    ) else {
      fatalError("Missing router.js — check Package.swift resources")
    }
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
  }()

  // Physical screen corner radius (via the private _displayCornerRadius),
  // passed to the WebView so slide layers round their leading edge to
  // match. iPhone/iPad only; others return 0. 44 if the KVC read fails.
  private static let deviceCornerRadius: CGFloat = {
    let idiom = UIDevice.current.userInterfaceIdiom
    guard idiom == .phone || idiom == .pad else { return 0 }
    guard let radius = UIScreen.main.value(forKey: "_displayCornerRadius") as? CGFloat else { return 44 }
    return radius
  }()

  private static let shellHtml: String = """
<!doctype html>
<html style="--sl-corner-radius: \(deviceCornerRadius)px"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1.0,maximum-scale=1.0,user-scalable=no">
<style>
html, body, #root { margin:0; padding:0; height:100%; width:100%; overflow:hidden; }
/* Transparent so the native shimmer shows through during load. */
body { -webkit-font-smoothing: antialiased; background: transparent; }
</style>
<script>\(reactBundle)</script>
<script>\(routerJs)</script>
</head>
<body><div id="root"></div></body></html>
"""
}

// MARK: - SteplarkFlowViewController

// Hosts the pre-warmed WebView as a non-dismissable fullScreen modal.
// The shimmer sits on top during load; revealWebView() crossfades to the
// WebView on `ready`.
@MainActor
final class SteplarkFlowViewController: UIViewController {

  let webView: SteplarkWebView
  private var shimmerView: ShimmerView?

  init(webView: SteplarkWebView) {
    self.webView = webView
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .fullScreen
    isModalInPresentation = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  // Screens draw into the full display, so hide the status bar.
  override var prefersStatusBarHidden: Bool { true }
  override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

  // Hold off auto-lock while the flow is up; a screen can sit idle a while.
  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    UIApplication.shared.isIdleTimerDisabled = true
  }
  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    UIApplication.shared.isIdleTimerDisabled = false
  }

  override func loadView() {
    let container = UIView()
    container.backgroundColor = .systemBackground
    self.view = container
  }

  override func viewDidLoad() {
    super.viewDidLoad()

    let bg = view.backgroundColor ?? .systemBackground
    let shimmer = ShimmerView(
      backgroundColor: bg,
      tintColor: bg.steplarkReadableOverlayColor,
      isLightBackground: !bg.steplarkIsDarkColor
    )
    shimmer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(shimmer)
    NSLayoutConstraint.activate([
      shimmer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      shimmer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      shimmer.topAnchor.constraint(equalTo: view.topAnchor),
      shimmer.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    ])
    self.shimmerView = shimmer

    webView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      webView.topAnchor.constraint(equalTo: view.topAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    ])
  }

  // Crossfade the shimmer out and the WebView in, on `ready`. Idempotent.
  func revealWebView() {
    guard let shimmer = shimmerView else { return }
    UIView.animate(
      withDuration: 0.4,
      delay: 0.05,
      options: [.curveEaseOut],
      animations: { [weak self] in
        shimmer.alpha = 0
        self?.webView.alpha = 1
      },
      completion: { [weak self] _ in
        shimmer.removeFromSuperview()
        self?.shimmerView = nil
        // Now opaque: the web content covers the viewport, so drop the
        // per-frame alpha blend during slides. The substrate matches the
        // runtime's --sl-bg (#FAFAFA light / #000 dark).
        guard let webView = self?.webView else { return }
        let bg = UIColor { $0.userInterfaceStyle == .dark ? .black : UIColor(white: 250.0 / 255.0, alpha: 1.0) }
        webView.isOpaque = true
        webView.backgroundColor = bg
        webView.scrollView.backgroundColor = bg
      }
    )
  }
}
