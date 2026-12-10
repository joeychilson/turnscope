import Foundation

nonisolated enum Failure: Error, Equatable, Sendable {
  /// The provider refused the login (401, or 403 with a JSON body).
  case refused
  /// An OAuth provider said the token expired: the agent renews it the next time it's used.
  case expired
  /// A 429: don't ask again before this.
  case paused(until: Date)
  /// Never reached the provider: no internet, a timeout, DNS, a refused or lost connection.
  case offline
  /// Anything else, including a wall in front of the provider and a reply with no limits in it.
  case failed
}

/// The one way a login leaves this Mac: a request to its own issuer, nowhere else, with no redirects, cookies, cache
/// or stored credentials, naming itself `Turnscope/<version>`.
nonisolated enum Request {
  static let session = privateSession(timeout: 15, resource: 15, delegate: NoRedirects())

  /// A session that keeps nothing: no cookies, cache or stored credentials (the update check's too).
  static func privateSession(timeout: TimeInterval, resource: TimeInterval, delegate: URLSessionDelegate? = nil)
    -> URLSession
  {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    configuration.timeoutIntervalForRequest = timeout
    configuration.timeoutIntervalForResource = resource
    configuration.httpAdditionalHeaders = ["User-Agent": "Turnscope/\(Env.version)"]
    return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }

  /// Sends the request with the secret in its header and returns the reply's body. Refused before anything is sent
  /// when the URL isn't the secret's issuer.
  static func send(
    _ url: URL, secret: Secret, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
    oauth: Bool = false
  ) async throws(Failure) -> Data {
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpBody = body
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    guard secret.authorize(&request) else { throw .failed }
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch {
      throw offline(error) ? .offline : .failed
    }
    guard let http = response as? HTTPURLResponse else { throw .failed }
    try check(status: http.statusCode, headers: http.allHeaderFields, body: data, oauth: oauth, now: Env.now())
    return data
  }

  /// What a reply's status means, per agents-and-providers.md "Answers".
  static func check(status: Int, headers: [AnyHashable: Any], body: Data, oauth: Bool, now: Date) throws(Failure) {
    switch status {
    case 200..<300:
      return
    case 401:
      let text = String(decoding: body.prefix(4096), as: UTF8.self).lowercased()
      throw oauth && text.contains("expired") ? .expired : .refused
    case 403:
      // A wall in front of the provider (Cloudflare, a captive page) isn't the provider refusing the login.
      let walled = header("cf-mitigated", in: headers) != nil || JSON.object(body) == nil
      throw walled ? .failed : .refused
    case 429:
      let wait = header("retry-after", in: headers).flatMap { retryAfter($0, now: now) } ?? 0
      throw .paused(until: now + max(wait, 300))
    default:
      throw .failed
    }
  }

  static func retryAfter(_ value: String, now: Date) -> TimeInterval? {
    if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)), seconds.isFinite { return seconds }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: value).map { $0.timeIntervalSince(now) }
  }

  private static func header(_ name: String, in headers: [AnyHashable: Any]) -> String? {
    headers.first { ($0.key as? String)?.lowercased() == name }?.value as? String
  }

  private static func offline(_ error: any Error) -> Bool {
    let codes: Set<URLError.Code> = [
      .notConnectedToInternet, .timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
      .networkConnectionLost, .internationalRoamingOff, .dataNotAllowed, .callIsActive,
    ]
    return (error as? URLError).map { codes.contains($0.code) } ?? false
  }
}

/// Never follow a redirect: the 3xx comes back as the reply (a failure for a login; the answer for the update check).
nonisolated final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
