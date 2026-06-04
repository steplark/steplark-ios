import Foundation
import UIKit

// HTTP client. Two endpoints: POST /api/v1/present (fetch a flow) and
// POST /api/v1/event (telemetry).

// Backend failures, mapped to SteplarkError by asSteplarkError so the
// delegate only sees the public type.
enum NetworkError: Error, Sendable {
  case malformedURL
  case transport(URLError)
  case decoding(Error)
  case invalidApiKey
  case noActiveCampaign(placement: String)
  case campaignHasNoVariants(campaignId: String)
  case temporarilyUnavailable
  case badRequest(message: String)
  case unexpectedStatus(Int)

  var asSteplarkError: SteplarkError {
    switch self {
    case .malformedURL, .decoding, .badRequest, .unexpectedStatus:
      return .loadFailed(reason: String(describing: self))
    case .transport:
      // Any URLError → generic load failure; recovery is the retry UI.
      return .loadFailed(reason: "Network unreachable")
    case .invalidApiKey:
      return .apiKeyInvalid
    case .noActiveCampaign(let placement):
      return .noActiveCampaign(placement: placement)
    case .campaignHasNoVariants(let campaignId):
      return .campaignHasNoVariants(campaignId: campaignId)
    case .temporarilyUnavailable:
      return .temporarilyUnavailable
    }
  }
}

private struct PresentErrorBody: Decodable {
  let error: String
  let placement: String?
  let campaignId: String?
  let message: String?
}

// One instance per configure(). Sendable for use from telemetry tasks.
final class Network: @unchecked Sendable {

  private let apiKey: String
  private let environment: SteplarkEnvironment
  private let session: URLSession
  // Host app version, cached so it isn't re-read per request.
  private let appVersion: String
  // SDK version, hand-bumped on release, so the server can spot old clients.
  private let sdkVersion: String
  private let osVersion: String

  init(
    apiKey: String,
    environment: SteplarkEnvironment,
    session: URLSession = .shared,
    appVersion: String? = nil,
    sdkVersion: String = "0.1.0",
    osVersion: String? = nil
  ) {
    self.apiKey = apiKey
    self.environment = environment
    self.session = session
    self.appVersion = appVersion
      ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
      ?? "unknown"
    self.sdkVersion = sdkVersion
    self.osVersion = osVersion ?? UIDevice.current.systemVersion
  }

  // MARK: - getPresent

  // 200 → fresh flow; 304 → notModified (only when contentVersion
  // matches and no new picks were made).
  func getPresent(
    placement: String,
    aliasId: String,
    appUserId: String?,
    sessionId: String,
    cachedPicks: [String: String],
    contentVersion: String?
  ) async throws -> PresentResult {
    guard let url = URL(string: "/api/v1/present", relativeTo: environment.baseURL) else {
      throw NetworkError.malformedURL
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    injectStandardHeaders(into: &request)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let contentVersion = contentVersion {
      request.setValue(contentVersion, forHTTPHeaderField: "X-SD-Content-Version")
    }

    let body = PresentRequest(
      placement: placement,
      appUserId: appUserId,
      aliasId: aliasId,
      sessionId: sessionId,
      cachedPicks: cachedPicks
    )
    request.httpBody = try JSONEncoder().encode(body)

    let (data, response) = try await perform(request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0

    switch status {
    case 200:
      do {
        let decoded = try JSONDecoder().decode(PresentResponse.self, from: data)
        return .fresh(decoded)
      } catch {
        throw NetworkError.decoding(error)
      }
    case 304:
      return .notModified
    case 400:
      let body = try? JSONDecoder().decode(PresentErrorBody.self, from: data)
      throw NetworkError.badRequest(message: body?.message ?? "bad request")
    case 401:
      throw NetworkError.invalidApiKey
    case 404:
      let body = try? JSONDecoder().decode(PresentErrorBody.self, from: data)
      throw NetworkError.noActiveCampaign(placement: body?.placement ?? placement)
    case 422:
      let body = try? JSONDecoder().decode(PresentErrorBody.self, from: data)
      throw NetworkError.campaignHasNoVariants(campaignId: body?.campaignId ?? "")
    case 503:
      throw NetworkError.temporarilyUnavailable
    default:
      throw NetworkError.unexpectedStatus(status)
    }
  }

  // MARK: - sendEvents

  // 204 on success. Throws on transport/auth failure; the caller drops it.
  func sendEvents(_ events: [SdkEvent]) async throws {
    guard !events.isEmpty else { return }
    guard let url = URL(string: "/api/v1/event", relativeTo: environment.baseURL) else {
      throw NetworkError.malformedURL
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    injectStandardHeaders(into: &request)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(EventBatch(events: events))

    let (_, response) = try await perform(request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    switch status {
    case 204:
      return
    case 400:
      throw NetworkError.badRequest(message: "event batch rejected")
    case 401:
      throw NetworkError.invalidApiKey
    default:
      throw NetworkError.unexpectedStatus(status)
    }
  }

  // MARK: - Helpers

  private func injectStandardHeaders(into request: inout URLRequest) {
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("ios", forHTTPHeaderField: "X-SD-Platform")
    request.setValue(sdkVersion, forHTTPHeaderField: "X-SD-SDK-Version")
    request.setValue(appVersion, forHTTPHeaderField: "X-SD-App-Version")
    request.setValue(osVersion, forHTTPHeaderField: "X-SD-OS-Version")
    // Build channel (production / testflight / xcode). See AppEnvironment.
    request.setValue(AppEnvironment.current.rawValue, forHTTPHeaderField: "X-SD-Environment")
  }

  // Wraps data(for:) so URLErrors surface as NetworkError.transport.
  private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
    do {
      return try await session.data(for: request)
    } catch let error as URLError {
      throw NetworkError.transport(error)
    } catch {
      throw NetworkError.decoding(error)
    }
  }
}
