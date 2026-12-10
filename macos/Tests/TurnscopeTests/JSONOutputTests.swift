#if DEBUG
import Foundation
import Testing
@testable import Turnscope

/// `turnscope --json` is a contract with scripts: field names never change and every key is always present.
@Suite struct JSONOutputTests {
  static let top: Set = ["schema", "at", "app_running", "newest_reading_at", "hidden_accounts", "accounts"]
  static let account: Set = [
    "id", "provider", "title", "nickname", "who", "plan", "email", "team", "key_hint", "section", "urgency", "status",
    "status_text", "in_use", "sessions", "signed_in", "saved_in", "not_running", "reading_at", "stale", "back_at",
    "paused_until", "headline", "limits",
  ]
  static let limit: Set = [
    "id", "name", "unit", "currency", "left", "total", "percent_left", "resets_at", "window_seconds", "rolling",
    "time_left_percent", "pace", "runs_out_at", "runs_out_rough", "stops_account", "add_on", "pool", "urgency",
  ]

  @Test func fieldNames() throws {
    let snapshot = Snapshot(of: SampleState.make(at: now), at: now)
    let root = try #require(JSON.object(try JSONOutput.data(snapshot, appRunning: true)))
    #expect(Set(root.keys) == Self.top)
    #expect(root.number("schema") == 1)
    #expect(root.bool("app_running") == true)
    #expect(root.number("hidden_accounts") == 2)
    let accounts = root.objects("accounts")
    #expect(accounts.count == snapshot.shownRows.count)
    for account in accounts {
      #expect(Set(account.keys) == Self.account)
      for limit in account.objects("limits") { #expect(Set(limit.keys) == Self.limit) }
    }
    let statuses = Set(accounts.compactMap { $0.string("status") })
    #expect(statuses == ["checking", "waiting-for-network", "loads-next-time", "no-reading", "sign-in-again",
                         "key-refused"])
    let sections = Set(accounts.compactMap { $0.string("section") })
    #expect(sections == ["pending", "in-use", "ready", "out", "needs-attention"])
  }

  @Test func valuesAreTyped() throws {
    let snapshot = Snapshot(of: SampleState.make(at: now), at: now)
    let accounts = try #require(JSON.object(try JSONOutput.data(snapshot, appRunning: false))).objects("accounts")
    let max = try #require(accounts.first { $0.string("title") == "Claude Max" })
    #expect(max.string("section") == "in-use")
    #expect(max.string("urgency") == "low")
    #expect(max.string("headline") == "session")
    #expect(max["signed_in"] as? [String] == ["claude-code"])
    let session = try #require(max.objects("limits").first { $0.string("id") == "session" })
    #expect(session.number("percent_left") == 18)
    #expect(session.string("runs_out_at") != nil)
    #expect(session.bool("runs_out_rough") == false)
    let money = try #require(max.objects("limits").first { $0.string("unit") == "money" })
    #expect(money.string("currency") == "USD")
    #expect(money.bool("add_on") == true)
  }
}
#endif
