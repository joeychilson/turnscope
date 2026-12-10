import SwiftUI
import Observation

/// Settings › Agents: the limits tool's switch in each agent, then the `turnscope` command. A copy running from its
/// disk image says so first, and nothing below can be pointed at it.
struct AgentsPage: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let onImage = model.updates.place == .diskImage
    PageLayout(header: { PageHeader(title: Wording.agents) }, content: {
      VStack(alignment: .leading, spacing: 3) {
        if onImage { DiskImageNote().padding(.bottom, 4) }
        VStack(alignment: .leading, spacing: 3) {
          VStack(alignment: .leading, spacing: 1) {
            SettingsCaption(text: Wording.limitsTool, top: 0)
            Text(Wording.limitsToolAbout)
              .font(Theme.line)
              .foregroundStyle(Color.hintText)
              .padding(.horizontal, Theme.margin)
          }
          .padding(.bottom, 2)
          ForEach(Agent.allCases, id: \.self) { AgentRow(agent: $0) }
          SettingsCaption(text: Wording.commandLine)
          CommandRow()
        }
        .disabled(onImage)
        .opacity(onImage ? 0.5 : 1)
      }
      .padding(.bottom, 12)
    }, footer: { EmptyView() })
  }
}

private struct DiskImageNote: View {
  var body: some View {
    HStack(spacing: 0) {
      Image(systemName: "externaldrive").font(.system(size: 13)).foregroundStyle(Color.amber).settingsLeading()
      VStack(alignment: .leading, spacing: 1) {
        Text(Wording.diskImage).font(Theme.settingsRow)
        Text(Wording.moveToApplications).font(Theme.line)
      }
      .foregroundStyle(Color.primaryText)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, Theme.margin)
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }
}

private struct AgentRow: View {
  let agent: Agent
  @Environment(PanelModel.self) private var model

  var body: some View {
    let tools = model.limitsTools
    let installed = model.snapshot.installedAgents.contains(agent)
    let note = model.wording.limitsToolNote(installed: installed, status: tools.statuses?[agent],
                                            updating: tools.updating.contains(agent), problem: tools.problems[agent])
    HStack(spacing: 0) {
      HStack(spacing: 0) {
        MarkView(name: Mark.name(agent), tint: installed ? nil : .tertiaryText).settingsLeading()
        VStack(alignment: .leading, spacing: 1) {
          Text(agent.name).font(Theme.settingsRow).foregroundStyle(installed ? Color.primaryText : .tertiaryText)
          if let note {
            Text(note.text)
              .font(Theme.line)
              .foregroundStyle(note.amber ? Color.amber : installed ? .secondaryText : .tertiaryText)
              .lineLimit(1)
              .truncationMode(.middle)
          }
        }
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 8)
      if installed {
        ItemSwitch(label: model.wording.limitsToolSwitch(agent), item: .limitsTool(agent), isOn: tools.isOn(agent))
      }
    }
    .padding(.horizontal, Theme.margin)
    .frame(minHeight: 32)
  }
}

private struct CommandRow: View {
  @Environment(PanelModel.self) private var model

  var body: some View {
    let link = model.commandLink
    HStack(spacing: 0) {
      HStack(spacing: 0) {
        Image(systemName: "apple.terminal").font(.system(size: 13)).foregroundStyle(Color.secondaryText)
          .settingsLeading()
        VStack(alignment: .leading, spacing: 1) {
          Text(Wording.command).font(.system(size: 13).monospaced()).foregroundStyle(Color.primaryText)
          // Room for the line is kept while the login shell is asked, so the row doesn't grow under the pointer.
          Text(link.problem ?? link.status.map(model.wording.commandStatus) ?? " ")
            .font(Theme.line)
            .foregroundStyle(link.problem != nil ? Color.amber : .secondaryText)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 8)
      if let action = link.action {
        SmallButton(title: model.wording.commandAction(action), item: .commandLink,
                    spoken: "\(model.wording.commandAction(action)) the turnscope command")
          .opacity(link.busy ? 0.5 : 1)
      }
    }
    .padding(.horizontal, Theme.margin)
    .frame(minHeight: 32)
  }
}

/// The limits tool in each installed agent, as Settings shows it. Agents' configs are read off the main actor each
/// time Settings opens; the last reading stays meanwhile, so the value doesn't flash. A flip shows at once and is
/// applied off the main actor, one after another per agent; only the latest flip's outcome lands, so a second flip
/// that finishes before the first never flashes the first one's result.
@MainActor @Observable final class LimitsTools {
  /// Nil until the first read finishes.
  private(set) var statuses: [Agent: LimitsToolStatus]?
  /// Where each switch was flipped to, while that's being applied.
  private(set) var flipped: [Agent: Bool] = [:]
  /// Agents whose change has taken long enough to say "Updating…".
  private(set) var updating: Set<Agent> = []
  private(set) var problems: [Agent: String] = [:]
  private(set) var failed: [Agent] = []

