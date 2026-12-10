import Foundation

/// A JSON object from outside (an agent's file, a provider's reply), read leniently: a field of the wrong type is
/// just absent, so one malformed field never discards the rest.
typealias JSONObject = [String: Any]

nonisolated enum JSON {
  static func object(_ data: Data) -> JSONObject? {
    (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? JSONObject
  }

  /// A finite number, or a string holding one. Booleans aren't numbers.
  static func number(_ value: Any?) -> Double? {
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      let double = number.doubleValue
      return double.isFinite ? double : nil
    }
    if let string = value as? String, let double = Double(string.trimmingCharacters(in: .whitespaces)),
      double.isFinite
    {
      return double
    }
    return nil
  }

  static func date(_ value: Any?) -> Date? {
    if let string = value as? String {
      if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) { return date }
      if let date = try? Date.ISO8601FormatStyle().parse(string) { return date }
    }
    guard let number = number(value) else { return nil }
    return Date(timeIntervalSince1970: number > 1e11 ? number / 1000 : number)
  }

  /// A reset, unless it's more than a year away either way: a zero date would make a used-up limit look full.
  static func reset(_ value: Any?, now: Date) -> Date? {
    date(value).flatMap { abs($0.timeIntervalSince(now)) <= 366 * 86400 ? $0 : nil }
  }
}

nonisolated extension Dictionary where Key == String, Value == Any {
  func object(_ key: String) -> JSONObject? { self[key] as? JSONObject }
  func objects(_ key: String) -> [JSONObject] { (self[key] as? [Any])?.compactMap { $0 as? JSONObject } ?? [] }
  func number(_ key: String) -> Double? { JSON.number(self[key]) }
  func bool(_ key: String) -> Bool? {
    (self[key] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }
  }

  /// A non-empty string.
  func string(_ key: String) -> String? {
    (self[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
  }
}

/// Text from outside (providers, agent files) is cleaned before anyone sees it: control and line-breaking characters
/// become spaces, runs of spaces collapse, and long text is cut with "…" so it never breaks a row or a line of output.
nonisolated enum Clean {
  static let plan = 16
  static let limitName = 20
  static let email = 254
  static let nickname = 40

  static func text(_ raw: String?, max: Int) -> String? {
    guard let raw else { return nil }
    var out = ""
    var pendingSpace = false
    for scalar in raw.unicodeScalars {
      if isSpace(scalar) {
        pendingSpace = !out.isEmpty
        continue
      }
      if pendingSpace { out.unicodeScalars.append(" ") }
      pendingSpace = false
      out.unicodeScalars.append(scalar)
    }
    guard !out.isEmpty else { return nil }
    return out.count <= max ? out : String(out.prefix(max - 1)) + "…"
  }

  private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator, .format: true
    default: false
    }
  }
}
