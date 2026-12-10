import CryptoKit
import Foundation

/// Who issued a login, and so the only host its secret may ever be sent to.
nonisolated enum Issuer: Equatable, Sendable {
  case anthropic, chatgpt, opencode, openrouter
  /// Antigravity's own language server on this Mac, over plain HTTP.
  case antigravity(port: Int)

  var scheme: String { if case .antigravity = self { "http" } else { "https" } }

  var host: String {
    switch self {
    case .anthropic: "api.anthropic.com"
    case .chatgpt: "chatgpt.com"
    case .opencode: "opencode.ai"
    case .openrouter: "openrouter.ai"
    case .antigravity: "127.0.0.1"
    }
  }

  var port: Int? { if case .antigravity(let port) = self { port } else { nil } }

  /// Whether a request to `url` goes to this issuer and nowhere else.
  func owns(_ url: URL) -> Bool {
    url.scheme == scheme && url.host() == host && url.port == port && url.user() == nil
  }
}

/// A login's secret. It can't be encoded, printed, interpolated or reflected (each shows a placeholder); its only way
/// out is the request header for its own issuer. Its fingerprint and key hint are safe to keep and show.
nonisolated struct Secret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  private let value: String
  let issuer: Issuer

  init(_ value: String, issuer: Issuer) {
    self.value = value
    self.issuer = issuer
  }

  var description: String { "<secret>" }
  var debugDescription: String { "<secret>" }
  var customMirror: Mirror { Mirror(self, children: [:]) }

  /// The first 8 bytes of the secret's SHA-256, in hex: stable across runs, and changes when the token is renewed.
  var fingerprint: String { Self.fingerprint(of: value) }

  static func fingerprint(of text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  /// Enough of a key to recognise it and not enough to use it: its prefix up to the last `-` or `_` within the first
  /// 12 characters, "…", then its last 4 (`sk-or-v1-…4f2a`). Keys under 16 characters get just "…", and the prefix
  /// is dropped when it would leave fewer than 8 characters hidden.
  var hint: String {
    guard value.count >= 16 else { return "…" }
    let head = value.prefix(12)
    var prefix = head.lastIndex { $0 == "-" || $0 == "_" }.map { String(head[...$0]) } ?? ""
    if value.count - prefix.count - 4 < 8 { prefix = "" }
    return (Clean.text(prefix, max: 12) ?? "") + "…" + value.suffix(4)
  }

  /// Puts the secret in the request's header, only when the request goes to this secret's issuer.
  func authorize(_ request: inout URLRequest) -> Bool {
    guard let url = request.url, issuer.owns(url) else { return false }
    if case .antigravity = issuer {
      request.setValue(value, forHTTPHeaderField: "X-Codeium-Csrf-Token")
    } else {
      request.setValue("Bearer \(value)", forHTTPHeaderField: "Authorization")
    }
    return true
  }
}