  @ObservationIgnored private let engine: Engine
  @ObservationIgnored private var changes: [Agent: Task<Void, Never>] = [:]
  @ObservationIgnored private var flips: [Agent: Int] = [:]

  init(engine: Engine) { self.engine = engine }

  func isOn(_ agent: Agent) -> Bool { flipped[agent] ?? (statuses?[agent] == .on) }

  func refresh(_ agents: [Agent]) async {
    let read = await withTaskGroup(of: (Agent, Result<LimitsToolStatus, LimitsToolFailure>).self) { group in
      for agent in agents { group.addTask { (agent, await Self.status(agent)) } }
      var read: [Agent: Result<LimitsToolStatus, LimitsToolFailure>] = [:]
      for await (agent, result) in group { read[agent] = result }
      return read
    }
    // A fresh reading replaces the last one and any failure; an agent mid-change keeps what it shows, and its change
    // reads it again when done.
    var statuses = statuses ?? [:], problems = problems, failed = failed
    for (agent, result) in read where changes[agent] == nil {
      statuses[agent] = try? result.get()
      problems[agent] = result.failure?.message
      failed.removeAll { $0 == agent }
    }
    if statuses != self.statuses { self.statuses = statuses }
    if problems != self.problems { self.problems = problems }
    if failed != self.failed { self.failed = failed }
  }

  func flip(_ agent: Agent) {
    let on = !isOn(agent)
    flipped[agent] = on
    let flip = flips[agent, default: 0] + 1
    flips[agent] = flip
    let previous = changes[agent]
    changes[agent] = Task {
      await previous?.value
      let slow = Task {
        guard (try? await Task.sleep(for: .seconds(0.3))) != nil, flips[agent] == flip else { return }
        updating.insert(agent)
      }
      let problem = await apply(on, in: agent)
      let status = await Self.status(agent)
      slow.cancel()
      guard flips[agent] == flip else { return }
      changes[agent] = nil
      flipped[agent] = nil
      updating.remove(agent)
      var statuses = statuses ?? [:]
      statuses[agent] = try? status.get()
      self.statuses = statuses
      problems[agent] = problem ?? status.failure?.message
      failed.removeAll { $0 == agent }
      if problem != nil { failed.append(agent) }
    }
  }

  private func apply(_ on: Bool, in agent: Agent) async -> String? {
    let tool = LimitsTool(agent)
    let made = engine.state.madeConfig[agent] ?? 0
    do throws(LimitsToolFailure) {
      if on {
        let next = try await tool.turnOn(made: made)
        engine.update { $0.madeConfig[agent] = next }
      } else {
        try await tool.turnOff(made: made)
        engine.update { $0.madeConfig[agent] = nil }
      }
      // Saved now: a copy killed before the usual save would forget what to take out when it's turned off.
      engine.flush()
      return nil
    } catch {
      return error.message
    }
  }

  private nonisolated static func status(_ agent: Agent) async -> Result<LimitsToolStatus, LimitsToolFailure> {
    do throws(LimitsToolFailure) { return .success(try await LimitsTool(agent).status()) } catch { return .failure(error) }
  }
}

private extension Result {
  var failure: Failure? {
    if case .failure(let failure) = self { failure } else { nil }
  }
}

/// The `turnscope` command as Settings › Agents shows it: what answers to the name, and the one thing its button does
/// about it (Install, Replace or Add to PATH). The status asks a login shell, so it's read off the main actor when the
/// page opens and again after each press; the last reading stays meanwhile.
@MainActor @Observable final class CommandLinkState {
  nonisolated enum Action { case install, replace, addToPath }

  private(set) var status: CommandLinkStatus?
  private(set) var problem: String?
  private(set) var busy = false

  var action: Action? {
    switch status {
    case .notInstalled?, .otherProgram(_, canInstall: true)?: .install
    case .anotherCopy(_, canReplace: true)?: .replace
    case .linkNotOnPath(canAdd: true)?: .addToPath
    default: nil
    }
  }

  func refresh() async {
    let status = await CommandLink().status()
    if status != self.status { self.status = status }
  }

  func press() async {
    guard let action, !busy else { return }
    busy = true
    let link = CommandLink()
    do throws(CommandLinkFailure) {
      switch action {
      case .install: try await link.install()
      case .replace: try await link.replace()
      case .addToPath: try await link.addToPath()
      }
      problem = nil
    } catch {
      problem = error.message
    }
    await refresh()
    busy = false
  }
}
