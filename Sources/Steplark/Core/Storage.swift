import Foundation

// File-level so it can be a default argument (MainActor statics can't).
let defaultSteplarkSuiteName = "com.steplark"

// Saved navigation position, so an app kill resumes onboarding instead
// of restarting it. Saved on every screen_view, cleared on complete,
// reset(), or once older than Storage.resumeTTL.
struct ResumeState: Codable, Sendable, Equatable {
  // Resume only fires when the fetched flow has the same id. Content
  // version isn't checked — clamping handles screens that were removed.
  let flowId: String
  let screenId: String
  // Back stack. Each animation is the one used to leave that screen,
  // replayed in reverse on back-pop.
  let history: [HistoryEntry]
  let savedAt: Date

  struct HistoryEntry: Codable, Sendable, Equatable {
    let id: String
    // "slide" / "none". nil falls back to "slide".
    let animation: String?
  }
}

// All SDK persistence. Small keys live in the com.steplark UserDefaults
// suite; the flow body (100+ KB of compiled JS) lives on disk at
// Application Support/Steplark/flow.json.
//
// MainActor because every caller is, which also avoids a TOCTOU on the
// lazy aliasId generator.
@MainActor
final class Storage {

  // MARK: - Construction

  private let defaults: UserDefaults
  private let flowFile: URL

  init(
    suiteName: String = defaultSteplarkSuiteName,
    appSupportRoot: URL? = nil
  ) {
    // suiteName only returns nil if reserved; the fallback is defensive.
    self.defaults = UserDefaults(suiteName: suiteName) ?? .standard

    let support = appSupportRoot ?? Self.defaultAppSupportRoot()
    let dir = support.appendingPathComponent("Steplark", isDirectory: true)
    try? FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true
    )
    self.flowFile = dir.appendingPathComponent("flow.json", isDirectory: false)
  }

  static let defaultSuiteName = defaultSteplarkSuiteName

  private static func defaultAppSupportRoot() -> URL {
    let urls = FileManager.default.urls(
      for: .applicationSupportDirectory, in: .userDomainMask
    )
    return urls.first ?? URL(fileURLWithPath: NSTemporaryDirectory())
  }

  // MARK: - Identity

  // Anonymous device id, generated on first access. Survives updates,
  // regenerates on reset(). The $SteplarkAlias: prefix marks it as
  // SDK-generated in event logs.
  var aliasId: String {
    if let existing = defaults.string(forKey: Key.aliasId), !existing.isEmpty {
      return existing
    }
    let new = "$SteplarkAlias:\(UUID().uuidString)"
    defaults.set(new, forKey: Key.aliasId)
    return new
  }

  // Set by Steplark.identify(userId:). Nil until the host calls it.
  var appUserId: String? {
    get { defaults.string(forKey: Key.appUserId) }
    set {
      if let v = newValue {
        defaults.set(v, forKey: Key.appUserId)
      } else {
        defaults.removeObject(forKey: Key.appUserId)
      }
    }
  }

  // MARK: - Picks + content version

  // Variant assignments from the last present response, sent back so the
  // server keeps stickiness across launches.
  var cachedPicks: [String: String] {
    get { defaults.dictionary(forKey: Key.cachedPicks) as? [String: String] ?? [:] }
    set { defaults.set(newValue, forKey: Key.cachedPicks) }
  }

  // Sent as X-SD-Content-Version so the server can 304 when unchanged.
  var contentVersion: String? {
    get { defaults.string(forKey: Key.contentVersion) }
    set {
      if let v = newValue {
        defaults.set(v, forKey: Key.contentVersion)
      } else {
        defaults.removeObject(forKey: Key.contentVersion)
      }
    }
  }

  // MARK: - API key bookkeeping

  // Key from the last configure(). On change the cached flow body must
  // be cleared — it's keyed to the owner, not the user.
  var lastApiKey: String? {
    get { defaults.string(forKey: Key.lastApiKey) }
    set { defaults.set(newValue, forKey: Key.lastApiKey) }
  }

  // MARK: - Cached flow body (on disk)

  // nil if absent or undecodable (corruption / schema change).
  func readCachedFlow() -> PresentResponse? {
    guard let data = try? Data(contentsOf: flowFile) else { return nil }
    return try? JSONDecoder().decode(PresentResponse.self, from: data)
  }

  // Best-effort, atomic. The next fetch rewrites on failure.
  func writeCachedFlow(_ response: PresentResponse) {
    do {
      let data = try JSONEncoder().encode(response)
      try data.write(to: flowFile, options: .atomic)
    } catch {
      print("[Steplark] flow.json write failed: \(error)")
    }
  }

  func clearCachedFlow() {
    try? FileManager.default.removeItem(at: flowFile)
  }

  // MARK: - Resume state

  // Long enough to bridge a few-day break, short enough that a week away
  // starts onboarding from the top.
  private static let resumeTTL: TimeInterval = 7 * 24 * 60 * 60

  // nil if missing, corrupt, or expired. Expired entries are wiped here.
  func readResumeState() -> ResumeState? {
    guard let data = defaults.data(forKey: Key.resumeState),
          let state = try? JSONDecoder().decode(ResumeState.self, from: data)
    else { return nil }
    if Date().timeIntervalSince(state.savedAt) > Self.resumeTTL {
      clearResumeState()
      return nil
    }
    return state
  }

  func saveResumeState(_ state: ResumeState) {
    guard let data = try? JSONEncoder().encode(state) else { return }
    defaults.set(data, forKey: Key.resumeState)
  }

  func clearResumeState() {
    defaults.removeObject(forKey: Key.resumeState)
  }

  // MARK: - Mutations

  // New id resets first, same id is a no-op, blank is dropped.
  func identify(userId: String) {
    let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if appUserId == trimmed { return }
    if appUserId != nil { reset() }
    appUserId = trimmed
  }

  // Clear user state and regenerate aliasId. The cached flow body is
  // owner-keyed and survives; resume state is user-scoped and is wiped.
  func reset() {
    defaults.removeObject(forKey: Key.appUserId)
    defaults.removeObject(forKey: Key.cachedPicks)
    defaults.removeObject(forKey: Key.resumeState)
    let new = "$SteplarkAlias:\(UUID().uuidString)"
    defaults.set(new, forKey: Key.aliasId)
  }

  // MARK: - Keys

  private enum Key {
    static let aliasId = "aliasId"
    static let appUserId = "appUserId"
    static let cachedPicks = "cachedPicks"
    static let contentVersion = "latestContentVersion"
    static let lastApiKey = "lastApiKey"
    static let resumeState = "resumeState"
  }
}
